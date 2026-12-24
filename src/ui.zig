//! Layout and drawing. `build` turns the app state into a flat list of visual
//! lines plus fixed-region geometry; `draw` paints it with libvaxis. Mouse
//! hit-testing in app.zig uses the geometry stored here.

const std = @import("std");
const vaxis = @import("vaxis");
const config = @import("config.zig");
const markdown = @import("markdown.zig");
const skills = @import("skills.zig");

pub const SelSpan = struct { start: usize, end: usize };

// ---------------------------------------------------------------------------
// Theme
// ---------------------------------------------------------------------------

const bg_color = vaxis.Color{ .rgb = .{ 0x0b, 0x12, 0x14 } };
const panel_color = vaxis.Color{ .rgb = .{ 0x13, 0x21, 0x25 } };
const deep_panel_color = vaxis.Color{ .rgb = .{ 0x1b, 0x2e, 0x34 } };
const hairline_color = vaxis.Color{ .rgb = .{ 0x2a, 0x3b, 0x40 } };
const text_color = vaxis.Color{ .rgb = .{ 0xd5, 0xde, 0xe0 } };
const muted_color = vaxis.Color{ .rgb = .{ 0x7e, 0x90, 0x94 } };
pub const accent = vaxis.Color{ .rgb = .{ 0x22, 0xd3, 0xee } };
pub const code_color = vaxis.Color{ .rgb = .{ 0xe5, 0xc0, 0x7b } };
const error_color = vaxis.Color{ .rgb = .{ 0xf0, 0x71, 0x78 } };
const success_color = vaxis.Color{ .rgb = .{ 0x77, 0xce, 0x77 } };

pub const sel_style: vaxis.Cell.Style = .{ .bg = deep_panel_color, .fg = text_color };
const sel_muted_style: vaxis.Cell.Style = .{ .bg = deep_panel_color, .fg = muted_color };
const sel_accent_style: vaxis.Cell.Style = .{ .bg = deep_panel_color, .fg = accent };
const selection_style: vaxis.Cell.Style = .{ .bg = accent, .fg = .{ .rgb = .{ 0, 0, 0 } } };
pub const accent_fg: vaxis.Cell.Style = .{ .fg = accent, .bg = bg_color };
pub const dim_style: vaxis.Cell.Style = .{ .fg = muted_color, .bg = bg_color, .dim = true };
pub const bold_style: vaxis.Cell.Style = .{ .fg = text_color, .bg = bg_color, .bold = true };

const base_style: vaxis.Cell.Style = .{ .fg = text_color, .bg = bg_color };
const muted_style: vaxis.Cell.Style = .{ .fg = muted_color, .bg = bg_color };
const accent_bold_style: vaxis.Cell.Style = .{ .fg = accent, .bg = bg_color, .bold = true };
const success_style: vaxis.Cell.Style = .{ .fg = success_color, .bg = bg_color };
const error_style: vaxis.Cell.Style = .{ .fg = error_color, .bg = bg_color };
const error_bold_style: vaxis.Cell.Style = .{ .fg = error_color, .bg = bg_color, .bold = true };
const code_style: vaxis.Cell.Style = .{ .fg = code_color, .bg = bg_color };
const panel_style: vaxis.Cell.Style = .{ .fg = text_color, .bg = panel_color };
const panel_accent_style: vaxis.Cell.Style = .{ .fg = accent, .bg = panel_color };
const panel_muted_style: vaxis.Cell.Style = .{ .fg = muted_color, .bg = panel_color };
const border_style: vaxis.Cell.Style = .{ .fg = hairline_color, .bg = bg_color };
const cyan_border_style: vaxis.Cell.Style = .{ .fg = accent, .bg = bg_color };

pub fn swidth(s: []const u8, method: vaxis.gwidth.Method) usize {
    return @intCast(vaxis.gwidth.gwidth(s, method));
}

pub const commands = [_][]const u8{ "/connect", "/models", "/strength", "/context", "/policy", "/plan", "/compact", "/sessions", "/skill", "/skill-install", "/new", "/exit" };

// ---------------------------------------------------------------------------
// Layout types
// ---------------------------------------------------------------------------

pub const VLine = struct {
    text: []const u8 = "",
    kind: Kind = .blank,
    entry: usize = 0,
    tool: ?usize = null,
    marker: bool = false,
    spans: []const markdown.Span = &.{},

    pub const Kind = enum {
        blank,
        user_top,
        user_line,
        user_bottom,
        assistant,
        md_heading,
        md_code,
        md_quote,
        md_rule,
        md_table,
        tool_group,
        tool_row,
        tool_out,
        tool_hint,
        dim,
        err,
        thought,
        thought_text,
        summary_head,
        summary_text,

        pub fn selectable(self: Kind) bool {
            return switch (self) {
                .user_line, .assistant, .md_heading, .md_code, .md_quote, .md_rule, .md_table, .tool_group, .tool_row, .tool_out, .tool_hint, .dim, .err, .thought, .thought_text, .summary_text => true,
                else => false,
            };
        }
        pub fn boxed(self: Kind) bool {
            return switch (self) {
                .user_line => true,
                else => false,
            };
        }
    };
};

pub const PopupKind = enum { connect_provider, connect_field, connect_busy, models, strength, context, sessions, approval, permissions, question, skills, skill_install, autocomplete };

pub const PopupGeom = struct {
    kind: PopupKind,
    x: u16,
    y: u16,
    w: u16,
    h: u16,
    list_y: u16 = 0,
    list_h: u16 = 0,
    first: usize = 0,
    count: usize = 0,
    field_off: usize = 0,
};

pub const Layout = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    width: u16 = 0,
    height: u16 = 0,
    margin: u16 = 0,
    content_w: u16 = 0,
    lines: std.ArrayList(VLine) = .empty,

    transcript_y: u16 = 3,
    transcript_h: u16 = 0,
    top_line: usize = 0,
    max_top: usize = 0,

    strength_x0: u16 = 0,
    strength_x1: u16 = 0,

    input_y: u16 = 0,
    input_h: u16 = 3,
    status_y: u16 = 0,
    footer_y: u16 = 0,
    input_line_off: usize = 0,

    input_cursor: ?struct { x: u16, y: u16 } = null,
    popup: ?PopupGeom = null,
    auto: ?PopupGeom = null,
    popup_cursor: ?struct { x: u16, y: u16 } = null,

    pub fn deinit(self: *Layout) void {
        self.lines.deinit(self.gpa);
        self.arena.deinit();
    }
};

fn satSub(a: usize, b: usize) usize {
    return if (a > b) a - b else 0;
}

// ---------------------------------------------------------------------------
// Wrapping
// ---------------------------------------------------------------------------

fn addLine(lay: *Layout, text: []const u8, kind: VLine.Kind, entry: usize, tool: ?usize, marker: bool) !void {
    try lay.lines.append(lay.gpa, .{ .text = text, .kind = kind, .entry = entry, .tool = tool, .marker = marker });
}

fn wrapParagraph(
    lay: *Layout,
    text: []const u8,
    wrap_w: usize,
    kind: VLine.Kind,
    entry: usize,
    tool: ?usize,
    marker_first: bool,
    method: vaxis.gwidth.Method,
) !void {
    const width = @max(wrap_w, 1);
    if (text.len == 0) {
        try addLine(lay, text, kind, entry, tool, marker_first);
        return;
    }
    var line_start: usize = 0;
    var cur_w: usize = 0;
    var last_end: usize = 0;
    var first = true;
    var it = vaxis.unicode.graphemeIterator(text);
    while (it.next()) |g| {
        const bytes = g.bytes(text);
        const gw = swidth(bytes, method);
        if (gw == 0) continue;
        if (cur_w > 0 and cur_w + gw > width) {
            try addLine(lay, text[line_start..last_end], kind, entry, tool, marker_first and first);
            first = false;
            line_start = g.start;
            cur_w = 0;
        }
        cur_w += gw;
        last_end = g.start + g.len;
    }
    if (last_end > line_start or first) {
        try addLine(lay, text[line_start..last_end], kind, entry, tool, marker_first and first);
    }
}

/// Wrap `text` (which may contain newlines) and append the resulting lines.
fn pushWrapped(
    lay: *Layout,
    text: []const u8,
    wrap_w: usize,
    kind: VLine.Kind,
    entry: usize,
    tool: ?usize,
    marker_first: bool,
    method: vaxis.gwidth.Method,
) !void {
    var start: usize = 0;
    var first = true;
    while (true) {
        const nl = std.mem.indexOfScalarPos(u8, text, start, '\n');
        const para = text[start .. nl orelse text.len];
        try wrapParagraph(lay, para, wrap_w, kind, entry, tool, marker_first and first, method);
        first = false;
        if (nl) |i| {
            start = i + 1;
            if (start > text.len) break;
        } else break;
    }
}

fn wrapIndentedLine(
    lay: *Layout,
    text: []const u8,
    wrap_w: usize,
    prefix: []const u8,
    kind: VLine.Kind,
    entry: usize,
    tool: ?usize,
    method: vaxis.gwidth.Method,
) !void {
    const a = lay.arena.allocator();
    const prefix_w = swidth(prefix, method);
    const width = @max(wrap_w -| prefix_w, 1);
    if (text.len == 0) {
        try addLine(lay, prefix, kind, entry, tool, false);
        return;
    }
    var line_start: usize = 0;
    var cur_w: usize = 0;
    var last_end: usize = 0;
    var first = true;
    var it = vaxis.unicode.graphemeIterator(text);
    while (it.next()) |g| {
        const bytes = g.bytes(text);
        const gw = swidth(bytes, method);
        if (gw == 0) continue;
        if (cur_w > 0 and cur_w + gw > width) {
            const chunk = try std.fmt.allocPrint(a, "{s}{s}", .{ prefix, text[line_start..last_end] });
            try addLine(lay, chunk, kind, entry, tool, false);
            first = false;
            line_start = g.start;
            cur_w = 0;
        }
        cur_w += gw;
        last_end = g.start + g.len;
    }
    if (last_end > line_start or first) {
        const chunk = try std.fmt.allocPrint(a, "{s}{s}", .{ prefix, text[line_start..last_end] });
        try addLine(lay, chunk, kind, entry, tool, false);
    }
}

fn wrapParagraphIndent(
    lay: *Layout,
    text: []const u8,
    wrap_w: usize,
    prefix: []const u8,
    kind: VLine.Kind,
    entry: usize,
    tool: ?usize,
    method: vaxis.gwidth.Method,
) !void {
    if (std.mem.indexOfScalar(u8, text, '\n') == null) {
        return wrapIndentedLine(lay, text, wrap_w, prefix, kind, entry, tool, method);
    }
    var start: usize = 0;
    while (true) {
        const nl = std.mem.indexOfScalarPos(u8, text, start, '\n');
        const line = text[start .. nl orelse text.len];
        try wrapIndentedLine(lay, line, wrap_w, prefix, kind, entry, tool, method);
        if (nl) |i| start = i + 1 else break;
    }
}

// ---------------------------------------------------------------------------
// Styled line builder
// ---------------------------------------------------------------------------

fn anyFlags(flags: markdown.Flags) bool {
    return @as(u16, @bitCast(flags)) != 0;
}

const LineBuilder = struct {
    a: std.mem.Allocator,
    method: vaxis.gwidth.Method,
    text: std.ArrayList(u8) = .empty,
    spans: std.ArrayList(markdown.Span) = .empty,
    width: usize = 0,

    fn add(self: *LineBuilder, s: []const u8, flags: markdown.Flags) !void {
        if (s.len == 0) return;
        const start = self.text.items.len;
        try self.text.appendSlice(self.a, s);
        const end = self.text.items.len;
        self.width += swidth(s, self.method);
        if (anyFlags(flags)) try self.spans.append(self.a, .{ .start = start, .end = end, .flags = flags });
    }

    fn addSpaces(self: *LineBuilder, n: usize) !void {
        var i: usize = 0;
        while (i < n) : (i += 1) try self.text.append(self.a, ' ');
        self.width += n;
    }

    fn addClipped(self: *LineBuilder, s: []const u8, max_w: usize, flags: markdown.Flags) !void {
        if (max_w == 0 or s.len == 0) return;
        const total = swidth(s, self.method);
        if (total <= max_w) {
            try self.add(s, flags);
            return;
        }
        if (max_w <= 1) {
            try self.add("…", flags);
            return;
        }
        const target = max_w - 1;
        var used: usize = 0;
        var last_end: usize = 0;
        var it = vaxis.unicode.graphemeIterator(s);
        while (it.next()) |g| {
            const bytes = g.bytes(s);
            const gw = swidth(bytes, self.method);
            if (gw == 0) continue;
            if (used + gw > target) break;
            used += gw;
            last_end = g.start + g.len;
        }
        if (last_end > 0) try self.add(s[0..last_end], flags);
        try self.add("…", flags);
    }
};

