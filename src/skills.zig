//! Reusable skills stored under `<data_dir>/skills/<name>/SKILL.md`.
//!
//! Skills are Markdown instruction files with optional YAML-ish frontmatter
//! (`name:` and `description:`). The body follows the frontmatter and is what
//! the model receives when it loads the skill. Nothing here stores secrets,
//! and installed files are written with 0600 permissions like config/sessions.

const std = @import("std");
const Io = std.Io;
const config = @import("config.zig");

pub const max_skill_bytes: usize = 256 * 1024;
pub const max_name_len: usize = 64;
pub const max_description_len: usize = 160;

pub const Summary = struct {
    name: []u8,
    description: []u8,

    pub fn deinit(self: *Summary, gpa: std.mem.Allocator) void {
        gpa.free(self.name);
        gpa.free(self.description);
        self.* = undefined;
    }
};

pub fn freeSummaries(gpa: std.mem.Allocator, items: []Summary) void {
    if (items.len == 0) return;
    for (items) |*s| s.deinit(gpa);
    gpa.free(items);
}

pub fn isValidName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_len) return false;
    for (name) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_')) return false;
    }
    return true;
}

/// Derive a safe skill name from arbitrary text (URL stem, file stem, title).
/// Returns an empty slice when nothing usable remains.
pub fn sanitizeName(a: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var last_dash = false;
    for (raw) |c| {
        if (out.items.len >= max_name_len) break;
        if (std.ascii.isAlphanumeric(c)) {
            try out.append(a, std.ascii.toLower(c));
            last_dash = false;
        } else if (out.items.len > 0 and !last_dash) {
            try out.append(a, '-');
            last_dash = true;
        }
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == '-') {
        _ = out.pop();
    }
    return out.toOwnedSlice(a);
}

pub const Meta = struct {
    name: ?[]const u8 = null,
    description: ?[]const u8 = null,
    /// Byte offset where the body starts (after the closing fence).
    body_start: usize = 0,
};

fn trimLine(line: []const u8) []const u8 {
    return std.mem.trim(u8, line, " \t\r");
}

fn unquote(raw: []const u8) []const u8 {
    const v = std.mem.trim(u8, raw, " \t");
    if (v.len >= 2) {
        const first = v[0];
        if ((first == '"' or first == '\'') and v[v.len - 1] == first) {
            return v[1 .. v.len - 1];
        }
    }
    return v;
}

/// Parse optional leading frontmatter. Never allocates; slices point into `text`.
pub fn parseMeta(text: []const u8) Meta {
    const first_nl = std.mem.indexOfScalar(u8, text, '\n') orelse return .{};
    if (!std.mem.eql(u8, trimLine(text[0..first_nl]), "---")) return .{};
    var meta: Meta = .{};
    var pos = first_nl + 1;
    while (pos <= text.len) {
        const nl = std.mem.indexOfScalarPos(u8, text, pos, '\n') orelse text.len;
        const line = text[pos..nl];
        const trimmed = trimLine(line);
        if (std.mem.eql(u8, trimmed, "---") or std.mem.eql(u8, trimmed, "...")) {
            meta.body_start = if (nl < text.len) nl + 1 else text.len;
            return meta;
        }
        if (std.mem.indexOfScalar(u8, line, ':')) |colon| {
            const key = std.mem.trim(u8, line[0..colon], " \t");
            const raw_val = std.mem.trim(u8, line[colon + 1 ..], " \t\r");
            if (std.ascii.eqlIgnoreCase(key, "name")) meta.name = unquote(raw_val) else if (std.ascii.eqlIgnoreCase(key, "description")) meta.description = unquote(raw_val);
        }
        if (nl >= text.len) break;
        pos = nl + 1;
    }
    return .{};
}

