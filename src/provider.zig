//! OpenAI-compatible provider client: `GET /models` and streaming
//! `POST /chat/completions` over SSE.
//!
//! Nothing here touches the UI. Results are plain tagged unions carrying
//! human-readable error strings (already formatted, ready for the transcript).

const std = @import("std");
const Io = std.Io;
const http = std.http;
const sse = @import("sse.zig");
const config = @import("config.zig");
const tools = @import("tools.zig");

pub const ModelInfo = struct {
    id: []u8,
    context_length: ?u64,
};

pub const ModelsOutcome = union(enum) {
    ok: []ModelInfo,
    failed: []u8,

    pub fn deinit(self: *ModelsOutcome, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .ok => |list| {
                for (list) |m| gpa.free(m.id);
                gpa.free(list);
            },
            .failed => |msg| gpa.free(msg),
        }
        self.* = undefined;
    }
};

pub const Usage = struct {
    prompt_tokens: ?u64 = null,
    completion_tokens: ?u64 = null,
    total_tokens: ?u64 = null,
};

/// One tool call emitted by the model. All fields are owned allocations when
/// the value comes from `StreamDone.tool_calls`.
pub const ToolCall = struct {
    id: []u8,
    name: []u8,
    arguments: []u8,
};

pub fn freeToolCalls(gpa: std.mem.Allocator, calls: []const ToolCall) void {
    for (calls) |c| {
        gpa.free(c.id);
        gpa.free(c.name);
        gpa.free(c.arguments);
    }
    gpa.free(calls);
}

pub const ChatMessage = struct {
    role: []const u8,
    content: []const u8 = "",
    /// Function calls requested by an assistant message (`role == "assistant"`).
    tool_calls: []const ToolCall = &.{},
    /// Set for `role == "tool"` messages: which call this result answers.
    tool_call_id: []const u8 = "",
};

/// Deep-copy a list of messages so a worker owns its snapshot. Free with
/// `freeMessages`. `content` may be empty; every field of the copy is owned.
pub fn cloneMessages(gpa: std.mem.Allocator, messages: []const ChatMessage) ![]ChatMessage {
    const out = try gpa.alloc(ChatMessage, messages.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |m| freeMessage(gpa, m);
        gpa.free(out);
    }
    for (messages, 0..) |m, i| {
        out[i] = try cloneMessage(gpa, m);
        filled = i + 1;
    }
    return out;
}

pub fn cloneMessage(gpa: std.mem.Allocator, m: ChatMessage) !ChatMessage {
    const role = try gpa.dupe(u8, m.role);
    errdefer gpa.free(role);
    const content = try gpa.dupe(u8, m.content);
    errdefer gpa.free(content);
    const call_id = try gpa.dupe(u8, m.tool_call_id);
    errdefer gpa.free(call_id);
    var calls: []ToolCall = &.{};
    if (m.tool_calls.len > 0) {
        calls = try gpa.alloc(ToolCall, m.tool_calls.len);
        var filled: usize = 0;
        errdefer {
            for (calls[0..filled]) |c| {
                gpa.free(c.id);
                gpa.free(c.name);
                gpa.free(c.arguments);
            }
            gpa.free(calls);
        }
        for (m.tool_calls, 0..) |c, i| {
            const cid = try gpa.dupe(u8, c.id);
            errdefer gpa.free(cid);
            const cname = try gpa.dupe(u8, c.name);
            errdefer gpa.free(cname);
            const cargs = try gpa.dupe(u8, c.arguments);
            calls[i] = .{ .id = cid, .name = cname, .arguments = cargs };
            filled = i + 1;
        }
    }
    return .{ .role = role, .content = content, .tool_calls = calls, .tool_call_id = call_id };
}

fn freeMessage(gpa: std.mem.Allocator, m: ChatMessage) void {
    gpa.free(m.role);
    gpa.free(m.content);
    gpa.free(m.tool_call_id);
    if (m.tool_calls.len > 0) freeToolCalls(gpa, m.tool_calls);
}

pub fn freeMessages(gpa: std.mem.Allocator, messages: []ChatMessage) void {
    for (messages) |m| freeMessage(gpa, m);
    gpa.free(messages);
}

pub const ChatOptions = struct {
    base_url: []const u8,
    api_key: []const u8,
    model: []const u8,
    messages: []const ChatMessage,
    strength: config.Strength = .off,
    /// Set false for internal requests (e.g. context compaction) that should
    /// not expose file tools to the model.
    use_tools: bool = true,
};

/// Callbacks into the caller's streaming state. Returning `false` from
/// `onText`/`onReasoning` asks the client to stop reading (cancellation).
pub const Sink = struct {
    ctx: *anyopaque,
    onText: *const fn (ctx: *anyopaque, text: []const u8) bool,
    onReasoning: *const fn (ctx: *anyopaque, text: []const u8) bool,
    onUsage: *const fn (ctx: *anyopaque, usage: Usage) void,
};

