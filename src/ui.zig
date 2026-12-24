//! Layout and drawing. `build` turns the app state into a flat list of visual
//! lines plus fixed-region geometry; `draw` paints it with libvaxis. Mouse
//! hit-testing in app.zig uses the geometry stored here.

const std = @import("std");
const vaxis = @import("vaxis");
const config = @import("config.zig");
const markdown = @import("markdown.zig");

pub const SelSpan = struct { start: usize, end: usize };

pub const accent = vaxis.Color{ .rgb = .{ 0x22, 0xD3, 0xEE } };
pub const code_color = vaxis.Color{ .rgb = .{ 0xE5, 0xC0, 0x7B } };
pub const sel_style: vaxis.Cell.Style = .{ .bg = accent, .fg = .{ .rgb = .{ 0, 0, 0 } } };
pub const accent_fg: vaxis.Cell.Style = .{ .fg = accent };
pub const dim_style: vaxis.Cell.Style = .{ .dim = true };
pub const bold_style: vaxis.Cell.Style = .{ .bold = true };

pub fn swidth(s: []const u8, method: vaxis.gwidth.Method) usize {
    return @intCast(vaxis.gwidth.gwidth(s, method));
}

pub const commands = [_][]const u8{ "/connect", "/models", "/strength", "/context", "/policy", "/plan", "/compact", "/sessions", "/new", "/exit" };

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

pub const PopupKind = enum { connect_provider, connect_field, connect_busy, models, strength, context, sessions, approval, permissions, question, autocomplete };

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
};

pub const Layout = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    width: u16 = 0,
    height: u16 = 0,
    lines: std.ArrayList(VLine) = .empty,

    transcript_y: u16 = 3,
    transcript_h: u16 = 0,
    top_line: usize = 0,
    max_top: usize = 0,

    strength_x0: u16 = 0,
    strength_x1: u16 = 0,

    sep_y: u16 = 0,
    dir_y: u16 = 0,
    input_y: u16 = 0,
    input_h: u16 = 3,
    status_y: u16 = 0,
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

fn borderLine(arena: std.mem.Allocator, width: u16, left: []const u8, mid: []const u8, right: []const u8) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(arena, left);
    var i: usize = 2;
    while (i < width) : (i += 1) try buf.appendSlice(arena, mid);
    try buf.appendSlice(arena, right);
    return buf.items;
}