/// Collapse whitespace, strip lightweight Markdown decoration, and clip to a
/// single line suitable for menu rows and frontmatter.
pub fn clipDescription(a: std.mem.Allocator, raw: []const u8) ![]u8 {
    var one: std.ArrayList(u8) = .empty;
    defer one.deinit(a);
    var pending_space = false;
    for (raw) |c| {
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
            if (one.items.len > 0) pending_space = true;
            continue;
        }
        if (pending_space) {
            try one.append(a, ' ');
            pending_space = false;
        }
        try one.append(a, c);
    }
    var text: []const u8 = one.items;
    while (text.len > 0 and (text[0] == '#' or text[0] == '>' or text[0] == '-' or text[0] == '*' or text[0] == '+' or text[0] == ' ')) {
        text = text[1..];
    }
    text = std.mem.trim(u8, text, " \t");
    if (text.len <= max_description_len) return a.dupe(u8, text);
    var end: usize = max_description_len;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return std.fmt.allocPrint(a, "{s}…", .{text[0..end]});
}

fn fallbackDescription(body: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        if (line[0] == '#') continue;
        if (std.mem.startsWith(u8, line, "```")) continue;
        if (std.mem.eql(u8, line, "---")) continue;
        return line;
    }
    return "";
}

pub const Prepared = struct {
    name: []u8,
    description: []u8,
    /// Slice into the original input text.
    body: []const u8,
    canonical: []u8,

    pub fn deinit(self: *Prepared, gpa: std.mem.Allocator) void {
        gpa.free(self.name);
        gpa.free(self.description);
        gpa.free(self.canonical);
        self.* = undefined;
    }
};

/// Validate skill text and build its normalized on-disk form. `fallback_name`
/// supplies the name when frontmatter omits one (for example a URL/file stem).
pub fn prepare(a: std.mem.Allocator, text: []const u8, fallback_name: []const u8) !Prepared {
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) return error.EmptySkill;
    const meta = parseMeta(text);
    const body_raw = text[meta.body_start..];
    const body = std.mem.trim(u8, body_raw, " \t\r\n");
    if (body.len == 0) return error.NoBody;

    var name_buf: []u8 = undefined;
    if (meta.name) |mn| {
        const t = std.mem.trim(u8, mn, " \t");
        if (t.len > 0) {
            if (!isValidName(t)) return error.InvalidName;
            name_buf = try a.dupe(u8, t);
        } else {
            name_buf = try sanitizeName(a, fallback_name);
        }
    } else {
        name_buf = try sanitizeName(a, fallback_name);
    }
    errdefer a.free(name_buf);
    if (!isValidName(name_buf)) return error.InvalidName;

    var desc_buf: []u8 = undefined;
    if (meta.description) |md| {
        const t = std.mem.trim(u8, md, " \t");
        if (t.len > 0) {
            desc_buf = try clipDescription(a, t);
        } else {
            desc_buf = try clipDescription(a, fallbackDescription(body));
        }
    } else {
        desc_buf = try clipDescription(a, fallbackDescription(body));
    }
    errdefer a.free(desc_buf);
    if (desc_buf.len == 0) {
        a.free(desc_buf);
        desc_buf = try a.dupe(u8, name_buf);
    }

    const canonical = try std.fmt.allocPrint(
        a,
        "---\nname: {s}\ndescription: {s}\n---\n\n{s}\n",
        .{ name_buf, desc_buf, body },
    );
    errdefer a.free(canonical);
    return .{
        .name = name_buf,
        .description = desc_buf,
        .body = body,
        .canonical = canonical,
    };
}

fn renderInstructions(a: std.mem.Allocator, name: []const u8, description: []const u8, body: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        a,
        "Skill: {s}\nDescription: {s}\n\n{s}\n",
        .{ name, description, body },
    );
}

fn nameLess(x: []const u8, y: []const u8) bool {
    const n = @min(x.len, y.len);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const a = std.ascii.toLower(x[i]);
        const b = std.ascii.toLower(y[i]);
        if (a != b) return a < b;
    }
    return x.len < y.len;
}

fn skillFilePath(gpa: std.mem.Allocator, dir: []const u8, name: []const u8) ![]u8 {
    return std.fs.path.join(gpa, &.{ dir, name, "SKILL.md" });
}