fn addSpanLine(lay: *Layout, lb: *LineBuilder, kind: VLine.Kind, entry: usize, tool: ?usize) !void {
    const text = try lb.text.toOwnedSlice(lb.a);
    const spans = try lb.spans.toOwnedSlice(lb.a);
    try lay.lines.append(lay.gpa, .{
        .text = text,
        .kind = kind,
        .entry = entry,
        .tool = tool,
        .spans = spans,
    });
}

// ---------------------------------------------------------------------------
// Tool rows and metadata
// ---------------------------------------------------------------------------

const ToolCategory = enum { explore, edit, ask_user, plan, state, permissions, generic };

fn toolCategory(name: []const u8) ToolCategory {
    if (std.mem.eql(u8, name, "read_file") or std.mem.eql(u8, name, "list_dir") or
        std.mem.eql(u8, name, "glob") or std.mem.eql(u8, name, "grep") or
        std.mem.eql(u8, name, "webfetch") or std.mem.eql(u8, name, "shell") or
        std.mem.eql(u8, name, "bash") or std.mem.eql(u8, name, "execute") or
        std.mem.eql(u8, name, "skill")) return .explore;
    if (std.mem.eql(u8, name, "write_file") or std.mem.eql(u8, name, "move_file") or
        std.mem.eql(u8, name, "make_dir")) return .edit;
    if (std.mem.eql(u8, name, "ask_user")) return .ask_user;
    if (std.mem.eql(u8, name, "propose_plan")) return .plan;
    if (std.mem.eql(u8, name, "update_state")) return .state;
    if (std.mem.eql(u8, name, "permissions")) return .permissions;
    return .generic;
}

fn categoryTitle(cat: ToolCategory) []const u8 {
    return switch (cat) {
        .explore => "Explored the project",
        .edit => "Edited the project",
        .ask_user => "Asked the user",
        .plan => "Proposed a plan",
        .state => "Updated working state",
        .permissions => "Requested folder access",
        .generic => "Used tools",
    };
}

fn compactToolName(name: []const u8) []const u8 {
    if (std.mem.eql(u8, name, "read_file")) return "read";
    if (std.mem.eql(u8, name, "write_file")) return "write";
    if (std.mem.eql(u8, name, "move_file")) return "move";
    if (std.mem.eql(u8, name, "list_dir")) return "list";
    if (std.mem.eql(u8, name, "make_dir")) return "mkdir";
    if (std.mem.eql(u8, name, "glob")) return "glob";
    if (std.mem.eql(u8, name, "grep")) return "grep";
    if (std.mem.eql(u8, name, "shell")) return "shell";
    if (std.mem.eql(u8, name, "bash")) return "bash";
    if (std.mem.eql(u8, name, "execute")) return "exec";
    if (std.mem.eql(u8, name, "webfetch")) return "fetch";
    if (std.mem.eql(u8, name, "permissions")) return "permissions";
    if (std.mem.eql(u8, name, "ask_user")) return "ask";
    if (std.mem.eql(u8, name, "propose_plan")) return "plan";
    if (std.mem.eql(u8, name, "update_state")) return "state";
    return name;
}

fn jsonFieldForTool(obj: std.json.ObjectMap, keys: []const []const u8) ?[]const u8 {
    for (keys) |k| {
        if (obj.get(k)) |v| {
            if (v == .string) return v.string;
        }
    }
    return null;
}

fn toolArgSummary(a: std.mem.Allocator, name: []const u8, args: []const u8) ![]const u8 {
    if (args.len == 0 or std.mem.eql(u8, args, "{}")) return "";
    // The layout arena owns the parse tree for the frame, so field slices stay
    // valid while rows are built.
    const parsed = std.json.parseFromSlice(std.json.Value, a, args, .{}) catch return args;
    if (parsed.value != .object) return args;
    const obj = parsed.value.object;
    if (std.mem.eql(u8, name, "read_file") or std.mem.eql(u8, name, "write_file") or
        std.mem.eql(u8, name, "list_dir") or std.mem.eql(u8, name, "make_dir"))
    {
        return jsonFieldForTool(obj, &.{"path"}) orelse args;
    }
    if (std.mem.eql(u8, name, "move_file")) {
        const from = jsonFieldForTool(obj, &.{ "from", "source", "src" }) orelse "?";
        const to = jsonFieldForTool(obj, &.{ "to", "destination", "dest" }) orelse "?";
        return std.fmt.allocPrint(a, "{s} → {s}", .{ from, to });
    }
    if (std.mem.eql(u8, name, "glob")) {
        const pat = jsonFieldForTool(obj, &.{"pattern"}) orelse return args;
        if (jsonFieldForTool(obj, &.{"path"})) |path| {
            if (!std.mem.eql(u8, path, ".")) return std.fmt.allocPrint(a, "{s} in {s}", .{ pat, path });
        }
        return pat;
    }
    if (std.mem.eql(u8, name, "grep")) {
        const pat = jsonFieldForTool(obj, &.{"pattern"}) orelse return args;
        if (jsonFieldForTool(obj, &.{"path"})) |path| {
            if (!std.mem.eql(u8, path, ".")) return std.fmt.allocPrint(a, "\"{s}\" in {s}", .{ pat, path });
        }
        return std.fmt.allocPrint(a, "\"{s}\"", .{pat});
    }
    if (std.mem.eql(u8, name, "shell") or std.mem.eql(u8, name, "bash")) {
        return jsonFieldForTool(obj, &.{"command"}) orelse args;
    }
    if (std.mem.eql(u8, name, "webfetch")) {
        return jsonFieldForTool(obj, &.{"url"}) orelse args;
    }
    if (std.mem.eql(u8, name, "execute")) {
        if (jsonFieldForTool(obj, &.{"code"})) |code| {
            const trimmed = std.mem.trim(u8, code, " \t\r\n");
            const end = std.mem.indexOfScalar(u8, trimmed, '\n') orelse trimmed.len;
            return trimmed[0..end];
        }
        return args;
    }
    if (std.mem.eql(u8, name, "permissions")) {
        if (obj.get("folders")) |fv| {
            if (fv == .array and fv.array.items.len > 0) {
                var out: std.ArrayList(u8) = .empty;
                for (fv.array.items) |item| {
                    if (item != .string) continue;
                    if (out.items.len > 0) out.appendSlice(a, ", ") catch {};
                    out.appendSlice(a, item.string) catch {};
                }
                if (out.items.len > 0) return out.items;
            }
        }
        return jsonFieldForTool(obj, &.{ "folder", "path" }) orelse args;
    }
    if (std.mem.eql(u8, name, "ask_user")) {
        if (jsonFieldForTool(obj, &.{ "question", "reason" })) |q| return q;
        if (obj.get("questions")) |qv| {
            if (qv == .array and qv.array.items.len > 0 and qv.array.items[0] == .object) {
                if (jsonFieldForTool(qv.array.items[0].object, &.{"question"})) |q| return q;
            }
        }
        return "question";
    }
    if (std.mem.eql(u8, name, "skill")) {
        if (jsonFieldForTool(obj, &.{"name"})) |n| {
            const t = std.mem.trim(u8, n, " \t\r\n");
            if (t.len > 0) return t;
        }
        return "list skills";
    }
    if (std.mem.eql(u8, name, "propose_plan")) {
        if (jsonFieldForTool(obj, &.{"plan"})) |plan| {
            const trimmed = std.mem.trim(u8, plan, " \t\r\n");
            const end = std.mem.indexOfScalar(u8, trimmed, '\n') orelse trimmed.len;
            return trimmed[0..end];
        }
        return "plan";
    }
    return args;
}

fn squashOneLine(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var pending_space = false;
    for (s) |c| {
        const is_ws = c == ' ' or c == '\t' or c == '\n' or c == '\r';
        if (is_ws) {
            if (out.items.len > 0) pending_space = true;
            continue;
        }
        if (pending_space) {
            try out.append(a, ' ');
            pending_space = false;
        }
        try out.append(a, c);
    }
    return out.toOwnedSlice(a);
}

const ToolMeta = struct {
    text: []const u8 = "",
    is_err: bool = false,
};

fn countTextLines(text: []const u8) usize {
    if (text.len == 0) return 0;
    var n: usize = 1;
    for (text) |c| {
        if (c == '\n') n += 1;
    }
    if (text[text.len - 1] == '\n') n -= 1;
    return n;
}

fn plural(n: usize, singular: []const u8, plural_word: []const u8) []const u8 {
    return if (n == 1) singular else plural_word;
}

fn listDirMeta(a: std.mem.Allocator, output: []const u8) ![]const u8 {
    var dirs: usize = 0;
    var files: usize = 0;
    var it = std.mem.splitScalar(u8, output, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, "d  ")) {
            dirs += 1;
        } else if (std.mem.startsWith(u8, line, "-  ") or std.mem.startsWith(u8, line, "l  ")) {
            files += 1;
        }
    }
    if (dirs > 0 and files > 0) {
        return std.fmt.allocPrint(a, "{d} {s}, {d} {s}", .{ dirs, plural(dirs, "dir", "dirs"), files, plural(files, "file", "files") });
    }
    if (dirs > 0) return std.fmt.allocPrint(a, "{d} {s}", .{ dirs, plural(dirs, "dir", "dirs") });
    if (files > 0) return std.fmt.allocPrint(a, "{d} {s}", .{ files, plural(files, "file", "files") });
    return "empty";
}

fn globMeta(a: std.mem.Allocator, output: []const u8) ![]const u8 {
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, output, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        if (line[0] == '[') continue;
        if (std.mem.startsWith(u8, line, "No files matched")) continue;
        count += 1;
    }
    return std.fmt.allocPrint(a, "{d} {s}", .{ count, plural(count, "file", "files") });
}

fn grepMeta(a: std.mem.Allocator, output: []const u8) ![]const u8 {
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, output, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, "[stderr]")) break;
        if (line.len == 0) continue;
        if (line[0] == '[') continue;
        if (std.mem.startsWith(u8, line, "No matches found")) continue;
        count += 1;
    }
    if (count == 1) return "1 match";
    return std.fmt.allocPrint(a, "{d} matches", .{count});
}

fn parseUintPrefix(s: []const u8) ?usize {
    var n: usize = 0;
    var any = false;
    for (s) |c| {
        if (c < '0' or c > '9') break;
        any = true;
        n = n * 10 + (c - '0');
    }
    return if (any) n else null;
}

fn permissionsMeta(a: std.mem.Allocator, args: []const u8, output: []const u8) !?[]const u8 {
    var count: usize = 0;
    if (args.len > 0) {
        if (std.json.parseFromSlice(std.json.Value, a, args, .{})) |parsed| {
            if (parsed.value == .object) {
                const obj = parsed.value.object;
                if (obj.get("folders")) |fv| {
                    if (fv == .array) {
                        for (fv.array.items) |item| {
                            if (item == .string and item.string.len > 0) count += 1;
                        }
                    }
                } else if (jsonFieldForTool(obj, &.{ "folder", "path" })) |p| {
                    if (p.len > 0) count = 1;
                }
            }
        } else |_| {}
    }
    if (count == 0) {
        if (std.mem.indexOf(u8, output, "Permission request for ")) |idx| {
            const rest = output[idx + "Permission request for ".len ..];
            if (parseUintPrefix(rest)) |n| {
                if (n > 0) count = n;
            }
        }
    }
    if (count == 0) return null;
    return try std.fmt.allocPrint(a, "{d} {s}", .{ count, plural(count, "folder", "folders") });
}

fn writeBytesMeta(a: std.mem.Allocator, output: []const u8) ![]const u8 {
    if (std.mem.indexOf(u8, output, "Wrote ")) |idx| {
        const rest = output[idx + "Wrote ".len ..];
        if (parseUintPrefix(rest)) |n| {
            return std.fmt.allocPrint(a, "{d} {s}", .{ n, plural(n, "byte", "bytes") });
        }
    }
    return "";
}

fn askUserMeta(output: []const u8) []const u8 {
    if (std.mem.startsWith(u8, output, "User answered:") or
        std.mem.startsWith(u8, output, "User answers:")) return "answered";
    if (std.mem.startsWith(u8, output, "User skipped")) return "skipped";
    if (std.mem.startsWith(u8, output, "User cancelled")) return "cancelled";
    return "";
}

fn shellExitMeta(a: std.mem.Allocator, output: []const u8) !?[]const u8 {
    if (std.mem.indexOf(u8, output, "[exit code ")) |idx| {
        const rest = output[idx + "[exit code ".len ..];
        if (parseUintPrefix(rest)) |code| {
            return try std.fmt.allocPrint(a, "exit {d}", .{code});
        }
    }
    return null;
}

