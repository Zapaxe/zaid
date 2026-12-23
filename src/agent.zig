//! Agent loop workers. Each job runs on its own task and reports progress to
//! the UI thread exclusively through events posted on the vaxis loop:
//! reasoning, text, tool_call, tool_output, done, stopped, failed.
//! The UI never calls the provider directly.

const std = @import("std");
const events = @import("events.zig");
const provider = @import("provider.zig");
const config = @import("config.zig");

pub const ChatJob = struct {
    gpa: std.mem.Allocator,
    base_url: []u8,
    api_key: []u8,
    model: []u8,
    messages: []provider.ChatMessage,
    strength: config.Strength,
    stop: *std.atomic.Value(bool),
    use_tools: bool = true,

    pub fn deinit(self: *ChatJob) void {
        const gpa = self.gpa;
        provider.freeMessages(gpa, self.messages);
        gpa.free(self.base_url);
        gpa.free(self.api_key);
        gpa.free(self.model);
        gpa.destroy(self);
    }
};

/// Build a chat job snapshot. Messages are copied so the UI can keep editing
/// its transcript while the worker runs.
pub fn makeChatJob(
    gpa: std.mem.Allocator,
    base_url: []const u8,
    api_key: []const u8,
    model: []const u8,
    messages: []const provider.ChatMessage,
    strength: config.Strength,
    stop: *std.atomic.Value(bool),
) !*ChatJob {
    const job = try gpa.create(ChatJob);
    errdefer gpa.destroy(job);
    const base_dup = try gpa.dupe(u8, base_url);
    errdefer gpa.free(base_dup);
    const key_dup = try gpa.dupe(u8, api_key);
    errdefer gpa.free(key_dup);
    const model_dup = try gpa.dupe(u8, model);
    errdefer gpa.free(model_dup);

    const msgs = try provider.cloneMessages(gpa, messages);
    errdefer provider.freeMessages(gpa, msgs);

    job.* = .{
        .gpa = gpa,
        .base_url = base_dup,
        .api_key = key_dup,
        .model = model_dup,
        .messages = msgs,
        .strength = strength,
        .stop = stop,
    };
    return job;
}

/// Worker entry for streaming a chat completion.
fn ChatRunner(comptime L: type) type {
    return struct {
        const Ctx = struct {
            gpa: std.mem.Allocator,
            loop: *L,
            stop: *std.atomic.Value(bool),
            post_failed: bool = false,

            fn onText(ctx: *anyopaque, text: []const u8) bool {
                const self: *Ctx = @ptrCast(@alignCast(ctx));
                if (self.stop.load(.acquire)) return false;
                return self.send(.{ .text = self.gpa.dupe(u8, text) catch return false });
            }
            fn onReasoning(ctx: *anyopaque, text: []const u8) bool {
                const self: *Ctx = @ptrCast(@alignCast(ctx));
                if (self.stop.load(.acquire)) return false;
                return self.send(.{ .reasoning = self.gpa.dupe(u8, text) catch return false });
            }
            fn onUsage(_: *anyopaque, _: provider.Usage) void {}
            fn send(self: *Ctx, ev: events.ChatEvent) bool {
                self.loop.postEvent(.{ .chat = ev }) catch {
                    var e = ev;
                    e.deinit(self.gpa);
                    return false;
                };
                return true;
            }
        };

        fn run(io: std.Io, job: *ChatJob, loop: *L) void {
            const gpa = job.gpa;
            defer job.deinit();

            var ctx: Ctx = .{ .gpa = gpa, .loop = loop, .stop = job.stop };
            const sink: provider.Sink = .{
                .ctx = &ctx,
                .onText = Ctx.onText,
                .onReasoning = Ctx.onReasoning,
                .onUsage = Ctx.onUsage,
            };

            const outcome = provider.streamChat(io, gpa, .{
                .base_url = job.base_url,
                .api_key = job.api_key,
                .model = job.model,
                .messages = job.messages,
                .strength = job.strength,
                .use_tools = job.use_tools,
            }, sink);

            switch (outcome) {
                .done => |d| {
                    const ev: events.ChatEvent = .{ .done = .{
                        .usage = d.usage,
                        .reasoning_rejected = d.reasoning_rejected,
                        .usage_rejected = d.usage_rejected,
                        .tools_rejected = d.tools_rejected,
                        .tool_calls = d.tool_calls,
                    } };
                    loop.postEvent(.{ .chat = ev }) catch {
                        var e = ev;
                        e.deinit(gpa);
                    };
                },
                .stopped => {
                    loop.postEvent(.{ .chat = .stopped }) catch {};
                },
                .failed => |msg| {
                    loop.postEvent(.{ .chat = .{ .failed = msg } }) catch {
                        gpa.free(msg);
                    };
                },
            }
        }
    };
}

pub fn spawnChat(io: std.Io, loop: anytype, job: *ChatJob) !std.Io.Future(void) {
    const L = @TypeOf(loop.*);
    return io.concurrent(ChatRunner(L).run, .{ io, job, loop });
}

fn ModelsRunner(comptime L: type) type {
    return struct {
        fn run(io: std.Io, gpa: std.mem.Allocator, loop: *L, base_url: []u8, api_key: []u8, gen: u64) void {
            defer gpa.free(base_url);
            defer gpa.free(api_key);
            const outcome = provider.fetchModels(io, gpa, base_url, api_key);
            loop.postEvent(.{ .models = .{ .gen = gen, .outcome = outcome } }) catch {
                var o = outcome;
                o.deinit(gpa);
            };
        }
    };
}

pub fn spawnModels(io: std.Io, gpa: std.mem.Allocator, loop: anytype, base_url: []const u8, api_key: []const u8, gen: u64) !std.Io.Future(void) {
    const L = @TypeOf(loop.*);
    const base_dup = try gpa.dupe(u8, base_url);
    errdefer gpa.free(base_dup);
    const key_dup = try gpa.dupe(u8, api_key);
    errdefer gpa.free(key_dup);
    return io.concurrent(ModelsRunner(L).run, .{ io, gpa, loop, base_dup, key_dup, gen });
}

fn VerifyRunner(comptime L: type) type {
    return struct {
        fn run(
            io: std.Io,
            gpa: std.mem.Allocator,
            loop: *L,
            provider_kind: config.ProviderKind,
            base_url: []u8,
            api_key: []u8,
            gen: u64,
        ) void {
            const outcome = provider.fetchModels(io, gpa, base_url, api_key);
            loop.postEvent(.{ .verify = .{
                .gen = gen,
                .provider = provider_kind,
                .base_url = base_url,
                .api_key = api_key,
                .outcome = outcome,
            } }) catch {
                var v: events.VerifyEvent = .{
                    .gen = gen,
                    .provider = provider_kind,
                    .base_url = base_url,
                    .api_key = api_key,
                    .outcome = outcome,
                };
                v.deinit(gpa);
            };
        }
    };
}

pub fn spawnVerify(
    io: std.Io,
    gpa: std.mem.Allocator,
    loop: anytype,
    provider_kind: config.ProviderKind,
    base_url: []const u8,
    api_key: []const u8,
    gen: u64,
) !std.Io.Future(void) {
    const L = @TypeOf(loop.*);
    const base_dup = try gpa.dupe(u8, base_url);
    errdefer gpa.free(base_dup);
    const key_dup = try gpa.dupe(u8, api_key);
    errdefer gpa.free(key_dup);
    return io.concurrent(VerifyRunner(L).run, .{ io, gpa, loop, provider_kind, base_dup, key_dup, gen });
}