/// Read a single skill's full instructions from `<dir>/<name>/SKILL.md`
/// (falling back to `<dir>/<name>.md`). Returns null when no such skill exists.
pub fn readSkill(io: Io, a: std.mem.Allocator, dir: []const u8, name: []const u8) !?[]u8 {
    if (!isValidName(name)) return null;
    const nested = try skillFilePath(a, dir, name);
    defer a.free(nested);
    var data_opt: ?[]u8 = null;
    if (Io.Dir.cwd().readFileAlloc(io, nested, a, .limited(max_skill_bytes))) |data| {
        data_opt = data;
    } else |_| {
        const flat_name = try std.fmt.allocPrint(a, "{s}.md", .{name});
        defer a.free(flat_name);
        const flat = try std.fs.path.join(a, &.{ dir, flat_name });
        defer a.free(flat);
        if (Io.Dir.cwd().readFileAlloc(io, flat, a, .limited(max_skill_bytes))) |data| {
            data_opt = data;
        } else |_| {}
    }
    const data = data_opt orelse return null;
    defer a.free(data);
    var prep = prepare(a, data, name) catch return null;
    defer prep.deinit(a);
    return try renderInstructions(a, prep.name, prep.description, prep.body);
}

/// List all valid skills in `dir`, sorted by name.
pub fn loadAll(io: Io, a: std.mem.Allocator, dir: []const u8) ![]Summary {
    var d = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return &.{},
        else => return err,
    };
    defer d.close(io);

    var out: std.ArrayList(Summary) = .empty;
    errdefer {
        for (out.items) |*s| s.deinit(a);
        out.deinit(a);
    }

    var it = d.iterate();
    while (try it.next(io)) |entry| {
        var full_path: ?[]u8 = null;
        var fallback: []const u8 = entry.name;
        defer if (full_path) |p| a.free(p);

        switch (entry.kind) {
            .directory => {
                const path = try skillFilePath(a, dir, entry.name);
                full_path = path;
                fallback = entry.name;
            },
            .file, .sym_link => {
                if (!std.mem.endsWith(u8, entry.name, ".md")) continue;
                const stem = entry.name[0 .. entry.name.len - 3];
                if (std.ascii.eqlIgnoreCase(stem, "SKILL")) continue;
                fallback = stem;
                full_path = try std.fs.path.join(a, &.{ dir, entry.name });
            },
            else => continue,
        }

        const data = Io.Dir.cwd().readFileAlloc(io, full_path.?, a, .limited(max_skill_bytes)) catch continue;
        defer a.free(data);
        var prep = prepare(a, data, fallback) catch continue;
        defer prep.deinit(a);

        const dup_name = try a.dupe(u8, prep.name);
        errdefer a.free(dup_name);
        const dup_desc = try a.dupe(u8, prep.description);
        errdefer a.free(dup_desc);
        try out.append(a, .{ .name = dup_name, .description = dup_desc });
    }

    std.mem.sort(Summary, out.items, {}, struct {
        fn lt(_: void, x: Summary, y: Summary) bool {
            return nameLess(x.name, y.name);
        }
    }.lt);
    return out.toOwnedSlice(a);
}

pub const Outcome = union(enum) {
    installed: []u8,
    failed: []u8,
    out_of_memory,

    pub fn deinit(self: *Outcome, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .installed => |m| gpa.free(m),
            .failed => |m| gpa.free(m),
            .out_of_memory => {},
        }
        self.* = undefined;
    }
};

fn failOutcome(a: std.mem.Allocator, comptime fmt: []const u8, args: anytype) Outcome {
    return .{ .failed = std.fmt.allocPrint(a, fmt, args) catch return .out_of_memory };
}

fn prepareErrorOutcome(a: std.mem.Allocator, err: anyerror) Outcome {
    return switch (err) {
        error.EmptySkill => failOutcome(a, "The skill file is empty.", .{}),
        error.NoBody => failOutcome(a, "The skill has no instructions after its frontmatter.", .{}),
        error.InvalidName => failOutcome(a, "Skill names must be 1-64 characters of letters, numbers, \"-\" or \"_\".", .{}),
        else => failOutcome(a, "Could not prepare the skill: {s}", .{@errorName(err)}),
    };
}