fn formatDurationMs(a: std.mem.Allocator, ms: i64) ![]const u8 {
    if (ms <= 0) return "";
    const tenths: i64 = @divTrunc(ms + 50, 100);
    if (tenths == 0) return "0s";
    if (@mod(tenths, 10) == 0) return std.fmt.allocPrint(a, "{d}s", .{@divTrunc(tenths, 10)});
    return std.fmt.allocPrint(a, "{d}.{d}s", .{ @divTrunc(tenths, 10), @mod(tenths, 10) });
}

fn deriveToolMeta(a: std.mem.Allocator, name: []const u8, args: []const u8, output: []const u8, status: anytype, elapsed_ms: i64) !ToolMeta {
    if (status == .pending) return .{ .text = "running" };
    if (status == .denied) return .{ .text = "denied", .is_err = true };
    if (status == .failed) {
        if (std.mem.eql(u8, name, "shell") or std.mem.eql(u8, name, "bash")) {
            if (try shellExitMeta(a, output)) |text| return .{ .text = text, .is_err = true };
        }
        return .{ .text = "failed", .is_err = true };
    }
    if (std.mem.eql(u8, name, "list_dir")) return .{ .text = try listDirMeta(a, output) };
    if (std.mem.eql(u8, name, "shell") or std.mem.eql(u8, name, "bash")) {
        return .{ .text = if (elapsed_ms > 0) try formatDurationMs(a, elapsed_ms) else "" };
    }
    if (std.mem.eql(u8, name, "glob")) return .{ .text = try globMeta(a, output) };
    if (std.mem.eql(u8, name, "grep")) return .{ .text = try grepMeta(a, output) };
    if (std.mem.eql(u8, name, "webfetch") or std.mem.eql(u8, name, "execute")) {
        const n = countTextLines(output);
        return .{ .text = try std.fmt.allocPrint(a, "{d} {s}", .{ n, plural(n, "line", "lines") }) };
    }
    if (std.mem.eql(u8, name, "permissions")) {
        if (try permissionsMeta(a, args, output)) |text| return .{ .text = text };
        return .{};
    }
    if (std.mem.eql(u8, name, "write_file")) return .{ .text = try writeBytesMeta(a, output) };
    if (std.mem.eql(u8, name, "skill")) {
        if (std.mem.startsWith(u8, output, "Skill:")) return .{ .text = "loaded" };
        if (std.mem.startsWith(u8, output, "Available skills") or std.mem.startsWith(u8, output, "No skills are installed")) return .{ .text = "listed" };
        return .{};
    }
    if (std.mem.eql(u8, name, "update_state")) return .{ .text = "updated" };
    if (std.mem.eql(u8, name, "ask_user")) return .{ .text = askUserMeta(output) };
    return .{};
}

fn addToolDetails(
    lay: *Layout,
    a: std.mem.Allocator,
    wrap_w: usize,
    entry: usize,
    ti: usize,
    tool: anytype,
    indent: []const u8,
    method: vaxis.gwidth.Method,
) !void {
    const detail_indent = try std.fmt.allocPrint(a, "{s}  ", .{indent});
    if (tool.args.len > 0 and !std.mem.eql(u8, tool.args, "{}")) {
        const args_line = try std.fmt.allocPrint(a, "args: {s}", .{tool.args});
        try wrapParagraphIndent(lay, args_line, wrap_w, detail_indent, .tool_hint, entry, ti, method);
    }
    if (tool.status != .done) {
        const status_line = try std.fmt.allocPrint(a, "status: {s}", .{tool.status.label()});
        try wrapParagraphIndent(lay, status_line, wrap_w, detail_indent, .tool_hint, entry, ti, method);
    }
    if (tool.output.len > 0) {
        const trimmed_out = if (tool.output[tool.output.len - 1] == '\n')
            tool.output[0 .. tool.output.len - 1]
        else
            tool.output;
        var it = std.mem.splitScalar(u8, trimmed_out, '\n');
        while (it.next()) |line| {
            try wrapParagraphIndent(lay, line, wrap_w, detail_indent, .tool_out, entry, ti, method);
        }
    } else if (tool.status == .pending) {
        try addLine(lay, try std.fmt.allocPrint(a, "{s}running…", .{detail_indent}), .tool_hint, entry, ti, false);
    } else {
        try addLine(lay, try std.fmt.allocPrint(a, "{s}(no output)", .{detail_indent}), .tool_hint, entry, ti, false);
    }
}

fn buildToolRow(
    lay: *Layout,
    a: std.mem.Allocator,
    content_w: usize,
    entry: usize,
    ti: usize,
    tool: anytype,
    grouped: bool,
    is_last: bool,
    max_name_w: usize,
    method: vaxis.gwidth.Method,
) !void {
    var lb: LineBuilder = .{ .a = a, .method = method };

    if (grouped) {
        try lb.add(if (is_last) "└ " else "│ ", .{ .muted = true });
    }
    switch (tool.status) {
        .pending => try lb.add("○", .{ .muted = true }),
        .done => try lb.add("✓", .{ .success = true }),
        .failed, .denied => try lb.add("✗", .{ .err = true }),
    }
    try lb.add(" ", .{});

    const compact = compactToolName(tool.name);
    const name_w = swidth(compact, method);
    try lb.add(compact, .{});
    if (max_name_w > name_w) try lb.addSpaces(max_name_w - name_w);
    try lb.add("  ", .{});

    const args_start = lb.width;
    const summary_raw = toolArgSummary(a, tool.name, tool.args) catch tool.args;
    const summary = try squashOneLine(a, summary_raw);
    const meta = try deriveToolMeta(a, tool.name, tool.args, tool.output, tool.status, tool.elapsed_ms);
    var meta_text = meta.text;
    var meta_flags: markdown.Flags = if (meta.is_err) .{ .err = true } else .{ .muted = true };
    if (meta_text.len == 0) {
        meta_text = "click to expand";
        meta_flags = .{ .muted = true };
    }

    const meta_x = content_w * 46 / 100;
    if (meta_x > args_start + 2) {
        const args_max = meta_x - args_start - 2;
        try lb.addClipped(summary, args_max, .{});
        if (lb.width < meta_x) try lb.addSpaces(meta_x - lb.width);
        const meta_max = satSub(content_w, meta_x);
        try lb.addClipped(meta_text, meta_max, meta_flags);
    } else {
        const meta_w = swidth(meta_text, method);
        const reserved = lb.width + 2 + meta_w;
        const args_max = satSub(content_w, reserved);
        try lb.addClipped(summary, args_max, .{});
        if (lb.width + 2 <= content_w) {
            try lb.addSpaces(2);
        } else if (lb.width < content_w) {
            try lb.addSpaces(content_w - lb.width);
        }
        const remaining = satSub(content_w, lb.width);
        try lb.addClipped(meta_text, remaining, meta_flags);
    }

    try addSpanLine(lay, &lb, .tool_row, entry, ti);

    if (tool.expanded) {
        try addToolDetails(lay, a, content_w, entry, ti, tool, if (grouped) "  " else "", method);
    }
}

fn buildGroupHeader(
    lay: *Layout,
    a: std.mem.Allocator,
    entry: usize,
    ti: usize,
    cat: ToolCategory,
    n: usize,
    elapsed_ms: i64,
    open: bool,
    method: vaxis.gwidth.Method,
) !void {
    var lb: LineBuilder = .{ .a = a, .method = method };
    try lb.add(if (open) "▾" else "▸", .{ .accent = true });
    try lb.add(" ", .{});
    try lb.add(categoryTitle(cat), .{ .bold = true });
    try lb.add("  ", .{});
    const steps_text = if (elapsed_ms > 0) blk: {
        const dur = try formatDurationMs(a, elapsed_ms);
        break :blk try std.fmt.allocPrint(a, "{d} steps, {s}", .{ n, dur });
    } else try std.fmt.allocPrint(a, "{d} steps", .{n});
    try lb.add(steps_text, .{ .muted = true });
    try addSpanLine(lay, &lb, .tool_group, entry, ti);
}

// ---------------------------------------------------------------------------
// Build
// ---------------------------------------------------------------------------