pub const StreamDone = struct {
    /// The provider rejected `reasoning_effort` and the retry succeeded without it.
    reasoning_rejected: bool = false,
    /// The provider rejected `stream_options`; usage may be missing.
    usage_rejected: bool = false,
    /// The provider rejected the tool declarations; the request was retried without them.
    tools_rejected: bool = false,
    usage: ?Usage = null,
    /// Tool calls requested by the model in this reply (owned; free with
    /// `freeToolCalls` or hand off to the caller).
    tool_calls: []ToolCall = &.{},
};

pub const StreamOutcome = union(enum) {
    done: StreamDone,
    stopped,
    failed: []u8,

    pub fn deinit(self: *StreamOutcome, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .failed => |msg| gpa.free(msg),
            .done => |*d| if (d.tool_calls.len > 0) freeToolCalls(gpa, d.tool_calls),
            else => {},
        }
        self.* = undefined;
    }
};

fn trimBase(base_url: []const u8) []const u8 {
    var b = base_url;
    while (b.len > 0 and b[b.len - 1] == '/') b = b[0 .. b.len - 1];
    return b;
}

fn authHeader(gpa: std.mem.Allocator, api_key: []const u8) !?[]u8 {
    if (api_key.len == 0) return null;
    return try std.fmt.allocPrint(gpa, "Bearer {s}", .{api_key});
}

/// Best-effort message from a provider error body: tries `error.message`,
/// `message`, `error` (string) and falls back to a trimmed raw snippet.
fn describeError(gpa: std.mem.Allocator, code: u16, body: []const u8) []u8 {
    const Snippet = struct {
        fn fromBody(gpa_: std.mem.Allocator, code_: u16, raw: []const u8) []u8 {
            var parsed = std.json.parseFromSlice(std.json.Value, gpa_, raw, .{}) catch {
                return rawSnippet(gpa_, code_, raw);
            };
            defer parsed.deinit();
            const root = parsed.value;
            if (root == .object) {
                if (root.object.get("error")) |e| {
                    if (e == .object) {
                        if (e.object.get("message")) |m| {
                            if (m == .string) {
                                return std.fmt.allocPrint(gpa_, "HTTP {d}: {s}", .{ code_, m.string }) catch fallbackMsg(gpa_, code_);
                            }
                        }
                    } else if (e == .string) {
                        return std.fmt.allocPrint(gpa_, "HTTP {d}: {s}", .{ code_, e.string }) catch fallbackMsg(gpa_, code_);
                    }
                }
                if (root.object.get("message")) |m| {
                    if (m == .string) {
                        return std.fmt.allocPrint(gpa_, "HTTP {d}: {s}", .{ code_, m.string }) catch fallbackMsg(gpa_, code_);
                    }
                }
            }
            return rawSnippet(gpa_, code_, raw);
        }

        fn rawSnippet(gpa_: std.mem.Allocator, code_: u16, raw: []const u8) []u8 {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (trimmed.len == 0) return fallbackMsg(gpa_, code_);
            const max: usize = 300;
            var end = @min(trimmed.len, max);
            while (end > 0 and end < trimmed.len and (trimmed[end] & 0xC0) == 0x80) end -= 1;
            if (end < trimmed.len) {
                return std.fmt.allocPrint(gpa_, "HTTP {d}: {s}…", .{ code_, trimmed[0..end] }) catch fallbackMsg(gpa_, code_);
            }
            return std.fmt.allocPrint(gpa_, "HTTP {d}: {s}", .{ code_, trimmed[0..end] }) catch fallbackMsg(gpa_, code_);
        }

        fn fallbackMsg(gpa_: std.mem.Allocator, code_: u16) []u8 {
            return std.fmt.allocPrint(gpa_, "HTTP {d}", .{code_}) catch
                std.fmt.allocPrint(gpa_, "HTTP error", .{}) catch unreachable;
        }
    };
    return Snippet.fromBody(gpa, code, body);
}

fn statusCode(status: http.Status) u16 {
    return @backingInt(status);
}

fn isSuccess(code: u16) bool {
    return code >= 200 and code < 300;
}

// ---------------------------------------------------------------------------
// GET /models
// ---------------------------------------------------------------------------