/// Validate `text` and write it as `<dir>/<name>/SKILL.md` with mode 0600.
pub fn installFromText(io: Io, a: std.mem.Allocator, dir: []const u8, text: []const u8, fallback_name: []const u8) Outcome {
    var prep = prepare(a, text, fallback_name) catch |err| return prepareErrorOutcome(a, err);
    defer prep.deinit(a);
    const path = skillFilePath(a, dir, prep.name) catch |err| {
        return failOutcome(a, "Could not build the skill path: {s}", .{@errorName(err)});
    };
    defer a.free(path);
    config.writePrivateFile(io, path, prep.canonical) catch |err| {
        return failOutcome(a, "Could not save skill \"{s}\": {s}", .{ prep.name, @errorName(err) });
    };
    return .{ .installed = std.fmt.allocPrint(a, "Installed skill \"{s}\".", .{prep.name}) catch return .out_of_memory };
}

fn stripUrlDecor(url: []const u8) []const u8 {
    var s = url;
    if (std.mem.indexOfAny(u8, s, "?#")) |i| s = s[0..i];
    while (s.len > 0 and s[s.len - 1] == '/') s = s[0 .. s.len - 1];
    return s;
}

fn nameFromPathOrUrl(a: std.mem.Allocator, source: []const u8) ![]u8 {
    const clean = stripUrlDecor(source);
    if (clean.len == 0) return a.dupe(u8, "");
    var base = std.fs.path.basename(clean);
    if (base.len == 0) base = clean;
    const lower_md = base.len >= 3 and std.ascii.eqlIgnoreCase(base[base.len - 3 ..], ".md");
    if (lower_md) {
        const stem = base[0 .. base.len - 3];
        if (std.ascii.eqlIgnoreCase(stem, "skill")) {
            const parent = std.fs.path.dirname(clean);
            if (parent) |p| {
                const pbase = std.fs.path.basename(p);
                if (pbase.len > 0) return sanitizeName(a, pbase);
            }
        }
        return sanitizeName(a, stem);
    }
    return sanitizeName(a, base);
}