pub fn build(app: anytype, gpa: std.mem.Allocator, width: u16, height: u16, method: vaxis.gwidth.Method) !Layout {
    var lay: Layout = .{
        .gpa = gpa,
        .arena = .init(gpa),
        .width = width,
        .height = height,
    };
    errdefer lay.deinit();
    const a = lay.arena.allocator();

    lay.margin = if (width >= 12) 2 else 0;
    lay.content_w = if (width > lay.margin + lay.margin) width - lay.margin - lay.margin else 0;

    // --- bottom fixed region sizes ---
    var input_newlines: usize = 0;
    for (app.input.buf.items) |c| {
        if (c == '\n') input_newlines += 1;
    }
    // Explicit usize: @min with a comptime bound narrows the result type in
    // Zig 0.17, which would overflow on the additions below.
    const input_text_lines: usize = 1 + @min(input_newlines, 2);
    lay.input_h = @intCast(2 + input_text_lines);
    lay.footer_y = if (height > 0) height - 1 else 0;
    lay.input_y = lay.footer_y -| lay.input_h;
    lay.status_y = lay.input_y -| 2;
    lay.transcript_y = 3;
    lay.transcript_h = lay.status_y -| lay.transcript_y;

    // --- header strength hit region ---
    {
        const model_label = if (app.config.model.len > 0) app.config.model else "no model";
        const strength_label = if (app.strength_na) "n/a" else app.config.strength.label();
        const rel_x0 = swidth("zaid", method) + 2 + swidth(model_label, method) + 2;
        const rel_x1 = rel_x0 + swidth("strength", method) + 1 + swidth(strength_label, method);
        const x0: usize = @as(usize, lay.margin) + rel_x0;
        const x1: usize = @as(usize, lay.margin) + rel_x1;
        lay.strength_x0 = @intCast(@min(x0, std.math.maxInt(u16)));
        lay.strength_x1 = @intCast(@min(x1, std.math.maxInt(u16)));
    }

    // --- transcript lines ---
    const content_w: usize = lay.content_w;
    const wrap_w: usize = @max(content_w, 1);

    for (app.entries.items, 0..) |entry, ei| {
        if (lay.lines.items.len > 0) {
            try addLine(&lay, "", .blank, ei, null, false);
        }
        switch (entry) {
            .user => |msg| {
                const user_wrap: usize = satSub(content_w, 2);
                try pushWrapped(&lay, msg.content.items, @max(user_wrap, 1), .user_line, ei, null, false, method);
            },
            .assistant => |msg| {
                const content = msg.content.items;
                if (msg.streaming and msg.first_token_ms == null) {
                    try addLine(&lay, "Thinking…", .dim, ei, null, false);
                } else if (msg.thought_secs) |ts| {
                    const s = try std.fmt.allocPrint(a, "Thought for {d:.1}s", .{ts});
                    try addLine(&lay, s, .thought, ei, null, false);
                    if (msg.thought_expanded and msg.reasoning.items.len > 0) {
                        try pushWrapped(&lay, msg.reasoning.items, wrap_w, .thought_text, ei, null, false, method);
                    }
                }
                {
                    var ti: usize = 0;
                    while (ti < msg.tools.items.len) {
                        const first_tool = msg.tools.items[ti];
                        const cat = toolCategory(first_tool.name);
                        var group_end = ti + 1;
                        while (group_end < msg.tools.items.len and
                            toolCategory(msg.tools.items[group_end].name) == cat)
                        {
                            group_end += 1;
                        }
                        const group_n = group_end - ti;
                        if (group_n >= 2) {
                            var max_name_w: usize = 0;
                            var elapsed_sum: i64 = 0;
                            for (msg.tools.items[ti..group_end]) |tool| {
                                const nw = swidth(compactToolName(tool.name), method);
                                if (nw > max_name_w) max_name_w = nw;
                                if (tool.elapsed_ms > 0) elapsed_sum +|= tool.elapsed_ms;
                            }
                            try buildGroupHeader(&lay, a, ei, ti, cat, group_n, elapsed_sum, first_tool.group_open, method);
                            if (first_tool.group_open) {
                                var gi = ti;
                                while (gi < group_end) : (gi += 1) {
                                    const tool = msg.tools.items[gi];
                                    try buildToolRow(&lay, a, content_w, ei, gi, tool, true, gi + 1 == group_end, max_name_w, method);
                                }
                            }
                        } else {
                            const tool = first_tool;
                            const max_name_w = swidth(compactToolName(tool.name), method);
                            try buildToolRow(&lay, a, content_w, ei, ti, tool, false, false, max_name_w, method);
                        }
                        ti = group_end;
                    }
                    if (msg.tools.items.len > 0) {
                        try addLine(&lay, "", .blank, ei, null, false);
                    }
                }
                if (content.len > 0 or msg.streaming) {
                    const md_lines = try markdown.render(a, wrap_w, content, method);
                    for (md_lines) |ml| {
                        const vkind: VLine.Kind = switch (ml.kind) {
                            .paragraph => .assistant,
                            .heading => .md_heading,
                            .code => .md_code,
                            .quote => .md_quote,
                            .rule => .md_rule,
                            .table => .md_table,
                        };
                        try lay.lines.append(lay.gpa, .{
                            .text = ml.text,
                            .kind = vkind,
                            .entry = ei,
                            .spans = ml.spans,
                        });
                    }
                }
                if (!msg.streaming) {
                    if (msg.took_secs) |ts| {
                        if (content.len > 0 or msg.tools.items.len > 0 or msg.thought_secs != null) {
                            const s = try std.fmt.allocPrint(a, "Took {d:.1}s", .{ts});
                            try addLine(&lay, s, .dim, ei, null, false);
                        }
                    }
                }
            },
            .summary => |text| {
                try addLine(&lay, "Context compacted", .summary_head, ei, null, false);
                try pushWrapped(&lay, text, wrap_w, .summary_text, ei, null, false, method);
            },
            .notice => |text| {
                try pushWrapped(&lay, text, wrap_w, .dim, ei, null, false, method);
            },
            .err => |text| {
                const full = try std.fmt.allocPrint(a, "Error: {s}", .{text});
                try pushWrapped(&lay, full, wrap_w, .err, ei, null, false, method);
            },
        }
    }

    lay.max_top = satSub(lay.lines.items.len, lay.transcript_h);
    lay.top_line = if (app.follow) lay.max_top else @min(app.scroll_top, lay.max_top);

    // --- input cursor geometry ---
    if (app.inputCursorVisible()) {
        const pos = cursorPos(app.input.buf.items, app.input.cursor, method);
        const visible_rows: usize = if (lay.input_h >= 2) lay.input_h - 2 else 1;
        lay.input_line_off = satSub(pos.line, visible_rows -| 1);
        const cy = lay.input_y + 1 + @as(u16, @intCast(pos.line - lay.input_line_off));
        const max_x: usize = if (lay.content_w >= 2)
            @as(usize, lay.margin) + lay.content_w - 2
        else
            lay.margin;
        const cand: usize = @as(usize, lay.margin) + 4 + pos.col;
        lay.input_cursor = .{ .x = @intCast(@min(cand, max_x)), .y = cy };
    }

    // --- autocomplete geometry ---
    if (app.autoCount() > 0 and height > 0 and lay.content_w > 0) {
        const n = app.autoCount();
        const pw: u16 = @intCast(@min(@as(usize, lay.content_w), 24));
        const ph: u16 = @intCast(n + 2);
        var py: u16 = lay.input_y;
        py -|= ph;
        if (py < lay.transcript_y) py = lay.transcript_y;
        lay.auto = .{
            .kind = .autocomplete,
            .x = lay.margin,
            .y = py,
            .w = pw,
            .h = ph,
            .list_y = py + 1,
            .list_h = @intCast(n),
            .first = 0,
            .count = n,
        };
    }

    // --- popup geometry ---
    if (app.popup) |popup| {
        const screen_w: usize = @max(width, 1);
        const popup_w_max: u16 = if (screen_w > 4) @intCast(screen_w - 2) else @intCast(screen_w);
        var pw: u16 = 0;
        var ph: u16 = 8;
        var kind: PopupKind = .connect_provider;
        switch (popup) {
            .connect => |c| {
                pw = @min(popup_w_max, 58);
                kind = switch (c.stage) {
                    .provider => .connect_provider,
                    .url, .key => .connect_field,
                };
                if (c.verifying) kind = .connect_busy;
                ph = 8;
                if (kind == .connect_provider) {
                    const avail: u16 = if (lay.transcript_h > 2) lay.transcript_h - 2 else 4;
                    const want: u16 = @intCast(config.ProviderKind.all().len + 4);
                    ph = @min(want, avail);
                    if (ph < 7) ph = @min(@as(u16, 7), avail);
                }
            },
            .models => {
                pw = @min(popup_w_max, 64);
                kind = .models;
                const want: u16 = @intCast(@min(@as(usize, 16), 3 + 10));
                const avail: u16 = if (lay.transcript_h > 2) lay.transcript_h - 2 else 4;
                ph = @min(want, avail);
                if (ph < 6) ph = if (avail >= 4) avail else @min(avail, 4);
            },
            .strength => {
                pw = @min(popup_w_max, 48);
                kind = .strength;
                const avail: u16 = if (lay.transcript_h > 2) lay.transcript_h - 2 else 4;
                ph = @min(@as(u16, 9), avail);
                if (ph < 6) ph = if (avail >= 4) avail else @min(avail, 4);
            },
            .context => {
                pw = @min(popup_w_max, 64);
                kind = .context;
                const avail: u16 = if (lay.transcript_h > 2) lay.transcript_h - 2 else 4;
                ph = @min(@as(u16, 12), avail);
                if (ph < 7) ph = if (avail >= 4) avail else @min(avail, 4);
            },
            .sessions => {
                pw = @min(popup_w_max, 64);
                kind = .sessions;
                const avail: u16 = if (lay.transcript_h > 2) lay.transcript_h - 2 else 4;
                ph = @min(@as(u16, 12), avail);
                if (ph < 5) ph = if (avail >= 4) avail else avail;
            },
            .approval => {
                pw = @min(popup_w_max, 60);
                kind = .approval;
                const avail: u16 = if (lay.transcript_h > 2) lay.transcript_h - 2 else 4;
                ph = @min(@as(u16, 9), avail);
                if (ph < 6) ph = if (avail >= 4) avail else @min(avail, 4);
            },
            .permissions => {
                pw = @min(popup_w_max, 64);
                kind = .permissions;
                const avail: u16 = if (lay.transcript_h > 2) lay.transcript_h - 2 else 4;
                ph = @min(@as(u16, 12), avail);
                if (ph < 6) ph = @min(avail, 6);
            },
            .question => |q| {
                pw = @min(popup_w_max, 68);
                kind = .question;
                const avail: u16 = if (lay.transcript_h > 2) lay.transcript_h - 2 else 4;
                const inner_w_calc: usize = if (pw >= 4) pw - 4 else 1;
                const item = q.currentConst();
                const q_lines = wrappedRowCount(item.question, inner_w_calc, method);
                const q_rows: usize = @min(@max(q_lines, 1), 4);
                const total: usize = item.options.items.len + 1 + (if (item.required) @as(usize, 0) else 1);
                const desired: u16 = @intCast(4 + q_rows + total);
                ph = @min(desired, avail);
                if (ph < 6) ph = @min(@as(u16, 6), avail);
            },
            .skills => {
                pw = @min(popup_w_max, 64);
                kind = .skills;
                const avail: u16 = if (lay.transcript_h > 2) lay.transcript_h - 2 else 4;
                const rows_want: usize = if (popup.skills.items.len == 0) 2 else popup.skills.items.len;
                const want: u16 = @intCast(@min(@as(usize, 12), 4 + rows_want));
                ph = @min(want, avail);
                if (ph < 6) ph = @min(@as(u16, 6), avail);
            },
            .skill_install => {
                pw = @min(popup_w_max, 68);
                kind = .skill_install;
                const avail: u16 = if (lay.transcript_h > 2) lay.transcript_h - 2 else 4;
                const want: u16 = @intCast(5 + skills.curated.len);
                ph = @min(want, avail);
                if (ph < 6) ph = @min(@as(u16, 6), avail);
            },
        }
        if (pw < 6) pw = @intCast(@max(screen_w, 1));
        const px: u16 = if (width > pw) @intCast(@min((width - pw) / 2, std.math.maxInt(u16))) else 0;
        const py: u16 = lay.transcript_y + @as(u16, @intCast(satSub(lay.transcript_h, ph) / 2));

        var pg: PopupGeom = .{ .kind = kind, .x = px, .y = py, .w = pw, .h = ph };

        switch (kind) {
            .connect_provider => {
                pg.list_y = py + 2;
                pg.list_h = @intCast(satSub(ph, 4));
                pg.count = config.ProviderKind.all().len;
                const sel = @min(popup.connect.provider_idx, pg.count -| 1);
                if (pg.list_h > 0 and sel + 1 > pg.list_h) {
                    pg.first = @min(sel + 1 - pg.list_h, pg.count - pg.list_h);
                }
            },
            .connect_field => {
                pg.list_y = py + 3;
                pg.list_h = 1;
                const c = popup.connect;
                const ti = switch (c.stage) {
                    .url => &c.base_url,
                    .key => &c.key,
                    else => &c.base_url,
                };
                const pos = cursorPos(ti.buf.items, ti.cursor, method);
                const field_w: usize = if (pw >= 6) pw - 4 else 1;
                const shown_off = satSub(pos.col, field_w -| 1);
                const cx: u16 = @intCast(@min(@as(usize, px + 2) + (pos.col - shown_off), screen_w - 1));
                pg.kind = .connect_field;
                lay.popup_cursor = .{ .x = cx, .y = py + 3 };
                pg.first = shown_off;
            },
            .connect_busy => {},
            .models => {
                pg.list_y = py + 3;
                pg.list_h = @intCast(satSub(ph, 5));
                pg.count = popup.models.filtered.items.len;
                const sel = @min(popup.models.selected, pg.count -| 1);
                pg.first = if (sel >= pg.list_h) sel - pg.list_h + 1 else 0;
                const pos = cursorPos(popup.models.query.buf.items, popup.models.query.cursor, method);
                const query_w: usize = if (pw >= 8) pw - 6 else 1;
                const shown_off = satSub(pos.col, query_w -| 1);
                const cx: u16 = @intCast(@min(@as(usize, px + 3) + (pos.col - shown_off), screen_w - 1));
                lay.popup_cursor = .{ .x = cx, .y = py + 2 };
            },
            .strength => {
                pg.list_y = py + 3;
                pg.list_h = @intCast(satSub(ph, 5));
                pg.count = config.Strength.all().len;
                const sel = @min(popup.strength.selected, pg.count -| 1);
                pg.first = if (sel >= pg.list_h) sel - pg.list_h + 1 else 0;
            },
            .context => {
                pg.list_y = py + 5;
                pg.list_h = 1;
                const pos = cursorPos(popup.context.input.buf.items, popup.context.input.cursor, method);
                const field_w: usize = if (pw >= 6) pw - 4 else 1;
                const shown_off = satSub(pos.col, field_w -| 1);
                const cx: u16 = @intCast(@min(@as(usize, px + 2) + (pos.col - shown_off), screen_w - 1));
                lay.popup_cursor = .{ .x = cx, .y = py + 5 };
                pg.first = shown_off;
            },
            .sessions => {
                pg.list_y = py + 2;
                pg.list_h = @intCast(satSub(ph, 4));
                pg.count = popup.sessions.items.len;
                const sel = @min(popup.sessions.selected, pg.count -| 1);
                pg.first = if (sel >= pg.list_h) sel - pg.list_h + 1 else 0;
            },
            .approval => {},
            .permissions => {
                const list_off: u16 = if (ph > 9) 7 else if (ph > 2) ph - 4 else 1;
                pg.list_y = py + list_off;
                pg.list_h = @min(@as(u16, 3), ph -| list_off -| 1);
                pg.count = 3;
            },
            .question => {
                const q = popup.question;
                const item = q.currentConst();
                const inner_w_calc: usize = if (pw >= 4) pw - 4 else 1;
                const q_lines = wrappedRowCount(item.question, inner_w_calc, method);
                var q_rows: u16 = @intCast(@min(@max(q_lines, 1), 4));
                const max_q: u16 = if (ph > 5) ph - 5 else 0;
                if (q_rows > max_q) q_rows = max_q;
                const total = item.options.items.len + 1 + (if (item.required) @as(usize, 0) else 1);
                pg.list_y = py + 2 + q_rows;
                const list_area: u16 = ph -| 4 -| q_rows;
                pg.list_h = @min(list_area, @as(u16, @intCast(total)));
                pg.count = total;
                const sel = @min(q.selected, total - 1);
                pg.first = if (pg.list_h > 0 and sel >= pg.list_h) sel - pg.list_h + 1 else 0;
                if (q.typing and item.options.items.len >= pg.first) {
                    const custom_row = item.options.items.len - pg.first;
                    if (custom_row < pg.list_h) {
                        const row = pg.list_y + @as(u16, @intCast(custom_row));
                        const pos = cursorPos(q.custom.buf.items, q.custom.cursor, method);
                        const prefix_w: usize = if (item.options.items.len > 0) 3 else 0;
                        const field_w: usize = if (inner_w_calc > prefix_w) inner_w_calc - prefix_w else 1;
                        const shown_off = satSub(pos.col, field_w - 1);
                        const x = @min(@as(usize, px + 2) + prefix_w + (pos.col - shown_off), screen_w - 1);
                        lay.popup_cursor = .{ .x = @intCast(x), .y = row };
                    }
                }
            },
            .skills => {
                pg.list_y = py + 2;
                pg.list_h = @intCast(satSub(ph, 4));
                pg.count = popup.skills.items.len;
                const sel = @min(popup.skills.selected, pg.count -| 1);
                if (pg.list_h > 0 and sel >= pg.list_h) pg.first = sel - pg.list_h + 1;
            },
            .skill_install => {
                pg.list_y = py + 4;
                pg.list_h = @intCast(satSub(ph, 6));
                pg.count = skills.curated.len;
                const sel = @min(popup.skill_install.selected, pg.count -| 1);
                if (pg.list_h > 0 and sel >= pg.list_h) pg.first = sel - pg.list_h + 1;
                const ti = popup.skill_install.input;
                const pos = cursorPos(ti.buf.items, ti.cursor, method);
                const field_w: usize = if (pw >= 6) pw - 4 else 1;
                pg.field_off = satSub(pos.col, field_w -| 1);
                const cx: u16 = @intCast(@min(@as(usize, px + 2) + (pos.col - pg.field_off), screen_w - 1));
                lay.popup_cursor = .{ .x = cx, .y = py + 2 };
            },
            .autocomplete => {},
        }
        lay.popup = pg;
    }

    return lay;
}

