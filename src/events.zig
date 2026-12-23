//! Event union shared by the UI loop and background workers. Vaxis fills the
//! input variants; workers post the `chat`, `models` and `verify` variants.

const std = @import("std");
const vaxis = @import("vaxis");
const provider = @import("provider.zig");
const config = @import("config.zig");

pub const ChatEvent = union(enum) {
    /// Reasoning/thinking delta from the model. Text not shown in the transcript.
    reasoning: []u8,
    /// Answer text delta.
    text: []u8,
    /// Tool events exist for the agent loop contract; phase 1 only uses them in demo mode.
    tool_call: []u8,
    tool_output: []u8,
    done: Done,
    stopped,
    failed: []u8,

    pub const Done = struct {
        usage: ?provider.Usage = null,
        reasoning_rejected: bool = false,
        usage_rejected: bool = false,
        tools_rejected: bool = false,
        /// Tool calls requested by the model (owned; freed by `ChatEvent.deinit`).
        tool_calls: []provider.ToolCall = &.{},
    };

    pub fn deinit(self: *ChatEvent, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .reasoning, .text, .tool_call, .tool_output, .failed => |s| gpa.free(s),
            .done => |*d| if (d.tool_calls.len > 0) provider.freeToolCalls(gpa, d.tool_calls),
            else => {},
        }
        self.* = undefined;
    }
};

pub const ModelsEvent = struct {
    /// Matches the app's models generation so stale replies are dropped.
    gen: u64 = 0,
    outcome: provider.ModelsOutcome,
};

pub const VerifyEvent = struct {
    gen: u64 = 0,
    provider: config.ProviderKind,
    base_url: []u8,
    api_key: []u8,
    outcome: provider.ModelsOutcome,

    pub fn deinit(self: *VerifyEvent, gpa: std.mem.Allocator) void {
        self.outcome.deinit(gpa);
        gpa.free(self.base_url);
        gpa.free(self.api_key);
        self.* = undefined;
    }
};

pub const Event = union(enum) {
    // vaxis input events
    key_press: vaxis.Key,
    key_release: vaxis.Key,
    mouse: vaxis.Mouse,
    paste: []const u8,
    focus_in,
    focus_out,
    winsize: vaxis.Winsize,
    cursor_position: vaxis.Screen.Cursor,

    // background workers
    chat: ChatEvent,
    models: ModelsEvent,
    verify: VerifyEvent,
};
