//! Dependency-free Markdown renderer for assistant transcript output.
//!
//! The renderer turns Markdown into laid-out display lines with inl style
//! spans. Width-aware wrapping happens here so lists, quotes, code blocks and
//! tables all share the same geometry as the rest of the transcript.

const std = @import("std");
const vaxis = @import("vaxis");

pub const Flags = packed struct(u16) {
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    underline: bool = false,
    code: bool = false,
    link: bool = false,
    accent: bool = false,
    strike: bool = false,
    success: bool = false,
    err: bool = false,
    muted: bool = false,
    _padding: u5 = 0,
};

pub const Span = struct {
    start: usize,
    end: usize,
    flags: Flags,
};

pub const Inline = struct {
    text: []const u8,
    spans: []const Span,
};

pub const Kind = enum {
    paragraph,
    heading,
    code,
    quote,
    rule,
    table,
};

pub const Line = struct {
    text: []const u8,
    kind: Kind = .paragraph,
    spans: []const Span = &.{},
};

fn hasAny(f: Flags) bool {
    return @as(u16, @bitCast(f)) != 0;
}

fn mergeFlags(a: Flags, b: Flags) Flags {
    return @bitCast(@as(u16, @bitCast(a)) | @as(u16, @bitCast(b)));
}

fn swidth(s: []const u8, method: vaxis.gwidth.Method) usize {
    return @intCast(vaxis.gwidth.gwidth(s, method));
}

fn appendSpaces(a: std.mem.Allocator, buf: *std.ArrayList(u8), n: usize) !void {
    var i: usize = 0;
    while (i < n) : (i += 1) try buf.append(a, ' ');
}

fn makeRuleText(a: std.mem.Allocator, width: usize) ![]const u8 {
    const n = @max(width, 1);
    const buf = try a.alloc(u8, n * 3);
    const glyph = [_]u8{ 0xE2, 0x94, 0x80 }; // ─
    var i: usize = 0;
    while (i < n) : (i += 1) {
        @memcpy(buf[i * 3 ..][0..3], &glyph);
    }
    return buf;
}

// ---------------------------------------------------------------------------
// Inline parsing
// ---------------------------------------------------------------------------

fn isSpecial(c: u8) bool {
    return switch (c) {
        '*', '_', '`', '[', '!', '<', '~', '\\' => true,
        else => false,
    };
}

fn appendStyled(
    a: std.mem.Allocator,
    text: *std.ArrayList(u8),
    spans: *std.ArrayList(Span),
    s: []const u8,
    flags: Flags,
) !void {
    if (s.len == 0) return;
    const start = text.items.len;
    try text.appendSlice(a, s);
    if (!hasAny(flags)) return;
    const end = text.items.len;
    if (spans.items.len > 0) {
        const last = &spans.items[spans.items.len - 1];
        if (last.end == start and @as(u16, @bitCast(last.flags)) == @as(u16, @bitCast(flags))) {
            last.end = end;
            return;
        }
    }
    try spans.append(a, .{ .start = start, .end = end, .flags = flags });
}

fn countRun(s: []const u8, at: usize, ch: u8) usize {
    var i = at;
    while (i < s.len and s[i] == ch) : (i += 1) {}
    return i - at;
}

fn findCodeClose(s: []const u8, from: usize, ch: u8, run_len: usize) ?usize {
    var i = from;
    while (i < s.len) {
        if (s[i] == '\\') {
            i += 2;
            continue;
        }
        if (s[i] == ch) {
            const run = countRun(s, i, ch);
            if (run == run_len) return i;
            i += run;
            continue;
        }
        i += 1;
    }
    return null;
}

fn findDelim(s: []const u8, from: usize, delim: []const u8) ?usize {
    var i = from;
    while (i + delim.len <= s.len) {
        if (s[i] == '\\') {
            i += 2;
            continue;
        }
        if (s[i] == '`') {
            const run = countRun(s, i, '`');
            if (findCodeClose(s, i + run, '`', run)) |close| {
                i = close + run;
                continue;
            }
        }
        if (std.mem.startsWith(u8, s[i..], delim)) return i;
        i += 1;
    }
    return null;
}

fn findSingleDelim(s: []const u8, from: usize, ch: u8) ?usize {
    var i = from;
    while (i < s.len) {
        if (s[i] == '\\') {
            i += 2;
            continue;
        }
        if (s[i] == '`') {
            const run = countRun(s, i, '`');
            if (findCodeClose(s, i + run, '`', run)) |close| {
                i = close + run;
                continue;
            }
        }
        if (s[i] == ch) {
            const run = countRun(s, i, ch);
            if (run == 1) return i;
            i += run;
            continue;
        }
        i += 1;
    }
    return null;
}

fn isWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c);
}

fn intraword(s: []const u8, i: usize) bool {
    if (i == 0 or i + 1 >= s.len) return false;
    return isWordChar(s[i - 1]) and isWordChar(s[i + 1]);
}