pub fn cursorPos(text: []const u8, cursor: usize, method: vaxis.gwidth.Method) struct { line: usize, col: usize } {
    const upto = text[0..@min(cursor, text.len)];
    var line: usize = 0;
    var col: usize = 0;
    var it = vaxis.unicode.graphemeIterator(upto);
    while (it.next()) |g| {
        const bytes = g.bytes(upto);
        if (bytes.len == 1 and bytes[0] == '\n') {
            line += 1;
            col = 0;
        } else {
            col += swidth(bytes, method);
        }
    }
    return .{ .line = line, .col = col };
}

fn wrappedRowCount(text: []const u8, wrap_w: usize, method: vaxis.gwidth.Method) usize {
    const width = @max(wrap_w, 1);
    if (text.len == 0) return 1;
    var rows: usize = 1;
    var col: usize = 0;
    var it = vaxis.unicode.graphemeIterator(text);
    while (it.next()) |g| {
        const bytes = g.bytes(text);
        if (bytes.len == 1 and bytes[0] == '\n') {
            rows += 1;
            col = 0;
            continue;
        }
        const w = swidth(bytes, method);
        if (w == 0) continue;
        if (col > 0 and col + w > width) {
            rows += 1;
            col = 0;
        }
        col += w;
    }
    return rows;
}

// ---------------------------------------------------------------------------
// Draw helpers
// ---------------------------------------------------------------------------

fn applyMdFlags(base: vaxis.Cell.Style, flags: markdown.Flags) vaxis.Cell.Style {
    var st = base;
    if (flags.bold) st.bold = true;
    if (flags.dim) st.dim = true;
    if (flags.italic) st.italic = true;
    if (flags.underline) st.ul_style = .single;
    if (flags.strike) st.strikethrough = true;
    if (flags.muted) st.fg = muted_color;
    if (flags.code) st.fg = code_color;
    if (flags.success) st.fg = success_color;
    if (flags.err) st.fg = error_color;
    if (flags.accent) st.fg = accent;
    if (flags.link) {
        st.fg = accent;
        st.ul_style = .single;
    }
    return st;
}

fn drawTextStyled(
    win: vaxis.Window,
    x0: u16,
    y: u16,
    max_w: u16,
    text: []const u8,
    style: vaxis.Cell.Style,
    spans: []const markdown.Span,
    sel: ?SelSpan,
) void {
    if (y >= win.height or x0 >= win.width or max_w == 0) return;
    const limit = @min(max_w, win.width - x0);
    var it = vaxis.unicode.graphemeIterator(text);
    var cx: u16 = 0;
    while (it.next()) |g| {
        const bytes = g.bytes(text);
        if (bytes.len == 1 and (bytes[0] == '\n' or bytes[0] == '\r')) continue;
        const w = win.gwidth(bytes);
        if (w == 0) continue;
        if (cx + w > limit) break;
        var st = style;
        for (spans) |sp| {
            if (g.start >= sp.start and g.start < sp.end) st = applyMdFlags(st, sp.flags);
        }
        if (sel) |s| {
            if (g.start >= s.start and g.start < s.end) st = selection_style;
        }
        win.writeCell(x0 + cx, y, .{
            .char = .{ .grapheme = bytes, .width = @intCast(w) },
            .style = st,
        });
        cx += w;
    }
}

fn drawText(win: vaxis.Window, x0: u16, y: u16, max_w: u16, text: []const u8, style: vaxis.Cell.Style, sel: ?SelSpan) void {
    drawTextStyled(win, x0, y, max_w, text, style, &.{}, sel);
}

fn putStr(win: vaxis.Window, x0: u16, y: u16, max_w: u16, text: []const u8, style: vaxis.Cell.Style) void {
    drawText(win, x0, y, max_w, text, style, null);
}

fn drawHLine(win: vaxis.Window, y: u16, x0: u16, w: u16, left: []const u8, mid: []const u8, right: []const u8, style: vaxis.Cell.Style) void {
    if (y >= win.height) return;
    if (w == 0) return;
    if (w == 1) {
        putStr(win, x0, y, 1, mid, style);
        return;
    }
    putStr(win, x0, y, 1, left, style);
    var i: u16 = 1;
    while (i < w - 1 and x0 + i < win.width) : (i += 1) {
        win.writeCell(x0 + i, y, .{ .char = .{ .grapheme = mid, .width = 1 }, .style = style });
    }
    putStr(win, x0 + w - 1, y, 1, right, style);
}

fn putWrappedText(
    win: vaxis.Window,
    x0: u16,
    y0: u16,
    max_w: u16,
    max_rows: u16,
    text: []const u8,
    style: vaxis.Cell.Style,
    method: vaxis.gwidth.Method,
) void {
    if (max_w == 0 or max_rows == 0) return;
    var row: u16 = 0;
    var col: usize = 0;
    var line_start: usize = 0;
    var it = vaxis.unicode.graphemeIterator(text);
    while (it.next()) |g| {
        const bytes = g.bytes(text);
        const gend = g.start + bytes.len;
        if (bytes.len > 0 and bytes[0] == '\n') {
            putStr(win, x0, y0 + row, max_w, text[line_start..g.start], style);
            row += 1;
            col = 0;
            line_start = gend;
            if (row >= max_rows) return;
            continue;
        }
        const w = swidth(bytes, method);
        if (col + w > max_w and col > 0) {
            putStr(win, x0, y0 + row, max_w, text[line_start..g.start], style);
            row += 1;
            col = 0;
            line_start = g.start;
            if (row >= max_rows) return;
        }
        col += w;
    }
    if (row < max_rows) putStr(win, x0, y0 + row, max_w, text[line_start..], style);
}

fn drawBox(win: vaxis.Window, x: u16, y: u16, w: u16, h: u16, style: vaxis.Cell.Style) void {
    if (w < 2 or h < 2) return;
    drawHLine(win, y, x, w, "╭", "─", "╮", style);
    var r: u16 = 1;
    while (r < h - 1) : (r += 1) {
        putStr(win, x, y + r, 1, "│", style);
        putStr(win, x + w - 1, y + r, 1, "│", style);
    }
    drawHLine(win, y + h - 1, x, w, "╰", "─", "╯", style);
}

fn fillRow(win: vaxis.Window, x: u16, y: u16, w: u16, style: vaxis.Cell.Style) void {
    var i: u16 = 0;
    while (i < w and x + i < win.width) : (i += 1) {
        win.writeCell(x + i, y, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = style });
    }
}

fn drawHintPiece(win: vaxis.Window, x: *u16, y: u16, rem: *u16, piece: []const u8, style: vaxis.Cell.Style, method: vaxis.gwidth.Method) void {
    if (rem.* == 0 or piece.len == 0) return;
    const pw = swidth(piece, method);
    putStr(win, x.*, y, rem.*, piece, style);
    if (pw >= rem.*) {
        rem.* = 0;
    } else {
        x.* += @intCast(pw);
        rem.* -= @intCast(pw);
    }
}

/// Draw a `·`-separated hint with the first token of each segment highlighted.
fn putHint(win: vaxis.Window, x0: u16, y: u16, max_w: u16, hint: []const u8, method: vaxis.gwidth.Method) void {
    if (max_w == 0 or hint.len == 0) return;
    var x = x0;
    var rem = max_w;
    var it = std.mem.splitSequence(u8, hint, "·");
    var first_seg = true;
    while (it.next()) |seg| {
        if (!first_seg) {
            if (rem > 0) {
                drawHintPiece(win, &x, y, &rem, "·", muted_style, method);
            }
        }
        first_seg = false;
        // Find the first token (non-space run) inside the segment.
        var tok_start: usize = 0;
        while (tok_start < seg.len and seg[tok_start] == ' ') : (tok_start += 1) {}
        if (tok_start < seg.len) {
            var tok_end = tok_start;
            while (tok_end < seg.len and seg[tok_end] != ' ') : (tok_end += 1) {}
            drawHintPiece(win, &x, y, &rem, seg[0..tok_start], muted_style, method);
            drawHintPiece(win, &x, y, &rem, seg[tok_start..tok_end], accent_fg, method);
            drawHintPiece(win, &x, y, &rem, seg[tok_end..], muted_style, method);
        } else {
            drawHintPiece(win, &x, y, &rem, seg, muted_style, method);
        }
    }
}

fn spinnerFrame(now_ms: i64) []const u8 {
    const frames = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };
    const ms = if (now_ms > 0) now_ms else 0;
    const idx: usize = @intCast(@mod(@divFloor(ms, 100), 10));
    return frames[idx];
}

fn drawQuestionLabel(
    win: vaxis.Window,
    x0: u16,
    y: u16,
    max_w: u16,
    label: []const u8,
    key_idx: ?usize,
    base: vaxis.Cell.Style,
    key_style: vaxis.Cell.Style,
    method: vaxis.gwidth.Method,
) void {
    if (key_idx) |ki| {
        if (ki < label.len and label.len > ki + 1 and label[ki] >= 'A' and label[ki] <= 'Z') {
            const pre = label[0..ki];
            const key = label[ki .. ki + 1];
            const post = label[ki + 1 ..];
            putStr(win, x0, y, max_w, pre, base);
            const px: usize = swidth(pre, method);
            if (px < max_w) putStr(win, x0 + @as(u16, @intCast(px)), y, max_w - @as(u16, @intCast(px)), key, key_style);
            const kx: usize = px + 1;
            if (kx < max_w) putStr(win, x0 + @as(u16, @intCast(kx)), y, max_w - @as(u16, @intCast(kx)), post, base);
            return;
        }
    }
    putStr(win, x0, y, max_w, label, base);
}

fn questionKeyIndex(prefix_flag: bool) usize {
    return if (prefix_flag) 4 else 0;
}

// ---------------------------------------------------------------------------
// Draw
// ---------------------------------------------------------------------------

fn headerModelLabel(app: anytype) []const u8 {
    return if (app.config.model.len > 0) app.config.model else "no model";
}

fn drawHeader(app: anytype, lay: *Layout, win: vaxis.Window, arena: std.mem.Allocator) void {
    const method = app.method;
    const width = lay.width;
    const height = lay.height;
    if (width == 0 or height == 0) return;
    const margin = lay.margin;
    const content_w = lay.content_w;

    if (height > 0 and content_w > 0) {
        var lb: LineBuilder = .{ .a = arena, .method = method };
        lb.add("zaid", .{ .accent = true, .bold = true }) catch {};
        lb.add("  ", .{}) catch {};
        lb.add(headerModelLabel(app), .{}) catch {};
        lb.add("  ", .{}) catch {};
        lb.add("strength", .{ .muted = true }) catch {};
        lb.add(" ", .{}) catch {};
        lb.add(if (app.strength_na) "n/a" else app.config.strength.label(), .{}) catch {};
        lb.add("  ", .{}) catch {};
        lb.add("policy", .{ .muted = true }) catch {};
        lb.add(" ", .{}) catch {};
        lb.add(app.policy.value(), .{ .code = true }) catch {};
        if (app.plan_mode) {
            lb.add("  ", .{}) catch {};
            lb.add("PLAN", .{ .accent = true, .bold = true }) catch {};
        }
        drawTextStyled(win, margin, 0, content_w, lb.text.items, base_style, lb.spans.items, null);

        const cwd = app.dir_display;
        if (cwd.len > 0) {
            const cwd_w = swidth(cwd, method);
            if (cwd_w < content_w) {
                const x: usize = @as(usize, margin) + content_w - cwd_w;
                if (x > @as(usize, margin) + lb.width) {
                    putStr(win, @intCast(x), 0, @intCast(cwd_w), cwd, muted_style);
                }
            }
        }
    }

    // Hairline divider under the header.
    if (height > 1 and content_w > 0) {
        var i: u16 = 0;
        while (i < content_w and margin + i < win.width) : (i += 1) {
            win.writeCell(margin + i, 1, .{ .char = .{ .grapheme = "─", .width = 1 }, .style = border_style });
        }
    }
}

