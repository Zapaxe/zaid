//! Session persistence. Each working directory gets its own folder under
//! `<data>/sessions/<sha256(cwd)[0..16 bytes] hex>/`, and every session is a
//! JSON file holding the conversation. API keys are never stored here.

const std = @import("std");
const Io = std.Io;
const config = @import("config.zig");

pub const StoredTool = struct {
    /// Legacy display command; new sessions store the tool name here too.
    command: []const u8 = "",
    output: []const u8 = "",
    /// Provider tool_call id; empty for demo/legacy command blocks.
    id: []const u8 = "",
    name: []const u8 = "",
    args: []const u8 = "",
    /// pending | done | denied | failed
    status: []const u8 = "done",
};

pub const StoredMessage = struct {
    role: []const u8 = "user",
    content: []const u8 = "",
    reasoning: []const u8 = "",
    thought_secs: ?f64 = null,
    took_secs: ?f64 = null,
    tools: []const StoredTool = &.{},
};

pub const Session = struct {
    id: []const u8 = "",
    cwd: []const u8 = "",
    created_at_ms: i64 = 0,
    updated_at_ms: i64 = 0,
    provider: []const u8 = "",
    model: []const u8 = "",
    context_tokens: ?u64 = null,
    context_length: ?u64 = null,
    messages: []const StoredMessage = &.{},
};

pub const SessionMeta = struct {
    id: []u8,
    title: []u8,
    updated_at_ms: i64,
    message_count: usize,
};

pub fn freeMetas(gpa: std.mem.Allocator, metas: []SessionMeta) void {
    for (metas) |m| {
        gpa.free(m.id);
        gpa.free(m.title);
    }
    gpa.free(metas);
}

pub fn dirForCwd(gpa: std.mem.Allocator, data_dir: []const u8, cwd: []const u8) ![]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(cwd, &digest, .{});
    const hex = "0123456789abcdef";
    var name: [32]u8 = undefined;
    for (digest[0..16], 0..) |b, i| {
        name[i * 2] = hex[b >> 4];
        name[i * 2 + 1] = hex[b & 0x0f];
    }
    return std.fs.path.join(gpa, &.{ data_dir, "sessions", &name });
}

pub fn newSessionId(gpa: std.mem.Allocator, io: Io) ![]u8 {
    const ms = Io.Clock.real.now(io).toMilliseconds();
    return std.fmt.allocPrint(gpa, "{d}", .{ms});
}

fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 128) return false;
    for (id) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_')) return false;
    }
    return true;
}

pub fn save(io: Io, gpa: std.mem.Allocator, data_dir: []const u8, session: Session) !void {
    if (!validId(session.id)) return error.InvalidSessionId;
    const dir = try dirForCwd(gpa, data_dir, session.cwd);
    defer gpa.free(dir);
    _ = try Io.Dir.cwd().createDirPathStatus(io, dir, .fromMode(0o700));
    const path = try std.fmt.allocPrint(gpa, "{s}/{s}.json", .{ dir, session.id });
    defer gpa.free(path);
    const data = try std.json.Stringify.valueAlloc(gpa, session, .{});
    defer gpa.free(data);
    try config.writePrivateFile(io, path, data);
}

pub fn load(
    io: Io,
    gpa: std.mem.Allocator,
    data_dir: []const u8,
    cwd: []const u8,
    id: []const u8,
) !std.json.Parsed(Session) {
    if (!validId(id)) return error.InvalidSessionId;
    const dir = try dirForCwd(gpa, data_dir, cwd);
    defer gpa.free(dir);
    const path = try std.fmt.allocPrint(gpa, "{s}/{s}.json", .{ dir, id });
    defer gpa.free(path);
    const data = try Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 << 20));
    defer gpa.free(data);
    var parsed = try std.json.parseFromSlice(Session, gpa, data, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    });
    errdefer parsed.deinit();
    if (!std.mem.eql(u8, parsed.value.cwd, cwd)) return error.SessionCwdMismatch;
    return parsed;
}