pub fn fetchModels(io: Io, gpa: std.mem.Allocator, base_url: []const u8, api_key: []const u8) ModelsOutcome {
    const base = trimBase(base_url);
    if (base.len == 0) {
        const msg = gpa.dupe(u8, "No base URL set") catch return .{ .failed = oomMsg() };
        return .{ .failed = msg };
    }
    const url = std.fmt.allocPrint(gpa, "{s}/models", .{base}) catch return .{ .failed = oomMsg() };
    defer gpa.free(url);

    const auth = authHeader(gpa, api_key) catch return .{ .failed = oomMsg() };
    defer if (auth) |a| gpa.free(a);

    var headers_buf: [1]http.Header = undefined;
    var headers: []const http.Header = &.{};
    if (auth) |a| {
        headers_buf[0] = .{ .name = "Authorization", .value = a };
        headers = headers_buf[0..1];
    }

    var client: http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    const res = client.fetch(.{
        .location = .{ .url = url },
        .method = .GET,
        .extra_headers = headers,
        .headers = .{ .accept_encoding = .{ .override = "identity" } },
        .response_writer = &aw.writer,
    }) catch |err| {
        return .{ .failed = std.fmt.allocPrint(gpa, "Could not reach provider: {s}", .{@errorName(err)}) catch oomMsg() };
    };

    const body = aw.written();
    const code = statusCode(res.status);
    if (!isSuccess(code)) return .{ .failed = describeError(gpa, code, body) };

    return parseModels(gpa, body);
}

fn parseModels(gpa: std.mem.Allocator, body: []const u8) ModelsOutcome {
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, body, .{}) catch {
        return .{ .failed = gpa.dupe(u8, "Provider returned invalid JSON") catch oomMsg() };
    };
    defer parsed.deinit();
    const root = parsed.value;
    if (root != .object) {
        return .{ .failed = gpa.dupe(u8, "Provider returned an unexpected models payload") catch oomMsg() };
    }
    const arr = root.object.get("data") orelse root.object.get("models") orelse {
        return .{ .failed = gpa.dupe(u8, "Provider response has no model list") catch oomMsg() };
    };
    if (arr != .array) {
        return .{ .failed = gpa.dupe(u8, "Provider returned an unexpected model list") catch oomMsg() };
    }

    var list: std.ArrayList(ModelInfo) = .empty;
    errdefer {
        for (list.items) |m| gpa.free(m.id);
        list.deinit(gpa);
    }

    for (arr.array.items) |item| {
        var id: ?[]const u8 = null;
        var ctx_len: ?u64 = null;
        switch (item) {
            .string => |s| id = s,
            .object => |obj| {
                if (obj.get("id")) |v| {
                    if (v == .string) id = v.string;
                }
                if (id == null) {
                    if (obj.get("name")) |v| {
                        if (v == .string) id = v.string;
                    }
                }
                ctx_len = contextLengthFrom(obj);
            },
            else => {},
        }
        const raw_id = id orelse continue;
        if (raw_id.len == 0) continue;

        const id_dup = gpa.dupe(u8, raw_id) catch {
            for (list.items) |m| gpa.free(m.id);
            list.deinit(gpa);
            return .{ .failed = oomMsg() };
        };
        list.append(gpa, .{ .id = id_dup, .context_length = ctx_len }) catch {
            gpa.free(id_dup);
            for (list.items) |m| gpa.free(m.id);
            list.deinit(gpa);
            return .{ .failed = oomMsg() };
        };
    }

    const owned = list.toOwnedSlice(gpa) catch {
        for (list.items) |m| gpa.free(m.id);
        list.deinit(gpa);
        return .{ .failed = oomMsg() };
    };
    return .{ .ok = owned };
}

const context_keys = [_][]const u8{
    "context_length",
    "context_window",
    "max_model_len",
    "max_context_length",
    "max_input_tokens",
    "max_tokens",
};

fn contextLengthFrom(obj: std.json.ObjectMap) ?u64 {
    for (context_keys) |key| {
        if (obj.get(key)) |v| {
            if (positiveInt(v)) |n| return n;
        }
    }
    if (obj.get("top_provider")) |tp| {
        if (tp == .object) {
            if (tp.object.get("context_length")) |v| {
                if (positiveInt(v)) |n| return n;
            }
        }
    }
    if (obj.get("meta")) |meta| {
        if (meta == .object) {
            if (meta.object.get("context_length")) |v| {
                if (positiveInt(v)) |n| return n;
            }
        }
    }
    return null;
}

fn jsonNonNeg(v: std.json.Value) ?usize {
    const n: i64 = switch (v) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch return null,
        else => return null,
    };
    if (n < 0) return null;
    return @intCast(n);
}

fn positiveInt(v: std.json.Value) ?u64 {
    const n: i64 = switch (v) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch return null,
        else => return null,
    };
    if (n <= 0) return null;
    return @intCast(n);
}

fn oomMsg() []u8 {
    // Last-resort static allocation so error reporting survives OOM.
    const page = std.heap.page_allocator;
    return page.dupe(u8, "Out of memory") catch unreachable;
}

// ---------------------------------------------------------------------------
// POST /chat/completions (streaming)
// ---------------------------------------------------------------------------