fn drawTranscript(app: anytype, lay: *Layout, win: vaxis.Window) void {
    if (lay.transcript_h == 0) return;
    const margin = lay.margin;
    const content_w = lay.content_w;
    const sel_norm = app.selectionRange();
    const end = @min(lay.lines.items.len, lay.top_line + lay.transcript_h);
    var li = lay.top_line;
    while (li < end) : (li += 1) {
        const vl = lay.lines.items[li];
        const y = lay.transcript_y + @as(u16, @intCast(li - lay.top_line));
        if (y >= lay.height) break;
        const sel: ?SelSpan = blk: {
            if (sel_norm) |s| {
                if (!vl.kind.selectable()) break :blk null;
                if (li < s.first_line or li > s.last_line) break :blk null;
                const start = if (li == s.first_line) s.first_off else 0;
                const stop = if (li == s.last_line) s.last_off else vl.text.len;
                if (stop <= start) break :blk null;
                break :blk .{ .start = start, .end = stop };
            }
            break :blk null;
        };
        switch (vl.kind) {
            .blank, .user_top, .user_bottom => {},
            .user_line => {
                if (content_w >= 2) {
                    fillRow(win, margin, y, content_w, panel_style);
                    putStr(win, margin, y, 1, "▎", panel_accent_style);
                    const text_w: u16 = content_w - 2;
                    if (text_w > 0) {
                        drawTextStyled(win, margin + 2, y, text_w, vl.text, panel_style, vl.spans, sel);
                    }
                } else if (content_w > 0) {
                    drawTextStyled(win, margin, y, content_w, vl.text, panel_style, vl.spans, sel);
                }
            },
            .md_code => drawTextStyled(win, margin, y, content_w, vl.text, code_style, vl.spans, sel),
            .md_rule => drawTextStyled(win, margin, y, content_w, vl.text, muted_style, vl.spans, sel),
            .md_quote => drawTextStyled(win, margin, y, content_w, vl.text, base_style, vl.spans, sel),
            .md_table, .md_heading, .assistant, .summary_text => drawTextStyled(win, margin, y, content_w, vl.text, base_style, vl.spans, sel),
            .tool_hint, .tool_out, .tool_group, .tool_row => drawTextStyled(win, margin, y, content_w, vl.text, base_style, vl.spans, sel),
            .dim, .thought, .thought_text => drawTextStyled(win, margin, y, content_w, vl.text, muted_style, vl.spans, sel),
            .err => drawTextStyled(win, margin, y, content_w, vl.text, error_bold_style, vl.spans, sel),
            .summary_head => drawTextStyled(win, margin, y, content_w, vl.text, accent_bold_style, vl.spans, sel),
        }
    }
}

fn rowLimitReached(iy: u16, ih: u16, line_idx: usize) bool {
    return iy + 1 + line_idx >= iy + ih - 1;
}

fn drawInput(app: anytype, lay: *Layout, win: vaxis.Window) void {
    const margin = lay.margin;
    const content_w = lay.content_w;
    if (content_w < 2 or lay.input_h < 2) return;
    const iy = lay.input_y;
    const ih = lay.input_h;
    if (iy + ih > win.height) return;
    drawBox(win, margin, iy, content_w, ih, border_style);

    // Prompt.
    if (ih >= 3) {
        putStr(win, margin + 2, iy + 1, 1, "›", accent_fg);
    }
    const text_x: u16 = margin + 4;
    const text_w: u16 = content_w -| 5;
    if (ih >= 3 and text_w > 0 and text_x < win.width) {
        const text = app.input.buf.items;
        if (text.len == 0) {
            putStr(win, text_x, iy + 1, text_w, "Message zaid, / for commands, @ for files", muted_style);
        } else {
            const focused = app.inputFocused();
            _ = focused;
            var line_no: usize = 0;
            var start: usize = 0;
            while (start <= text.len) {
                const nl = std.mem.indexOfScalarPos(u8, text, start, '\n');
                const line_txt = text[start .. nl orelse text.len];
                if (line_no >= lay.input_line_off) {
                    const row = iy + 1 + @as(u16, @intCast(line_no - lay.input_line_off));
                    drawText(win, text_x, row, text_w, line_txt, base_style, null);
                }
                line_no += 1;
                if (nl) |next_nl| start = next_nl + 1 else break;
                if (rowLimitReached(iy, ih, line_no - lay.input_line_off)) break;
            }
        }
    }
    if (lay.input_cursor) |c| {
        if (app.inputCursorVisible()) win.showCursor(c.x, c.y);
    }
}

fn statusLeftText(app: anytype) []const u8 {
    if (app.popup) |p| {
        switch (p) {
            .approval => return "Waiting for your approval",
            .permissions => return "Waiting for folder permission",
            .question => return "Waiting for your answer",
            else => {},
        }
    }
    if (app.compacting) return "Compacting context…";
    if (app.streaming) {
        if (app.stop_requested_ms != 0) return "Stopping…";
        return "Working…";
    }
    if (app.demo) return "Demo";
    return "";
}

fn drawStatus(app: anytype, lay: *Layout, win: vaxis.Window) void {
    const y = lay.status_y;
    if (y >= lay.height) return;
    const margin = lay.margin;
    const content_w = lay.content_w;
    if (content_w == 0) return;
    const method = app.method;

    const left_text = statusLeftText(app);
    var left_end: usize = margin;
    if (left_text.len > 0) {
        putStr(win, margin, y, 1, spinnerFrame(app.now_ms), accent_fg);
        const tx: u16 = margin + 2;
        if (tx < win.width and content_w > 2) {
            putStr(win, tx, y, content_w - 2, left_text, base_style);
        }
        left_end = @as(usize, margin) + 2 + swidth(left_text, method);
    }

    const now = app.now_ms;
    var hint: ?[]const u8 = null;
    var hint_style: vaxis.Cell.Style = muted_style;
    if (now < app.copied_until_ms) {
        hint = "Copied";
        hint_style = accent_fg;
    } else {
        const waiting = if (app.popup) |p| switch (p) {
            .approval, .permissions, .question => true,
            else => false,
        } else false;
        if (app.streaming or waiting or app.compacting or app.esc_hint_until_ms > now) {
            hint = "esc esc to stop";
            hint_style = muted_style;
        }
    }
    if (hint) |h| {
        const hw = swidth(h, method);
        if (hw < content_w) {
            const x: usize = @as(usize, margin) + content_w - hw;
            if (x > left_end) {
                putStr(win, @intCast(x), y, @intCast(hw), h, hint_style);
            }
        }
    }
}

fn drawFooter(app: anytype, lay: *Layout, win: vaxis.Window, arena: std.mem.Allocator) void {
    const y = lay.footer_y;
    if (y >= lay.height) return;
    const margin = lay.margin;
    const content_w = lay.content_w;
    if (content_w == 0) return;
    const method = app.method;

    const left: []const u8 = if (app.demo and !app.config.isConnected()) "Demo" else app.config.providerLabel();
    const left_w = swidth(left, method);
    putStr(win, margin, y, content_w, left, muted_style);
    const left_end: usize = @as(usize, margin) + left_w;

    const used: u64 = app.contextUsed() orelse app.context_tokens orelse 0;
    const limit: u64 = app.contextLimit();
    var filled: usize = 0;
    if (used > 0 and limit > 0) {
        const scaled = (@as(u128, used) * 10 + limit / 2) / limit;
        filled = @intCast(@min(@as(u128, 10), scaled));
        if (filled == 0) filled = 1;
    } else if (used > 0) {
        filled = 1;
    }

    var ubuf: [32]u8 = undefined;
    var lbuf: [32]u8 = undefined;
    const used_s = if (used > 0 or limit > 0) formatTokens(&ubuf, used) else "0";
    const limit_s = formatTokens(&lbuf, limit);
    const label = "context";
    const total_w: usize = swidth(label, method) + 1 + 10 + 1 + swidth(used_s, method) + 3 + swidth(limit_s, method);
    if (total_w > 0 and total_w < content_w) {
        const x: usize = @as(usize, margin) + content_w - total_w;
        if (x > left_end) {
            var cx: u16 = @intCast(x);
            var rem: u16 = @intCast(total_w);
            putStr(win, cx, y, rem, label, muted_style);
            cx += @intCast(swidth(label, method));
            rem -= @intCast(swidth(label, method));
            if (rem > 0) {
                putStr(win, cx, y, 1, " ", muted_style);
                cx += 1;
                rem -= 1;
            }
            var k: usize = 0;
            while (k < 10 and rem > 0) : (k += 1) {
                const cell_char: []const u8 = if (k < filled) "▰" else "▱";
                putStr(win, cx, y, 1, cell_char, if (k < filled) accent_fg else muted_style);
                cx += 1;
                rem -= 1;
            }
            if (rem > 0) {
                putStr(win, cx, y, 1, " ", muted_style);
                cx += 1;
                rem -= 1;
            }
            if (rem > 0) {
                const uw: u16 = @intCast(swidth(used_s, method));
                if (uw <= rem) {
                    putStr(win, cx, y, uw, used_s, muted_style);
                    cx += uw;
                    rem -= uw;
                } else {
                    putStr(win, cx, y, rem, used_s, muted_style);
                    rem = 0;
                }
            }
            if (rem > 0) {
                const sep = " / ";
                putStr(win, cx, y, rem, sep, muted_style);
                cx += 3;
                rem = if (rem > 3) rem - 3 else 0;
            }
            if (rem > 0) putStr(win, cx, y, rem, limit_s, muted_style);
        }
    }
    _ = arena;
}

pub fn draw(app: anytype, lay: *Layout, win: vaxis.Window) void {
    const arena = lay.arena.allocator();
    const width = lay.width;
    const height = lay.height;
    if (width == 0 or height == 0) return;
    win.hideCursor();
    win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = base_style });

    drawHeader(app, lay, win, arena);
    drawTranscript(app, lay, win);
    drawInput(app, lay, win);
    drawStatus(app, lay, win);
    drawFooter(app, lay, win, arena);

    // ---- autocomplete ----
    if (lay.auto) |g| {
        if (g.y + g.h <= height and g.w >= 2) {
            drawBox(win, g.x, g.y, g.w, g.h, border_style);
            if (g.h > 2) {
                var fr: u16 = 1;
                while (fr < g.h - 1) : (fr += 1) {
                    fillRow(win, g.x + 1, g.y + fr, g.w - 2, base_style);
                }
            }
            const prefix = app.input.buf.items;
            var idx: usize = 0;
            for (commands) |cmd| {
                if (!std.mem.startsWith(u8, cmd, prefix)) continue;
                if (idx >= g.list_h) break;
                const y = g.list_y + @as(u16, @intCast(idx));
                const selected = idx == app.auto_selected;
                if (selected) fillRow(win, g.x + 1, y, g.w - 2, sel_style);
                putStr(win, g.x + 2, y, g.w - 4, cmd, if (selected) sel_style else base_style);
                idx += 1;
            }
        }
    }

    // ---- popups ----
    if (app.popup) |popup| {
        if (lay.popup) |g| drawPopup(app, lay, win, popup, g);
    }
}

// ---------------------------------------------------------------------------
// Popups
// ---------------------------------------------------------------------------