/// Install from an HTTP(S) URL, a `file://` URL, or a local path (relative to
/// `cwd`, absolute, or `~/...`). Directories resolve to `<dir>/SKILL.md`.
pub fn installFromSource(
    io: Io,
    a: std.mem.Allocator,
    env: ?*const std.process.Environ.Map,
    cwd: []const u8,
    dir: []const u8,
    raw_source: []const u8,
) Outcome {
    const source = std.mem.trim(u8, raw_source, " \t\r\n");
    if (source.len == 0) return failOutcome(a, "Paste a link or local path to a skill file.", .{});

    if (std.mem.startsWith(u8, source, "http://") or std.mem.startsWith(u8, source, "https://")) {
        for (source) |c| {
            if (c <= 0x20 or c == 0x7f) return failOutcome(a, "The link contains whitespace or control characters.", .{});
        }
        var maxbuf: [24]u8 = undefined;
        const max_arg = std.fmt.bufPrint(&maxbuf, "{d}", .{max_skill_bytes}) catch unreachable;
        const run = std.process.run(a, io, .{
            .argv = &.{
                "curl",
                "-fsSL",
                "--compressed",
                "--max-time",
                "25",
                "--connect-timeout",
                "10",
                "--proto",
                "=http,https",
                "--proto-redir",
                "=http,https",
                "--max-redirs",
                "5",
                "--max-filesize",
                max_arg,
                "-A",
                "Zaid/1.0 (terminal agent; skill-install)",
                "--",
                source,
            },
            .cwd = .{ .path = cwd },
            .environ_map = env,
            .stdout_limit = .limited(max_skill_bytes + 16 * 1024),
            .stderr_limit = .limited(64 * 1024),
            .reserve_amount = 4096,
            .timeout = .{ .duration = .{ .raw = Io.Duration.fromSeconds(35), .clock = .awake } },
        }) catch |err| switch (err) {
            error.Timeout => return failOutcome(a, "Download timed out.", .{}),
            error.StreamTooLong => return failOutcome(a, "Skill file is too large (limit {d} bytes).", .{max_skill_bytes}),
            else => return failOutcome(a, "Could not run curl: {s}", .{@errorName(err)}),
        };
        defer a.free(run.stdout);
        defer a.free(run.stderr);
        const code: ?u8 = switch (run.term) {
            .exited => |c| c,
            else => null,
        };
        if (code) |c| {
            if (c != 0) {
                if (c == 28) return failOutcome(a, "Download timed out.", .{});
                if (c == 63) return failOutcome(a, "Skill file is too large (limit {d} bytes).", .{max_skill_bytes});
                const err_trim = std.mem.trim(u8, run.stderr, " \t\r\n");
                if (err_trim.len > 0) {
                    var end = @min(err_trim.len, 200);
                    while (end > 0 and (err_trim[end] & 0xC0) == 0x80) end -= 1;
                    return failOutcome(a, "Download failed: {s}", .{err_trim[0..end]});
                }
                return failOutcome(a, "Download failed (curl exit {d}).", .{c});
            }
        } else {
            return failOutcome(a, "Download terminated unexpectedly.", .{});
        }
        const fallback = nameFromPathOrUrl(a, source) catch return failOutcome(a, "Out of memory.", .{});
        defer a.free(fallback);
        return installFromText(io, a, dir, run.stdout, fallback);
    }

    var path_buf: []u8 = undefined;
    if (std.mem.startsWith(u8, source, "file://")) {
        const rest = source["file://".len..];
        path_buf = a.dupe(u8, rest) catch return failOutcome(a, "Out of memory.", .{});
    } else if (std.mem.startsWith(u8, source, "~/")) {
        const home: []const u8 = if (env) |e| e.get("HOME") orelse "" else "";
        if (home.len == 0) return failOutcome(a, "Could not resolve \"~\" because HOME is not set.", .{});
        path_buf = std.fs.path.join(a, &.{ home, source[2..] }) catch return failOutcome(a, "Out of memory.", .{});
    } else if (std.fs.path.isAbsolute(source)) {
        path_buf = a.dupe(u8, source) catch return failOutcome(a, "Out of memory.", .{});
    } else {
        path_buf = std.fs.path.join(a, &.{ cwd, source }) catch return failOutcome(a, "Out of memory.", .{});
    }
    defer a.free(path_buf);

    const st = Io.Dir.cwd().statFile(io, path_buf, .{}) catch |err| {
        return failOutcome(a, "Could not open {s}: {s}", .{ source, @errorName(err) });
    };
    var file_path: []u8 = undefined;
    var fallback_owned: ?[]u8 = null;
    defer if (fallback_owned) |f| a.free(f);
    if (st.kind == .directory) {
        file_path = std.fs.path.join(a, &.{ path_buf, "SKILL.md" }) catch return failOutcome(a, "Out of memory.", .{});
        const base = std.fs.path.basename(path_buf);
        fallback_owned = sanitizeName(a, base) catch return failOutcome(a, "Out of memory.", .{});
    } else if (st.kind == .file) {
        file_path = a.dupe(u8, path_buf) catch return failOutcome(a, "Out of memory.", .{});
        fallback_owned = nameFromPathOrUrl(a, path_buf) catch return failOutcome(a, "Out of memory.", .{});
    } else {
        return failOutcome(a, "{s} is not a regular file or folder.", .{source});
    }
    defer a.free(file_path);

    const data = Io.Dir.cwd().readFileAlloc(io, file_path, a, .limited(max_skill_bytes)) catch |err| switch (err) {
        error.StreamTooLong => return failOutcome(a, "Skill file is too large (limit {d} bytes).", .{max_skill_bytes}),
        else => return failOutcome(a, "Could not read {s}: {s}", .{ source, @errorName(err) }),
    };
    defer a.free(data);
    return installFromText(io, a, dir, data, fallback_owned orelse "");
}