pub fn list(io: Io, gpa: std.mem.Allocator, data_dir: []const u8, cwd: []const u8) ![]SessionMeta {
    const dir_path = try dirForCwd(gpa, data_dir, cwd);
    defer gpa.free(dir_path);
    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return &.{},
        else => return err,
    };
    defer dir.close(io);

    var out: std.ArrayList(SessionMeta) = .empty;
    errdefer {
        for (out.items) |m| {
            gpa.free(m.id);
            gpa.free(m.title);
        }
        out.deinit(gpa);
    }

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        if (!std.mem.endsWith(u8, entry.name, ".json")) continue;
        const id = entry.name[0 .. entry.name.len - 5];
        if (!validId(id)) continue;
        const full = try std.fs.path.join(gpa, &.{ dir_path, entry.name });
        defer gpa.free(full);
        const data = Io.Dir.cwd().readFileAlloc(io, full, gpa, .limited(64 << 20)) catch continue;
        defer gpa.free(data);
        var parsed = std.json.parseFromSlice(Session, gpa, data, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = true,
        }) catch continue;
        defer parsed.deinit();
        const s = parsed.value;
        if (!std.mem.eql(u8, s.cwd, cwd)) continue;
        const title = try makeTitle(gpa, s);
        errdefer gpa.free(title);
        const id_dup = try gpa.dupe(u8, s.id);
        try out.append(gpa, .{
            .id = id_dup,
            .title = title,
            .updated_at_ms = s.updated_at_ms,
            .message_count = s.messages.len,
        });
    }

    std.mem.sort(SessionMeta, out.items, {}, struct {
        fn lt(_: void, a: SessionMeta, b: SessionMeta) bool {
            if (a.updated_at_ms != b.updated_at_ms) return a.updated_at_ms > b.updated_at_ms;
            return std.mem.order(u8, a.id, b.id) == .gt;
        }
    }.lt);
    return out.toOwnedSlice(gpa);
}

fn makeTitle(gpa: std.mem.Allocator, s: Session) ![]u8 {
    var picked: []const u8 = "";
    outer: for (s.messages) |m| {
        if (!std.mem.eql(u8, m.role, "user")) continue;
        var line_it = std.mem.splitScalar(u8, m.content, '\n');
        while (line_it.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len > 0) {
                picked = line;
                break :outer;
            }
        }
    }
    if (picked.len == 0) return gpa.dupe(u8, "(empty)");
    var end = @min(picked.len, 72);
    while (end > 0 and end < picked.len and (picked[end] & 0xC0) == 0x80) end -= 1;
    if (end < picked.len) {
        return std.fmt.allocPrint(gpa, "{s}…", .{picked[0..end]});
    }
    return gpa.dupe(u8, picked[0..end]);
}

