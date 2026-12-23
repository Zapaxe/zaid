//! Incremental Server-Sent Events parser.
//!
//! Feed it arbitrary byte chunks (a line or event may be split across chunks
//! at any point, including between CR and LF). Each complete event is handed
//! to the caller's handler before the next one is parsed.

const std = @import("std");

pub const Event = struct {
    /// Event name, "message" when the stream did not set one.
    event: []const u8,
    /// Data lines joined with '\n'. Valid only for the duration of the handler call.
    data: []const u8,
};

pub const Parser = struct {
    gpa: std.mem.Allocator,
    line: std.ArrayList(u8) = .empty,
    data: std.ArrayList(u8) = .empty,
    event_buf: [32]u8 = undefined,
    event_len: usize = 0,
    has_data: bool = false,
    /// Previous byte was a CR; swallow an immediately following LF.
    skip_lf: bool = false,

    pub fn init(gpa: std.mem.Allocator) Parser {
        var self: Parser = .{ .gpa = gpa };
        self.resetEventName();
        return self;
    }

    pub fn deinit(self: *Parser) void {
        self.line.deinit(self.gpa);
        self.data.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn reset(self: *Parser) void {
        self.line.clearRetainingCapacity();
        self.data.clearRetainingCapacity();
        self.has_data = false;
        self.skip_lf = false;
        self.resetEventName();
    }

    fn resetEventName(self: *Parser) void {
        const default = "message";
        @memcpy(self.event_buf[0..default.len], default);
        self.event_len = default.len;
    }

    /// Parse `chunk`. `handler` must have a method
    /// `onEvent(self, event: Event) !void`.
    pub fn feed(self: *Parser, chunk: []const u8, handler: anytype) !void {
        for (chunk) |b| {
            if (self.skip_lf) {
                self.skip_lf = false;
                if (b == '\n') continue;
            }
            switch (b) {
                '\r' => {
                    self.skip_lf = true;
                    try self.endLine(handler);
                },
                '\n' => try self.endLine(handler),
                else => try self.line.append(self.gpa, b),
            }
        }
    }

    /// Flush a trailing event if the stream ended without a blank line.
    pub fn finish(self: *Parser, handler: anytype) !void {
        if (self.line.items.len > 0) try self.endLine(handler);
        try self.dispatch(handler);
    }

    fn endLine(self: *Parser, handler: anytype) !void {
        defer self.line.clearRetainingCapacity();
        const line = self.line.items;
        if (line.len == 0) {
            try self.dispatch(handler);
            return;
        }
        if (line[0] == ':') return; // comment

        const colon = std.mem.indexOfScalar(u8, line, ':');
        const field = if (colon) |i| line[0..i] else line;
        var value: []const u8 = if (colon) |i| line[i + 1 ..] else "";
        if (value.len > 0 and value[0] == ' ') value = value[1..];

        if (std.mem.eql(u8, field, "data")) {
            if (self.has_data) try self.data.append(self.gpa, '\n');
            try self.data.appendSlice(self.gpa, value);
            self.has_data = true;
        } else if (std.mem.eql(u8, field, "event")) {
            const n = @min(value.len, self.event_buf.len);
            @memcpy(self.event_buf[0..n], value[0..n]);
            self.event_len = n;
        }
        // "id", "retry" and unknown fields are ignored.
    }

    fn dispatch(self: *Parser, handler: anytype) !void {
        defer {
            self.data.clearRetainingCapacity();
            self.has_data = false;
            self.resetEventName();
        }
        if (!self.has_data) return;
        try handler.onEvent(.{
            .event = self.event_buf[0..self.event_len],
            .data = self.data.items,
        });
    }
};

/// Convenience handler that appends every event to a list, for tests.
const TestCollector = struct {
    gpa: std.mem.Allocator,
    events: std.ArrayList(Owned) = .empty,

    const Owned = struct { event: []u8, data: []u8 };

    fn onEvent(self: *TestCollector, ev: Event) !void {
        const e = try self.gpa.dupe(u8, ev.event);
        errdefer self.gpa.free(e);
        const d = try self.gpa.dupe(u8, ev.data);
        try self.events.append(self.gpa, .{ .event = e, .data = d });
    }

    fn deinit(self: *TestCollector) void {
        for (self.events.items) |it| {
            self.gpa.free(it.event);
            self.gpa.free(it.data);
        }
        self.events.deinit(self.gpa);
    }
};

fn parseAll(gpa: std.mem.Allocator, chunks: []const []const u8) !TestCollector {
    var p = Parser.init(gpa);
    defer p.deinit();
    var c: TestCollector = .{ .gpa = gpa };
    errdefer c.deinit();
    for (chunks) |chunk| try p.feed(chunk, &c);
    try p.finish(&c);
    return c;
}

test "basic data events" {
    const gpa = std.testing.allocator;
    var c = try parseAll(gpa, &.{
        "data: {\"a\":1}\n\ndata: {\"a\":2}\n\n",
    });
    defer c.deinit();
    try std.testing.expectEqual(@as(usize, 2), c.events.items.len);
    try std.testing.expectEqualStrings("message", c.events.items[0].event);
    try std.testing.expectEqualStrings("{\"a\":1}", c.events.items[0].data);
    try std.testing.expectEqualStrings("{\"a\":2}", c.events.items[1].data);
}

test "chunk boundaries everywhere" {
    const gpa = std.testing.allocator;
    const stream = "data: hello\r\n\r\nevent: custom\rdata: line1\ndata: line2\n\n: comment\ndata: tail\n\n";
    // one byte at a time
    var chunks: [stream.len][]const u8 = undefined;
    for (stream, 0..) |_, i| chunks[i] = stream[i .. i + 1];
    var c = try parseAll(gpa, &chunks);
    defer c.deinit();
    try std.testing.expectEqual(@as(usize, 3), c.events.items.len);
    try std.testing.expectEqualStrings("hello", c.events.items[0].data);
    try std.testing.expectEqualStrings("custom", c.events.items[1].event);
    try std.testing.expectEqualStrings("line1\nline2", c.events.items[1].data);
    try std.testing.expectEqualStrings("message", c.events.items[2].event);
    try std.testing.expectEqualStrings("tail", c.events.items[2].data);
}

test "multiline data, comments, no trailing blank line" {
    const gpa = std.testing.allocator;
    var c = try parseAll(gpa, &.{
        ": keepalive\n\n",
        "data: first\ndata: second\n",
    });
    defer c.deinit();
    try std.testing.expectEqual(@as(usize, 1), c.events.items.len);
    try std.testing.expectEqualStrings("first\nsecond", c.events.items[0].data);
}

test "unterminated data at eof is flushed" {
    const gpa = std.testing.allocator;
    var c = try parseAll(gpa, &.{"data: [DONE]"});
    defer c.deinit();
    try std.testing.expectEqual(@as(usize, 1), c.events.items.len);
    try std.testing.expectEqualStrings("[DONE]", c.events.items[0].data);
}

test "event name resets and empty data ignored" {
    const gpa = std.testing.allocator;
    var c = try parseAll(gpa, &.{
        "event: error\ndata: boom\n\nevent: other\n\ndata\n\n",
    });
    defer c.deinit();
    try std.testing.expectEqual(@as(usize, 2), c.events.items.len);
    try std.testing.expectEqualStrings("error", c.events.items[0].event);
    try std.testing.expectEqualStrings("message", c.events.items[1].event);
    try std.testing.expectEqualStrings("", c.events.items[1].data);
}