fn isEscapable(c: u8) bool {
    return switch (c) {
        '\\', '`', '*', '_', '{', '}', '[', ']', '(', ')', '#', '+', '-', '.', '!', '|', '~', '>' => true,
        else => false,
    };
}

const Link = struct {
    label_start: usize,
    label_end: usize,
    url: []const u8,
    end: usize,
};

fn findLink(s: []const u8, lb: usize) ?Link {
    var i = lb + 1;
    var depth: usize = 0;
    var rb: ?usize = null;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\') {
            i += 1;
            continue;
        }
        if (s[i] == '[') depth += 1;
        if (s[i] == ']') {
            if (depth == 0) {
                rb = i;
                break;
            }
            depth -= 1;
        }
    }
    const close_label = rb orelse return null;
    if (close_label + 1 >= s.len or s[close_label + 1] != '(') return null;

    var j = close_label + 2;
    var pdepth: usize = 0;
    var close_paren: ?usize = null;
    while (j < s.len) : (j += 1) {
        if (s[j] == '\\') {
            j += 1;
            continue;
        }
        if (s[j] == '(') pdepth += 1;
        if (s[j] == ')') {
            if (pdepth == 0) {
                close_paren = j;
                break;
            }
            pdepth -= 1;
        }
    }
    const end = close_paren orelse return null;
    var url = std.mem.trim(u8, s[close_label + 2 .. end], " \t");
    if (url.len >= 2 and url[0] == '<' and url[url.len - 1] == '>') {
        url = url[1 .. url.len - 1];
    } else if (std.mem.indexOfAny(u8, url, " \t")) |sp| {
        url = url[0..sp];
    }
    return .{
        .label_start = lb + 1,
        .label_end = close_label,
        .url = url,
        .end = end + 1,
    };
}

fn parseInto(
    a: std.mem.Allocator,
    src: []const u8,
    base: Flags,
    text: *std.ArrayList(u8),
    spans: *std.ArrayList(Span),
    depth: u8,
) !void {
    if (depth > 8) {
        try appendStyled(a, text, spans, src, base);
        return;
    }
    var i: usize = 0;
    while (i < src.len) {
        const c = src[i];

        // Backslash escape.
        if (c == '\\' and i + 1 < src.len and isEscapable(src[i + 1])) {
            const one = src[i + 1 .. i + 2];
            try appendStyled(a, text, spans, one, base);
            i += 2;
            continue;
        }

        // Inline code with matching backtick run.
        if (c == '`') {
            const run = countRun(src, i, '`');
            if (findCodeClose(src, i + run, '`', run)) |close| {
                var content = src[i + run .. close];
                if (content.len >= 2 and content[0] == ' ' and content[content.len - 1] == ' ' and
                    std.mem.trim(u8, content, " ").len > 0)
                {
                    content = content[1 .. content.len - 1];
                }
                var f = base;
                f.code = true;
                try appendStyled(a, text, spans, content, f);
                i = close + run;
                continue;
            }
        }

        // Images and links.
        if ((c == '!' and i + 1 < src.len and src[i + 1] == '[') or c == '[') {
            const lb = if (c == '!') i + 1 else i;
            if (findLink(src, lb)) |link| {
                var f = base;
                f.link = true;
                try parseInto(a, src[link.label_start..link.label_end], f, text, spans, depth + 1);
                if (link.url.len > 0 and !std.mem.eql(u8, link.url, src[link.label_start..link.label_end])) {
                    var df = base;
                    df.dim = true;
                    try appendStyled(a, text, spans, " (", df);
                    try appendStyled(a, text, spans, link.url, df);
                    try appendStyled(a, text, spans, ")", df);
                }
                i = link.end;
                continue;
            }
        }

        // Autolinks: <https://...> or <user@example.com>.
        if (c == '<') {
            if (std.mem.indexOfScalarPos(u8, src, i + 1, '>')) |gt| {
                const inner = src[i + 1 .. gt];
                const is_url = std.mem.startsWith(u8, inner, "http://") or std.mem.startsWith(u8, inner, "https://");
                const is_mail = std.mem.indexOfScalar(u8, inner, '@') != null and
                    std.mem.indexOfScalar(u8, inner, ' ') == null;
                if (is_url or is_mail) {
                    var f = base;
                    f.link = true;
                    try appendStyled(a, text, spans, inner, f);
                    i = gt + 1;
                    continue;
                }
            }
        }

        // Strikethrough.
        if (c == '~' and i + 1 < src.len and src[i + 1] == '~') {
            if (findDelim(src, i + 2, "~~")) |close| {
                if (close > i + 2) {
                    var f = base;
                    f.strike = true;
                    try parseInto(a, src[i + 2 .. close], f, text, spans, depth + 1);
                    i = close + 2;
                    continue;
                }
            }
        }

        // Bold + italic.
        if (c == '*' and i + 2 < src.len and src[i + 1] == '*' and src[i + 2] == '*') {
            if (findDelim(src, i + 3, "***")) |close| {
                if (close > i + 3) {
                    var f = base;
                    f.bold = true;
                    f.italic = true;
                    try parseInto(a, src[i + 3 .. close], f, text, spans, depth + 1);
                    i = close + 3;
                    continue;
                }
            }
        }

        // Bold.
        if ((c == '*' and i + 1 < src.len and src[i + 1] == '*') or
            (c == '_' and i + 1 < src.len and src[i + 1] == '_'))
        {
            if (c != '_' or !intraword(src, i)) {
                const delim = src[i .. i + 2];
                if (findDelim(src, i + 2, delim)) |close| {
                    if (close > i + 2) {
                        var f = base;
                        f.bold = true;
                        try parseInto(a, src[i + 2 .. close], f, text, spans, depth + 1);
                        i = close + 2;
                        continue;
                    }
                }
            }
        }

        // Italic.
        if (c == '*' or c == '_') {
            if (c != '_' or !intraword(src, i)) {
                if (findSingleDelim(src, i + 1, c)) |close| {
                    if (close > i + 1) {
                        var f = base;
                        f.italic = true;
                        try parseInto(a, src[i + 1 .. close], f, text, spans, depth + 1);
                        i = close + 1;
                        continue;
                    }
                }
            }
        }

        // Plain run.
        const start = i;
        if (!isSpecial(c)) {
            i += 1;
            while (i < src.len and !isSpecial(src[i])) : (i += 1) {}
        } else {
            i += 1;
        }
        try appendStyled(a, text, spans, src[start..i], base);
    }
}