test "session save, load, list and cwd isolation" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const data_dir = try std.fs.path.join(gpa, &.{ buf[0..n], "data" });
    defer gpa.free(data_dir);

    const cwd_a = "/tmp/project-a";
    const cwd_b = "/tmp/project-b";

    const tools = [_]StoredTool{
        .{ .command = "ls -la", .output = "file1\nfile2" },
        .{ .command = "read_file", .name = "read_file", .args = "{\"path\":\"a.txt\"}", .id = "call_1", .output = "1\thi", .status = "done" },
    };
    const msgs = [_]StoredMessage{
        .{ .role = "user", .content = "Hello there" },
        .{
            .role = "assistant",
            .content = "Hi! How can I help?",
            .reasoning = "Let me greet the user.",
            .thought_secs = 1.25,
            .took_secs = 2.5,
            .tools = &tools,
        },
    };

    const s1: Session = .{
        .id = "1000",
        .cwd = cwd_a,
        .created_at_ms = 1000,
        .updated_at_ms = 1000,
        .provider = "OpenAI",
        .model = "gpt-test",
        .context_tokens = 42,
        .context_length = 128000,
        .messages = &msgs,
    };
    try save(io, gpa, data_dir, s1);

    // older/newer ordering: saved second, updated later
    const msgs2 = [_]StoredMessage{.{ .role = "user", .content = "Second session" }};
    const s2: Session = .{
        .id = "2000",
        .cwd = cwd_a,
        .created_at_ms = 2000,
        .updated_at_ms = 3000,
        .messages = &msgs2,
    };
    try save(io, gpa, data_dir, s2);

    // another folder must not show up in cwd_a's list
    const s3: Session = .{
        .id = "1500",
        .cwd = cwd_b,
        .created_at_ms = 1500,
        .updated_at_ms = 9000,
        .messages = &msgs2,
    };
    try save(io, gpa, data_dir, s3);

    // load roundtrip
    var loaded = try load(io, gpa, data_dir, cwd_a, "1000");
    defer loaded.deinit();
    try std.testing.expectEqualStrings("gpt-test", loaded.value.model);
    try std.testing.expectEqual(@as(usize, 2), loaded.value.messages.len);
    try std.testing.expectEqualStrings("Hi! How can I help?", loaded.value.messages[1].content);
    try std.testing.expectEqual(@as(?f64, 1.25), loaded.value.messages[1].thought_secs);
    try std.testing.expectEqualStrings("Let me greet the user.", loaded.value.messages[1].reasoning);
    try std.testing.expectEqual(@as(usize, 2), loaded.value.messages[1].tools.len);
    try std.testing.expectEqualStrings("ls -la", loaded.value.messages[1].tools[0].command);
    try std.testing.expectEqualStrings("done", loaded.value.messages[1].tools[0].status);
    try std.testing.expectEqualStrings("call_1", loaded.value.messages[1].tools[1].id);
    try std.testing.expectEqualStrings("read_file", loaded.value.messages[1].tools[1].name);
    try std.testing.expectEqualStrings("{\"path\":\"a.txt\"}", loaded.value.messages[1].tools[1].args);
    try std.testing.expectEqualStrings("1\thi", loaded.value.messages[1].tools[1].output);

    // a session from another folder is not visible there
    try std.testing.expectError(error.FileNotFound, load(io, gpa, data_dir, cwd_b, "1000"));
    // a file dropped into the wrong folder without a matching cwd is rejected
    {
        const dir_b = try dirForCwd(gpa, data_dir, cwd_b);
        defer gpa.free(dir_b);
        _ = try Io.Dir.cwd().createDirPathStatus(io, dir_b, .fromMode(0o700));
        const forged = try std.json.Stringify.valueAlloc(gpa, s1, .{});
        defer gpa.free(forged);
        const forged_path = try std.fmt.allocPrint(gpa, "{s}/9999.json", .{dir_b});
        defer gpa.free(forged_path);
        try config.writePrivateFile(io, forged_path, forged);
        try std.testing.expectError(error.SessionCwdMismatch, load(io, gpa, data_dir, cwd_b, "9999"));
    }
    // bad id is rejected
    try std.testing.expectError(error.InvalidSessionId, load(io, gpa, data_dir, cwd_a, "../1000"));

    // list newest first, only for this cwd
    const metas = try list(io, gpa, data_dir, cwd_a);
    defer freeMetas(gpa, metas);
    try std.testing.expectEqual(@as(usize, 2), metas.len);
    try std.testing.expectEqualStrings("2000", metas[0].id);
    try std.testing.expectEqualStrings("Second session", metas[0].title);
    try std.testing.expectEqualStrings("1000", metas[1].id);
    try std.testing.expectEqualStrings("Hello there", metas[1].title);

    // file mode 0600
    const dir = try dirForCwd(gpa, data_dir, cwd_a);
    defer gpa.free(dir);
    const p = try std.fmt.allocPrint(gpa, "{s}/1000.json", .{dir});
    defer gpa.free(p);
    const st = try Io.Dir.cwd().statFile(io, p, .{});
    try std.testing.expectEqual(@as(u32, 0o600), st.permissions.toMode() & 0o777);

    // empty list for unknown folder
    const none = try list(io, gpa, data_dir, "/tmp/never-used");
    defer freeMetas(gpa, none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}