pub fn addBoxLine(lay: *Layout, width: u16, kind: VLine.Kind, entry: usize) !void {
    const a = lay.arena.allocator();
    const text = switch (kind) {
        .user_top => try borderLine(a, width, "╭", "─", "╮"),
        .user_bottom => try borderLine(a, width, "╰", "─", "╯"),
        else => unreachable,
    };
    try addLine(lay, text, kind, entry, null, false);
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

/// Human-readable tool name and compact argument summary for transcript rows.
fn toolLabel(name: []const u8) []const u8 {
    if (std.mem.eql(u8, name, "read_file")) return "read file";
    if (std.mem.eql(u8, name, "write_file")) return "write file";
    if (std.mem.eql(u8, name, "move_file")) return "move file";
    if (std.mem.eql(u8, name, "list_dir")) return "list dir";
    if (std.mem.eql(u8, name, "make_dir")) return "make dir";
    if (std.mem.eql(u8, name, "update_state")) return "update state";
    if (std.mem.eql(u8, name, "ask_user")) return "ask user";
    if (std.mem.eql(u8, name, "propose_plan")) return "propose plan";
    return name;
}

fn toolGroupLabel(a: std.mem.Allocator, name: []const u8, n: usize) ![]const u8 {
    if (std.mem.eql(u8, name, "read_file")) return std.fmt.allocPrint(a, "read {d} files", .{n});
    if (std.mem.eql(u8, name, "write_file")) return std.fmt.allocPrint(a, "write {d} files", .{n});
    if (std.mem.eql(u8, name, "move_file")) return std.fmt.allocPrint(a, "move {d} files", .{n});
    if (std.mem.eql(u8, name, "list_dir")) return std.fmt.allocPrint(a, "list {d} dirs", .{n});
    if (std.mem.eql(u8, name, "make_dir")) return std.fmt.allocPrint(a, "make {d} dirs", .{n});
    if (std.mem.eql(u8, name, "glob")) return std.fmt.allocPrint(a, "glob {d} patterns", .{n});
    if (std.mem.eql(u8, name, "grep")) return std.fmt.allocPrint(a, "grep {d} patterns", .{n});
    if (std.mem.eql(u8, name, "shell") or std.mem.eql(u8, name, "bash")) return std.fmt.allocPrint(a, "run {d} commands", .{n});
    if (std.mem.eql(u8, name, "execute")) return std.fmt.allocPrint(a, "run {d} snippets", .{n});
    if (std.mem.eql(u8, name, "webfetch")) return std.fmt.allocPrint(a, "fetch {d} URLs", .{n});
    if (std.mem.eql(u8, name, "permissions")) return std.fmt.allocPrint(a, "request {d} folder permissions", .{n});
    if (std.mem.eql(u8, name, "ask_user")) return std.fmt.allocPrint(a, "ask {d} questions", .{n});
    if (std.mem.eql(u8, name, "propose_plan")) return std.fmt.allocPrint(a, "propose {d} plans", .{n});
    if (std.mem.eql(u8, name, "update_state")) return std.fmt.allocPrint(a, "update state {d} times", .{n});
    return std.fmt.allocPrint(a, "{s} ×{d}", .{ toolLabel(name), n });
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
                for (fv.array.items, 0..) |item, i| {
                    if (item != .string) continue;
                    if (out.items.len > 0) out.appendSlice(a, ", ") catch {};
                    out.appendSlice(a, item.string) catch {};
                    _ = i;
                }
                if (out.items.len > 0) return out.items;
            }
        }
        return jsonFieldForTool(obj, &.{ "folder", "path" }) orelse args;
    }
    if (std.mem.eql(u8, name, "ask_user")) {
        return jsonFieldForTool(obj, &.{ "question", "reason" }) orelse "question";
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

fn toolRowText(a: std.mem.Allocator, name: []const u8, args: []const u8) ![]const u8 {
    const label = toolLabel(name);
    const summary = try toolArgSummary(a, name, args);
    if (summary.len > 0) {
        return std.fmt.allocPrint(a, "→ {s} ({s})", .{ label, summary });
    }
    return std.fmt.allocPrint(a, "→ {s}", .{label});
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

    // --- bottom fixed region sizes ---
    var input_newlines: usize = 0;
    for (app.input.buf.items) |c| {
        if (c == '\n') input_newlines += 1;
    }
    // Explicit usize: @min with a comptime bound narrows the result type in
    // Zig 0.17, which would overflow on the additions below.
    const input_text_lines: usize = 1 + @min(input_newlines, 2);
    lay.input_h = @intCast(2 + input_text_lines);
    const bottom_h: u16 = 1 + 1 + lay.input_h + 1;
    lay.sep_y = if (height > 3 + bottom_h and height >= bottom_h) height - bottom_h else 0;
    lay.dir_y = lay.sep_y +| 1;
    lay.input_y = lay.sep_y +| 2;
    lay.status_y = if (height > 0) height - 1 else 0;
    lay.transcript_y = 3;
    lay.transcript_h = if (lay.sep_y > 3) lay.sep_y - 3 else 0;

    // --- header strength hit region ---
    {
        const model_label = if (app.config.model.len > 0) app.config.model else "no model";
        const strength_label = if (app.strength_na) "n/a" else app.config.strength.label();
        const prefix = try std.fmt.allocPrint(a, " Zaid │ {s} │ strength: ", .{model_label});
        const x0 = swidth(prefix, method);
        lay.strength_x0 = @intCast(@min(x0, std.math.maxInt(u16)));
        lay.strength_x1 = @intCast(@min(x0 + swidth(strength_label, method), std.math.maxInt(u16)));
    }

    // --- transcript lines ---
    const cw: usize = @max(width, 1);
    const inner_w: usize = if (cw >= 6) cw - 4 else 1;

    for (app.entries.items, 0..) |entry, ei| {
        if (lay.lines.items.len > 0) {
            try addLine(&lay, "", .blank, ei, null, false);
        }
        switch (entry) {
            .user => |msg| {
                try addBoxLine(&lay, width, .user_top, ei);
                try pushWrapped(&lay, msg.content.items, inner_w, .user_line, ei, null, true, method);
                try addBoxLine(&lay, width, .user_bottom, ei);
            },
            .assistant => |msg| {
                const content = msg.content.items;
                if (msg.streaming and msg.first_token_ms == null) {
                    try addLine(&lay, "Thinking…", .dim, ei, null, false);
                } else if (msg.thought_secs) |ts| {
                    const s = try std.fmt.allocPrint(a, "Thought for {d:.1}s", .{ts});
                    try addLine(&lay, s, .thought, ei, null, false);
                    if (msg.thought_expanded and msg.reasoning.items.len > 0) {
                        try pushWrapped(&lay, msg.reasoning.items, inner_w, .thought_text, ei, null, false, method);
                    }
                }
                {
                    var ti: usize = 0;
                    while (ti < msg.tools.items.len) {
                        const first_tool = msg.tools.items[ti];
                        var group_end = ti + 1;
                        while (group_end < msg.tools.items.len and
                            std.mem.eql(u8, msg.tools.items[group_end].name, first_tool.name))
                        {
                            group_end += 1;
                        }
                        const group_n = group_end - ti;
                        if (group_n >= 2) {
                            const group_label = try toolGroupLabel(a, first_tool.name, group_n);
                            const group_line = try std.fmt.allocPrint(a, "→ {s}", .{group_label});
                            try pushWrapped(&lay, group_line, cw, .tool_group, ei, ti, false, method);
                            if (first_tool.group_open) {
                                var gi = ti;
                                while (gi < group_end) : (gi += 1) {
                                    const tool = msg.tools.items[gi];
                                    const row = try toolRowText(a, tool.name, tool.args);
                                    try wrapParagraphIndent(&lay, row, cw, "  ", .tool_row, ei, gi, method);
                                    if (tool.expanded) {
                                        try addToolDetails(&lay, a, cw, ei, gi, tool, "  ", method);
                                    }
                                }
                            }
                        } else {
                            const tool = first_tool;
                            const row = try toolRowText(a, tool.name, tool.args);
                            try wrapParagraphIndent(&lay, row, cw, "", .tool_row, ei, ti, method);
                            if (tool.expanded) {
                                try addToolDetails(&lay, a, cw, ei, ti, tool, "", method);
                            }
                        }
                        ti = group_end;
                    }
                    if (msg.tools.items.len > 0) {
                        try addLine(&lay, "", .blank, ei, null, false);
                    }
                }
                if (content.len > 0 or msg.streaming) {
                    const md_lines = try markdown.render(a, cw, content, method);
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
                try pushWrapped(&lay, text, cw, .summary_text, ei, null, false, method);
            },
            .notice => |text| {
                try pushWrapped(&lay, text, cw, .dim, ei, null, false, method);
            },
            .err => |text| {
                const full = try std.fmt.allocPrint(a, "Error: {s}", .{text});
                try pushWrapped(&lay, full, cw, .err, ei, null, false, method);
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
        const text_x: u16 = 2;
        const cy = lay.input_y + 1 + @as(u16, @intCast(pos.line - lay.input_line_off));
        const cxi: usize = @min(@as(usize, text_x) + pos.col, @max(cw, 1) - 1);
        lay.input_cursor = .{ .x = @intCast(cxi), .y = cy };
    }

    // --- autocomplete geometry ---
    if (app.autoCount() > 0 and height > 0) {
        const n = app.autoCount();
        const pw: u16 = @intCast(@min(cw, @as(usize, 24)));
        const ph: u16 = @intCast(n + 2);
        var py: u16 = lay.input_y;
        py -|= ph;
        if (py < lay.transcript_y) py = lay.transcript_y;
        lay.auto = .{
            .kind = .autocomplete,
            .x = 1,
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
        const popup_w_max: u16 = if (cw > 4) @intCast(cw - 2) else @intCast(cw);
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
        }
        if (pw < 6) pw = @intCast(@max(cw, 1));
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
                // cursor in the active text field
                const c = popup.connect;
                const ti = switch (c.stage) {
                    .url => &c.base_url,
                    .key => &c.key,
                    else => &c.base_url,
                };
                const pos = cursorPos(ti.buf.items, ti.cursor, method);
                const field_w: usize = if (pw >= 6) pw - 4 else 1;
                const shown_off = satSub(pos.col, field_w -| 1);
                const cx: u16 = @intCast(@min(@as(usize, px + 2) + (pos.col - shown_off), cw - 1));
                pg.kind = .connect_field;
                lay.popup_cursor = .{ .x = cx, .y = py + 3 };
                pg.first = shown_off; // horizontal scroll of the field text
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
                const cx: u16 = @intCast(@min(@as(usize, px + 3) + (pos.col - shown_off), cw - 1));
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
                const cx: u16 = @intCast(@min(@as(usize, px + 2) + (pos.col - shown_off), cw - 1));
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
                        const x = @min(@as(usize, px + 2) + prefix_w + (pos.col - shown_off), cw - 1);
                        lay.popup_cursor = .{ .x = @intCast(x), .y = row };
                    }
                }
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
// Draw
// ---------------------------------------------------------------------------

fn applyMdFlags(base: vaxis.Cell.Style, flags: markdown.Flags) vaxis.Cell.Style {
    var st = base;
    if (flags.bold) st.bold = true;
    if (flags.dim) st.dim = true;
    if (flags.italic) st.italic = true;
    if (flags.underline) st.ul_style = .single;
    if (flags.strike) st.strikethrough = true;
    if (flags.accent) st.fg = accent;
    if (flags.code) st.fg = code_color;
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
            if (g.start >= s.start and g.start < s.end) st = sel_style;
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

pub fn draw(app: anytype, lay: *Layout, win: vaxis.Window) void {
    const arena = lay.arena.allocator();
    const width = lay.width;
    const height = lay.height;
    if (width == 0 or height == 0) return;
    win.clear();
    win.hideCursor();

    const cyan_border: vaxis.Cell.Style = .{ .fg = accent };

    // ---- header ----
    drawHLine(win, 0, 0, width, "╭", "─", "╮", .{});
    {
        const model_label = if (app.config.model.len > 0) app.config.model else "no model";
        const strength_label = if (app.strength_na) "n/a" else app.config.strength.label();
        const plan_part: []const u8 = if (app.plan_mode) " │ PLAN" else "";
        const text = std.fmt.allocPrint(arena, " Zaid │ {s} │ strength: {s} │ policy: {s}{s}", .{ model_label, strength_label, app.policy.label(), plan_part }) catch "";
        drawText(win, 0, 1, width, text, .{}, null);
    }
    drawHLine(win, 2, 0, width, "╰", "─", "╯", .{});

    // ---- transcript ----
    if (lay.transcript_h > 0) {
        const sel_norm = app.selectionRange();
        const end = @min(lay.lines.items.len, lay.top_line + lay.transcript_h);
        var li = lay.top_line;
        while (li < end) : (li += 1) {
            const vl = lay.lines.items[li];
            const y = lay.transcript_y + @as(u16, @intCast(li - lay.top_line));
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
            const style: vaxis.Cell.Style = switch (vl.kind) {
                .tool_hint, .dim, .thought, .thought_text => dim_style,
                .md_code => .{ .fg = code_color },
                .md_quote, .md_rule => dim_style,
                .md_heading => bold_style,
                .tool_group => bold_style,
                .err => bold_style,
                .summary_head => accent_fg,
                else => .{},
            };
            switch (vl.kind) {
                .blank => {},
                .user_top => drawHLine(win, y, 0, width, "╭", "─", "╮", .{}),
                .user_bottom => drawHLine(win, y, 0, width, "╰", "─", "╯", .{}),
                .user_line => {
                    putStr(win, 0, y, 1, "│", .{});
                    if (width >= 2) putStr(win, width - 1, y, 1, "│", .{});
                    const cw: u16 = if (width >= 4) width - 4 else 0;
                    drawTextStyled(win, 2, y, cw, vl.text, style, vl.spans, sel);
                    if (vl.marker and width >= 6) {
                        putStr(win, width - 2, y, 1, "◀", accent_fg);
                    }
                },
                .tool_group, .tool_row, .tool_out, .tool_hint => {
                    drawTextStyled(win, 0, y, width, vl.text, style, vl.spans, sel);
                },
                .assistant, .md_heading, .md_code, .md_quote, .md_rule, .md_table, .dim, .err, .thought, .thought_text, .summary_head, .summary_text => {
                    drawTextStyled(win, 0, y, width, vl.text, style, vl.spans, sel);
                },
            }
        }
    }

    // ---- separator + directory ----
    if (lay.sep_y > 0 and lay.sep_y < height) {
        var i: u16 = 0;
        while (i < width) : (i += 1) {
            win.writeCell(i, lay.sep_y, .{ .char = .{ .grapheme = "─", .width = 1 }, .style = dim_style });
        }
    }
    if (lay.dir_y < height) {
        putStr(win, 0, lay.dir_y, width, app.dir_display, dim_style);
    }

    // ---- input box ----
    {
        const focused = app.inputFocused();
        const bstyle: vaxis.Cell.Style = if (focused) cyan_border else .{};
        const iy = lay.input_y;
        const ih = lay.input_h;
        if (iy + 1 < height and ih >= 2) {
            drawHLine(win, iy, 0, width, "╭", "─", "╮", bstyle);
            drawHLine(win, iy + ih - 1, 0, width, "╰", "─", "╯", bstyle);
            var r: u16 = 1;
            while (r < ih - 1) : (r += 1) {
                putStr(win, 0, iy + r, 1, "│", bstyle);
                if (width >= 2) putStr(win, width - 1, iy + r, 1, "│", bstyle);
            }
            const cw: u16 = if (width >= 4) width - 4 else 0;
            const text = app.input.buf.items;
            if (text.len == 0) {
                putStr(win, 2, iy + 1, cw, "Type here", dim_style);
            } else {
                var line_no: usize = 0;
                var start: usize = 0;
                while (start <= text.len) {
                    const nl = std.mem.indexOfScalarPos(u8, text, start, '\n');
                    const line_txt = text[start .. nl orelse text.len];
                    if (line_no >= lay.input_line_off) {
                        const row = iy + 1 + @as(u16, @intCast(line_no - lay.input_line_off));
                        drawText(win, 2, row, cw, line_txt, .{}, null);
                    }
                    line_no += 1;
                    if (nl) |next_nl| start = next_nl + 1 else break;
                    if (rowLimitReached(iy, ih, line_no - lay.input_line_off)) break;
                }
            }
            if (lay.input_cursor) |c| {
                if (focused) win.showCursor(c.x, c.y);
            }
        }
    }

    // ---- status line ----
    {
        const left = if (app.demo and !app.config.isConnected()) "Demo" else app.config.providerLabel();
        putStr(win, 0, lay.status_y, width, " ", dim_style);
        if (width > 1) putStr(win, 1, lay.status_y, width - 1, left, dim_style);
        const ltext = std.fmt.allocPrint(arena, " {s}", .{left}) catch left;

        const now = app.now_ms;
        if (now < app.copied_until_ms) {
            const hint = "Copied";
            const x: u16 = @intCast(satSub(width, swidth(hint, app.method) + 1));
            if (x > swidth(ltext, app.method)) putStr(win, x, lay.status_y, width, hint, accent_fg);
        } else if (app.esc_hint_until_ms > now) {
            const hint = "press Esc again to stop";
            const x: u16 = @intCast(satSub(width, swidth(hint, app.method) + 1));
            if (x > swidth(ltext, app.method)) putStr(win, x, lay.status_y, width, hint, accent_fg);
        } else {
            var tbuf: [32]u8 = undefined;
            var lbuf2: [32]u8 = undefined;
            const used = app.contextUsed() orelse app.context_tokens;
            const ctx = if (app.compacting)
                "Compacting context…"
            else blk: {
                const ts = if (used) |t| formatTokens(&tbuf, t) else "—";
                const len = app.contextLimit();
                break :blk std.fmt.allocPrint(arena, "Context: {s}/{s}", .{ ts, formatTokens(&lbuf2, len) }) catch "Context";
            };
            const x: u16 = @intCast(satSub(width, swidth(ctx, app.method) + 1));
            if (x > swidth(ltext, app.method)) putStr(win, x, lay.status_y, width, ctx, if (app.compacting) accent_fg else .{});
        }
    }

    // ---- autocomplete ----
    if (lay.auto) |g| {
        if (g.y + g.h <= height) {
            drawBox(win, g.x, g.y, g.w, g.h, .{});
            const prefix = app.input.buf.items;
            var idx: usize = 0;
            for (commands) |cmd| {
                if (!std.mem.startsWith(u8, cmd, prefix)) continue;
                if (idx >= g.list_h) break;
                const y = g.list_y + @as(u16, @intCast(idx));
                const selected = idx == app.auto_selected;
                if (selected) fillRow(win, g.x + 1, y, g.w - 2, sel_style);
                putStr(win, g.x + 2, y, g.w - 4, cmd, if (selected) sel_style else .{});
                idx += 1;
            }
        }
    }

    // ---- popups ----
    if (app.popup) |popup| {
        if (lay.popup) |g| drawPopup(app, lay, win, popup, g);
    }
}

fn rowLimitReached(iy: u16, ih: u16, line_idx: usize) bool {
    return iy + 1 + line_idx >= iy + ih - 1;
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

fn drawPopup(app: anytype, lay: *Layout, win: vaxis.Window, popup: anytype, g: PopupGeom) void {
    const arena = lay.arena.allocator();
    const inner_x = g.x + 2;
    const inner_w: u16 = if (g.w >= 4) g.w - 4 else 0;

    drawBox(win, g.x, g.y, g.w, g.h, .{});
    if (g.h > 2) {
        var fill_r: u16 = 1;
        while (fill_r < g.h - 1) : (fill_r += 1) {
            fillRow(win, g.x + 1, g.y + fill_r, g.w - 2, .{});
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
                        putStr(win, inner_x, y, inner_w, kinds[idx].label(), if (selected) sel_style else .{});
                    }
                },
                .connect_field => {
                    const is_url = c.stage == .url;
                    putStr(win, inner_x, g.y + 2, inner_w, if (is_url) "Base URL:" else "API key:", dim_style);
                    const ti = if (is_url) &c.base_url else &c.key;
                    const value = ti.buf.items;
                    if (value.len == 0) {
                        putStr(win, inner_x, g.y + 3, inner_w, if (is_url) "https://…" else "paste key", dim_style);
                    } else {
                        const pos = cursorPos(value, ti.cursor, app.method);
                        const shown_off: usize = g.first;
                        // Build the visible slice starting at grapheme boundary `shown_off` columns back.
                        var shown = value;
                        if (shown_off > 0) {
                            var col: usize = 0;
                            var it = vaxis.unicode.graphemeIterator(value);
                            while (it.next()) |gr| {
                                const w = swidth(gr.bytes(value), app.method);
                                if (col >= shown_off) {
                                    shown = value[gr.start..];
                                    break;
                                }
                                col += w;
                            }
                            _ = pos;
                        }
                        if (is_url) {
                            putStr(win, inner_x, g.y + 3, inner_w, shown, .{});
                        } else {
                            var mbuf: [256]u8 = undefined;
                            var n: usize = 0;
                            var it2 = vaxis.unicode.graphemeIterator(shown);
                            while (it2.next()) |gr| {
                                const bytes = gr.bytes(shown);
                                const w = swidth(bytes, app.method);
                                var k: usize = 0;
                                while (k < w and n < mbuf.len) : (k += 1) {
                                    mbuf[n] = '*';
                                    n += 1;
                                }
                            }
                            const masked = arena.dupe(u8, mbuf[0..n]) catch "";
                            putStr(win, inner_x, g.y + 3, inner_w, masked, .{});
                        }
                    }
                },
                else => {
                    if (c.error_msg) |msg| {
                        putStr(win, inner_x, g.y + 3, inner_w, msg, bold_style);
                    } else {
                        const s = std.fmt.allocPrint(arena, "Checking {s}…", .{c.verified_url orelse c.base_url.buf.items}) catch "Checking…";
                        putStr(win, inner_x, g.y + 3, inner_w, s, dim_style);
                    }
                },
            }
            if (c.error_msg != null and g.kind == .connect_field) {
                if (g.y + 5 < g.y + g.h) putStr(win, inner_x, g.y + 5, inner_w, c.error_msg.?, bold_style);
            } else if (g.kind == .connect_busy and c.error_msg != null) {
                putStr(win, inner_x, g.y + 4, inner_w, c.error_msg.?, bold_style);
            }
            const hint = switch (g.kind) {
                .connect_provider => "↑↓ choose · Enter confirm · Esc cancel",
                .connect_field => if (c.verifying) "please wait" else "Enter next · Esc back",
                else => "Esc cancel",
            };
            if (g.y + g.h >= 2) putStr(win, inner_x, g.y + g.h - 2, inner_w, hint, dim_style);
        },
        .models => |m| {
            putStr(win, inner_x, g.y + 1, inner_w, "Models", bold_style);
            // search row
            if (g.w >= 8) {
                putStr(win, inner_x, g.y + 2, 2, "/ ", dim_style);
                const q = m.query.buf.items;
                if (q.len == 0) {
                    putStr(win, inner_x + 2, g.y + 2, inner_w -| 2, "search", dim_style);
                } else {
                    const pos = cursorPos(q, m.query.cursor, app.method);
                    const field_w: usize = if (g.w >= 8) g.w - 6 else 1;
                    const off = satSub(pos.col, field_w -| 1);
                    var shown = q;
                    if (off > 0) {
                        var col: usize = 0;
                        var it = vaxis.unicode.graphemeIterator(q);
                        while (it.next()) |gr| {
                            const w = swidth(gr.bytes(q), app.method);
                            if (col >= off) {
                                shown = q[gr.start..];
                                break;
                            }
                            col += w;
                        }
                    }
                    putStr(win, inner_x + 2, g.y + 2, inner_w -| 2, shown, .{});
                }
            }
            if (m.loading and !m.loaded) {
                putStr(win, inner_x, g.list_y, inner_w, "Loading models…", dim_style);
            } else if (m.error_msg) |msg| {
                putStr(win, inner_x, g.list_y, inner_w, msg, bold_style);
            } else if (m.filtered.items.len == 0) {
                putStr(win, inner_x, g.list_y, inner_w, if (m.items.items.len == 0) "No models returned" else "No matches", dim_style);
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
                    putStr(win, inner_x, y, inner_w, item.id, if (selected) sel_style else .{});
                }
            }
            if (g.y + g.h >= 2) putStr(win, inner_x, g.y + g.h - 2, inner_w, "type to filter · ↑↓ select · Enter choose · Esc close", dim_style);
        },
        .strength => |st| {
            putStr(win, inner_x, g.y + 1, inner_w, "Strength", bold_style);
            if (g.h > 3) {
                const model = app.config.model;
                const mtext = std.fmt.allocPrint(arena, "Model: {s}", .{model}) catch "Model:";
                putStr(win, inner_x, g.y + 2, inner_w, mtext, dim_style);
            }
            const levels = config.Strength.all();
            var row: u16 = 0;
            while (row < g.list_h) : (row += 1) {
                const idx = g.first + row;
                if (idx >= levels.len) break;
                const y = g.list_y + row;
                const selected = idx == st.selected;
                if (selected) fillRow(win, g.x + 1, y, g.w - 2, sel_style);
                putStr(win, inner_x, y, inner_w, levels[idx].label(), if (selected) sel_style else .{});
            }
            if (g.y + g.h >= 2) putStr(win, inner_x, g.y + g.h - 2, inner_w, "↑↓ select · Enter confirm · Esc close", dim_style);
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
                putStr(win, inner_x, g.y + 2, inner_w, "Current: ", dim_style);
                var cx: u16 = inner_x + 9;
                const rem0: u16 = inner_w -| 9;
                putStr(win, cx, g.y + 2, rem0, used_s, dim_style);
                cx += @intCast(swidth(used_s, app.method));
                if (cx < inner_x + inner_w) {
                    putStr(win, cx, g.y + 2, 1, "/", dim_style);
                    cx += 1;
                    const rem1: u16 = if (cx < inner_x + inner_w) inner_x + inner_w - cx else 0;
                    if (rem1 > 0) putStr(win, cx, g.y + 2, rem1, lim_s, dim_style);
                }
            }
            if (g.h > 4) {
                const ptext = if (app.providerContextLimit()) |max| blk: {
                    var tb: [32]u8 = undefined;
                    const ms = formatTokens(&tb, max);
                    break :blk std.fmt.allocPrint(arena, "Provider limit: {s}", .{ms}) catch "Provider limit";
                } else "Provider limit: not reported (harness default: 200k)";
                putStr(win, inner_x, g.y + 3, inner_w, ptext, dim_style);
            }
            if (g.h > 6) {
                putStr(win, inner_x, g.y + 4, inner_w, "New limit (e.g. 150k, empty = default):", dim_style);
                const value = c.input.buf.items;
                if (value.len == 0) {
                    putStr(win, inner_x, g.list_y, inner_w, "150k", dim_style);
                } else {
                    var shown = value;
                    const off: usize = g.first;
                    if (off > 0) {
                        var col: usize = 0;
                        var it = vaxis.unicode.graphemeIterator(value);
                        while (it.next()) |gr| {
                            const w = swidth(gr.bytes(value), app.method);
                            if (col >= off) {
                                shown = value[gr.start..];
                                break;
                            }
                            col += w;
                        }
                    }
                    putStr(win, inner_x, g.list_y, inner_w, shown, .{});
                }
            }
            const warn_y = g.y + 6;
            const warn_rows: u16 = @intCast(satSub(g.h, 9));
            if (warn_rows > 0) {
                const warning = if (app.providerContextLimit() == null)
                    "200k is the harness default because this model's\nprovider does not report a limit. You can try other\nlimits, but higher values may cause context rot."
                else
                    "This model's provider reports a limit.\nYou can set a lower limit, but not a higher one.";
                putWrappedText(win, inner_x, warn_y, inner_w, warn_rows, warning, dim_style, app.method);
            }
            if (c.error_msg) |msg| {
                if (g.h > 8) putStr(win, inner_x, g.y + g.h - 3, inner_w, msg, bold_style);
            }
            if (g.y + g.h >= 2) putStr(win, inner_x, g.y + g.h - 2, inner_w, "Enter save · empty resets · Esc close", dim_style);
        },
        .sessions => |s| {
            putStr(win, inner_x, g.y + 1, inner_w, "Sessions in this folder", bold_style);
            if (s.items.len == 0) {
                putStr(win, inner_x, g.list_y, inner_w, "No past sessions here yet", dim_style);
            } else {
                var row: u16 = 0;
                while (row < g.list_h) : (row += 1) {
                    const idx = g.first + row;
                    if (idx >= s.items.len) break;
                    const item = s.items[idx];
                    const y = g.list_y + row;
                    const selected = idx == s.selected;
                    if (selected) fillRow(win, g.x + 1, y, g.w - 2, sel_style);
                    const st: vaxis.Cell.Style = if (selected) sel_style else .{};
                    const count = std.fmt.allocPrint(arena, "{d} msg{s}", .{ item.message_count, if (item.message_count == 1) "" else "s" }) catch "";
                    const right_w = swidth(count, app.method);
                    const title_w: u16 = if (inner_w > right_w + 1) inner_w - @as(u16, @intCast(right_w + 1)) else inner_w;
                    putStr(win, inner_x, y, title_w, item.title, st);
                    if (inner_w > right_w + 1) {
                        putStr(win, g.x + g.w - 2 - @as(u16, @intCast(right_w)), y, @intCast(right_w), count, if (selected) sel_style else dim_style);
                    }
                }
            }
            if (g.y + g.h >= 2) putStr(win, inner_x, g.y + g.h - 2, inner_w, "↑↓ select · Enter resume · Esc close", dim_style);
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
                "The model wants to run this tool in this folder.", dim_style);
            const args_rows: u16 = if (g.h > 5) g.h - 5 else 1;
            putWrappedText(win, inner_x, g.y + 3, inner_w, args_rows, a.plan_text orelse a.args, .{}, app.method);
            if (g.y + g.h >= 2) putStr(win, inner_x, g.y + g.h - 2, inner_w, if (a.is_plan)
                "Enter/y approve · n/Esc keep planning"
            else
                "Enter/y allow · a allow all · n/Esc deny", dim_style);
        },
        .permissions => |p| {
            putStr(win, inner_x, g.y + 1, inner_w, "Folder permission", bold_style);
            if (g.h > 2 and g.list_y > g.y + 2) {
                const tline = std.fmt.allocPrint(arena, "Tool: {s}", .{p.name}) catch "Tool:";
                putStr(win, inner_x, g.y + 2, inner_w, tline, dim_style);
            }
            if (g.h > 3 and g.list_y > g.y + 3) putStr(win, inner_x, g.y + 3, inner_w, "Folders:", dim_style);
            if (g.list_y > g.y + 4) {
                var row_y: u16 = g.y + 4;
                const max_rows = g.list_y - row_y;
                const reason_rows: u16 = if (p.reason != null and max_rows > 1) 1 else 0;
                const folder_rows = max_rows - reason_rows;
                if (folder_rows > 0) {
                    if (p.folders.items.len == 0) {
                        putStr(win, inner_x, row_y, inner_w, "(no folder specified)", dim_style);
                        row_y += 1;
                    } else {
                        const total = p.folders.items.len;
                        const reserve_more: usize = if (total > folder_rows) 1 else 0;
                        const normal = @as(usize, folder_rows) - reserve_more;
                        var i: usize = 0;
                        while (i < total and i < normal) : (i += 1) {
                            putStr(win, inner_x, row_y, inner_w, p.folders.items[i], .{});
                            row_y += 1;
                        }
                        if (reserve_more == 1) {
                            const more = std.fmt.allocPrint(arena, "+{d} more folders", .{total - i}) catch "";
                            putStr(win, inner_x, row_y, inner_w, more, dim_style);
                            row_y += 1;
                        }
                    }
                }
                if (reason_rows == 1) {
                    if (p.reason) |reason| {
                        putStr(win, inner_x, row_y, inner_w, "Reason: ", dim_style);
                        if (inner_w > 8) putStr(win, inner_x + 8, row_y, inner_w - 8, reason, dim_style);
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
                putStr(win, inner_x, y, inner_w, opts[idx], if (selected) sel_style else .{});
            }
            if (g.y + g.h >= 2 and g.y + g.h - 2 >= g.list_y + g.list_h) {
                putStr(win, inner_x, g.y + g.h - 2, inner_w, "↑↓ select · Enter confirm · Esc deny", dim_style);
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
                putWrappedText(win, inner_x, g.y + 2, inner_w, q_rows, item.question, .{}, app.method);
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
                const st: vaxis.Cell.Style = if (selected) sel_style else .{};
                const letter: u8 = @intCast('A' + idx);
                if (idx < item.options.items.len) {
                    if (item.multi_select) {
                        const checked = idx < q.checks.items.len and q.checks.items[idx];
                        const label = std.fmt.allocPrint(arena, "[{s}] {c}. {s}", .{ if (checked) "x" else " ", letter, item.options.items[idx] }) catch item.options.items[idx];
                        putStr(win, inner_x, y, inner_w, label, st);
                    } else {
                        const label = std.fmt.allocPrint(arena, "{c}. {s}", .{ letter, item.options.items[idx] }) catch item.options.items[idx];
                        putStr(win, inner_x, y, inner_w, label, st);
                    }
                } else if (idx == item.options.items.len) {
                    if (q.typing) {
                        if (has_opts) {
                            const prefix = std.fmt.allocPrint(arena, "{c}. ", .{letter}) catch "  ";
                            putStr(win, inner_x, y, custom_prefix_w, prefix, st);
                        }
                        const start_x = inner_x + custom_prefix_w;
                        const field_w: u16 = inner_w -| custom_prefix_w;
                        const value = q.custom.buf.items;
                        if (value.len == 0) {
                            putStr(win, start_x, y, field_w, "Type your own answer…", st);
                        } else {
                            const pos = cursorPos(value, q.custom.cursor, app.method);
                            const off = satSub(pos.col, field_w -| 1);
                            var shown = value;
                            if (off > 0) {
                                var col: usize = 0;
                                var it = vaxis.unicode.graphemeIterator(value);
                                while (it.next()) |gr| {
                                    const w = swidth(gr.bytes(value), app.method);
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
                        putStr(win, inner_x, y, inner_w, label, st);
                    } else {
                        const text = if (has_opts)
                            std.fmt.allocPrint(arena, "{c}. Type your own answer…", .{letter}) catch "Type your own answer…"
                        else
                            "Type your own answer…";
                        putStr(win, inner_x, y, inner_w, text, if (selected) sel_style else dim_style);
                    }
                } else {
                    const label = std.fmt.allocPrint(arena, "{c}. Skip this question", .{letter}) catch "Skip this question";
                    putStr(win, inner_x, y, inner_w, label, if (selected) sel_style else dim_style);
                }
            }
            if (g.y + g.h >= 2 and g.y + g.h - 2 >= g.list_y + g.list_h) {
                const hint = if (q.typing)
                    if (item.multi_select) "Type answer · Enter add · Esc cancel" else "Type answer · Enter submit · Esc cancel"
                else if (item.multi_select)
                    "↑↓ move · Space toggle · Enter confirm · Esc cancel"
                else
                    "↑↓ select · Enter confirm · Esc cancel";
                putStr(win, inner_x, g.y + g.h - 2, inner_w, hint, dim_style);
            }
        },
    }

    if (lay.popup_cursor) |c| {
        win.showCursor(c.x, c.y);
    }
}