fn drawPopup(app: anytype, lay: *Layout, win: vaxis.Window, popup: anytype, g: PopupGeom) void {
    const arena = lay.arena.allocator();
    const inner_x = g.x + 2;
    const inner_w: u16 = if (g.w >= 4) g.w - 4 else 0;
    const method = app.method;

    const border: vaxis.Cell.Style = switch (g.kind) {
        .approval, .permissions, .question => cyan_border_style,
        else => border_style,
    };
    drawBox(win, g.x, g.y, g.w, g.h, border);
    if (g.h > 2 or g.w > 2) {
        var fill_r: u16 = 1;
        while (fill_r < g.h -| 1) : (fill_r += 1) {
            if (g.w >= 2) fillRow(win, g.x + 1, g.y + fill_r, g.w - 2, base_style);
        }
    }

    switch (popup) {
        .connect => |c| {
            const title = if (c.verifying) "Connect: checking…" else switch (c.stage) {
                .provider => "Connect: choose provider",
                .url => "Connect: base URL",
                .key => "Connect: API key",
            };
            putStr(win, inner_x, g.y + 1, inner_w, title, bold_style);
            switch (g.kind) {
                .connect_provider => {
                    const kinds = config.ProviderKind.all();
                    var row_i: u16 = 0;
                    while (row_i < g.list_h) : (row_i += 1) {
                        const idx = g.first + row_i;
                        if (idx >= kinds.len) break;
                        const y = g.list_y + row_i;
                        const selected = idx == c.provider_idx;
                        if (selected) fillRow(win, g.x + 1, y, g.w - 2, sel_style);
                        putStr(win, inner_x, y, inner_w, kinds[idx].label(), if (selected) sel_style else base_style);
                    }
                },
                .connect_field => {
                    const is_url = c.stage == .url;
                    putStr(win, inner_x, g.y + 2, inner_w, if (is_url) "Base URL:" else "API key:", muted_style);
                    const ti = if (is_url) &c.base_url else &c.key;
                    const value = ti.buf.items;
                    if (value.len == 0) {
                        putStr(win, inner_x, g.y + 3, inner_w, if (is_url) "https://…" else "paste key", muted_style);
                    } else {
                        const shown_off: usize = g.first;
                        var shown = value;
                        if (shown_off > 0) {
                            var col: usize = 0;
                            var it = vaxis.unicode.graphemeIterator(value);
                            while (it.next()) |gr| {
                                const w = swidth(gr.bytes(value), method);
                                if (col >= shown_off) {
                                    shown = value[gr.start..];
                                    break;
                                }
                                col += w;
                            }
                        }
                        if (is_url) {
                            putStr(win, inner_x, g.y + 3, inner_w, shown, base_style);
                        } else {
                            var mbuf: [256]u8 = undefined;
                            var n: usize = 0;
                            var it2 = vaxis.unicode.graphemeIterator(shown);
                            while (it2.next()) |gr| {
                                const bytes = gr.bytes(shown);
                                const w = swidth(bytes, method);
                                var k: usize = 0;
                                while (k < w and n < mbuf.len) : (k += 1) {
                                    mbuf[n] = '*';
                                    n += 1;
                                }
                            }
                            const masked = arena.dupe(u8, mbuf[0..n]) catch "";
                            putStr(win, inner_x, g.y + 3, inner_w, masked, base_style);
                        }
                    }
                },
                else => {
                    if (c.error_msg) |msg| {
                        putStr(win, inner_x, g.y + 3, inner_w, msg, error_bold_style);
                    } else {
                        const s = std.fmt.allocPrint(arena, "Checking {s}…", .{c.verified_url orelse c.base_url.buf.items}) catch "Checking…";
                        putStr(win, inner_x, g.y + 3, inner_w, s, muted_style);
                    }
                },
            }
            if (c.error_msg != null and g.kind == .connect_field) {
                if (g.y + 5 < g.y + g.h) putStr(win, inner_x, g.y + 5, inner_w, c.error_msg.?, error_bold_style);
            } else if (g.kind == .connect_busy and c.error_msg != null) {
                putStr(win, inner_x, g.y + 4, inner_w, c.error_msg.?, error_bold_style);
            }
            const hint = switch (g.kind) {
                .connect_provider => "↑↓ choose · Enter confirm · Esc cancel",
                .connect_field => if (c.verifying) "please wait" else "Enter next · Esc back",
                else => "Esc cancel",
            };
            if (g.y + g.h >= 2) putHint(win, inner_x, g.y + g.h - 2, inner_w, hint, method);
        },
        .models => |m| {
            putStr(win, inner_x, g.y + 1, inner_w, "Models", bold_style);
            if (g.w >= 8) {
                putStr(win, inner_x, g.y + 2, 2, "/ ", muted_style);
                const q = m.query.buf.items;
                if (q.len == 0) {
                    putStr(win, inner_x + 2, g.y + 2, inner_w -| 2, "search", muted_style);
                } else {
                    const pos = cursorPos(q, m.query.cursor, method);
                    const field_w: usize = if (g.w >= 8) g.w - 6 else 1;
                    const off = satSub(pos.col, field_w -| 1);
                    var shown = q;
                    if (off > 0) {
                        var col: usize = 0;
                        var it = vaxis.unicode.graphemeIterator(q);
                        while (it.next()) |gr| {
                            const w = swidth(gr.bytes(q), method);
                            if (col >= off) {
                                shown = q[gr.start..];
                                break;
                            }
                            col += w;
                        }
                    }
                    putStr(win, inner_x + 2, g.y + 2, inner_w -| 2, shown, base_style);
                }
            }
            if (m.loading and !m.loaded) {
                putStr(win, inner_x, g.list_y, inner_w, "Loading models…", muted_style);
            } else if (m.error_msg) |msg| {
                putStr(win, inner_x, g.list_y, inner_w, msg, error_bold_style);
            } else if (m.filtered.items.len == 0) {
                putStr(win, inner_x, g.list_y, inner_w, if (m.items.items.len == 0) "No models returned" else "No matches", muted_style);
            } else {
                var row: u16 = 0;
                while (row < g.list_h) : (row += 1) {
                    const idx = g.first + row;
                    if (idx >= m.filtered.items.len) break;
                    if (idx >= m.items.items.len) break;
                    const item = m.items.items[m.filtered.items[idx]];
                    const y = g.list_y + row;
                    const selected = idx == m.selected;
                    if (selected) fillRow(win, g.x + 1, y, g.w - 2, sel_style);
                    putStr(win, inner_x, y, inner_w, item.id, if (selected) sel_style else base_style);
                }
            }
            if (g.y + g.h >= 2) putHint(win, inner_x, g.y + g.h - 2, inner_w, "type to filter · ↑↓ select · Enter choose · Esc close", method);
        },
        .strength => |st| {
            putStr(win, inner_x, g.y + 1, inner_w, "Strength", bold_style);
            if (g.h > 3) {
                const model = app.config.model;
                const mtext = std.fmt.allocPrint(arena, "Model: {s}", .{model}) catch "Model:";
                putStr(win, inner_x, g.y + 2, inner_w, mtext, muted_style);
            }
            const levels = config.Strength.all();
            var row: u16 = 0;
            while (row < g.list_h) : (row += 1) {
                const idx = g.first + row;
                if (idx >= levels.len) break;
                const y = g.list_y + row;
                const selected = idx == st.selected;
                if (selected) fillRow(win, g.x + 1, y, g.w - 2, sel_style);
                putStr(win, inner_x, y, inner_w, levels[idx].label(), if (selected) sel_style else base_style);
            }
            if (g.y + g.h >= 2) putHint(win, inner_x, g.y + g.h - 2, inner_w, "↑↓ select · Enter confirm · Esc close", method);
        },
        .context => |c| {
            putStr(win, inner_x, g.y + 1, inner_w, "Context limit", bold_style);
            if (g.h > 3) {
                var tbuf: [32]u8 = undefined;
                var lbuf: [32]u8 = undefined;
                const used_opt = app.contextUsed() orelse app.context_tokens;
                const used_raw = if (used_opt) |u| formatTokens(&tbuf, u) else "—";
                const lim_raw = formatTokens(&lbuf, app.contextLimit());
                const used_s = arena.dupe(u8, used_raw) catch "—";
                const lim_s = arena.dupe(u8, lim_raw) catch "—";
                putStr(win, inner_x, g.y + 2, inner_w, "Current: ", muted_style);
                var cx: u16 = inner_x + 9;
                const rem0: u16 = inner_w -| 9;
                putStr(win, cx, g.y + 2, rem0, used_s, muted_style);
                cx += @intCast(swidth(used_s, method));
                if (cx < inner_x + inner_w) {
                    putStr(win, cx, g.y + 2, 1, "/", muted_style);
                    cx += 1;
                    const rem1: u16 = if (cx < inner_x + inner_w) inner_x + inner_w - cx else 0;
                    if (rem1 > 0) putStr(win, cx, g.y + 2, rem1, lim_s, muted_style);
                }
            }
            if (g.h > 4) {
                const ptext = if (app.providerContextLimit()) |max| blk: {
                    var tb: [32]u8 = undefined;
                    const ms = formatTokens(&tb, max);
                    break :blk std.fmt.allocPrint(arena, "Provider limit: {s}", .{ms}) catch "Provider limit";
                } else "Provider limit: not reported (harness default: 200k)";
                putStr(win, inner_x, g.y + 3, inner_w, ptext, muted_style);
            }
            if (g.h > 6) {
                putStr(win, inner_x, g.y + 4, inner_w, "New limit (e.g. 150k, empty = default):", muted_style);
                const value = c.input.buf.items;
                if (value.len == 0) {
                    putStr(win, inner_x, g.list_y, inner_w, "150k", muted_style);
                } else {
                    var shown = value;
                    const off: usize = g.first;
                    if (off > 0) {
                        var col: usize = 0;
                        var it = vaxis.unicode.graphemeIterator(value);
                        while (it.next()) |gr| {
                            const w = swidth(gr.bytes(value), method);
                            if (col >= off) {
                                shown = value[gr.start..];
                                break;
                            }
                            col += w;
                        }
                    }
                    putStr(win, inner_x, g.list_y, inner_w, shown, base_style);
                }
            }
            const warn_y = g.y + 6;
            const warn_rows: u16 = @intCast(satSub(g.h, 9));
            if (warn_rows > 0) {
                const warning = if (app.providerContextLimit() == null)
                    "200k is the harness default because this model's\nprovider does not report a limit. You can try other\nlimits, but higher values may cause context rot."
                else
                    "This model's provider reports a limit.\nYou can set a lower limit, but not a higher one.";
                putWrappedText(win, inner_x, warn_y, inner_w, warn_rows, warning, muted_style, method);
            }
            if (c.error_msg) |msg| {
                if (g.h > 8) putStr(win, inner_x, g.y + g.h - 3, inner_w, msg, error_bold_style);
            }
            if (g.y + g.h >= 2) putHint(win, inner_x, g.y + g.h - 2, inner_w, "Enter save · empty resets · Esc close", method);
        },
        .sessions => |s| {
            putStr(win, inner_x, g.y + 1, inner_w, "Sessions in this folder", bold_style);
            if (s.items.len == 0) {
                putStr(win, inner_x, g.list_y, inner_w, "No past sessions here yet", muted_style);
            } else {
                var row: u16 = 0;
                while (row < g.list_h) : (row += 1) {
                    const idx = g.first + row;
                    if (idx >= s.items.len) break;
                    const item = s.items[idx];
                    const y = g.list_y + row;
                    const selected = idx == s.selected;
                    if (selected) fillRow(win, g.x + 1, y, g.w - 2, sel_style);
                    const st: vaxis.Cell.Style = if (selected) sel_style else base_style;
                    const count = std.fmt.allocPrint(arena, "{d} msg{s}", .{ item.message_count, if (item.message_count == 1) "" else "s" }) catch "";
                    const right_w = swidth(count, method);
                    const title_w: u16 = if (inner_w > right_w + 1) inner_w - @as(u16, @intCast(right_w + 1)) else inner_w;
                    putStr(win, inner_x, y, title_w, item.title, st);
                    if (inner_w > right_w + 1) {
                        putStr(win, g.x + g.w - 2 - @as(u16, @intCast(right_w)), y, @intCast(right_w), count, if (selected) sel_muted_style else muted_style);
                    }
                }
            }
            if (g.y + g.h >= 2) putHint(win, inner_x, g.y + g.h - 2, inner_w, "↑↓ select · Enter resume · Esc close", method);
        },
        .approval => |a| {
            const title = if (a.is_plan)
                std.fmt.allocPrint(arena, "Approve plan: {s}", .{a.name}) catch "Approve plan?"
            else
                std.fmt.allocPrint(arena, "Allow tool: {s}", .{a.name}) catch "Allow tool?";
            putStr(win, inner_x, g.y + 1, inner_w, title, bold_style);
            putStr(win, inner_x, g.y + 2, inner_w, if (a.is_plan)
                "Approving unlocks edit tools and turns plan mode off."
            else
                "The model wants to run this tool in this folder.", muted_style);
            const args_rows: u16 = if (g.h > 5) g.h - 5 else 1;
            putWrappedText(win, inner_x, g.y + 3, inner_w, args_rows, a.plan_text orelse a.args, base_style, method);
            if (g.y + g.h >= 2) putHint(win, inner_x, g.y + g.h - 2, inner_w, if (a.is_plan)
                "Enter/y approve · n/Esc keep planning"
            else
                "Enter/y allow · a allow all · n/Esc deny", method);
        },
        .permissions => |p| {
            putStr(win, inner_x, g.y + 1, inner_w, "Folder permission", bold_style);
            if (g.h > 2 and g.list_y > g.y + 2) {
                const tline = std.fmt.allocPrint(arena, "Tool: {s}", .{p.name}) catch "Tool:";
                putStr(win, inner_x, g.y + 2, inner_w, tline, muted_style);
            }
            if (g.h > 3 and g.list_y > g.y + 3) putStr(win, inner_x, g.y + 3, inner_w, "Folders:", muted_style);
            if (g.list_y > g.y + 4) {
                var row_y: u16 = g.y + 4;
                const max_rows = g.list_y - row_y;
                const reason_rows: u16 = if (p.reason != null and max_rows > 1) 1 else 0;
                const folder_rows = max_rows - reason_rows;
                if (folder_rows > 0) {
                    if (p.folders.items.len == 0) {
                        putStr(win, inner_x, row_y, inner_w, "(no folder specified)", muted_style);
                        row_y += 1;
                    } else {
                        const total = p.folders.items.len;
                        const reserve_more: usize = if (total > folder_rows) 1 else 0;
                        const normal = @as(usize, folder_rows) - reserve_more;
                        var i: usize = 0;
                        while (i < total and i < normal) : (i += 1) {
                            putStr(win, inner_x, row_y, inner_w, p.folders.items[i], base_style);
                            row_y += 1;
                        }
                        if (reserve_more == 1) {
                            const more = std.fmt.allocPrint(arena, "+{d} more folders", .{total - i}) catch "";
                            putStr(win, inner_x, row_y, inner_w, more, muted_style);
                            row_y += 1;
                        }
                    }
                }
                if (reason_rows == 1) {
                    if (p.reason) |reason| {
                        putStr(win, inner_x, row_y, inner_w, "Reason: ", muted_style);
                        if (inner_w > 8) putStr(win, inner_x + 8, row_y, inner_w - 8, reason, muted_style);
                    }
                }
            }
            const opts = [_][]const u8{
                "Allow Once",
                "Allow Always (for this conversation only)",
                "Deny",
            };
            var row: u16 = 0;
            while (row < g.list_h) : (row += 1) {
                const idx = g.first + row;
                if (idx >= opts.len) break;
                const y = g.list_y + row;
                const selected = idx == p.selected;
                if (selected) fillRow(win, g.x + 1, y, g.w - 2, sel_style);
                putStr(win, inner_x, y, inner_w, opts[idx], if (selected) sel_style else base_style);
            }
            if (g.y + g.h >= 2 and g.y + g.h - 2 >= g.list_y + g.list_h) {
                putHint(win, inner_x, g.y + g.h - 2, inner_w, "↑↓ select · Enter confirm · Esc deny", method);
            }
        },
        .question => |q| {
            const item = q.currentConst();
            const title = if (q.args.questions.items.len > 1)
                std.fmt.allocPrint(arena, "Question {d}/{d} from the model", .{ q.index + 1, q.args.questions.items.len }) catch "Question from the model"
            else
                "Question from the model";
            putStr(win, inner_x, g.y + 1, inner_w, title, bold_style);
            const q_rows: u16 = if (g.list_y > g.y + 2) g.list_y - (g.y + 2) else 0;
            if (q_rows > 0) {
                putWrappedText(win, inner_x, g.y + 2, inner_w, q_rows, item.question, base_style, method);
            }
            const has_opts = item.options.items.len > 0;
            const custom_prefix_w: u16 = if (has_opts) 3 else 0;
            const total = item.options.items.len + 1 + (if (item.required) @as(usize, 0) else 1);
            var row: u16 = 0;
            while (row < g.list_h) : (row += 1) {
                const idx = g.first + row;
                if (idx >= total) break;
                const y = g.list_y + row;
                const selected = idx == q.selected;
                if (selected) fillRow(win, g.x + 1, y, g.w - 2, sel_style);
                const st: vaxis.Cell.Style = if (selected) sel_style else base_style;
                const key_st: vaxis.Cell.Style = if (selected) sel_accent_style else accent_fg;
                const letter: u8 = @intCast('A' + idx);
                if (idx < item.options.items.len) {
                    if (item.multi_select) {
                        const checked = idx < q.checks.items.len and q.checks.items[idx];
                        const label = std.fmt.allocPrint(arena, "[{s}] {c}. {s}", .{ if (checked) "x" else " ", letter, item.options.items[idx] }) catch item.options.items[idx];
                        drawQuestionLabel(win, inner_x, y, inner_w, label, questionKeyIndex(true), st, key_st, method);
                    } else {
                        const label = std.fmt.allocPrint(arena, "{c}. {s}", .{ letter, item.options.items[idx] }) catch item.options.items[idx];
                        drawQuestionLabel(win, inner_x, y, inner_w, label, questionKeyIndex(false), st, key_st, method);
                    }
                } else if (idx == item.options.items.len) {
                    if (q.typing) {
                        if (has_opts) {
                            const prefix = std.fmt.allocPrint(arena, "{c}. ", .{letter}) catch "  ";
                            drawQuestionLabel(win, inner_x, y, custom_prefix_w, prefix, questionKeyIndex(false), st, key_st, method);
                        }
                        const start_x = inner_x + custom_prefix_w;
                        const field_w: u16 = inner_w -| custom_prefix_w;
                        const value = q.custom.buf.items;
                        if (value.len == 0) {
                            putStr(win, start_x, y, field_w, "Type your own answer…", muted_style);
                        } else {
                            const pos = cursorPos(value, q.custom.cursor, method);
                            const off = satSub(pos.col, field_w -| 1);
                            var shown = value;
                            if (off > 0) {
                                var col: usize = 0;
                                var it = vaxis.unicode.graphemeIterator(value);
                                while (it.next()) |gr| {
                                    const w = swidth(gr.bytes(value), method);
                                    if (col >= off) {
                                        shown = value[gr.start..];
                                        break;
                                    }
                                    col += w;
                                }
                            }
                            putStr(win, start_x, y, field_w, shown, st);
                        }
                    } else if (item.multi_select and q.custom_answer != null) {
                        const label = std.fmt.allocPrint(arena, "{c}. Custom: {s}", .{ letter, q.custom_answer.? }) catch "Custom answer";
                        drawQuestionLabel(win, inner_x, y, inner_w, label, questionKeyIndex(false), st, key_st, method);
                    } else {
                        const text = if (has_opts)
                            std.fmt.allocPrint(arena, "{c}. Type your own answer…", .{letter}) catch "Type your own answer…"
                        else
                            "Type your own answer…";
                        if (has_opts) {
                            drawQuestionLabel(win, inner_x, y, inner_w, text, questionKeyIndex(false), if (selected) sel_style else muted_style, key_st, method);
                        } else {
                            putStr(win, inner_x, y, inner_w, text, if (selected) sel_style else muted_style);
                        }
                    }
                } else {
                    const label = std.fmt.allocPrint(arena, "{c}. Skip this question", .{letter}) catch "Skip this question";
                    drawQuestionLabel(win, inner_x, y, inner_w, label, questionKeyIndex(false), if (selected) sel_style else muted_style, key_st, method);
                }
            }
            if (g.y + g.h >= 2 and g.y + g.h - 2 >= g.list_y + g.list_h) {
                const hint = if (q.typing)
                    if (item.multi_select) "Type answer · Enter add · Esc cancel" else "Type answer · Enter submit · Esc cancel"
                else if (item.multi_select)
                    "↑↓ move · Space toggle · Enter confirm · Esc cancel"
                else
                    "↑↓ select · Enter confirm · Esc cancel";
                putHint(win, inner_x, g.y + g.h - 2, inner_w, hint, method);
            }
        },
        .skills => |s| {
            putStr(win, inner_x, g.y + 1, inner_w, "Skills", bold_style);
            if (s.items.len == 0) {
                putStr(win, inner_x, g.list_y, inner_w, "No skills installed", muted_style);
                if (g.list_y + 1 < g.y + g.h - 2) putStr(win, inner_x, g.list_y + 1, inner_w, "Use /skill-install to add one", muted_style);
            } else {
                var row: u16 = 0;
                while (row < g.list_h) : (row += 1) {
                    const idx = g.first + row;
                    if (idx >= s.items.len) break;
                    const item = s.items[idx];
                    const y = g.list_y + row;
                    const selected = idx == s.selected;
                    if (selected) fillRow(win, g.x + 1, y, g.w - 2, sel_style);
                    const st_name: vaxis.Cell.Style = if (selected) sel_accent_style else accent_bold_style;
                    putStr(win, inner_x, y, inner_w, item.name, st_name);
                    const name_w: usize = swidth(item.name, method);
                    const gap: usize = 2;
                    if (@as(usize, inner_w) > name_w + gap) {
                        const dx: u16 = inner_x + @as(u16, @intCast(name_w + gap));
                        const dw: u16 = inner_w - @as(u16, @intCast(name_w + gap));
                        putStr(win, dx, y, dw, item.description, if (selected) sel_muted_style else muted_style);
                    }
                }
            }
            if (g.y + g.h >= 2) putHint(win, inner_x, g.y + g.h - 2, inner_w, "↑↓ select · Enter link to prompt · Esc close", method);
        },
        .skill_install => |st| {
            putStr(win, inner_x, g.y + 1, inner_w, "Install a skill", bold_style);
            const value = st.input.buf.items;
            if (value.len == 0) {
                putStr(win, inner_x, g.y + 2, inner_w, "Paste a skill link or local path…", muted_style);
            } else {
                var shown = value;
                const off = g.field_off;
                if (off > 0) {
                    var col: usize = 0;
                    var it = vaxis.unicode.graphemeIterator(value);
                    while (it.next()) |gr| {
                        const w = swidth(gr.bytes(value), method);
                        if (col >= off) {
                            shown = value[gr.start..];
                            break;
                        }
                        col += w;
                    }
                }
                putStr(win, inner_x, g.y + 2, inner_w, shown, base_style);
            }
            if (st.error_msg) |msg| {
                putStr(win, inner_x, g.y + 3, inner_w, msg, error_bold_style);
            } else {
                putStr(win, inner_x, g.y + 3, inner_w, "Curated skills:", muted_style);
            }
            const list = skills.curated;
            var row: u16 = 0;
            while (row < g.list_h) : (row += 1) {
                const idx = g.first + row;
                if (idx >= list.len) break;
                const y = g.list_y + row;
                const selected = idx == st.selected;
                if (selected) fillRow(win, g.x + 1, y, g.w - 2, sel_style);
                const item = list[idx];
                const label = std.fmt.allocPrint(arena, "{s}  {s}", .{ item.name, item.description }) catch item.name;
                putStr(win, inner_x, y, inner_w, label, if (selected) sel_style else base_style);
            }
            if (g.y + g.h >= 2) putHint(win, inner_x, g.y + g.h - 2, inner_w, "Enter install · ↑↓ curated · Esc close", method);
        },
    }

    if (lay.popup_cursor) |c| {
        win.showCursor(c.x, c.y);
    }
}