// ---------------------------------------------------------------------------
// Curated list
// ---------------------------------------------------------------------------

pub const CuratedSkill = struct {
    name: []const u8,
    description: []const u8,
    text: []const u8,
};

pub const curated = [_]CuratedSkill{
    .{
        .name = "code-review",
        .description = "Review changes for bugs, clarity, and regressions before shipping.",
        .text =
        \\---
        \\name: code-review
        \\description: Review changes for bugs, clarity, and regressions before shipping.
        \\---
        \\
        \\# Code review
        \\
        \\Review the requested changes like a senior engineer.
        \\
        \\1. Read the changed files and enough surrounding code to understand intent.
        \\2. Check correctness first: edge cases, error handling, off-by-one errors, state, and concurrency.
        \\3. Look for regressions and missing tests, then for clarity and consistency with existing patterns.
        \\4. Report findings as a short prioritized list with file and line references. Lead with bugs, not style nits.
        \\5. If nothing is wrong, say so plainly and name the checks you ran or could not run.
        \\
        \\Keep findings concrete and actionable; do not rewrite unrelated code unless asked.
        ,
    },
    .{
        .name = "debug",
        .description = "Reproduce, isolate, and fix a bug with a minimal verified change.",
        .text =
        \\---
        \\name: debug
        \\description: Reproduce, isolate, and fix a bug with a minimal verified change.
        \\---
        \\
        \\# Debugging
        \\
        \\Approach bugs systematically.
        \\
        \\1. Reproduce the failure and capture the exact error or unexpected behavior.
        \\2. Trace the data and control flow to find the smallest responsible code path.
        \\3. Form a specific hypothesis, then test it with the cheapest useful check or command.
        \\4. Fix the root cause with the smallest focused change; avoid speculative rewrites.
        \\5. Re-run the reproduction and any related tests to verify the fix and check for regressions.
        \\6. Explain the cause, the fix, and how it was verified.
        ,
    },
    .{
        .name = "write-tests",
        .description = "Add focused tests that cover behavior, edge cases, and regressions.",
        .text =
        \\---
        \\name: write-tests
        \\description: Add focused tests that cover behavior, edge cases, and regressions.
        \\---
        \\
        \\# Writing tests
        \\
        \\Write tests that protect behavior without locking in implementation details.
        \\
        \\1. Identify the public behavior and the failure modes that matter.
        \\2. Match the project's existing test framework, layout, and naming style.
        \\3. Cover the happy path plus boundary and error cases; keep each test focused on one behavior.
        \\4. Use deterministic inputs and clear assertions with helpful failure messages.
        \\5. Run the new tests and the closest relevant suite, and report any failures honestly.
        ,
    },
};

pub fn curatedText(a: std.mem.Allocator, idx: usize) ![]u8 {
    if (idx >= curated.len) return error.InvalidIndex;
    return std.fmt.allocPrint(a, "{s}\n", .{curated[idx].text});
}