pub fn parseInlineBase(a: std.mem.Allocator, src: []const u8, base: Flags) !Inline {
    var text: std.ArrayList(u8) = .empty;
    var spans: std.ArrayList(Span) = .empty;
    try parseInto(a, src, base, &text, &spans, 0);
    return .{
        .text = try text.toOwnedSlice(a),
        .spans = try spans.toOwnedSlice(a),
    };
}

pub fn parseInline(a: std.mem.Allocator, src: []const u8) !Inline {
    return parseInlineBase(a, src, .{});
}

// ---------------------------------------------------------------------------
// Wrapped output
// ---------------------------------------------------------------------------

fn emitWrappedLine(
    a: std.mem.Allocator,
    out: *std.ArrayList(Line),
    inl: Inline,
    prefix: []const u8,
    prefix_flags: Flags,
    start: usize,
    end: usize,
    kind: Kind,
) !void {
    const piece = inl.text[start..end];
    const text = if (prefix.len == 0)
        piece
    else blk: {
        var buf: std.ArrayList(u8) = .empty;
        try buf.appendSlice(a, prefix);
        try buf.appendSlice(a, piece);
        break :blk try buf.toOwnedSlice(a);
    };

    var spans: std.ArrayList(Span) = .empty;
    if (prefix.len > 0 and hasAny(prefix_flags)) {
        try spans.append(a, .{ .start = 0, .end = prefix.len, .flags = prefix_flags });
    }
    for (inl.spans) |sp| {
        const s = @max(sp.start, start);
        const e = @min(sp.end, end);
        if (e > s) {
            try spans.append(a, .{
                .start = prefix.len + (s - start),
                .end = prefix.len + (e - start),
                .flags = sp.flags,
            });
        }
    }
    try out.append(a, .{
        .text = text,
        .kind = kind,
        .spans = try spans.toOwnedSlice(a),
    });
}

fn appendWrapped(
    a: std.mem.Allocator,
    out: *std.ArrayList(Line),
    inl: Inline,
    first_prefix: []const u8,
    cont_prefix: []const u8,
    prefix_flags: Flags,
    wrap_w: usize,
    kind: Kind,
    method: vaxis.gwidth.Method,
) !void {
    if (inl.text.len == 0) {
        try out.append(a, .{ .text = first_prefix, .kind = kind });
        return;
    }
    const total_w = @max(wrap_w, 1);
    var line_start: usize = 0;
    var cur_w: usize = 0;
    var last_end: usize = 0;
    var first = true;
    var it = vaxis.unicode.graphemeIterator(inl.text);
    while (it.next()) |g| {
        const bytes = g.bytes(inl.text);
        const gw = swidth(bytes, method);
        if (gw == 0) {
            last_end = g.start + g.len;
            continue;
        }
        const prefix = if (first) first_prefix else cont_prefix;
        const content_w = @max(total_w -| swidth(prefix, method), 1);
        if (cur_w > 0 and cur_w + gw > content_w) {
            try emitWrappedLine(a, out, inl, prefix, prefix_flags, line_start, last_end, kind);
            first = false;
            line_start = g.start;
            cur_w = 0;
        }
        cur_w += gw;
        last_end = g.start + g.len;
    }
    if (last_end > line_start or first) {
        const prefix = if (first) first_prefix else cont_prefix;
        try emitWrappedLine(a, out, inl, prefix, prefix_flags, line_start, last_end, kind);
    }
}

// ---------------------------------------------------------------------------
// Block parsing
// ---------------------------------------------------------------------------