pub fn formatContext(buf: []u8, tokens: ?u64, context_length: ?u64, tbuf: []u8, lbuf: []u8) []const u8 {
    const ts = if (tokens) |t| formatTokens(tbuf, t) else "—";
    if (context_length) |len| {
        if (len > 0) {
            const ls = formatTokens(lbuf, len);
            return std.fmt.bufPrint(buf, "Context: {s}/{s}", .{ ts, ls }) catch "Context";
        }
    }
    return std.fmt.bufPrint(buf, "Context: {s}", .{ts}) catch "Context";
}

test "formatContext shows used and limit" {
    var buf: [96]u8 = undefined;
    var tbuf: [32]u8 = undefined;
    var lbuf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("Context: 2.2k/200k", formatContext(&buf, 2200, config.default_context_length, &tbuf, &lbuf));
    try std.testing.expectEqualStrings("Context: 2.2k/1M", formatContext(&buf, 2200, 1_000_000, &tbuf, &lbuf));
    try std.testing.expectEqualStrings("Context: 2.2k", formatContext(&buf, 2200, null, &tbuf, &lbuf));
}

pub fn formatTokens(buf: []u8, tokens: u64) []const u8 {
    if (tokens < 1000) return std.fmt.bufPrint(buf, "{d}", .{tokens}) catch "?";
    if (tokens < 1_000_000) {
        const tenths = (tokens + 50) / 100;
        if (tenths % 10 == 0) return std.fmt.bufPrint(buf, "{d}k", .{tenths / 10}) catch "?";
        return std.fmt.bufPrint(buf, "{d}.{d}k", .{ tenths / 10, tenths % 10 }) catch "?";
    }
    const tenths = (tokens + 50_000) / 100_000;
    if (tenths % 10 == 0) return std.fmt.bufPrint(buf, "{d}M", .{tenths / 10}) catch "?";
    return std.fmt.bufPrint(buf, "{d}.{d}M", .{ tenths / 10, tenths % 10 }) catch "?";
}