/// Build a ready-to-read listing of available skills for the model or UI.
pub fn listingText(a: std.mem.Allocator, items: []const Summary) ![]u8 {
    if (items.len == 0) return a.dupe(u8, "No skills are installed. The user can add one with /skill-install.");
    var aw: std.Io.Writer.Allocating = .init(a);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("Available skills (load one with the skill tool by name):\n");
    for (items) |s| {
        try w.print("- {s}: {s}\n", .{ s.name, s.description });
    }
    return aw.toOwnedSlice();
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "skill parsing handles frontmatter, fallbacks and validation" {
    const a = std.testing.allocator;
    const text =
        \\---
        \\name: demo-skill
        \\description: "A quoted description"
        \\---
        \\
        \\# Heading
        \\
        \\Do the thing.
        \\
    ;
    const meta = parseMeta(text);
    try std.testing.expectEqualStrings("demo-skill", meta.name.?);
    try std.testing.expectEqualStrings("A quoted description", meta.description.?);
    try std.testing.expect(std.mem.startsWith(u8, text[meta.body_start..], "\n# Heading"));

    var prep = try prepare(a, text, "fallback");
    defer prep.deinit(a);
    try std.testing.expectEqualStrings("demo-skill", prep.name);
    try std.testing.expectEqualStrings("A quoted description", prep.description);
    try std.testing.expect(std.mem.indexOf(u8, prep.canonical, "Do the thing.") != null);

    // Missing frontmatter derives a safe name and description from the body.
    var prep2 = try prepare(a, "# Title\n\nFirst useful line about testing.\nMore.", "My Skill!");
    defer prep2.deinit(a);
    try std.testing.expectEqualStrings("my-skill", prep2.name);
    try std.testing.expectEqualStrings("First useful line about testing.", prep2.description);

    try std.testing.expect(isValidName("code-review"));
    try std.testing.expect(!isValidName("../evil"));
    try std.testing.expect(!isValidName("has space"));
    try std.testing.expect(!isValidName(""));
    const sanitized = try sanitizeName(a, "  My Weird Skill!!  ");
    defer a.free(sanitized);
    try std.testing.expectEqualStrings("my-weird-skill", sanitized);

    try std.testing.expectError(error.InvalidName, prepare(a, "---\nname: ../evil\n---\n\nbody\n", "x"));
    try std.testing.expectError(error.EmptySkill, prepare(a, "   \n", "x"));
    try std.testing.expectError(error.NoBody, prepare(a, "---\nname: x\n---\n\n", "x"));
}

test "skills install, list and load instructions" {
    const io = std.testing.io;
    const a = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const dir = try std.fs.path.join(a, &.{ buf[0..n], "skills" });
    defer a.free(dir);

    const text =
        \\---
        \\name: alpha
        \\description: Alpha skill description
        \\---
        \\
        \\Follow the alpha steps.
        \\
    ;
    var out = installFromText(io, a, dir, text, "ignored");
    defer out.deinit(a);
    switch (out) {
        .installed => |msg| try std.testing.expect(std.mem.indexOf(u8, msg, "alpha") != null),
        .failed, .out_of_memory => return error.TestUnexpectedResult,
    }

    // Curated install.
    const ct = try curatedText(a, 0);
    defer a.free(ct);
    var out2 = installFromText(io, a, dir, ct, curated[0].name);
    defer out2.deinit(a);
    try std.testing.expect(out2 == .installed);

    const items = try loadAll(io, a, dir);
    defer freeSummaries(a, items);
    try std.testing.expectEqual(@as(usize, 2), items.len);
    try std.testing.expectEqualStrings("alpha", items[0].name);
    try std.testing.expectEqualStrings("Alpha skill description", items[0].description);
    try std.testing.expectEqualStrings("code-review", items[1].name);

    const instr = (try readSkill(io, a, dir, "alpha")).?;
    defer a.free(instr);
    try std.testing.expect(std.mem.indexOf(u8, instr, "Skill: alpha") != null);
    try std.testing.expect(std.mem.indexOf(u8, instr, "Follow the alpha steps.") != null);
    try std.testing.expect((try readSkill(io, a, dir, "../evil")) == null);
    try std.testing.expect((try readSkill(io, a, dir, "missing")) == null);

    // Install from a local directory resolves SKILL.md.
    const src_file = try std.fs.path.join(a, &.{ buf[0..n], "beta", "SKILL.md" });
    defer a.free(src_file);
    try config.writePrivateFile(io, src_file, "# Beta\n\nBeta body line.\n");
    const src_dir = try std.fs.path.join(a, &.{ buf[0..n], "beta" });
    defer a.free(src_dir);
    var out3 = installFromSource(io, a, null, buf[0..n], dir, src_dir);
    defer out3.deinit(a);
    try std.testing.expect(out3 == .installed);
    const instr2 = (try readSkill(io, a, dir, "beta")).?;
    defer a.free(instr2);
    try std.testing.expect(std.mem.indexOf(u8, instr2, "Beta body line.") != null);

    const ltxt = try listingText(a, items);
    defer a.free(ltxt);
    try std.testing.expect(std.mem.indexOf(u8, ltxt, "alpha") != null);
}