fn splitLines(a: std.mem.Allocator, content: []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    while (start < content.len) {
        const nl = std.mem.indexOfScalarPos(u8, content, start, '\n');
        var line = content[start .. nl orelse content.len];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        try list.append(a, line);
        if (nl) |i| start = i + 1 else break;
    }
    return list.toOwnedSlice(a);
}

fn trimLine(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r");
}

fn stripLeadingSpacesUpTo3(s: []const u8) []const u8 {
    var out = s;
    var n: usize = 0;
    while (n < 3 and out.len > 0 and out[0] == ' ') : (n += 1) out = out[1..];
    return out;
}

fn addSpacer(a: std.mem.Allocator, out: *std.ArrayList(Line)) !void {
    if (out.items.len == 0) return;
    if (out.items[out.items.len - 1].text.len == 0) return;
    try out.append(a, .{ .text = "" });
}

const Fence = struct {
    ch: u8,
    len: usize,
    lang: []const u8,
};

fn fenceOpen(line: []const u8) ?Fence {
    const s = stripLeadingSpacesUpTo3(line);
    if (s.len < 3) return null;
    const ch = s[0];
    if (ch != '`' and ch != '~') return null;
    const n = countRun(s, 0, ch);
    if (n < 3) return null;
    var lang = std.mem.trim(u8, s[n..], " \t");
    // Backtick fence info strings cannot contain backticks.
    if (ch == '`' and std.mem.indexOfScalar(u8, lang, '`') != null) return null;
    if (std.mem.indexOfAny(u8, lang, " \t")) |sp| lang = lang[0..sp];
    return .{ .ch = ch, .len = n, .lang = lang };
}

fn fenceClose(line: []const u8, ch: u8, min_len: usize) bool {
    const s = stripLeadingSpacesUpTo3(line);
    if (s.len < min_len or s[0] != ch) return false;
    const n = countRun(s, 0, ch);
    if (n < min_len) return false;
    return trimLine(s[n..]).len == 0;
}

fn headingLevel(line: []const u8) ?usize {
    const s = stripLeadingSpacesUpTo3(line);
    if (s.len == 0 or s[0] != '#') return null;
    var n: usize = 0;
    while (n < s.len and s[n] == '#' and n < 7) : (n += 1) {}
    if (n == 0 or n > 6) return null;
    if (n < s.len and s[n] != ' ' and s[n] != '\t') return null;
    return n;
}

fn headingText(line: []const u8, level: usize) []const u8 {
    var s = stripLeadingSpacesUpTo3(line);
    s = s[level..];
    s = std.mem.trim(u8, s, " \t");
    if (s.len > 0) {
        var end = s.len;
        while (end > 0 and s[end - 1] == '#') end -= 1;
        if (end < s.len and (end == 0 or s[end - 1] == ' ' or s[end - 1] == '\t')) {
            s = std.mem.trimEnd(u8, s[0..end], " \t");
        }
    }
    return s;
}

fn quoteContent(line: []const u8) ?[]const u8 {
    const s = stripLeadingSpacesUpTo3(line);
    if (s.len == 0 or s[0] != '>') return null;
    var rest = s[1..];
    if (rest.len > 0 and rest[0] == ' ') rest = rest[1..];
    return rest;
}

fn isHorizontalRule(line: []const u8) bool {
    const s = trimLine(line);
    if (s.len == 0) return false;
    var ch: u8 = 0;
    var count: usize = 0;
    for (s) |c| {
        if (c == ' ' or c == '\t') continue;
        if (ch == 0) {
            if (c != '-' and c != '*' and c != '_') return false;
            ch = c;
        } else if (c != ch) return false;
        count += 1;
    }
    return count >= 3;
}

const ListItem = struct {
    prefix: []const u8,
    cont: []const u8,
    content: []const u8,
};

fn parseListMarker(a: std.mem.Allocator, line: []const u8) !?ListItem {
    var spaces: usize = 0;
    while (spaces < line.len and line[spaces] == ' ') : (spaces += 1) {}
    const indent = line[0..spaces];
    const rest = line[spaces..];
    if (rest.len < 2) return null;

    // Unordered marker.
    if ((rest[0] == '-' or rest[0] == '*' or rest[0] == '+') and
        (rest[1] == ' ' or rest[1] == '\t'))
    {
        var content = rest[2..];
        var prefix: []const u8 = undefined;
        if (content.len >= 3 and content[0] == '[' and content[2] == ']' and
            (content[1] == ' ' or content[1] == 'x' or content[1] == 'X') and
            (content.len == 3 or content[3] == ' ' or content[3] == '\t'))
        {
            const checked = content[1] == 'x' or content[1] == 'X';
            prefix = try std.fmt.allocPrint(a, "{s}{s} ", .{ indent, if (checked) "☑" else "☐" });
            content = if (content.len >= 4) content[4..] else "";
        } else {
            prefix = try std.fmt.allocPrint(a, "{s}• ", .{indent});
        }
        const cont = try std.fmt.allocPrint(a, "{s}  ", .{indent});
        return .{ .prefix = prefix, .cont = cont, .content = content };
    }

    // Ordered marker.
    var j: usize = 0;
    while (j < rest.len and std.ascii.isDigit(rest[j])) : (j += 1) {}
    if (j > 0 and j + 1 < rest.len and (rest[j] == '.' or rest[j] == ')') and
        (rest[j + 1] == ' ' or rest[j + 1] == '\t'))
    {
        const marker = rest[0 .. j + 1];
        const prefix = try std.fmt.allocPrint(a, "{s}{s} ", .{ indent, marker });
        const cont_pad = try a.alloc(u8, marker.len + 1);
        @memset(cont_pad, ' ');
        const cont = try std.fmt.allocPrint(a, "{s}{s}", .{ indent, cont_pad });
        return .{ .prefix = prefix, .cont = cont, .content = rest[j + 2 ..] };
    }
    return null;
}