const StreamOptions = struct {
    include_usage: bool = true,
};

/// Build the JSON request body. Uses a JSON value tree because tool calls and
/// tool declarations have shapes that are awkward to model with static structs.
fn buildRequestBody(
    gpa: std.mem.Allocator,
    opts: ChatOptions,
    use_effort: bool,
    use_stream_options: bool,
    use_tools: bool,
) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var root = try std.json.ObjectMap.init(a, &.{}, &.{});
    try root.put(a, "model", .{ .string = opts.model });

    var msgs = std.json.Array.init(a);
    for (opts.messages) |m| {
        var mo = try std.json.ObjectMap.init(a, &.{}, &.{});
        try mo.put(a, "role", .{ .string = m.role });
        if (m.tool_calls.len > 0) {
            if (m.content.len > 0) {
                try mo.put(a, "content", .{ .string = m.content });
            } else {
                try mo.put(a, "content", .null);
            }
            var calls = std.json.Array.init(a);
            for (m.tool_calls) |c| {
                var co = try std.json.ObjectMap.init(a, &.{}, &.{});
                try co.put(a, "id", .{ .string = c.id });
                try co.put(a, "type", .{ .string = "function" });
                var fo = try std.json.ObjectMap.init(a, &.{}, &.{});
                try fo.put(a, "name", .{ .string = c.name });
                try fo.put(a, "arguments", .{ .string = c.arguments });
                try co.put(a, "function", .{ .object = fo });
                try calls.append(.{ .object = co });
            }
            try mo.put(a, "tool_calls", .{ .array = calls });
        } else {
            try mo.put(a, "content", .{ .string = m.content });
            if (std.mem.eql(u8, m.role, "tool")) {
                try mo.put(a, "tool_call_id", .{ .string = m.tool_call_id });
            }
        }
        try msgs.append(.{ .object = mo });
    }
    try root.put(a, "messages", .{ .array = msgs });
    try root.put(a, "stream", .{ .bool = true });
    if (use_stream_options) {
        var so = try std.json.ObjectMap.init(a, &.{}, &.{});
        try so.put(a, "include_usage", .{ .bool = true });
        try root.put(a, "stream_options", .{ .object = so });
    }
    if (use_effort) {
        try root.put(a, "reasoning_effort", .{ .string = opts.strength.label() });
    }
    if (use_tools) {
        const decls = std.json.parseFromSliceLeaky(std.json.Value, a, tools.declarations_json, .{}) catch
            return error.InvalidToolDeclarations;
        try root.put(a, "tools", decls);
    }
    return std.json.Stringify.valueAlloc(gpa, std.json.Value{ .object = root }, .{});
}

/// Parse one SSE `data:` payload. Returns error only for real failures that
/// should end the stream (OOM); provider-reported errors are recorded on the
/// handler.
const AccToolCall = struct {
    index: usize,
    id: std.ArrayList(u8) = .empty,
    name: std.ArrayList(u8) = .empty,
    arguments: std.ArrayList(u8) = .empty,

    fn deinit(self: *AccToolCall, gpa: std.mem.Allocator) void {
        self.id.deinit(gpa);
        self.name.deinit(gpa);
        self.arguments.deinit(gpa);
    }
};