fn isTableSeparator(line: []const u8) bool {
    const s = trimLine(line);
    if (s.len == 0) return false;
    var has_dash = false;
    var has_pipe = false;
    for (s) |c| {
        switch (c) {
            '-' => has_dash = true,
            '|' => has_pipe = true,
            ':', ' ', '\t' => {},
            else => return false,
        }
    }
    return has_dash and has_pipe;
}

fn isTableStart(lines: []const []const u8, idx: usize) bool {
    if (idx + 1 >= lines.len) return false;
    if (std.mem.indexOfScalar(u8, lines[idx], '|') == null) return false;
    return isTableSeparator(lines[idx + 1]);
}

fn startsBlockAt(lines: []const []const u8, idx: usize) bool {
    const line = lines[idx];
    if (fenceOpen(line) != null) return true;
    if (headingLevel(line) != null) return true;
    if (quoteContent(line) != null) return true;
    if (isHorizontalRule(line)) return true;
    if (std.mem.indexOfScalar(u8, line, '|') != null and isTableStart(lines, idx)) return true;
    const spaces: usize = blk: {
        var n: usize = 0;
        while (n < line.len and line[n] == ' ') : (n += 1) {}
        break :blk n;
    };
    const rest = line[spaces..];
    if (rest.len >= 2 and (rest[0] == '-' or rest[0] == '*' or rest[0] == '+') and
        (rest[1] == ' ' or rest[1] == '\t')) return true;
    if (rest.len >= 2 and std.ascii.isDigit(rest[0])) {
        var j: usize = 0;
        while (j < rest.len and std.ascii.isDigit(rest[j])) : (j += 1) {}
        if (j > 0 and j + 1 < rest.len and (rest[j] == '.' or rest[j] == ')') and
            (rest[j + 1] == ' ' or rest[j + 1] == '\t')) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// Tables
// ---------------------------------------------------------------------------

const Align = enum { left, center, right };

const CellPart = struct {
    text: []const u8,
    spans: []const Span,
};

fn splitRow(a: std.mem.Allocator, line: []const u8) ![][]const u8 {
    var s = std.mem.trim(u8, line, " \t\r");
    if (s.len > 0 and s[0] == '|') s = s[1..];
    if (s.len > 0 and s[s.len - 1] == '|' and (s.len < 2 or s[s.len - 2] != '\\')) {
        s = s[0 .. s.len - 1];
    }
    var cells: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    var i: usize = 0;
    while (true) {
        if (i == s.len or (s[i] == '|' and (i == 0 or s[i - 1] != '\\'))) {
            try cells.append(a, std.mem.trim(u8, s[start..i], " \t"));
            if (i == s.len) break;
            start = i + 1;
        }
        i += 1;
    }
    return cells.toOwnedSlice(a);
}

fn parseAlign(cell: []const u8) Align {
    const s = trimLine(cell);
    const left = s.len > 0 and s[0] == ':';
    const right = s.len > 0 and s[s.len - 1] == ':';
    if (left and right) return .center;
    if (right) return .right;
    return .left;
}

fn parseTableRow(a: std.mem.Allocator, cells: []const []const u8, ncols: usize) ![]Inline {
    const out = try a.alloc(Inline, ncols);
    for (0..ncols) |c| {
        const raw = if (c < cells.len) cells[c] else "";
        out[c] = try parseInline(a, raw);
    }
    return out;
}

fn appendCellPart(
    a: std.mem.Allocator,
    parts: *std.ArrayList(CellPart),
    inl: Inline,
    start: usize,
    end: usize,
) !void {
    var spans: std.ArrayList(Span) = .empty;
    for (inl.spans) |sp| {
        const s = @max(sp.start, start);
        const e = @min(sp.end, end);
        if (e > s) {
            try spans.append(a, .{
                .start = s - start,
                .end = e - start,
                .flags = sp.flags,
            });
        }
    }
    try parts.append(a, .{
        .text = inl.text[start..end],
        .spans = try spans.toOwnedSlice(a),
    });
}

fn wrapCell(
    a: std.mem.Allocator,
    inl: Inline,
    width: usize,
    method: vaxis.gwidth.Method,
) ![]CellPart {
    var parts: std.ArrayList(CellPart) = .empty;
    if (inl.text.len == 0) {
        try parts.append(a, .{ .text = "", .spans = &.{} });
        return parts.toOwnedSlice(a);
    }
    const w = @max(width, 1);
    var line_start: usize = 0;
    var cur_w: usize = 0;
    var last_end: usize = 0;
    var first = true;
    var it = vaxis.unicode.graphemeIterator(inl.text);
    while (it.next()) |g| {
        const bytes = g.bytes(inl.text);
        const gw = swidth(bytes, method);
        if (gw == 0) {
            last_end = g.start + g.len;
            continue;
        }
        if (cur_w > 0 and cur_w + gw > w) {
            try appendCellPart(a, &parts, inl, line_start, last_end);
            first = false;
            line_start = g.start;
            cur_w = 0;
        }
        cur_w += gw;
        last_end = g.start + g.len;
    }
    if (last_end > line_start or first) {
        try appendCellPart(a, &parts, inl, line_start, last_end);
    }
    if (parts.items.len == 0) try parts.append(a, .{ .text = "", .spans = &.{} });
    return parts.toOwnedSlice(a);
}

fn renderTable(
    a: std.mem.Allocator,
    out: *std.ArrayList(Line),
    width: usize,
    lines: []const []const u8,
    method: vaxis.gwidth.Method,
) !void {
    const header_cells = try splitRow(a, lines[0]);
    if (header_cells.len == 0) return;
    const sep_cells = try splitRow(a, lines[1]);
    const ncols = header_cells.len;

    const aligns = try a.alloc(Align, ncols);
    for (0..ncols) |c| {
        aligns[c] = parseAlign(if (c < sep_cells.len) sep_cells[c] else "");
    }

    var parsed: std.ArrayList([]Inline) = .empty;
    try parsed.append(a, try parseTableRow(a, header_cells, ncols));
    for (lines[2..]) |raw| {
        const cells = try splitRow(a, raw);
        try parsed.append(a, try parseTableRow(a, cells, ncols));
    }

    const col_w = try a.alloc(usize, ncols);
    for (0..ncols) |c| col_w[c] = 1;
    for (parsed.items) |row| {
        for (row, 0..) |cell, c| {
            const w = swidth(cell.text, method);
            if (w > col_w[c]) col_w[c] = w;
        }
    }

    var gap: []const u8 = "  ";
    var gap_w: usize = 2;
    if (width < ncols * 4 + (ncols - 1) * 2) {
        gap = " ";
        gap_w = 1;
    }
    const min_total = ncols + (ncols - 1) * gap_w;
    const avail = @max(width, min_total);
    var total: usize = (ncols - 1) * gap_w;
    for (col_w) |w| total += w;
    while (total > avail) {
        var widest: usize = 0;
        var widest_w: usize = 1;
        for (col_w, 0..) |w, c| {
            if (w > widest_w) {
                widest_w = w;
                widest = c;
            }
        }
        if (widest_w <= 1) break;
        col_w[widest] -= 1;
        total -= 1;
    }

    const parsed_parts = try a.alloc([]CellPart, ncols);
    for (parsed.items, 0..) |row, ri| {
        for (0..ncols) |c| {
            parsed_parts[c] = try wrapCell(a, row[c], col_w[c], method);
        }
        var max_lines: usize = 1;
        for (parsed_parts) |parts| {
            if (parts.len > max_lines) max_lines = parts.len;
        }
        var li: usize = 0;
        while (li < max_lines) : (li += 1) {
            var buf: std.ArrayList(u8) = .empty;
            var spans: std.ArrayList(Span) = .empty;
            for (0..ncols) |c| {
                if (c > 0) try buf.appendSlice(a, gap);
                const part = if (li < parsed_parts[c].len)
                    parsed_parts[c][li]
                else
                    CellPart{ .text = "", .spans = &.{} };
                const w = swidth(part.text, method);
                const pad_total = col_w[c] -| w;
                const left: usize = switch (aligns[c]) {
                    .left => 0,
                    .right => pad_total,
                    .center => pad_total / 2,
                };
                const right: usize = if (c == ncols - 1) 0 else pad_total - left;
                try appendSpaces(a, &buf, left);
                const col_start = buf.items.len;
                try buf.appendSlice(a, part.text);
                for (part.spans) |sp| {
                    try spans.append(a, .{
                        .start = col_start + sp.start,
                        .end = col_start + sp.end,
                        .flags = sp.flags,
                    });
                }
                if (ri > 0 and c == 0 and part.text.len > 0) {
                    try spans.append(a, .{
                        .start = col_start,
                        .end = col_start + part.text.len,
                        .flags = .{ .code = true },
                    });
                }
                try appendSpaces(a, &buf, right);
            }
            const text = try buf.toOwnedSlice(a);
            var line_spans = try spans.toOwnedSlice(a);
            if (ri == 0 and text.len > 0) {
                var all: std.ArrayList(Span) = .empty;
                try all.appendSlice(a, line_spans);
                try all.append(a, .{ .start = 0, .end = text.len, .flags = .{ .bold = true, .muted = true } });
                line_spans = try all.toOwnedSlice(a);
            }
            try out.append(a, .{ .text = text, .kind = .table, .spans = line_spans });
        }
        if (ri == 0) {
            var sbuf: std.ArrayList(u8) = .empty;
            for (0..ncols) |c| {
                if (c > 0) try appendSpaces(a, &sbuf, gap_w);
                var k: usize = 0;
                while (k < col_w[c]) : (k += 1) try sbuf.appendSlice(a, "─");
            }
            try out.append(a, .{ .text = try sbuf.toOwnedSlice(a), .kind = .rule });
        }
    }
}

// ---------------------------------------------------------------------------
// Public entry point
// ---------------------------------------------------------------------------

pub fn render(
    a: std.mem.Allocator,
    width: usize,
    content: []const u8,
    method: vaxis.gwidth.Method,
) ![]const Line {
    var out: std.ArrayList(Line) = .empty;
    if (content.len == 0) return out.toOwnedSlice(a);
    const lines = try splitLines(a, content);

    var i: usize = 0;
    var prev_was_list = false;
    var last_list_cont: []const u8 = "";

    while (i < lines.len) {
        const line = lines[i];
        const trimmed = trimLine(line);

        if (trimmed.len == 0) {
            try addSpacer(a, &out);
            prev_was_list = false;
            i += 1;
            continue;
        }

        // Fenced code block.
        if (fenceOpen(line)) |fence| {
            try addSpacer(a, &out);
            if (fence.lang.len > 0) {
                const label = try std.fmt.allocPrint(a, "  {s}", .{fence.lang});
                try out.append(a, .{
                    .text = label,
                    .kind = .quote,
                    .spans = try a.dupe(Span, &.{.{ .start = 0, .end = label.len, .flags = .{ .muted = true } }}),
                });
            }
            i += 1;
            while (i < lines.len) {
                if (fenceClose(lines[i], fence.ch, fence.len)) {
                    i += 1;
                    break;
                }
                const raw = lines[i];
                const code_inline = Inline{
                    .text = raw,
                    .spans = if (raw.len > 0)
                        try a.dupe(Span, &.{.{ .start = 0, .end = raw.len, .flags = .{ .code = true } }})
                    else
                        &.{},
                };
                try appendWrapped(
                    a,
                    &out,
                    code_inline,
                    "│ ",
                    "│ ",
                    .{ .accent = true },
                    width,
                    .code,
                    method,
                );
                i += 1;
            }
            prev_was_list = false;
            continue;
        }

        // Heading.
        if (headingLevel(line)) |level| {
            try addSpacer(a, &out);
            const content_text = headingText(line, level);
            const flags: Flags = .{ .bold = true, .accent = true };
            const inl = try parseInlineBase(a, content_text, flags);
            try appendWrapped(a, &out, inl, "", "", .{}, width, .heading, method);
            prev_was_list = false;
            i += 1;
            continue;
        }

        // Horizontal rule.
        if (isHorizontalRule(line)) {
            try addSpacer(a, &out);
            try out.append(a, .{ .text = try makeRuleText(a, width), .kind = .rule });
            prev_was_list = false;
            i += 1;
            continue;
        }

        // Table.
        if (isTableStart(lines, i)) {
            try addSpacer(a, &out);
            var table_lines: std.ArrayList([]const u8) = .empty;
            try table_lines.append(a, lines[i]);
            try table_lines.append(a, lines[i + 1]);
            i += 2;
            while (i < lines.len) {
                const l = lines[i];
                if (trimLine(l).len == 0) break;
                if (std.mem.indexOfScalar(u8, l, '|') == null) break;
                if (fenceOpen(l) != null or headingLevel(l) != null) break;
                try table_lines.append(a, l);
                i += 1;
            }
            try renderTable(a, &out, width, table_lines.items, method);
            prev_was_list = false;
            continue;
        }

        // Blockquote.
        if (quoteContent(line) != null) {
            try addSpacer(a, &out);
            while (i < lines.len) {
                const q = quoteContent(lines[i]) orelse break;
                const inl = try parseInline(a, q);
                try appendWrapped(
                    a,
                    &out,
                    inl,
                    "│ ",
                    "│ ",
                    .{ .accent = true, .dim = true },
                    width,
                    .quote,
                    method,
                );
                i += 1;
            }
            prev_was_list = false;
            continue;
        }

        // List item.
        if (try parseListMarker(a, line)) |item| {
            if (!prev_was_list) try addSpacer(a, &out);
            const inl = try parseInline(a, item.content);
            try appendWrapped(a, &out, inl, item.prefix, item.cont, .{ .accent = true }, width, .paragraph, method);
            prev_was_list = true;
            last_list_cont = item.cont;
            i += 1;
            continue;
        }

        // Indented continuation line under the previous list item.
        if (prev_was_list and (line[0] == ' ' or line[0] == '\t')) {
            const content_text = std.mem.trimStart(u8, line, " \t");
            const inl = try parseInline(a, content_text);
            try appendWrapped(a, &out, inl, last_list_cont, last_list_cont, .{}, width, .paragraph, method);
            i += 1;
            continue;
        }

        // Paragraph: merge consecutive source lines with spaces.
        var joined: std.ArrayList(u8) = .empty;
        try joined.appendSlice(a, trimmed);
        i += 1;
        while (i < lines.len) {
            const nxt = lines[i];
            if (trimLine(nxt).len == 0) break;
            if (startsBlockAt(lines, i)) break;
            const part = trimLine(nxt);
            try joined.append(a, ' ');
            try joined.appendSlice(a, part);
            i += 1;
        }
        try addSpacer(a, &out);
        const inl = try parseInline(a, joined.items);
        try appendWrapped(a, &out, inl, "", "", .{}, width, .paragraph, method);
        prev_was_list = false;
    }

    while (out.items.len > 0 and out.items[out.items.len - 1].text.len == 0) {
        _ = out.pop();
    }
    return out.toOwnedSlice(a);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "inl marks bold, italic, code, links and escapes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inl = try parseInline(a, "a **b** _c_ `d` [e](https://x) \\*f\\*");
    try std.testing.expectEqualStrings("a b c d e (https://x) *f*", inl.text);
    try std.testing.expect(inl.spans.len >= 5);
    for (inl.spans) |sp| {
        const slice = inl.text[sp.start..sp.end];
        if (std.mem.eql(u8, slice, "b")) try std.testing.expect(sp.flags.bold);
        if (std.mem.eql(u8, slice, "c")) try std.testing.expect(sp.flags.italic);
        if (std.mem.eql(u8, slice, "d")) try std.testing.expect(sp.flags.code);
        if (std.mem.eql(u8, slice, "e")) try std.testing.expect(sp.flags.link);
    }
}

test "blocks render headings, lists, code, quotes and rules" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const md =
        \\# Title
        \\
        \\- one
        \\- two
        \\
        \\> quoted
        \\
        \\```zig
        \\const x = 1;
        \\```
        \\
        \\---
    ;
    const lines = try render(a, 40, md, .unicode);
    var saw_heading = false;
    var saw_bullet = false;
    var saw_code = false;
    var saw_quote = false;
    var saw_rule = false;
    for (lines) |l| {
        switch (l.kind) {
            .heading => {
                if (std.mem.indexOf(u8, l.text, "Title") != null) saw_heading = true;
            },
            .code => {
                if (std.mem.indexOf(u8, l.text, "const x = 1;") != null) saw_code = true;
            },
            .quote => {
                if (std.mem.indexOf(u8, l.text, "quoted") != null) saw_quote = true;
            },
            .rule => saw_rule = true,
            .paragraph, .table => {
                if (std.mem.indexOf(u8, l.text, "• one") != null) saw_bullet = true;
            },
        }
    }
    try std.testing.expect(saw_heading);
    try std.testing.expect(saw_bullet);
    try std.testing.expect(saw_code);
    try std.testing.expect(saw_quote);
    try std.testing.expect(saw_rule);
}

test "table aligns columns and keeps header styling" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const md =
        \\| Name | Count |
        \\|:-----|------:|
        \\| a    | 12    |
        \\| b    | 3     |
    ;
    const lines = try render(a, 40, md, .unicode);
    try std.testing.expect(lines.len >= 4);
    try std.testing.expectEqual(Kind.table, lines[0].kind);
    try std.testing.expectEqualStrings("Name  Count", std.mem.trimEnd(u8, lines[0].text, " "));
    try std.testing.expect(std.mem.indexOf(u8, lines[0].text, "│") == null);
    try std.testing.expectEqual(Kind.rule, lines[1].kind);
    try std.testing.expectEqualStrings("────  ─────", lines[1].text);
    try std.testing.expectEqualStrings("a        12", lines[2].text);
    try std.testing.expectEqualStrings("b         3", lines[3].text);
}

test "partial fenced code renders while streaming" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lines = try render(a, 30, "```\nline1\nline2", .unicode);
    try std.testing.expectEqual(@as(usize, 2), lines.len);
    try std.testing.expectEqual(Kind.code, lines[0].kind);
    try std.testing.expect(std.mem.indexOf(u8, lines[0].text, "line1") != null);
}

test "narrow tables wrap cells and stay within width" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const md =
        \\| Word | Description |
        \\|------|-------------|
        \\| alpha | longcellvalue |
    ;
    const width: usize = 14;
    const lines = try render(a, width, md, .unicode);
    try std.testing.expect(lines.len >= 4);
    for (lines) |l| {
        try std.testing.expect(swidth(l.text, .unicode) <= width);
    }
}