const ChunkHandler = struct {
    gpa: std.mem.Allocator,
    sink: Sink,
    usage: ?Usage = null,
    done: bool = false,
    stopped: bool = false,
    err_msg: ?[]u8 = null,
    tool_calls: std.ArrayList(AccToolCall) = .empty,

    fn deinitAcc(self: *ChunkHandler, gpa: std.mem.Allocator) void {
        for (self.tool_calls.items) |*t| t.deinit(gpa);
        self.tool_calls.deinit(gpa);
        self.tool_calls = .empty;
    }

    fn accFor(self: *ChunkHandler, index: usize) !*AccToolCall {
        for (self.tool_calls.items) |*t| {
            if (t.index == index) return t;
        }
        try self.tool_calls.append(self.gpa, .{ .index = index });
        return &self.tool_calls.items[self.tool_calls.items.len - 1];
    }

    /// Convert accumulated fragments into owned tool calls in index order.
    /// The accumulator is emptied, so `deinitAcc` afterwards is a no-op.
    fn takeToolCalls(self: *ChunkHandler, gpa: std.mem.Allocator) ![]ToolCall {
        std.mem.sort(AccToolCall, self.tool_calls.items, {}, struct {
            fn lt(_: void, a: AccToolCall, b: AccToolCall) bool {
                return a.index < b.index;
            }
        }.lt);
        var count: usize = 0;
        for (self.tool_calls.items) |t| {
            if (t.name.items.len > 0) count += 1;
        }
        const out = try gpa.alloc(ToolCall, count);
        var filled: usize = 0;
        errdefer {
            for (out[0..filled]) |c| {
                gpa.free(c.id);
                gpa.free(c.name);
                gpa.free(c.arguments);
            }
            gpa.free(out);
        }
        for (self.tool_calls.items) |*t| {
            if (t.name.items.len == 0) continue;
            const id = if (t.id.items.len > 0)
                try gpa.dupe(u8, t.id.items)
            else
                try std.fmt.allocPrint(gpa, "call_{d}", .{t.index});
            errdefer gpa.free(id);
            const name = try gpa.dupe(u8, t.name.items);
            errdefer gpa.free(name);
            const args = if (t.arguments.items.len > 0)
                try gpa.dupe(u8, t.arguments.items)
            else
                try gpa.dupe(u8, "{}");
            out[filled] = .{ .id = id, .name = name, .arguments = args };
            filled += 1;
        }
        for (self.tool_calls.items) |*t| t.deinit(gpa);
        self.tool_calls.deinit(gpa);
        self.tool_calls = .empty;
        return out;
    }

    pub fn onEvent(self: *ChunkHandler, ev: sse.Event) !void {
        if (self.done or self.stopped) return;
        if (std.mem.eql(u8, ev.data, "[DONE]")) {
            self.done = true;
            return;
        }
        self.handleData(ev.data) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
        };
    }

    fn handleData(self: *ChunkHandler, data: []const u8) !void {
        const trimmed = std.mem.trim(u8, data, " \t\r\n");
        if (trimmed.len == 0) return;

        var parsed = std.json.parseFromSlice(std.json.Value, self.gpa, trimmed, .{}) catch {
            // Not JSON (some servers send keepalives or comments as data).
            return;
        };
        defer parsed.deinit();
        const root = parsed.value;
        if (root != .object) return;

        if (root.object.get("error")) |e| {
            self.setApiError(e);
            return;
        }

        if (root.object.get("usage")) |u| {
            if (u == .object) {
                var usage: Usage = .{};
                if (u.object.get("prompt_tokens")) |v| usage.prompt_tokens = positiveInt(v);
                if (u.object.get("completion_tokens")) |v| usage.completion_tokens = positiveInt(v);
                if (u.object.get("total_tokens")) |v| usage.total_tokens = positiveInt(v);
                if (usage.prompt_tokens != null or usage.completion_tokens != null or usage.total_tokens != null) {
                    self.usage = usage;
                    self.sink.onUsage(self.sink.ctx, usage);
                }
            }
        }

        const choices_val = root.object.get("choices") orelse return;
        if (choices_val != .array or choices_val.array.items.len == 0) return;
        const first = choices_val.array.items[0];
        if (first != .object) return;

        const delta_val = first.object.get("delta") orelse first.object.get("message") orelse return;
        if (delta_val != .object) return;

        if (delta_val.object.get("content")) |c| {
            if (c == .string and c.string.len > 0) {
                if (!self.sink.onText(self.sink.ctx, c.string)) {
                    self.stopped = true;
                }
            }
        }
        if (self.stopped) return;

        inline for (.{ "reasoning_content", "reasoning" }) |key| {
            if (delta_val.object.get(key)) |r| {
                if (r == .string and r.string.len > 0) {
                    if (!self.sink.onReasoning(self.sink.ctx, r.string)) {
                        self.stopped = true;
                    }
                }
            }
        }
        if (self.stopped) return;

        if (delta_val.object.get("tool_calls")) |tcv| {
            if (tcv == .array) {
                for (tcv.array.items, 0..) |item, item_i| {
                    if (item != .object) continue;
                    const to = item.object;
                    var idx: usize = item_i;
                    if (to.get("index")) |iv| {
                        if (jsonNonNeg(iv)) |n| idx = n;
                    }
                    const slot = try self.accFor(idx);
                    if (to.get("id")) |v| {
                        if (v == .string and v.string.len > 0 and !std.mem.eql(u8, slot.id.items, v.string)) {
                            slot.id.clearRetainingCapacity();
                            try slot.id.appendSlice(self.gpa, v.string);
                        }
                    }
                    if (to.get("function")) |fv| {
                        if (fv == .object) {
                            if (fv.object.get("name")) |nv| {
                                if (nv == .string and nv.string.len > 0 and !std.mem.eql(u8, slot.name.items, nv.string)) {
                                    try slot.name.appendSlice(self.gpa, nv.string);
                                }
                            }
                            if (fv.object.get("arguments")) |av| {
                                if (av == .string and av.string.len > 0) {
                                    try slot.arguments.appendSlice(self.gpa, av.string);
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    fn setApiError(self: *ChunkHandler, e: std.json.Value) void {
        if (self.err_msg != null) return;
        var text: ?[]const u8 = null;
        switch (e) {
            .string => |s| text = s,
            .object => |obj| {
                if (obj.get("message")) |m| {
                    if (m == .string) text = m.string;
                }
            },
            else => {},
        }
        const msg = if (text) |t|
            std.fmt.allocPrint(self.gpa, "API error: {s}", .{t}) catch oomMsg()
        else
            self.gpa.dupe(u8, "API error") catch oomMsg();
        self.err_msg = msg;
        self.done = true;
    }
};

const AttemptResult = union(enum) {
    done: struct {
        usage: ?Usage,
        chunks: ChunkHandler,
    },
    http_error: struct { code: u16, msg: []u8 },
    stopped,
    /// Handler-level provider error during the stream.
    api_failed: []u8,
    failed: []u8,
};

pub fn streamChat(io: Io, gpa: std.mem.Allocator, opts: ChatOptions, sink: Sink) StreamOutcome {
    var use_effort = opts.strength != .off;
    var use_stream_options = true;
    var use_tools = opts.use_tools;
    var effort_dropped = false;
    var tools_dropped = false;

    var attempt: usize = 0;
    while (attempt < 5) : (attempt += 1) {
        const res = attemptStream(io, gpa, opts, sink, use_effort, use_stream_options, use_tools);
        switch (res) {
            .done => |d| {
                var chunks = d.chunks;
                chunks.gpa = gpa;
                defer chunks.deinitAcc(gpa);
                // free any recorded api error string (none on success)
                if (chunks.err_msg) |m| gpa.free(m);
                chunks.err_msg = null;
                const tcs = chunks.takeToolCalls(gpa) catch {
                    return .{ .failed = oomMsg() };
                };
                return .{ .done = .{
                    .reasoning_rejected = effort_dropped,
                    .usage_rejected = !use_stream_options,
                    .tools_rejected = tools_dropped,
                    .usage = d.usage,
                    .tool_calls = tcs,
                } };
            },
            .stopped => return .stopped,
            .api_failed => |msg| return .{ .failed = msg },
            .failed => |msg| return .{ .failed = msg },
            .http_error => |he| {
                const code = he.code;
                const rejectable = code == 400 or code == 422;
                if (rejectable and use_effort) {
                    gpa.free(he.msg);
                    use_effort = false;
                    effort_dropped = true;
                    continue;
                }
                if (rejectable and use_stream_options and mentionsStreamOptions(he.msg)) {
                    gpa.free(he.msg);
                    use_stream_options = false;
                    continue;
                }
                if (rejectable and use_tools and mentionsTools(he.msg)) {
                    gpa.free(he.msg);
                    use_tools = false;
                    tools_dropped = true;
                    continue;
                }
                return .{ .failed = he.msg };
            },
        }
    }
    return .{ .failed = gpa.dupe(u8, "Request failed") catch oomMsg() };
}

fn mentionsStreamOptions(msg: []const u8) bool {
    return std.mem.indexOf(u8, msg, "stream_options") != null;
}

fn mentionsTools(msg: []const u8) bool {
    var lower_buf: [512]u8 = undefined;
    const n = @min(msg.len, lower_buf.len);
    for (msg[0..n], 0..) |c, i| lower_buf[i] = std.ascii.toLower(c);
    const lower = lower_buf[0..n];
    return std.mem.indexOf(u8, lower, "tool") != null or std.mem.indexOf(u8, lower, "function") != null;
}

fn attemptStream(
    io: Io,
    gpa: std.mem.Allocator,
    opts: ChatOptions,
    sink: Sink,
    use_effort: bool,
    use_stream_options: bool,
    use_tools: bool,
) AttemptResult {
    const base = trimBase(opts.base_url);
    if (base.len == 0) return .{ .failed = gpa.dupe(u8, "No base URL set") catch oomMsg() };
    if (opts.model.len == 0) return .{ .failed = gpa.dupe(u8, "No model selected") catch oomMsg() };

    const url = std.fmt.allocPrint(gpa, "{s}/chat/completions", .{base}) catch return .{ .failed = oomMsg() };
    defer gpa.free(url);

    const auth = authHeader(gpa, opts.api_key) catch return .{ .failed = oomMsg() };
    defer if (auth) |a| gpa.free(a);

    const body_bytes = buildRequestBody(gpa, opts, use_effort, use_stream_options, use_tools) catch return .{ .failed = oomMsg() };
    defer gpa.free(body_bytes);

    var client: http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    const uri = std.Uri.parse(url) catch return .{ .failed = gpa.dupe(u8, "Invalid base URL") catch oomMsg() };

    var headers_buf: [1]http.Header = undefined;
    var extra: []const http.Header = &.{};
    if (auth) |a| {
        headers_buf[0] = .{ .name = "Authorization", .value = a };
        extra = headers_buf[0..1];
    }

    var req = client.request(.POST, uri, .{
        .headers = .{
            .content_type = .{ .override = "application/json" },
            .accept_encoding = .{ .override = "identity" },
        },
        .extra_headers = extra,
    }) catch |err| {
        return .{ .failed = std.fmt.allocPrint(gpa, "Could not reach provider: {s}", .{@errorName(err)}) catch oomMsg() };
    };
    defer req.deinit();

    req.sendBodyComplete(@constCast(body_bytes)) catch |err| {
        return .{ .failed = std.fmt.allocPrint(gpa, "Could not send request: {s}", .{@errorName(err)}) catch oomMsg() };
    };

    var head_buf: [32 * 1024]u8 = undefined;
    var response = req.receiveHead(&head_buf) catch |err| {
        return .{ .failed = std.fmt.allocPrint(gpa, "No response from provider: {s}", .{@errorName(err)}) catch oomMsg() };
    };

    const code = statusCode(response.head.status);
    const is_sse = blk: {
        const ct = response.head.content_type orelse break :blk false;
        break :blk std.mem.indexOf(u8, ct, "event-stream") != null;
    };

    var transfer_buf: [16 * 1024]u8 = undefined;
    const rdr = response.reader(&transfer_buf);

    if (!isSuccess(code)) {
        const raw = rdr.allocRemaining(gpa, .limited(16 * 1024)) catch "";
        defer if (raw.len > 0) gpa.free(raw);
        return .{ .http_error = .{ .code = code, .msg = describeError(gpa, code, raw) } };
    }

    var handler: ChunkHandler = .{ .gpa = gpa, .sink = sink };
    errdefer if (handler.err_msg) |m| gpa.free(m);
    var keep_acc = false;
    defer if (!keep_acc) handler.deinitAcc(gpa);

    if (is_sse) {
        var parser = sse.Parser.init(gpa);
        defer parser.deinit();
        var read_buf: [16 * 1024]u8 = undefined;

        while (!handler.done and !handler.stopped) {
            var read_slices = [1][]u8{&read_buf};
            const n = rdr.readVec(&read_slices) catch |err| {
                if (err == error.Canceled) {
                    if (handler.err_msg) |m| {
                        // stream already ended with a provider error
                        return .{ .api_failed = m };
                    }
                    return .stopped;
                }
                if (handler.err_msg) |m| return .{ .api_failed = m };
                return .{ .failed = std.fmt.allocPrint(gpa, "Connection lost: {s}", .{@errorName(err)}) catch oomMsg() };
            };
            if (n == 0) break;
            parser.feed(read_buf[0..n], &handler) catch |err| switch (err) {
                error.OutOfMemory => {
                    if (handler.err_msg) |m| gpa.free(m);
                    return .{ .failed = oomMsg() };
                },
            };
        }
        if (!handler.done and !handler.stopped) {
            parser.finish(&handler) catch {};
        }
    } else {
        // Some compatible servers ignore `stream` and answer with one JSON
        // document (or send SSE with a plain content type). Handle both.
        const raw = rdr.allocRemaining(gpa, .limited(32 << 20)) catch |err| {
            return .{ .failed = std.fmt.allocPrint(gpa, "Could not read response: {s}", .{@errorName(err)}) catch oomMsg() };
        };
        defer gpa.free(raw);
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, raw, " \t\r\n"), "data:") or std.mem.indexOf(u8, raw, "data: ") != null) {
            var parser = sse.Parser.init(gpa);
            defer parser.deinit();
            parser.feed(raw, &handler) catch {};
            parser.finish(&handler) catch {};
        } else {
            handler.handleData(raw) catch {};
        }
    }

    if (handler.err_msg) |m| return .{ .api_failed = m };
    if (handler.stopped) return .stopped;
    keep_acc = true;
    return .{ .done = .{ .usage = handler.usage, .chunks = handler } };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "parseModels extracts ids and context lengths" {
    const gpa = testing.allocator;
    const body =
        \\{"object":"list","data":[
        \\  {"id":"gpt-a","context_length":128000},
        \\  {"id":"gpt-b","top_provider":{"context_length":200000}},
        \\  {"id":"gpt-c","max_model_len":8192},
        \\  {"id":"gpt-d"},
        \\  {"name":"gpt-e"}
        \\]}
    ;
    var out = parseModels(gpa, body);
    defer out.deinit(gpa);
    try testing.expect(out == .ok);
    const list = out.ok;
    try testing.expectEqual(@as(usize, 5), list.len);
    try testing.expectEqualStrings("gpt-a", list[0].id);
    try testing.expectEqual(@as(?u64, 128000), list[0].context_length);
    try testing.expectEqual(@as(?u64, 200000), list[1].context_length);
    try testing.expectEqual(@as(?u64, 8192), list[2].context_length);
    try testing.expectEqual(@as(?u64, null), list[3].context_length);
    try testing.expectEqualStrings("gpt-e", list[4].id);
}

test "parseModels accepts models array and empty list" {
    const gpa = testing.allocator;
    {
        var out = parseModels(gpa, "{\"models\":[{\"name\":\"llama\"}]}");
        defer out.deinit(gpa);
        try testing.expect(out == .ok);
        try testing.expectEqual(@as(usize, 1), out.ok.len);
        try testing.expectEqualStrings("llama", out.ok[0].id);
    }
    {
        var out = parseModels(gpa, "{\"data\":[]}");
        defer out.deinit(gpa);
        try testing.expect(out == .ok);
        try testing.expectEqual(@as(usize, 0), out.ok.len);
    }
    {
        var out = parseModels(gpa, "not json");
        defer out.deinit(gpa);
        try testing.expect(out == .failed);
    }
}

test "describeError pulls message out of provider errors" {
    const gpa = testing.allocator;
    const msg = describeError(gpa, 400, "{\"error\":{\"message\":\"unknown field reasoning_effort\"}}");
    defer gpa.free(msg);
    try testing.expectEqualStrings("HTTP 400: unknown field reasoning_effort", msg);

    const raw = describeError(gpa, 502, "  <html>bad gateway</html> ");
    defer gpa.free(raw);
    try testing.expectEqualStrings("HTTP 502: <html>bad gateway</html>", raw);
}

test "ChunkHandler collects text, reasoning, usage and stops on request" {
    const gpa = testing.allocator;

    const Collector = struct {
        text: std.ArrayList(u8) = .empty,
        reasoning: std.ArrayList(u8) = .empty,
        usage: ?Usage = null,
        stop_after: usize = std.math.maxInt(usize),

        fn onText(ctx: *anyopaque, t: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.text.appendSlice(gpa, t) catch return false;
            return self.text.items.len < self.stop_after;
        }
        fn onReasoning(ctx: *anyopaque, t: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.reasoning.appendSlice(gpa, t) catch return false;
            return true;
        }
        fn onUsage(ctx: *anyopaque, u: Usage) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.usage = u;
        }
    };

    var col: Collector = .{};
    defer col.text.deinit(gpa);
    defer col.reasoning.deinit(gpa);
    const sink: Sink = .{ .ctx = &col, .onText = Collector.onText, .onReasoning = Collector.onReasoning, .onUsage = Collector.onUsage };

    var handler: ChunkHandler = .{ .gpa = gpa, .sink = sink };
    var parser = sse.Parser.init(gpa);
    defer parser.deinit();

    const stream =
        "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"hmm\"}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"content\":\"Hel\"}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"content\":\"lo\"}}]}\n\n" ++
        "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":4,\"total_tokens\":14}}\n\n" ++
        "data: [DONE]\n\n";
    try parser.feed(stream, &handler);
    try testing.expectEqualStrings("Hello", col.text.items);
    try testing.expectEqualStrings("hmm", col.reasoning.items);
    try testing.expectEqual(@as(?u64, 14), col.usage.?.total_tokens);
    try testing.expectEqual(@as(?u64, 10), col.usage.?.prompt_tokens);
    try testing.expect(handler.done);

    // cancellation: sink asks to stop after first content chunk
    col.text.clearRetainingCapacity();
    col.stop_after = 3;
    var handler2: ChunkHandler = .{ .gpa = gpa, .sink = sink };
    var parser2 = sse.Parser.init(gpa);
    defer parser2.deinit();
    try parser2.feed(stream, &handler2);
    try testing.expectEqualStrings("Hel", col.text.items);
    try testing.expect(handler2.stopped);
    try testing.expect(!handler2.done);
}

test "ChunkHandler records provider error events" {
    const gpa = testing.allocator;
    const Dummy = struct {
        fn onText(_: *anyopaque, _: []const u8) bool {
            return true;
        }
        fn onReasoning(_: *anyopaque, _: []const u8) bool {
            return true;
        }
        fn onUsage(_: *anyopaque, _: Usage) void {}
    };
    var dummy: u8 = 0;
    const sink: Sink = .{ .ctx = &dummy, .onText = Dummy.onText, .onReasoning = Dummy.onReasoning, .onUsage = Dummy.onUsage };
    var handler: ChunkHandler = .{ .gpa = gpa, .sink = sink };
    defer if (handler.err_msg) |m| gpa.free(m);
    var parser = sse.Parser.init(gpa);
    defer parser.deinit();
    try parser.feed("event: error\ndata: {\"error\":{\"message\":\"rate limited\"}}\n\n", &handler);
    try testing.expect(handler.err_msg != null);
    try testing.expectEqualStrings("API error: rate limited", handler.err_msg.?);
    try testing.expect(handler.done);
}
