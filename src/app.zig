//! Application state and behavior for the Zaid TUI: transcript entries,
//! input editing, commands, popups, mouse/selection handling, session
//! persistence, and the `--demo` simulated stream.
//!
//! The UI only reads from this state (see ui.zig). Network work happens in
//! agent.zig workers and comes back as events handled here.

const std = @import("std");
const vaxis = @import("vaxis");
const config = @import("config.zig");
const sessions = @import("sessions.zig");
const skills = @import("skills.zig");
const provider = @import("provider.zig");
const events = @import("events.zig");
const agent = @import("agent.zig");
const ui = @import("ui.zig");
const clipboard = @import("clipboard.zig");
const tools_mod = @import("tools.zig");
const Io = std.Io;

pub const max_input_bytes: usize = 256 * 1024;

// ---------------------------------------------------------------------------
// Transcript types
// ---------------------------------------------------------------------------

pub const ToolStatus = enum {
    pending,
    done,
    denied,
    failed,

    pub fn label(self: ToolStatus) []const u8 {
        return @tagName(self);
    }

    pub fn parse(s: []const u8) ToolStatus {
        return std.meta.stringToEnum(ToolStatus, s) orelse .done;
    }
};

pub const ToolBlock = struct {
    /// Provider tool_call id (empty for demo/legacy command blocks).
    id: []u8,
    /// Tool name, e.g. `read_file`.
    name: []u8,
    /// Raw JSON arguments string as sent by the model.
    args: []u8,
    output: []u8,
    status: ToolStatus = .done,
    expanded: bool = false,
    /// Non-negative wall time spent executing the tool, in milliseconds.
    elapsed_ms: i64 = 0,
    /// For the first tool in a grouped run, whether the group is expanded.
    group_open: bool = false,

    pub fn deinit(self: *ToolBlock, gpa: std.mem.Allocator) void {
        gpa.free(self.id);
        gpa.free(self.name);
        gpa.free(self.args);
        gpa.free(self.output);
        self.* = undefined;
    }
};

fn makeToolBlock(
    gpa: std.mem.Allocator,
    id: []const u8,
    name: []const u8,
    args: []const u8,
    output: []const u8,
    status: ToolStatus,
) !ToolBlock {
    const id_d = try gpa.dupe(u8, id);
    errdefer gpa.free(id_d);
    const name_d = try gpa.dupe(u8, name);
    errdefer gpa.free(name_d);
    const args_d = try gpa.dupe(u8, args);
    errdefer gpa.free(args_d);
    const out_d = try gpa.dupe(u8, output);
    return .{ .id = id_d, .name = name_d, .args = args_d, .output = out_d, .status = status };
}

pub const Msg = struct {
    content: std.ArrayList(u8) = .empty,
    reasoning: std.ArrayList(u8) = .empty,
    thought_expanded: bool = false,
    thought_secs: ?f64 = null,
    took_secs: ?f64 = null,
    tools: std.ArrayList(ToolBlock) = .empty,
    streaming: bool = false,
    started_ms: i64 = 0,
    first_token_ms: ?i64 = null,
    reasoning_seen: bool = false,

    pub fn deinit(self: *Msg, gpa: std.mem.Allocator) void {
        self.content.deinit(gpa);
        self.reasoning.deinit(gpa);
        for (self.tools.items) |*t| t.deinit(gpa);
        self.tools.deinit(gpa);
        self.* = undefined;
    }
};

pub const Entry = union(enum) {
    user: Msg,
    assistant: Msg,
    /// Compaction summary of older messages that were folded away to save context.
    summary: []u8,
    notice: []u8,
    err: []u8,

    pub fn deinit(self: *Entry, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .user => |*m| m.deinit(gpa),
            .assistant => |*m| m.deinit(gpa),
            .summary => |s| gpa.free(s),
            .notice => |s| gpa.free(s),
            .err => |s| gpa.free(s),
        }
        self.* = undefined;
    }
};

/// Small structured working state kept outside chat history. It is injected
/// right before the latest user message so the recent tail stays cacheable.
pub const PinnedState = struct {
    goal: []u8 = &.{},
    files_modified: []u8 = &.{},
    decisions: []u8 = &.{},
    pending_steps: []u8 = &.{},

    pub fn deinit(self: *PinnedState, gpa: std.mem.Allocator) void {
        if (self.goal.len > 0) gpa.free(self.goal);
        if (self.files_modified.len > 0) gpa.free(self.files_modified);
        if (self.decisions.len > 0) gpa.free(self.decisions);
        if (self.pending_steps.len > 0) gpa.free(self.pending_steps);
        self.* = .{};
    }

    pub fn isEmpty(self: PinnedState) bool {
        return self.goal.len == 0 and self.files_modified.len == 0 and
            self.decisions.len == 0 and self.pending_steps.len == 0;
    }

    pub fn render(self: PinnedState, a: std.mem.Allocator) ![]u8 {
        var aw: std.Io.Writer.Allocating = .init(a);
        const w = &aw.writer;
        try w.writeAll("Pinned state (working memory kept outside chat history; update with update_state):\n");
        try w.print("Goal: {s}\n", .{if (self.goal.len > 0) self.goal else "(not set)"});
        try w.print("Files modified (and why): {s}\n", .{if (self.files_modified.len > 0) self.files_modified else "(none)"});
        try w.print("Key constraints/decisions: {s}\n", .{if (self.decisions.len > 0) self.decisions else "(none)"});
        try w.print("Pending steps: {s}", .{if (self.pending_steps.len > 0) self.pending_steps else "(none)"});
        return aw.toOwnedSlice();
    }
};

// ---------------------------------------------------------------------------
// Text input
// ---------------------------------------------------------------------------

pub const TextInput = struct {
    buf: std.ArrayList(u8) = .empty,
    cursor: usize = 0,

    pub fn deinit(self: *TextInput, gpa: std.mem.Allocator) void {
        self.buf.deinit(gpa);
        self.* = .{};
    }

    pub fn clear(self: *TextInput) void {
        self.buf.clearRetainingCapacity();
        self.cursor = 0;
    }

    pub fn set(self: *TextInput, gpa: std.mem.Allocator, text: []const u8) !void {
        // `text` may be a slice of our own buffer (e.g. a trimmed view of the
        // current value), which would alias the append below.
        const copy = try gpa.dupe(u8, text);
        defer gpa.free(copy);
        clear(self);
        try self.buf.appendSlice(gpa, copy);
        self.cursor = self.buf.items.len;
    }

    /// Insert already-sanitized text at the cursor.
    pub fn insert(self: *TextInput, gpa: std.mem.Allocator, text: []const u8) !void {
        const at = @min(self.cursor, self.buf.items.len);
        try self.buf.insertSlice(gpa, at, text);
        self.cursor = at + text.len;
    }

    /// Insert arbitrary text, stripping control characters and (unless
    /// `multiline`) newlines. Tabs become single spaces.
    pub fn insertSanitized(self: *TextInput, gpa: std.mem.Allocator, text: []const u8, multiline: bool) !void {
        var tmp: std.ArrayList(u8) = .empty;
        defer tmp.deinit(gpa);
        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            const c = text[i];
            switch (c) {
                '\r' => {
                    if (i + 1 < text.len and text[i + 1] == '\n') continue; // handled on the '\n'
                    if (multiline) try tmp.append(gpa, '\n');
                },
                '\n' => {
                    if (multiline) try tmp.append(gpa, '\n');
                },
                '\t' => try tmp.append(gpa, ' '),
                else => {
                    if (c < 0x20 or c == 0x7f) continue;
                    try tmp.append(gpa, c);
                },
            }
        }
        if (tmp.items.len == 0) return;
        if (self.buf.items.len + tmp.items.len > max_input_bytes) return;
        try insert(self, gpa, tmp.items);
    }

    fn deleteRange(self: *TextInput, start: usize, len: usize) void {
        if (len == 0) return;
        const n = self.buf.items.len;
        std.mem.copyForwards(u8, self.buf.items[start .. n - len], self.buf.items[start + len .. n]);
        self.buf.shrinkRetainingCapacity(n - len);
        self.cursor = start;
    }
};

fn prevBoundary(text: []const u8, pos: usize) usize {
    if (pos == 0) return 0;
    const end = @min(pos, text.len);
    var last: usize = 0;
    var it = vaxis.unicode.graphemeIterator(text[0..end]);
    while (it.next()) |g| {
        if (g.start < end) last = g.start;
    }
    return last;
}

fn nextBoundary(text: []const u8, pos: usize) usize {
    if (pos >= text.len) return text.len;
    var it = vaxis.unicode.graphemeIterator(text[pos..]);
    if (it.next()) |g| {
        if (g.len > 0) return pos + g.len;
    }
    return text.len;
}

fn lineStartOf(text: []const u8, pos: usize) usize {
    var i = @min(pos, text.len);
    while (i > 0) {
        if (text[i - 1] == '\n') break;
        i -= 1;
    }
    return i;
}

fn lineEndOf(text: []const u8, pos: usize) usize {
    var i = @min(pos, text.len);
    while (i < text.len) : (i += 1) {
        if (text[i] == '\n') break;
    }
    return i;
}

fn clampToBoundary(text: []const u8, pos: usize) usize {
    const p = @min(pos, text.len);
    var it = vaxis.unicode.graphemeIterator(text[0..p]);
    var b: usize = 0;
    while (it.next()) |g| {
        if (g.start + g.len <= p) b = g.start + g.len else break;
    }
    return b;
}

fn moveVertical(ti: *TextInput, dir: i8) void {
    const text = ti.buf.items;
    const cur = @min(ti.cursor, text.len);
    const ls = lineStartOf(text, cur);
    const col = cur - ls;
    if (dir < 0) {
        if (ls == 0) return;
        const prev_end = ls - 1;
        const prev_start = lineStartOf(text, prev_end);
        ti.cursor = clampToBoundary(text, prev_start + @min(col, prev_end - prev_start));
    } else {
        const le = lineEndOf(text, cur);
        if (le >= text.len) return;
        const next_start = le + 1;
        const next_end = lineEndOf(text, next_start);
        ti.cursor = clampToBoundary(text, next_start + @min(col, next_end - next_start));
    }
}

fn deleteWordBack(ti: *TextInput) void {
    const text = ti.buf.items;
    var p = @min(ti.cursor, text.len);
    if (p == 0) return;
    while (p > 0 and (text[p - 1] == ' ' or text[p - 1] == '\t' or text[p - 1] == '\n')) p -= 1;
    while (p > 0 and text[p - 1] != ' ' and text[p - 1] != '\t' and text[p - 1] != '\n') p -= 1;
    p = clampToBoundary(text, p);
    ti.deleteRange(p, ti.cursor - p);
}

/// Apply a key press to a text input. Returns true when the buffer changed.
fn editTextInput(gpa: std.mem.Allocator, ti: *TextInput, key: vaxis.Key, multiline: bool) bool {
    const text = ti.buf.items;
    if (key.matches(vaxis.Key.left, .{})) {
        if (ti.cursor > 0) ti.cursor = prevBoundary(text, ti.cursor);
        return false;
    }
    if (key.matches(vaxis.Key.right, .{})) {
        if (ti.cursor < text.len) ti.cursor = nextBoundary(text, ti.cursor);
        return false;
    }
    if (key.matches(vaxis.Key.home, .{}) or key.matches('a', .{ .ctrl = true })) {
        ti.cursor = lineStartOf(text, ti.cursor);
        return false;
    }
    if (key.matches(vaxis.Key.end, .{}) or key.matches('e', .{ .ctrl = true })) {
        ti.cursor = lineEndOf(text, ti.cursor);
        return false;
    }
    if (key.matches(vaxis.Key.up, .{})) {
        if (multiline) moveVertical(ti, -1);
        return false;
    }
    if (key.matches(vaxis.Key.down, .{})) {
        if (multiline) moveVertical(ti, 1);
        return false;
    }
    if (key.matches(vaxis.Key.backspace, .{})) {
        if (key.mods.ctrl or key.mods.alt) {
            const before = ti.buf.items.len;
            deleteWordBack(ti);
            return ti.buf.items.len != before;
        }
        if (ti.cursor > 0) {
            const p = prevBoundary(text, ti.cursor);
            ti.deleteRange(p, ti.cursor - p);
            return true;
        }
        return false;
    }
    if (key.matches(vaxis.Key.delete, .{})) {
        if (ti.cursor < text.len) {
            const nx = nextBoundary(text, ti.cursor);
            ti.deleteRange(ti.cursor, nx - ti.cursor);
            return true;
        }
        return false;
    }
    if (key.matches('u', .{ .ctrl = true })) {
        if (ti.buf.items.len == 0 and ti.cursor == 0) return false;
        ti.clear();
        return true;
    }
    if (key.matches('w', .{ .ctrl = true })) {
        const before = ti.buf.items.len;
        deleteWordBack(ti);
        return ti.buf.items.len != before;
    }

    const printable = !key.mods.ctrl and !key.mods.alt and !key.mods.super and !key.mods.meta;
    if (!printable) return false;
    if (key.text) |t| {
        if (t.len == 0) return false;
        const before = ti.buf.items.len;
        ti.insertSanitized(gpa, t, multiline) catch return false;
        return ti.buf.items.len != before;
    }
    if (key.codepoint >= 0x20 and key.codepoint < 0xE000 and key.codepoint != 0x7f) {
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(key.codepoint, &buf) catch return false;
        const before = ti.buf.items.len;
        ti.insertSanitized(gpa, buf[0..n], multiline) catch return false;
        return ti.buf.items.len != before;
    }
    return false;
}

// ---------------------------------------------------------------------------
// Popups
// ---------------------------------------------------------------------------

pub const ConnectStage = enum { provider, url, key };

pub const ConnectState = struct {
    stage: ConnectStage = .provider,
    provider_idx: usize = 0,
    base_url: TextInput = .{},
    key: TextInput = .{},
    verifying: bool = false,
    verified_url: ?[]u8 = null,
    error_msg: ?[]u8 = null,

    pub fn deinit(self: *ConnectState, gpa: std.mem.Allocator) void {
        self.base_url.deinit(gpa);
        if (self.key.buf.items.len > 0) @memset(self.key.buf.items, 0);
        self.key.deinit(gpa);
        if (self.verified_url) |u| gpa.free(u);
        if (self.error_msg) |m| gpa.free(m);
        self.* = undefined;
    }
};

pub const ModelsState = struct {
    items: std.ArrayList(provider.ModelInfo) = .empty,
    filtered: std.ArrayList(usize) = .empty,
    selected: usize = 0,
    query: TextInput = .{},
    loading: bool = false,
    loaded: bool = false,
    error_msg: ?[]u8 = null,

    pub fn deinit(self: *ModelsState, gpa: std.mem.Allocator) void {
        for (self.items.items) |m| gpa.free(m.id);
        self.items.deinit(gpa);
        self.filtered.deinit(gpa);
        self.query.deinit(gpa);
        if (self.error_msg) |m| gpa.free(m);
        self.* = undefined;
    }
};

pub const StrengthState = struct {
    selected: usize = 0,
};

pub const ContextState = struct {
    input: TextInput = .{},
    error_msg: ?[]u8 = null,

    pub fn deinit(self: *ContextState, gpa: std.mem.Allocator) void {
        self.input.deinit(gpa);
        if (self.error_msg) |m| gpa.free(m);
        self.* = undefined;
    }
};

pub const SessionsState = struct {
    items: []sessions.SessionMeta = &.{},
    selected: usize = 0,

    pub fn deinit(self: *SessionsState, gpa: std.mem.Allocator) void {
        sessions.freeMetas(gpa, self.items);
        self.* = undefined;
    }
};

pub const SkillsState = struct {
    items: []skills.Summary = &.{},
    selected: usize = 0,

    pub fn deinit(self: *SkillsState, gpa: std.mem.Allocator) void {
        skills.freeSummaries(gpa, self.items);
        self.* = undefined;
    }
};

pub const SkillInstallState = struct {
    input: TextInput = .{},
    selected: usize = 0,
    error_msg: ?[]u8 = null,

    pub fn deinit(self: *SkillInstallState, gpa: std.mem.Allocator) void {
        self.input.deinit(gpa);
        if (self.error_msg) |m| gpa.free(m);
        self.* = undefined;
    }

    pub fn clearError(self: *SkillInstallState, gpa: std.mem.Allocator) void {
        if (self.error_msg) |m| gpa.free(m);
        self.error_msg = null;
    }
};

pub const ApprovalPolicy = enum {
    ask,
    read_only,
    deny_all,
    skip_all,

    pub fn label(self: ApprovalPolicy) []const u8 {
        return switch (self) {
            .ask => "Ask",
            .read_only => "Read-only",
            .deny_all => "Deny all",
            .skip_all => "Skip all permissions",
        };
    }

    /// Lowercase value shown in the compact header.
    pub fn value(self: ApprovalPolicy) []const u8 {
        return switch (self) {
            .ask => "ask",
            .read_only => "read-only",
            .deny_all => "deny all",
            .skip_all => "skip all permissions",
        };
    }

    pub fn parse(raw: []const u8) ?ApprovalPolicy {
        if (std.ascii.eqlIgnoreCase(raw, "ask")) return .ask;
        if (std.ascii.eqlIgnoreCase(raw, "read-only") or std.ascii.eqlIgnoreCase(raw, "read_only") or
            std.ascii.eqlIgnoreCase(raw, "readonly")) return .read_only;
        if (std.ascii.eqlIgnoreCase(raw, "deny") or std.ascii.eqlIgnoreCase(raw, "deny-all") or
            std.ascii.eqlIgnoreCase(raw, "deny_all") or std.ascii.eqlIgnoreCase(raw, "denyall")) return .deny_all;
        if (std.ascii.eqlIgnoreCase(raw, "skip-all") or std.ascii.eqlIgnoreCase(raw, "skip_all") or
            std.ascii.eqlIgnoreCase(raw, "skipall") or std.ascii.eqlIgnoreCase(raw, "skip")) return .skip_all;
        return null;
    }
};

pub const ApprovalState = struct {
    /// Entry index of the assistant message owning the pending tool block.
    entry: usize = 0,
    /// Index of the pending tool block inside that message.
    tool: usize = 0,
    name: []u8,
    args: []u8,
    /// True when this is a propose_plan confirmation rather than a tool run.
    is_plan: bool = false,
    plan_text: ?[]u8 = null,

    pub fn deinit(self: *ApprovalState, gpa: std.mem.Allocator) void {
        gpa.free(self.name);
        gpa.free(self.args);
        if (self.plan_text) |t| gpa.free(t);
        self.* = undefined;
    }
};

pub const PermissionChoice = enum { allow_once, allow_always, deny };

pub const PermissionsState = struct {
    entry: usize = 0,
    tool: usize = 0,
    name: []u8,
    args: []u8,
    /// Folders to show in the prompt; each entry is owned.
    folders: std.ArrayList([]u8) = .empty,
    reason: ?[]u8 = null,
    /// True when the model explicitly called the `permissions` tool.
    explicit: bool = false,
    selected: usize = 0,

    pub fn deinit(self: *PermissionsState, gpa: std.mem.Allocator) void {
        gpa.free(self.name);
        gpa.free(self.args);
        for (self.folders.items) |f| gpa.free(f);
        self.folders.deinit(gpa);
        if (self.reason) |r| gpa.free(r);
        self.* = undefined;
    }
};

pub const QuestionState = struct {
    entry: usize = 0,
    tool: usize = 0,
    args: tools_mod.AskUserArgs = .{},
    index: usize = 0,
    answers: std.ArrayList(?[]u8) = .empty,
    selected: usize = 0,
    /// Checkbox state for the active multi-select question.
    checks: std.ArrayList(bool) = .empty,
    /// True while the user is typing a custom answer.
    typing: bool = false,
    custom: TextInput = .{},
    custom_answer: ?[]u8 = null,

    pub fn current(self: *QuestionState) *tools_mod.AskQuestion {
        return &self.args.questions.items[self.index];
    }

    pub fn currentConst(self: *const QuestionState) *const tools_mod.AskQuestion {
        return &self.args.questions.items[self.index];
    }

    pub fn deinit(self: *QuestionState, gpa: std.mem.Allocator) void {
        self.args.deinit(gpa);
        for (self.answers.items) |a| {
            if (a) |text| gpa.free(text);
        }
        self.answers.deinit(gpa);
        self.checks.deinit(gpa);
        self.custom.deinit(gpa);
        if (self.custom_answer) |a| gpa.free(a);
        self.* = undefined;
    }
};

pub const Popup = union(enum) {
    connect: ConnectState,
    models: ModelsState,
    strength: StrengthState,
    context: ContextState,
    sessions: SessionsState,
    approval: ApprovalState,
    permissions: PermissionsState,
    question: QuestionState,
    skills: SkillsState,
    skill_install: SkillInstallState,

    pub fn deinit(self: *Popup, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .connect => |*c| c.deinit(gpa),
            .models => |*m| m.deinit(gpa),
            .strength => {},
            .context => |*c| c.deinit(gpa),
            .sessions => |*s| s.deinit(gpa),
            .approval => |*a| a.deinit(gpa),
            .permissions => |*p| p.deinit(gpa),
            .question => |*q| q.deinit(gpa),
            .skills => |*s| s.deinit(gpa),
            .skill_install => |*s| s.deinit(gpa),
        }
        self.* = undefined;
    }
};

// ---------------------------------------------------------------------------
// Demo stream state
// ---------------------------------------------------------------------------

const demo_reasoning =
    "The user is asking what this project does and which files are in the folder. " ++
    "I should list the top-level directory and then summarise the layout: build files, " ++
    "plan.md, and the src folder with the Zig modules. In --demo mode the command output " ++
    "is sample data, and no commands are actually executed yet.";

const demo_answer =
    \\This is a demo response streamed from inside Zaid, so no provider is needed.
    \\
    \\The transcript above shows compact tool rows: phase 1 never runs real commands, it only renders tool output handed to it by the agent loop. Click a row to reveal its details, and consecutive tool calls of the same kind group into one summary you can collapse or expand.
    \\
    \\Things to try: type another message, drag to select text (it copies on release), scroll with the wheel, or press Esc twice while this answer is still arriving to stop it and keep what is already there.
;

const DemoRun = struct {
    phase: enum { thinking, text } = .thinking,
    start_ms: i64 = 0,
    first_text_ms: ?i64 = null,
    text_pos: usize = 0,
    reason_pos: usize = 0,
    tool_added: bool = false,
    next_ms: i64 = 0,
};

// ---------------------------------------------------------------------------
// Selection
// ---------------------------------------------------------------------------

pub const SelRange = struct {
    first_line: usize,
    first_off: usize,
    last_line: usize,
    last_off: usize,
};

const Selection = struct {
    active: bool = false,
    has: bool = false,
    anchor_line: usize = 0,
    anchor_off: usize = 0,
    focus_line: usize = 0,
    focus_off: usize = 0,
    auto_dir: i8 = 0,
};

// ---------------------------------------------------------------------------
// App
// ---------------------------------------------------------------------------

pub const App = struct {
    io: Io,
    gpa: std.mem.Allocator,
    env: *std.process.Environ.Map,
    cwd: []u8,
    config_path: []u8,
    data_dir: []u8,
    skills_dir: []u8,
    dir_display: []u8,
    config: config.Config,
    demo: bool,
    /// Session-only approval policy (never persisted).
    policy: ApprovalPolicy = .ask,
    /// When true, mutating tools are blocked until a plan is approved.
    plan_mode: bool = false,

    // Transcript and composer (read by ui.zig).
    entries: std.ArrayList(Entry) = .empty,
    input: TextInput = .{},
    scroll_top: usize = 0,
    follow: bool = true,
    popup: ?Popup = null,
    auto_selected: usize = 0,
    strength_na: bool = false,
    tools_unavailable: bool = false,
    context_tokens: ?u64 = null,
    context_length: ?u64 = null,
    now_ms: i64 = 0,
    copied_until_ms: i64 = 0,
    esc_hint_until_ms: i64 = 0,
    method: vaxis.gwidth.Method = .unicode,
    running: bool = true,

    // Session
    session_id: []u8 = &.{},
    session_created_ms: i64 = 0,
    last_save_ms: i64 = -1_000_000,
    /// Outside folders approved for this conversation only (in memory).
    allowed_folders: std.ArrayList([]u8) = .empty,
    /// One-shot outside folder grants from the explicit permissions tool.
    once_folders: std.ArrayList([]u8) = .empty,

    // Workers
    chat_future: ?Io.Future(void) = null,
    chat_stop: std.atomic.Value(bool) = .init(false),
    streaming: bool = false,
    stop_requested_ms: i64 = 0,

    // Pinned working state kept outside chat history.
    pinned: PinnedState = .{},

    // Context compaction: summarize older entries when the context fills up.
    compacting: bool = false,
    compaction_queue: std.ArrayList([]u8) = .empty,
    compaction_next: usize = 0,
    compaction_text: std.ArrayList(u8) = .empty,
    compaction_prev: ?[]u8 = null,
    compaction_keep_from: usize = 0,
    compaction_prefix_count: usize = 0,
    compaction_manual: bool = false,
    just_compacted: bool = false,

    models_future: ?Io.Future(void) = null,
    models_gen: u64 = 0,
    verify_future: ?Io.Future(void) = null,
    verify_gen: u64 = 0,

    // Layout snapshot from the last frame (used for hit-testing).
    lay: ui.Layout = undefined,
    has_lay: bool = false,
    view_rows: usize = 10,
    max_top: usize = 0,

    sel: Selection = .{},
    last_esc_ms: i64 = -1_000_000,

    // Demo
    demo_ev: ?DemoRun = null,

    pub fn inputFocused(self: *const App) bool {
        return @import("app.zig").inputFocused(self);
    }
    pub fn inputCursorVisible(self: *const App) bool {
        return @import("app.zig").inputCursorVisible(self);
    }
    pub fn autoCount(self: *const App) usize {
        return @import("app.zig").autoCount(self);
    }
    pub fn selectionRange(self: *const App) ?SelRange {
        return @import("app.zig").selectionRange(self);
    }
    pub fn contextUsed(self: *const App) ?u64 {
        return @import("app.zig").contextUsed(self);
    }
    pub fn contextLimit(self: *const App) u64 {
        return @import("app.zig").contextLimit(self);
    }
    pub fn providerContextLimit(self: *const App) ?u64 {
        return @import("app.zig").providerContextLimit(self);
    }
};

pub fn nowMs(io: Io) i64 {
    return Io.Clock.real.now(io).toMilliseconds();
}

fn displayDir(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, cwd: []const u8) ![]u8 {
    if (env.get("HOME")) |home| {
        if (home.len > 0) {
            if (std.mem.eql(u8, cwd, home)) return gpa.dupe(u8, "~");
            if (cwd.len > home.len and std.mem.startsWith(u8, cwd, home) and cwd[home.len] == '/') {
                return std.fmt.allocPrint(gpa, "~{s}", .{cwd[home.len..]});
            }
        }
    }
    return gpa.dupe(u8, cwd);
}

pub fn init(
    io: Io,
    gpa: std.mem.Allocator,
    env: *std.process.Environ.Map,
    cwd: []const u8,
    config_path: []const u8,
    data_dir: []const u8,
    demo: bool,
    skip_all_permissions: bool,
) !App {
    const cwd_dup = try gpa.dupe(u8, cwd);
    errdefer gpa.free(cwd_dup);
    const cfg_path = try gpa.dupe(u8, config_path);
    errdefer gpa.free(cfg_path);
    const data_dup = try gpa.dupe(u8, data_dir);
    errdefer gpa.free(data_dup);
    const skills_dup = try std.fs.path.join(gpa, &.{ data_dir, "skills" });
    errdefer gpa.free(skills_dup);
    const dir_disp = try displayDir(gpa, env, cwd);
    errdefer gpa.free(dir_disp);

    var cfg = config.Config.load(gpa, io, cfg_path);
    errdefer cfg.deinit(gpa);

    var self: App = .{
        .io = io,
        .gpa = gpa,
        .env = env,
        .cwd = cwd_dup,
        .config_path = cfg_path,
        .data_dir = data_dup,
        .skills_dir = skills_dup,
        .dir_display = dir_disp,
        .config = cfg,
        .demo = demo,
        .policy = if (skip_all_permissions) .skip_all else .ask,
        .context_length = cfg.context_length,
    };
    self.session_id = try sessions.newSessionId(gpa, io);
    self.session_created_ms = nowMs(io);
    self.now_ms = self.session_created_ms;

    if (demo) {
        loadDemoTranscript(&self);
    } else {
        // Session memory: pick up the most recent conversation in this folder
        // so the agent keeps its context between runs.
        resumeLatest(&self);
        if (!cfg.isConnected()) {
            addNotice(&self, "Not connected yet. Run /connect to add a provider, or try zaid --demo.");
        } else if (cfg.model.len == 0) {
            addNotice(&self, "No model selected. Run /models to choose one.");
        }
    }
    return self;
}

pub fn deinit(self: *App) void {
    // Stop background work before tearing down anything it references.
    if (self.chat_future) |*f| {
        _ = f.cancel(self.io);
        self.chat_future = null;
    }
    if (self.models_future) |*f| {
        _ = f.cancel(self.io);
        self.models_future = null;
    }
    if (self.verify_future) |*f| {
        _ = f.cancel(self.io);
        self.verify_future = null;
    }
    closePopup(self);
    cleanupCompaction(self);
    if (self.has_lay) self.lay.deinit();
    freeEntries(self);
    self.entries.deinit(self.gpa);
    self.pinned.deinit(self.gpa);
    if (self.input.buf.items.len > 0) @memset(self.input.buf.items, 0);
    self.input.deinit(self.gpa);
    self.config.deinit(self.gpa);
    clearFolderLists(self);
    self.gpa.free(self.cwd);
    self.gpa.free(self.config_path);
    self.gpa.free(self.data_dir);
    self.gpa.free(self.skills_dir);
    self.gpa.free(self.dir_display);
    if (self.session_id.len > 0) self.gpa.free(self.session_id);
}

// ---------------------------------------------------------------------------
// UI-facing queries
// ---------------------------------------------------------------------------

pub fn inputFocused(self: *const App) bool {
    return self.popup == null;
}

pub fn inputCursorVisible(self: *const App) bool {
    return self.popup == null;
}

fn matchesAuto(self: *const App) usize {
    const text = self.input.buf.items;
    if (text.len == 0 or text[0] != '/') return 0;
    for (text) |c| {
        if (c == ' ' or c == '\n' or c == '\t') return 0;
    }
    var n: usize = 0;
    for (ui.commands) |cmd| {
        if (std.mem.startsWith(u8, cmd, text)) n += 1;
    }
    return n;
}

pub fn autoCount(self: *const App) usize {
    return matchesAuto(self);
}

fn autoCommandAt(self: *const App, want: usize) ?[]const u8 {
    const text = self.input.buf.items;
    var idx: usize = 0;
    for (ui.commands) |cmd| {
        if (!std.mem.startsWith(u8, cmd, text)) continue;
        if (idx == want) return cmd;
        idx += 1;
    }
    return null;
}

fn clampAuto(self: *App) void {
    const n = matchesAuto(self);
    if (n == 0 or self.auto_selected >= n) self.auto_selected = 0;
}

pub fn selectionRange(self: *const App) ?SelRange {
    if (!self.sel.has) return null;
    var a_line = self.sel.anchor_line;
    var a_off = self.sel.anchor_off;
    var b_line = self.sel.focus_line;
    var b_off = self.sel.focus_off;
    if (a_line > b_line or (a_line == b_line and a_off > b_off)) {
        std.mem.swap(usize, &a_line, &b_line);
        std.mem.swap(usize, &a_off, &b_off);
    }
    if (a_line == b_line and a_off == b_off) return null;
    return .{ .first_line = a_line, .first_off = a_off, .last_line = b_line, .last_off = b_off };
}

// ---------------------------------------------------------------------------
// Small mutators
// ---------------------------------------------------------------------------

fn freeEntries(self: *App) void {
    for (self.entries.items) |*e| e.deinit(self.gpa);
    self.entries.clearRetainingCapacity();
}

fn addNotice(self: *App, text: []const u8) void {
    const dup = self.gpa.dupe(u8, text) catch return;
    self.entries.append(self.gpa, .{ .notice = dup }) catch self.gpa.free(dup);
}

fn addError(self: *App, text: []const u8) void {
    const dup = self.gpa.dupe(u8, text) catch return;
    self.entries.append(self.gpa, .{ .err = dup }) catch self.gpa.free(dup);
    self.follow = true;
}

fn addErrorFmt(self: *App, comptime fmt: []const u8, args: anytype) void {
    const s = std.fmt.allocPrint(self.gpa, fmt, args) catch return;
    self.entries.append(self.gpa, .{ .err = s }) catch self.gpa.free(s);
    self.follow = true;
}

fn addNoticeFmt(self: *App, comptime fmt: []const u8, args: anytype) void {
    const s = std.fmt.allocPrint(self.gpa, fmt, args) catch return;
    self.entries.append(self.gpa, .{ .notice = s }) catch self.gpa.free(s);
}

fn clearSelection(self: *App) void {
    self.sel = .{};
}

fn quit(self: *App) void {
    self.running = false;
}

pub fn rebuildLayout(self: *App, width: u16, height: u16) void {
    const new_lay = ui.build(self, self.gpa, width, height, self.method) catch return;
    if (self.has_lay) self.lay.deinit();
    self.lay = new_lay;
    self.has_lay = true;
    self.view_rows = if (self.lay.transcript_h > 0) self.lay.transcript_h else 1;
    self.max_top = self.lay.max_top;
}

fn saveConfig(self: *App) void {
    self.config.save(self.io, self.gpa, self.config_path) catch {};
}

fn cycleStrength(self: *App) void {
    self.config.strength = self.config.strength.next();
    self.strength_na = false;
    saveConfig(self);
}

fn scrollBy(self: *App, delta: isize) void {
    const max_top: isize = if (self.has_lay) @intCast(self.lay.max_top) else 0;
    const cur: isize = if (self.follow) max_top else @intCast(@min(self.scroll_top, @as(usize, @intCast(@max(max_top, 0)))));
    var nt = cur + delta;
    if (nt < 0) nt = 0;
    if (nt > max_top) nt = max_top;
    self.scroll_top = @intCast(nt);
    self.follow = self.scroll_top >= @as(usize, @intCast(max_top));
    if (self.has_lay) self.lay.top_line = @intCast(nt);
}

// ---------------------------------------------------------------------------
// Session persistence
// ---------------------------------------------------------------------------

fn saveSession(self: *App) void {
    if (self.demo) return;
    var arena = std.heap.ArenaAllocator.init(self.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var list: std.ArrayList(sessions.StoredMessage) = .empty;
    for (self.entries.items) |entry| {
        switch (entry) {
            .user => |m| {
                list.append(a, .{ .role = "user", .content = m.content.items }) catch return;
            },
            .assistant => |m| {
                if (m.streaming and m.first_token_ms == null and m.tools.items.len == 0) continue;
                if (m.content.items.len == 0 and m.tools.items.len == 0 and m.reasoning.items.len == 0) continue;
                const tools = a.alloc(sessions.StoredTool, m.tools.items.len) catch return;
                for (m.tools.items, 0..) |t, i| tools[i] = .{
                    .command = t.name,
                    .output = t.output,
                    .id = t.id,
                    .name = t.name,
                    .args = t.args,
                    .status = t.status.label(),
                };
                list.append(a, .{
                    .role = "assistant",
                    .content = m.content.items,
                    .reasoning = m.reasoning.items,
                    .thought_secs = m.thought_secs,
                    .took_secs = m.took_secs,
                    .tools = tools,
                }) catch return;
            },
            .summary => |t| {
                list.append(a, .{ .role = "summary", .content = t }) catch return;
            },
            .err => |t| {
                list.append(a, .{ .role = "error", .content = t }) catch return;
            },
            .notice => {},
        }
    }
    if (list.items.len == 0) return;

    const now = self.now_ms;
    const sess: sessions.Session = .{
        .id = self.session_id,
        .cwd = self.cwd,
        .created_at_ms = self.session_created_ms,
        .updated_at_ms = now,
        .provider = self.config.providerLabel(),
        .model = self.config.model,
        .context_tokens = self.context_tokens,
        .context_length = self.context_length,
        .messages = list.items,
    };
    sessions.save(self.io, self.gpa, self.data_dir, sess) catch return;
    self.last_save_ms = now;
}

fn entryFromStored(self: *App, m: sessions.StoredMessage) !?Entry {
    if (std.mem.eql(u8, m.role, "user")) {
        var msg: Msg = .{};
        errdefer msg.deinit(self.gpa);
        try msg.content.appendSlice(self.gpa, m.content);
        return .{ .user = msg };
    }
    if (std.mem.eql(u8, m.role, "assistant")) {
        var msg: Msg = .{};
        errdefer msg.deinit(self.gpa);
        try msg.content.appendSlice(self.gpa, m.content);
        try msg.reasoning.appendSlice(self.gpa, m.reasoning);
        msg.thought_secs = m.thought_secs;
        msg.took_secs = m.took_secs;
        if (msg.thought_secs != null) msg.first_token_ms = 0;
        for (m.tools) |t| {
            const name_src = if (t.name.len > 0) t.name else t.command;
            var status = ToolStatus.parse(t.status);
            var output_src = t.output;
            if (status == .pending) {
                // A tool that was waiting for approval when the app closed is
                // treated as interrupted rather than silently re-run.
                status = .denied;
                output_src = "Tool call was interrupted (not executed).";
            }
            const blk = try makeToolBlock(self.gpa, t.id, name_src, t.args, output_src, status);
            errdefer {
                var b = blk;
                b.deinit(self.gpa);
            }
            try msg.tools.append(self.gpa, blk);
        }
        return .{ .assistant = msg };
    }
    if (std.mem.eql(u8, m.role, "summary")) {
        const dup = try self.gpa.dupe(u8, m.content);
        return .{ .summary = dup };
    }
    if (std.mem.eql(u8, m.role, "error")) {
        const dup = try self.gpa.dupe(u8, m.content);
        return .{ .err = dup };
    }
    return null;
}

/// Load the most recent session for this folder, if any, so the agent keeps
/// conversation memory between runs. Quietly does nothing when there are none.
fn resumeLatest(self: *App) void {
    const metas = sessions.list(self.io, self.gpa, self.data_dir, self.cwd) catch return;
    defer sessions.freeMetas(self.gpa, metas);
    if (metas.len == 0) return;
    var best: usize = 0;
    for (metas, 0..) |m, i| {
        if (m.updated_at_ms > metas[best].updated_at_ms) best = i;
    }
    if (metas[best].message_count == 0) return;
    const id = self.gpa.dupe(u8, metas[best].id) catch return;
    defer self.gpa.free(id);
    resumeSession(self, id);
}

fn resumeSession(self: *App, id: []const u8) void {
    if (self.streaming) {
        addError(self, "Stop the current response before resuming a session.");
        return;
    }
    var parsed = sessions.load(self.io, self.gpa, self.data_dir, self.cwd, id) catch |err| {
        addErrorFmt(self, "Could not load session: {s}", .{@errorName(err)});
        return;
    };
    defer parsed.deinit();
    const s = parsed.value;

    var new_entries: std.ArrayList(Entry) = .empty;
    for (s.messages) |m| {
        const maybe = entryFromStored(self, m) catch {
            for (new_entries.items) |*e| e.deinit(self.gpa);
            new_entries.deinit(self.gpa);
            addError(self, "Could not load session: out of memory");
            return;
        };
        if (maybe) |e| {
            new_entries.append(self.gpa, e) catch {
                var owned = e;
                owned.deinit(self.gpa);
                for (new_entries.items) |*x| x.deinit(self.gpa);
                new_entries.deinit(self.gpa);
                addError(self, "Could not load session: out of memory");
                return;
            };
        }
    }

    freeEntries(self);
    self.entries.deinit(self.gpa);
    self.entries = new_entries;

    const id_dup = self.gpa.dupe(u8, s.id) catch null;
    if (id_dup) |d| {
        if (self.session_id.len > 0) self.gpa.free(self.session_id);
        self.session_id = d;
    }
    self.session_created_ms = if (s.created_at_ms != 0) s.created_at_ms else self.now_ms;
    self.context_tokens = s.context_tokens;
    self.context_length = s.context_length orelse self.config.context_length;
    if (s.model.len > 0 and !std.mem.eql(u8, self.config.model, s.model)) {
        self.config.setModel(self.gpa, s.model) catch {};
        self.config.save(self.io, self.gpa, self.config_path) catch {};
    }
    self.follow = true;
    self.scroll_top = 0;
    self.just_compacted = false;
    self.plan_mode = false;
    clearFolderLists(self);
    self.pinned.deinit(self.gpa);
    clearSelection(self);
    self.last_save_ms = -1_000_000;
}

// ---------------------------------------------------------------------------
// Demo transcript and simulated stream
// ---------------------------------------------------------------------------

fn appendDemoTool(
    self: *App,
    msg: *Msg,
    name: []const u8,
    args: []const u8,
    output: []const u8,
    status: ToolStatus,
    elapsed_ms: i64,
) void {
    if (makeToolBlock(self.gpa, "", name, args, output, status) catch null) |blk0| {
        var blk = blk0;
        blk.elapsed_ms = elapsed_ms;
        msg.tools.append(self.gpa, blk) catch {
            blk.deinit(self.gpa);
        };
    }
}

fn loadDemoTranscript(self: *App) void {
    // User message.
    {
        var msg: Msg = .{};
        msg.content.appendSlice(self.gpa, "Show me what this project does and list the files in this folder.") catch return;
        self.entries.append(self.gpa, .{ .user = msg }) catch {
            msg.deinit(self.gpa);
            return;
        };
    }
    // Assistant message with a sample explore run, matching the sketch.
    {
        var msg: Msg = .{};
        msg.thought_secs = 3.2;
        msg.took_secs = 8.4;
        msg.first_token_ms = 0;
        msg.reasoning.appendSlice(self.gpa, demo_reasoning) catch {};
        const list_output =
            "Folder: .\n" ++
            "d  src/\n" ++
            "d  tests/\n" ++
            "-  README.md (1820 bytes)\n" ++
            "-  build.zig (2314 bytes)\n" ++
            "-  build.zig.zon (512 bytes)\n";
        appendDemoTool(self, &msg, "list_dir", "{\"path\":\".\"}", list_output, .done, 1200);
        const readme_output =
            "   1\t# Zaid\n" ++
            "   2\t\n" ++
            "   3\tA small terminal coding agent written in Zig.\n" ++
            "   4\tIt streams replies, runs tools with your approval, and\n" ++
            "   5\tkeeps the transcript in a scrollable, selectable view.\n";
        appendDemoTool(self, &msg, "read_file", "{\"path\":\"README.md\"}", readme_output, .done, 5800);
        const ls_output =
            "total 48\n" ++
            "drwxr-xr-x 6 dilith users 4096 Dec 22 09:14 .\n" ++
            "drwxr-xr-x 3 dilith users 4096 Dec 20 18:02 ..\n" ++
            "-rw-r--r-- 1 dilith users 2314 Dec 21 21:40 build.zig\n" ++
            "-rw-r--r-- 1 dilith users  512 Dec 21 21:40 build.zig.zon\n" ++
            "-rw-r--r-- 1 dilith users 4510 Dec 22 08:55 plan.md\n" ++
            "drwxr-xr-x 4 dilith users 4096 Dec 22 09:12 src\n";
        appendDemoTool(self, &msg, "shell", "{\"command\":\"ls -la\"}", ls_output, .done, 200);
        const log_output =
            "fatal: not a git repository (or any of the parent directories): .git\n" ++
            "[exit code 128]\n";
        appendDemoTool(self, &msg, "shell", "{\"command\":\"git log --oneline -5\"}", log_output, .failed, 6500);
        const plan_output =
            "   1\t# Plan\n" ++
            "   2\t\n" ++
            "   3\t1. Render the transcript.\n" ++
            "   4\t2. Group tool runs by activity.\n" ++
            "   5\t3. Keep approvals explicit and local.\n";
        appendDemoTool(self, &msg, "read_file", "{\"path\":\"plan.md\"}", plan_output, .done, 15100);
        msg.content.appendSlice(
            self.gpa,
            "This folder holds the Zaid terminal agent, written in Zig. The build files sit at the top level, plan.md describes what it should do, and src/ contains the source modules.\n\nThe tool run above is sample output shown in --demo mode; real command execution arrives in phase 2.",
        ) catch {};
        self.entries.append(self.gpa, .{ .assistant = msg }) catch {
            msg.deinit(self.gpa);
            return;
        };
    }
    self.context_tokens = 4120;
    self.follow = true;
}

fn startDemoStream(self: *App) void {
    var msg: Msg = .{ .streaming = true, .started_ms = self.now_ms };
    msg.content.ensureTotalCapacity(self.gpa, demo_answer.len) catch {};
    msg.reasoning.ensureTotalCapacity(self.gpa, demo_reasoning.len) catch {};
    self.entries.append(self.gpa, .{ .assistant = msg }) catch {
        msg.deinit(self.gpa);
        addError(self, "Out of memory");
        return;
    };
    self.streaming = true;
    self.stop_requested_ms = 0;
    self.follow = true;
    self.demo_ev = .{ .start_ms = self.now_ms, .next_ms = self.now_ms + 80 };
}

fn demoTick(self: *App) void {
    if (!self.streaming) {
        self.demo_ev = null;
        return;
    }
    var run = if (self.demo_ev) |r| r else return;
    const now = self.now_ms;
    if (now < run.next_ms) return;

    if (self.entries.items.len == 0) {
        self.demo_ev = null;
        return;
    }
    const last = &self.entries.items[self.entries.items.len - 1];
    if (last.* != .assistant or !last.assistant.streaming) {
        self.demo_ev = null;
        return;
    }
    const msg = &last.assistant;

    if (run.phase == .thinking) {
        if (run.reason_pos < demo_reasoning.len) {
            var rend = @min(run.reason_pos + 6, demo_reasoning.len);
            while (rend < demo_reasoning.len and (demo_reasoning[rend] & 0xC0) == 0x80) rend += 1;
            msg.reasoning.appendSlice(self.gpa, demo_reasoning[run.reason_pos..rend]) catch {};
            run.reason_pos = rend;
            run.next_ms = now + 24;
            self.demo_ev = run;
            return;
        }
        if (now - run.start_ms < 550) {
            run.next_ms = now + 40;
            self.demo_ev = run;
            return;
        }
        run.phase = .text;
        run.next_ms = now;
    }

    // Tool block arrives just before the first answer token.
    if (!run.tool_added) {
        run.tool_added = true;
        const out =
            "total 8\n" ++
            "drwxr-xr-x 2 dilith users 4096 Dec 22 09:14 .\n" ++
            "drwxr-xr-x 3 dilith users 4096 Dec 22 09:14 ..\n" ++
            "-rw-r--r-- 1 dilith users  128 Dec 22 09:14 notes.txt\n";
        if (makeToolBlock(self.gpa, "", "list_dir", "{\"path\":\".\"}", out, .done) catch null) |blk0| {
            var blk = blk0;
            blk.elapsed_ms = 1200;
            msg.tools.append(self.gpa, blk) catch {
                blk.deinit(self.gpa);
            };
        }
    }

    if (run.text_pos < demo_answer.len) {
        var end = @min(run.text_pos + 5, demo_answer.len);
        while (end < demo_answer.len and (demo_answer[end] & 0xC0) == 0x80) end += 1;
        msg.content.appendSlice(self.gpa, demo_answer[run.text_pos..end]) catch {};
        run.text_pos = end;
        if (msg.first_token_ms == null) {
            msg.first_token_ms = now;
            msg.thought_secs = @as(f64, @floatFromInt(now - msg.started_ms)) / 1000.0;
        }
        run.next_ms = now + 28;
        self.demo_ev = run;
        return;
    }

    // Finished.
    msg.streaming = false;
    if (msg.first_token_ms != null) {
        msg.took_secs = @as(f64, @floatFromInt(now - msg.started_ms)) / 1000.0;
    }
    self.streaming = false;
    self.demo_ev = null;
    const prev = self.context_tokens orelse 0;
    self.context_tokens = prev + 340;
}

// ---------------------------------------------------------------------------
// Sending and commands
// ---------------------------------------------------------------------------

fn isEnter(key: vaxis.Key, alt: bool) bool {
    if (alt) {
        return key.matches(vaxis.Key.enter, .{ .alt = true }) or key.matches(vaxis.Key.kp_enter, .{ .alt = true });
    }
    return key.matches(vaxis.Key.enter, .{}) or key.matches(vaxis.Key.kp_enter, .{});
}

fn submit(self: *App, loop: anytype) void {
    const raw = self.input.buf.items;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return;

    if (autoCount(self) > 0) {
        if (autoCommandAt(self, self.auto_selected)) |cmd| {
            self.input.clear();
            self.auto_selected = 0;
            runCommand(self, cmd, loop);
        }
        return;
    }

    if (trimmed[0] == '/') {
        var end: usize = 0;
        while (end < trimmed.len and trimmed[end] != ' ' and trimmed[end] != '\t' and trimmed[end] != '\n') end += 1;
        const token = trimmed[0..end];
        if (std.mem.eql(u8, token, "/exit")) {
            quit(self);
        } else if (std.mem.eql(u8, token, "/connect")) {
            openConnect(self);
        } else if (std.mem.eql(u8, token, "/models") or std.mem.eql(u8, token, "/model")) {
            openModels(self, loop);
        } else if (std.mem.eql(u8, token, "/strength")) {
            openStrength(self);
        } else if (std.mem.eql(u8, token, "/context")) {
            openContext(self);
        } else if (std.mem.eql(u8, token, "/compact")) {
            runCompact(self, loop);
        } else if (std.mem.eql(u8, token, "/sessions")) {
            openSessions(self);
        } else if (std.mem.eql(u8, token, "/new")) {
            newSession(self);
        } else if (std.mem.eql(u8, token, "/plan")) {
            togglePlan(self);
        } else if (std.mem.eql(u8, token, "/skill")) {
            openSkills(self);
        } else if (std.mem.eql(u8, token, "/skill-install")) {
            openSkillInstall(self);
        } else if (std.mem.eql(u8, token, "/policy")) {
            const arg = std.mem.trim(u8, trimmed[end..], " \t\r\n");
            policyCommand(self, arg);
        } else {
            addErrorFmt(self, "Unknown command: {s}. Try /connect, /models, /strength, /context, /compact, /sessions, /skill, /skill-install, /plan, /policy, /new or /exit.", .{token});
        }
        self.input.clear();
        self.auto_selected = 0;
        return;
    }

    sendMessage(self, loop);
}

fn runCommand(self: *App, cmd: []const u8, loop: anytype) void {
    if (std.mem.eql(u8, cmd, "/exit")) {
        quit(self);
    } else if (std.mem.eql(u8, cmd, "/connect")) {
        openConnect(self);
    } else if (std.mem.eql(u8, cmd, "/models") or std.mem.eql(u8, cmd, "/model")) {
        openModels(self, loop);
    } else if (std.mem.eql(u8, cmd, "/strength")) {
        openStrength(self);
    } else if (std.mem.eql(u8, cmd, "/context")) {
        openContext(self);
    } else if (std.mem.eql(u8, cmd, "/compact")) {
        runCompact(self, loop);
    } else if (std.mem.eql(u8, cmd, "/sessions")) {
        openSessions(self);
    } else if (std.mem.eql(u8, cmd, "/new")) {
        newSession(self);
    } else if (std.mem.eql(u8, cmd, "/plan")) {
        togglePlan(self);
    } else if (std.mem.eql(u8, cmd, "/skill")) {
        openSkills(self);
    } else if (std.mem.eql(u8, cmd, "/skill-install")) {
        openSkillInstall(self);
    } else if (std.mem.eql(u8, cmd, "/policy")) {
        policyCommand(self, "");
    }
}

fn togglePlan(self: *App) void {
    self.plan_mode = !self.plan_mode;
    if (self.plan_mode) {
        addNotice(self, "Plan mode on: edit and command tools are blocked until you approve a proposed plan.");
        addNotice(self, "Use propose_plan to present a plan, or /plan to turn plan mode off.");
    } else {
        addNotice(self, "Plan mode off: edits are allowed again.");
    }
}

fn policyCommand(self: *App, arg: []const u8) void {
    if (arg.len == 0) {
        addNoticeFmt(self, "Approval policy: {s}. Use /policy ask, /policy read-only, /policy deny, or /policy skip-all.", .{self.policy.label()});
        return;
    }
    const parsed = ApprovalPolicy.parse(arg) orelse {
        addErrorFmt(self, "Unknown policy: {s}. Use ask, read-only, deny, or skip-all.", .{arg});
        return;
    };
    self.policy = parsed;
    addNoticeFmt(self, "Approval policy set to {s} for this session.", .{parsed.label()});
}

fn newSession(self: *App) void {
    if (self.streaming) {
        addError(self, "Stop the current response before starting a new session.");
        return;
    }
    if (self.demo) return;
    closePopup(self);
    freeEntries(self);
    const id = sessions.newSessionId(self.gpa, self.io) catch {
        addError(self, "Out of memory");
        return;
    };
    if (self.session_id.len > 0) self.gpa.free(self.session_id);
    self.session_id = id;
    self.session_created_ms = self.now_ms;
    self.last_save_ms = -1_000_000;
    self.context_tokens = null;
    self.context_length = self.config.context_length;
    self.strength_na = false;
    self.tools_unavailable = false;
    self.just_compacted = false;
    self.plan_mode = false;
    clearFolderLists(self);
    self.pinned.deinit(self.gpa);
    self.follow = true;
    self.scroll_top = 0;
    self.esc_hint_until_ms = 0;
    clearSelection(self);
    addNotice(self, "Started a new session.");
}

fn removeLastEntry(self: *App) void {
    if (self.entries.pop()) |removed| {
        var e = removed;
        e.deinit(self.gpa);
    }
}

fn sendMessage(self: *App, loop: anytype) void {
    if (self.streaming) return;
    const raw = self.input.buf.items;
    if (std.mem.trim(u8, raw, " \t\r\n").len == 0) return;

    if (!self.demo) {
        if (!self.config.isConnected()) {
            addError(self, "Not connected. Run /connect to add a provider.");
            return;
        }
        if (self.config.model.len == 0) {
            addError(self, "No model selected. Run /models to choose one.");
            return;
        }
    }

    var user_msg: Msg = .{};
    user_msg.content.appendSlice(self.gpa, raw) catch {
        user_msg.deinit(self.gpa);
        addError(self, "Out of memory");
        return;
    };
    self.entries.append(self.gpa, .{ .user = user_msg }) catch {
        user_msg.deinit(self.gpa);
        addError(self, "Out of memory");
        return;
    };
    self.input.clear();
    self.auto_selected = 0;
    self.just_compacted = false;
    self.follow = true;
    clearSelection(self);

    if (self.demo) {
        startDemoStream(self);
        return;
    }

    startChatRequest(self, loop);
}

const static_system_prompt =
    "You are Zaid, a coding agent running in a terminal. " ++
    "Inspect files before changing them, keep changes focused, and be concise and accurate. " ++
    "Use the available tools to read, search, edit, and run commands in the working directory. " ++
    "When the user links a skill with @skill:<name>, follow that skill's instructions; " ++
    "you can list or load installed skills with the skill tool.";

/// Keep this many most recent tool call/result pairs verbatim before pruning.
const prune_keep_tool_pairs: usize = 5;
/// Older tool outputs larger than this (or longer than 4 lines) become stubs.
const prune_min_chars: usize = 240;

fn isAnsiFinal(c: u8) bool {
    return c >= 0x40 and c <= 0x7e;
}

fn stripAnsi(a: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (c == 0x1b) {
            if (i + 1 < text.len and text[i + 1] == '[') {
                i += 2;
                while (i < text.len and !isAnsiFinal(text[i])) : (i += 1) {}
                if (i < text.len) i += 1;
            } else if (i + 1 < text.len and text[i + 1] == ']') {
                i += 2;
                while (i < text.len) {
                    if (text[i] == 0x07) {
                        i += 1;
                        break;
                    }
                    if (text[i] == 0x1b and i + 1 < text.len and text[i + 1] == '\\') {
                        i += 2;
                        break;
                    }
                    i += 1;
                }
            } else {
                i += if (i + 1 < text.len) 2 else 1;
            }
            continue;
        }
        if (c == 0x08) {
            i += 1;
            continue;
        }
        try out.append(a, c);
        i += 1;
    }
    return out.toOwnedSlice(a) catch return error.OutOfMemory;
}

/// Collapse carriage-return progress updates to the final visible segment.
fn progressLine(line: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, line, '\r') == null) return line;
    var best: []const u8 = "";
    var pos: usize = 0;
    while (pos <= line.len) {
        const end = if (pos < line.len) (std.mem.indexOfScalarPos(u8, line, pos, '\r') orelse line.len) else line.len;
        const seg = line[pos..end];
        if (seg.len > 0) best = seg;
        if (end >= line.len) break;
        pos = end + 1;
    }
    return best;
}

/// Deterministic cleanup applied to tool output before it enters a request:
/// strip ANSI escapes and backspaces, keep final progress-bar text, collapse
/// consecutive duplicate lines.
fn sanitizeToolOutput(a: std.mem.Allocator, text: []const u8) ![]u8 {
    const stripped = try stripAnsi(a, text);
    defer a.free(stripped);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    const trailing_nl = stripped.len > 0 and stripped[stripped.len - 1] == '\n';
    var prev_line: ?[]const u8 = null;
    var pos: usize = 0;
    while (pos < stripped.len) {
        const nl = std.mem.indexOfScalarPos(u8, stripped, pos, '\n');
        const end = nl orelse stripped.len;
        const clean = progressLine(stripped[pos..end]);
        if (prev_line) |p| {
            if (std.mem.eql(u8, p, clean)) {
                pos = if (nl) |i| i + 1 else stripped.len;
                continue;
            }
        }
        prev_line = clean;
        try out.appendSlice(a, clean);
        if (nl != null or trailing_nl) try out.append(a, '\n');
        pos = if (nl) |i| i + 1 else stripped.len;
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == '\n') _ = out.pop();
    if (trailing_nl and out.items.len > 0) try out.append(a, '\n');
    return out.toOwnedSlice(a) catch return error.OutOfMemory;
}

fn countOutputLines(text: []const u8) usize {
    if (text.len == 0) return 0;
    var n: usize = 1;
    for (text) |c| {
        if (c == '\n') n += 1;
    }
    if (text[text.len - 1] == '\n') n -= 1;
    return n;
}

fn isLargeToolOutput(text: []const u8) bool {
    if (text.len > prune_min_chars) return true;
    var lines: usize = 1;
    for (text) |c| {
        if (c == '\n') {
            lines += 1;
            if (lines > 4) return true;
        }
    }
    return false;
}

fn clipOneLine(a: std.mem.Allocator, s: []const u8, max: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var n: usize = 0;
    for (s) |c| {
        if (n >= max) {
            try out.appendSlice(a, "...");
            break;
        }
        const ch: u8 = if (c == '\n' or c == '\r' or c == '\t') ' ' else c;
        try out.append(a, ch);
        n += 1;
    }
    return out.toOwnedSlice(a) catch return error.OutOfMemory;
}

fn jsonStrField(obj: ?std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const o = obj orelse return null;
    const v = o.get(key) orelse return null;
    if (v != .string) return null;
    return v.string;
}

/// Single-line stub preserving what an older large tool output did.
fn makeToolStub(a: std.mem.Allocator, name: []const u8, args: []const u8, output: []const u8, status: ToolStatus) ![]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, a, args, .{}) catch null;
    defer if (parsed) |*p| p.deinit();
    const obj: ?std.json.ObjectMap = if (parsed) |p|
        (if (p.value == .object) p.value.object else null)
    else
        null;

    if (std.mem.eql(u8, name, "read_file")) {
        const path = try clipOneLine(a, jsonStrField(obj, "path") orelse "?", 100);
        if (status != .done) return std.fmt.allocPrint(a, "[read_file {s}: {s}]", .{ path, status.label() });
        return std.fmt.allocPrint(a, "[Output truncated: read {s} ({d} lines)]", .{ path, countOutputLines(output) });
    }
    if (std.mem.eql(u8, name, "grep")) {
        const pattern = try clipOneLine(a, jsonStrField(obj, "pattern") orelse "?", 80);
        var files = std.StringHashMap(void).init(a);
        var matches: usize = 0;
        var it = std.mem.splitScalar(u8, output, '\n');
        while (it.next()) |line| {
            if (line.len == 0 or line[0] == '[') continue;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (colon == 0) continue;
            matches += 1;
            try files.put(line[0..colon], {});
        }
        if (matches == 0) return std.fmt.allocPrint(a, "[grep \"{s}\": no matches]", .{pattern});
        return std.fmt.allocPrint(a, "[grep \"{s}\": {d} matches in {d} files]", .{ pattern, matches, files.count() });
    }
    if (std.mem.eql(u8, name, "glob")) {
        const pattern = try clipOneLine(a, jsonStrField(obj, "pattern") orelse "?", 80);
        return std.fmt.allocPrint(a, "[glob \"{s}\": {d} files]", .{ pattern, countOutputLines(output) });
    }
    if (std.mem.eql(u8, name, "list_dir")) {
        const path = try clipOneLine(a, jsonStrField(obj, "path") orelse ".", 100);
        return std.fmt.allocPrint(a, "[list_dir {s}: {d} entries]", .{ path, countOutputLines(output) });
    }
    if (std.mem.eql(u8, name, "shell") or std.mem.eql(u8, name, "bash")) {
        const cmd_raw = std.mem.trim(u8, jsonStrField(obj, "command") orelse "", " \t\r\n");
        const ok_word: []const u8 = if (status == .done) "passed" else "failed";
        if (std.mem.startsWith(u8, cmd_raw, "cargo test")) return std.fmt.allocPrint(a, "[cargo test {s}]", .{ok_word});
        if (std.mem.indexOf(u8, cmd_raw, "pytest") != null) return std.fmt.allocPrint(a, "[pytest {s}]", .{ok_word});
        if (std.mem.indexOf(u8, cmd_raw, "zig build test") != null) return std.fmt.allocPrint(a, "[zig build test {s}]", .{ok_word});
        if (std.mem.indexOf(u8, cmd_raw, "npm test") != null) return std.fmt.allocPrint(a, "[npm test {s}]", .{ok_word});
        const cmd = try clipOneLine(a, cmd_raw, 70);
        return std.fmt.allocPrint(a, "[shell \"{s}\": {d} lines, {s}]", .{ cmd, countOutputLines(output), ok_word });
    }
    if (std.mem.eql(u8, name, "webfetch")) {
        const url = try clipOneLine(a, jsonStrField(obj, "url") orelse "?", 100);
        return std.fmt.allocPrint(a, "[webfetch {s}: {d} lines]", .{ url, countOutputLines(output) });
    }
    if (std.mem.eql(u8, name, "execute")) {
        return std.fmt.allocPrint(a, "[execute: {d} lines, {d} chars]", .{ countOutputLines(output), output.len });
    }
    if (status == .done) return std.fmt.allocPrint(a, "[{s}: {d} lines, {d} chars]", .{ name, countOutputLines(output), output.len });
    return std.fmt.allocPrint(a, "[{s} {s}: {d} lines]", .{ name, status.label(), countOutputLines(output) });
}

/// Flatten the transcript into provider messages, including assistant tool
/// calls and their results. Allocations come from `a`.
fn buildHistory(self: *App, a: std.mem.Allocator) ![]provider.ChatMessage {
    var msgs: std.ArrayList(provider.ChatMessage) = .empty;
    try msgs.append(a, .{ .role = "system", .content = static_system_prompt });

    var total_tool_results: usize = 0;
    for (self.entries.items) |entry| {
        if (entry != .assistant) continue;
        for (entry.assistant.tools.items) |t| {
            if (t.id.len == 0 or t.status == .pending) continue;
            total_tool_results += 1;
        }
    }
    var tool_index: usize = 0;
    for (self.entries.items) |entry| {
        switch (entry) {
            .user => |m| try msgs.append(a, .{ .role = "user", .content = m.content.items }),
            .summary => |t| {
                const text = try std.fmt.allocPrint(a, "Summary of earlier conversation (older messages were compacted to save context):\n{s}", .{t});
                try msgs.append(a, .{ .role = "system", .content = text });
            },
            .assistant => |m| {
                var calls: std.ArrayList(provider.ToolCall) = .empty;
                for (m.tools.items) |t| {
                    if (t.id.len == 0 or t.status == .pending) continue;
                    try calls.append(a, .{ .id = t.id, .name = t.name, .arguments = t.args });
                }
                if (calls.items.len > 0) {
                    try msgs.append(a, .{
                        .role = "assistant",
                        .content = m.content.items,
                        .tool_calls = calls.items,
                    });
                    for (m.tools.items) |t| {
                        if (t.id.len == 0 or t.status == .pending) continue;
                        const clean = try sanitizeToolOutput(a, t.output);
                        const keep_intact = tool_index + prune_keep_tool_pairs >= total_tool_results;
                        const content = if (!keep_intact and isLargeToolOutput(clean))
                            try makeToolStub(a, t.name, t.args, clean, t.status)
                        else
                            clean;
                        tool_index += 1;
                        try msgs.append(a, .{
                            .role = "tool",
                            .content = content,
                            .tool_call_id = t.id,
                        });
                    }
                } else if (m.content.items.len > 0) {
                    try msgs.append(a, .{ .role = "assistant", .content = m.content.items });
                }
            },
            else => {},
        }
    }

    // Pinned state is outside chat history and injected immediately before the
    // latest user message so the static prefix stays immutable across turns.
    if (!self.pinned.isEmpty()) {
        const block = try self.pinned.render(a);
        var insert_at: ?usize = null;
        var i = msgs.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, msgs.items[i].role, "user")) {
                insert_at = i;
                break;
            }
        }
        if (insert_at) |pos| {
            try msgs.insert(a, pos, .{ .role = "system", .content = block });
        } else {
            try msgs.append(a, .{ .role = "system", .content = block });
        }
    }

    if (try buildSkillsContext(self, a)) |block| {
        var insert_at: ?usize = null;
        var i = msgs.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, msgs.items[i].role, "user")) {
                insert_at = i;
                break;
            }
        }
        if (insert_at) |pos| {
            try msgs.insert(a, pos, .{ .role = "system", .content = block });
        } else {
            try msgs.append(a, .{ .role = "system", .content = block });
        }
    }
    return msgs.items;
}

fn latestUserContent(self: *const App) ?[]const u8 {
    var i = self.entries.items.len;
    while (i > 0) {
        i -= 1;
        switch (self.entries.items[i]) {
            .user => |m| return m.content.items,
            else => {},
        }
    }
    return null;
}

/// Extract `@skill:<name>` names from the latest user message (deduplicated).
fn collectLinkedSkillNames(a: std.mem.Allocator, text: []const u8) ![][]const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    const prefix = "@skill:";
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, text, pos, prefix)) |idx| {
        var end = idx + prefix.len;
        while (end < text.len and (std.ascii.isAlphanumeric(text[end]) or text[end] == '-' or text[end] == '_')) end += 1;
        const name = text[idx + prefix.len .. end];
        pos = @max(end, idx + prefix.len);
        if (!skills.isValidName(name)) continue;
        var dup = false;
        for (names.items) |seen| {
            if (std.mem.eql(u8, seen, name)) {
                dup = true;
                break;
            }
        }
        if (!dup) try names.append(a, name);
    }
    return names.toOwnedSlice(a);
}

fn buildSkillsContext(self: *const App, a: std.mem.Allocator) !?[]u8 {
    const linked = if (latestUserContent(self)) |text|
        try collectLinkedSkillNames(a, text)
    else
        &.{};

    // `loadAll` returns an empty static slice when no skills are installed.
    const installed = skills.loadAll(self.io, a, self.skills_dir) catch &.{};
    if (installed.len == 0 and linked.len == 0) return null;

    var aw: std.Io.Writer.Allocating = .init(a);
    errdefer aw.deinit();
    const w = &aw.writer;

    if (installed.len > 0) {
        try w.writeAll("Available skills (use the skill tool by name to load one when relevant):\n");
        for (installed) |s| {
            try w.print("- {s}: {s}\n", .{ s.name, s.description });
        }
    }
    if (linked.len > 0) {
        try w.writeAll("The user linked these skills to their message; follow their instructions for this task:\n\n");
        for (linked) |name| {
            if (skills.readSkill(self.io, a, self.skills_dir, name) catch null) |instructions| {
                try w.writeAll(instructions);
                try w.writeAll("\n");
            } else {
                try w.print("Linked skill \"{s}\" is not installed. Use the skill tool or /skill-install to find or add skills.\n", .{name});
            }
        }
    }
    return try aw.toOwnedSlice();
}

/// Append a fresh assistant placeholder and start a streaming request for the
/// current transcript. Used for a new user message and after tool results.
fn startChatRequest(self: *App, loop: anytype) void {
    if (self.streaming) return;
    if (!self.config.isConnected()) {
        addError(self, "Not connected. Run /connect to add a provider.");
        return;
    }
    if (self.config.model.len == 0) {
        addError(self, "No model selected. Run /models to choose one.");
        return;
    }

    var arena = std.heap.ArenaAllocator.init(self.gpa);
    defer arena.deinit();
    const history = buildHistory(self, arena.allocator()) catch {
        addError(self, "Out of memory");
        return;
    };

    // Context compaction: when estimated tokens exceed the soft limit, fold
    // older turns into a structured summary before sending the request.
    if (self.just_compacted) {
        self.just_compacted = false;
    } else if (effectiveSoftLimit(self)) |soft_limit| {
        var used = historyTokens(history);
        if (!self.tools_unavailable) used += estimateTextTokens(tools_mod.declarations_json.len);
        if (used > soft_limit and beginCompaction(self, soft_limit, loop)) return;
    }

    const now = self.now_ms;
    var asst: Msg = .{ .streaming = true, .started_ms = now };
    self.entries.append(self.gpa, .{ .assistant = asst }) catch {
        asst.deinit(self.gpa);
        addError(self, "Out of memory");
        return;
    };
    self.follow = true;

    if (self.chat_future) |*f| {
        _ = f.cancel(self.io);
        self.chat_future = null;
    }
    self.chat_stop.store(false, .release);

    const job = agent.makeChatJob(
        self.gpa,
        self.config.base_url,
        self.config.api_key,
        self.config.model,
        history,
        self.config.strength,
        &self.chat_stop,
    ) catch {
        removeLastEntry(self);
        addError(self, "Out of memory");
        return;
    };
    self.chat_future = agent.spawnChat(self.io, loop, job) catch {
        job.deinit();
        removeLastEntry(self);
        addError(self, "Could not start the request.");
        return;
    };
    self.streaming = true;
    self.stop_requested_ms = 0;
    saveSession(self);
}

fn requestStop(self: *App) void {
    if (!self.streaming) return;
    if (self.demo) {
        self.demo_ev = null;
        finalizeStream(self);
        return;
    }
    self.chat_stop.store(true, .release);
    self.stop_requested_ms = self.now_ms;
}

fn awaitChatFuture(self: *App) void {
    if (self.chat_future) |*f| {
        _ = f.await(self.io);
        self.chat_future = null;
    }
}

fn applyUsage(self: *App, u: provider.Usage) void {
    var total = u.total_tokens;
    if (total == null) {
        if (u.prompt_tokens != null and u.completion_tokens != null) total = u.prompt_tokens.? + u.completion_tokens.?;
    }
    if (total) |t| self.context_tokens = t;
}

fn finalizeStream(self: *App) void {
    self.streaming = false;
    self.stop_requested_ms = 0;
    if (self.entries.items.len > 0) {
        const last = &self.entries.items[self.entries.items.len - 1];
        if (last.* == .assistant) {
            const msg = &last.assistant;
            if (msg.streaming) {
                msg.streaming = false;
                if (msg.first_token_ms != null) {
                    msg.took_secs = @as(f64, @floatFromInt(self.now_ms - msg.started_ms)) / 1000.0;
                }
                if (msg.content.items.len == 0 and msg.tools.items.len == 0 and msg.reasoning.items.len == 0) {
                    msg.deinit(self.gpa);
                    _ = self.entries.pop();
                } else if (msg.thought_secs == null and msg.reasoning.items.len > 0) {
                    msg.thought_secs = @as(f64, @floatFromInt(self.now_ms - msg.started_ms)) / 1000.0;
                }
            }
        }
    }
    saveSession(self);
}

fn replacePinnedField(gpa: std.mem.Allocator, slot: *[]u8, value: []const u8) !void {
    if (value.len == 0) {
        if (slot.*.len > 0) gpa.free(slot.*);
        slot.* = &.{};
        return;
    }
    const dup = try gpa.dupe(u8, value);
    if (slot.*.len > 0) gpa.free(slot.*);
    slot.* = dup;
}

fn stateValueText(a: std.mem.Allocator, v: std.json.Value) ![]const u8 {
    switch (v) {
        .string => |str| return str,
        .null => return "",
        .array => |arr| {
            var out: std.ArrayList(u8) = .empty;
            for (arr.items, 0..) |item, i| {
                if (item != .string) return error.InvalidStateValue;
                if (i > 0) try out.append(a, '\n');
                try out.appendSlice(a, item.string);
            }
            return out.toOwnedSlice(a) catch return error.OutOfMemory;
        },
        else => return error.InvalidStateValue,
    }
}

fn prepareStateField(a: std.mem.Allocator, obj: std.json.ObjectMap, key: []const u8) !?[]const u8 {
    const v = obj.get(key) orelse return null;
    return try stateValueText(a, v);
}

const StateUpdateResult = struct {
    output: []u8,
    ok: bool,
};

fn stateError(self: *App, msg: []const u8) StateUpdateResult {
    const dup = self.gpa.dupe(u8, msg) catch return .{ .output = &.{}, .ok = false };
    return .{ .output = dup, .ok = false };
}

/// Apply an `update_state` tool call to the in-memory pinned state.
fn updatePinnedFromArgs(self: *App, args: []const u8) StateUpdateResult {
    var arena = std.heap.ArenaAllocator.init(self.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var parsed = std.json.parseFromSlice(std.json.Value, a, args, .{}) catch
        return stateError(self, "Error: invalid JSON arguments for update_state");
    defer parsed.deinit();
    if (parsed.value != .object) return stateError(self, "Error: update_state arguments must be a JSON object");
    const obj = parsed.value.object;

    const goal = prepareStateField(a, obj, "goal") catch return stateError(self, "Error: update_state fields must be strings or arrays of strings");
    const files = prepareStateField(a, obj, "files_modified") catch return stateError(self, "Error: update_state fields must be strings or arrays of strings");
    const decisions = prepareStateField(a, obj, "decisions") catch return stateError(self, "Error: update_state fields must be strings or arrays of strings");
    const pending = prepareStateField(a, obj, "pending_steps") catch return stateError(self, "Error: update_state fields must be strings or arrays of strings");

    if (goal) |v| replacePinnedField(self.gpa, &self.pinned.goal, v) catch return stateError(self, "Error: out of memory");
    if (files) |v| replacePinnedField(self.gpa, &self.pinned.files_modified, v) catch return stateError(self, "Error: out of memory");
    if (decisions) |v| replacePinnedField(self.gpa, &self.pinned.decisions, v) catch return stateError(self, "Error: out of memory");
    if (pending) |v| replacePinnedField(self.gpa, &self.pinned.pending_steps, v) catch return stateError(self, "Error: out of memory");
    const out = self.gpa.dupe(u8, "Pinned state updated.") catch return stateError(self, "Error: out of memory");
    return .{ .output = out, .ok = true };
}

/// Move tool calls from a completed stream into pending tool blocks on the
/// last assistant message so each can be approved before running.
fn attachPendingToolCalls(self: *App, calls: []const provider.ToolCall) void {
    if (calls.len == 0 or self.entries.items.len == 0) return;
    const last = &self.entries.items[self.entries.items.len - 1];
    if (last.* != .assistant) return;
    for (calls) |c| {
        if (std.mem.eql(u8, c.name, "update_state")) {
            const res = updatePinnedFromArgs(self, c.arguments);
            const blk = makeToolBlock(self.gpa, c.id, c.name, c.arguments, res.output, if (res.ok) .done else .failed) catch {
                if (res.output.len > 0) self.gpa.free(res.output);
                return;
            };
            if (res.output.len > 0) self.gpa.free(res.output);
            last.assistant.tools.append(self.gpa, blk) catch {
                var b = blk;
                b.deinit(self.gpa);
                return;
            };
            continue;
        }
        const blk = makeToolBlock(self.gpa, c.id, c.name, c.arguments, "Waiting for approval…", .pending) catch return;
        last.assistant.tools.append(self.gpa, blk) catch {
            var b = blk;
            b.deinit(self.gpa);
            return;
        };
    }
}

/// Find the first tool block still waiting for approval in the last assistant
/// message, if any.
fn firstPendingTool(self: *App) ?struct { entry: usize, tool: usize } {
    var ei = self.entries.items.len;
    while (ei > 0) {
        ei -= 1;
        const entry = &self.entries.items[ei];
        if (entry.* != .assistant) continue;
        for (entry.assistant.tools.items, 0..) |t, ti| {
            if (t.status == .pending) return .{ .entry = ei, .tool = ti };
        }
        return null;
    }
    return null;
}

fn freeFolderList(gpa: std.mem.Allocator, list: *std.ArrayList([]u8)) void {
    for (list.items) |f| gpa.free(f);
    list.deinit(gpa);
    list.* = .empty;
}

fn clearFolderLists(self: *App) void {
    freeFolderList(self.gpa, &self.allowed_folders);
    freeFolderList(self.gpa, &self.once_folders);
}

fn appendFolderUnique(list: *std.ArrayList([]u8), gpa: std.mem.Allocator, folder: []u8) !void {
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing, folder)) {
            gpa.free(folder);
            return;
        }
    }
    list.append(gpa, folder) catch {
        gpa.free(folder);
        return error.OutOfMemory;
    };
}

fn folderCovers(folder: []const u8, path: []const u8) bool {
    if (std.mem.eql(u8, folder, path)) return true;
    if (std.mem.eql(u8, folder, "/")) return path.len > 0 and path[0] == '/';
    return path.len > folder.len and std.mem.startsWith(u8, path, folder) and path[folder.len] == '/';
}

fn folderListCovers(list: []const []u8, path: []const u8) bool {
    for (list) |folder| {
        if (folderCovers(folder, path)) return true;
    }
    return false;
}

/// Resolve symlinks in an absolute path, keeping the non-existent suffix so
/// writes to new files still map to their real parent folder.
fn canonicalizeAbsolute(self: *App, abs: []const u8) ![]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (Io.Dir.realPathFileAbsolute(self.io, abs, &buf)) |n| {
        return self.gpa.dupe(u8, buf[0..n]);
    } else |_| {}
    const parent = std.fs.path.dirname(abs) orelse return self.gpa.dupe(u8, abs);
    if (std.mem.eql(u8, parent, abs)) return self.gpa.dupe(u8, abs);
    const base = std.fs.path.basename(abs);
    const canon_parent = try canonicalizeAbsolute(self, parent);
    defer self.gpa.free(canon_parent);
    return std.fs.path.join(self.gpa, &.{ canon_parent, base });
}

fn expandHomePath(self: *App, raw: []const u8) ![]u8 {
    if (self.env.get("HOME")) |home| {
        if (home.len > 0) {
            if (std.mem.eql(u8, raw, "~")) return self.gpa.dupe(u8, home);
            if (std.mem.startsWith(u8, raw, "~/")) return std.fs.path.join(self.gpa, &.{ home, raw[2..] });
            if (std.mem.eql(u8, raw, "$HOME")) return self.gpa.dupe(u8, home);
            if (std.mem.startsWith(u8, raw, "$HOME/")) return std.fs.path.join(self.gpa, &.{ home, raw[6..] });
            if (std.mem.eql(u8, raw, "${HOME}")) return self.gpa.dupe(u8, home);
            if (std.mem.startsWith(u8, raw, "${HOME}/")) return std.fs.path.join(self.gpa, &.{ home, raw[8..] });
        }
    }
    return self.gpa.dupe(u8, raw);
}

fn isHarmlessDevicePath(path: []const u8) bool {
    const names = [_][]const u8{
        "/dev/null",   "/dev/zero", "/dev/stdin",  "/dev/stdout",
        "/dev/stderr", "/dev/tty",  "/dev/random", "/dev/urandom",
    };
    for (names) |n| {
        if (std.mem.eql(u8, path, n)) return true;
    }
    return std.mem.startsWith(u8, path, "/dev/fd/");
}

fn addOutsideFolderForResolved(self: *App, out: *std.ArrayList([]u8), canonical: []const u8, as_file: bool) !void {
    if (isHarmlessDevicePath(canonical)) return;
    const cwd_abs = try std.fs.path.resolve(self.gpa, &.{self.cwd});
    defer self.gpa.free(cwd_abs);
    if (folderCovers(cwd_abs, canonical)) return;
    var folder: []const u8 = canonical;
    if (as_file) {
        var is_dir = false;
        if (Io.Dir.cwd().statFile(self.io, canonical, .{})) |st| {
            if (st.kind == .directory) is_dir = true;
        } else |_| {}
        if (!is_dir) folder = std.fs.path.dirname(canonical) orelse "/";
    }
    const dup = try self.gpa.dupe(u8, folder);
    try appendFolderUnique(out, self.gpa, dup);
}

fn addRequestedFolder(self: *App, out: *std.ArrayList([]u8), raw: []const u8) !void {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return;
    const expanded = try expandHomePath(self, trimmed);
    defer self.gpa.free(expanded);
    const abs = try std.fs.path.resolve(self.gpa, &.{ self.cwd, expanded });
    defer self.gpa.free(abs);
    const canonical = try canonicalizeAbsolute(self, abs);
    defer self.gpa.free(canonical);
    const cwd_abs = try std.fs.path.resolve(self.gpa, &.{self.cwd});
    defer self.gpa.free(cwd_abs);
    if (folderCovers(cwd_abs, canonical)) return;
    try appendFolderUnique(out, self.gpa, try self.gpa.dupe(u8, canonical));
}

fn addOutsideFolderForPath(self: *App, out: *std.ArrayList([]u8), raw: []const u8, as_file: bool) !void {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return;
    const expanded = try expandHomePath(self, trimmed);
    defer self.gpa.free(expanded);
    const abs = try std.fs.path.resolve(self.gpa, &.{ self.cwd, expanded });
    defer self.gpa.free(abs);
    const canonical = try canonicalizeAbsolute(self, abs);
    defer self.gpa.free(canonical);
    try addOutsideFolderForResolved(self, out, canonical, as_file);
}

fn isTextPathBoundary(c: u8) bool {
    return switch (c) {
        ' ', '\t', '\n', '\r', '"', '\'', '`', ';', '|', '&', '<', '>', '(', ')', '{', '}', '[', ']', ',', '=', ':' => true,
        else => false,
    };
}

fn textPathStartsAt(text: []const u8, i: usize, code_mode: bool) bool {
    const c = text[i];
    if (c == '/') {
        if (i >= 1 and text[i - 1] == ':') return false;
        if (i + 1 < text.len) {
            const next = text[i + 1];
            if (next == '/') return false;
            if (code_mode and next == '*') return false;
        }
        return true;
    }
    if (c == '~') {
        if (i + 1 >= text.len or text[i + 1] == '/' or isTextPathBoundary(text[i + 1])) return true;
        return false;
    }
    if (c == '$') {
        if (std.mem.startsWith(u8, text[i..], "$HOME")) {
            const j = i + 5;
            if (j >= text.len or text[j] == '/' or isTextPathBoundary(text[j])) return true;
        }
        if (std.mem.startsWith(u8, text[i..], "${HOME}")) {
            const j = i + 7;
            if (j >= text.len or text[j] == '/' or isTextPathBoundary(text[j])) return true;
        }
        return false;
    }
    if (c == '.' and i + 1 < text.len and text[i + 1] == '.') {
        if (i + 2 >= text.len or text[i + 2] == '/' or isTextPathBoundary(text[i + 2])) return true;
        return false;
    }
    return false;
}

/// Scan shell commands and Code Mode snippets for paths outside the project.
fn collectTextPaths(self: *App, text: []const u8, out: *std.ArrayList([]u8), code_mode: bool) !void {
    var i: usize = 0;
    while (i < text.len) {
        const prev_ok = i == 0 or isTextPathBoundary(text[i - 1]);
        if (prev_ok and textPathStartsAt(text, i, code_mode)) {
            var end = i;
            while (end < text.len and !isTextPathBoundary(text[end])) end += 1;
            if (end > i) {
                const raw = text[i..end];
                const as_file = raw[raw.len - 1] != '/';
                const expanded = try expandHomePath(self, raw);
                defer self.gpa.free(expanded);
                const abs = try std.fs.path.resolve(self.gpa, &.{ self.cwd, expanded });
                defer self.gpa.free(abs);
                const canonical = try canonicalizeAbsolute(self, abs);
                defer self.gpa.free(canonical);
                try addOutsideFolderForResolved(self, out, canonical, as_file);
                i = end;
                continue;
            }
        }
        i += 1;
    }
}

/// Collect the folders a tool wants to access. Returns true when the model
/// explicitly called the `permissions` tool.
fn collectToolFolders(self: *App, name: []const u8, args: []const u8, out: *std.ArrayList([]u8)) !bool {
    var parsed = std.json.parseFromSlice(std.json.Value, self.gpa, args, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const obj = parsed.value.object;

    if (std.mem.eql(u8, name, "permissions")) {
        if (obj.get("folders")) |fv| {
            if (fv == .array) {
                for (fv.array.items) |item| {
                    if (item == .string) try addRequestedFolder(self, out, item.string);
                }
            }
        }
        if (jsonStrField(obj, "folder") orelse jsonStrField(obj, "path")) |p| {
            try addRequestedFolder(self, out, p);
        }
        return true;
    }
    if (std.mem.eql(u8, name, "read_file") or std.mem.eql(u8, name, "write_file")) {
        if (jsonStrField(obj, "path")) |p| try addOutsideFolderForPath(self, out, p, true);
    } else if (std.mem.eql(u8, name, "list_dir") or std.mem.eql(u8, name, "make_dir")) {
        if (jsonStrField(obj, "path")) |p| try addOutsideFolderForPath(self, out, p, false);
    } else if (std.mem.eql(u8, name, "glob") or std.mem.eql(u8, name, "grep")) {
        const p = jsonStrField(obj, "path") orelse ".";
        try addOutsideFolderForPath(self, out, p, false);
    } else if (std.mem.eql(u8, name, "move_file")) {
        const from = jsonStrField(obj, "from") orelse jsonStrField(obj, "source") orelse jsonStrField(obj, "src");
        const to = jsonStrField(obj, "to") orelse jsonStrField(obj, "destination") orelse jsonStrField(obj, "dest");
        if (from) |p| try addOutsideFolderForPath(self, out, p, true);
        if (to) |p| try addOutsideFolderForPath(self, out, p, true);
    } else if (std.mem.eql(u8, name, "shell") or std.mem.eql(u8, name, "bash")) {
        if (jsonStrField(obj, "command")) |cmd| try collectTextPaths(self, cmd, out, false);
    } else if (std.mem.eql(u8, name, "execute")) {
        if (jsonStrField(obj, "code")) |code| try collectTextPaths(self, code, out, true);
    }
    return false;
}

fn extractReason(gpa: std.mem.Allocator, args: []const u8) ?[]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, args, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const raw = jsonStrField(parsed.value.object, "reason") orelse return null;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    return gpa.dupe(u8, trimmed) catch null;
}

fn grantFolders(self: *App, list: *std.ArrayList([]u8), folders: []const []u8) void {
    for (folders) |folder| {
        const dup = self.gpa.dupe(u8, folder) catch continue;
        appendFolderUnique(list, self.gpa, dup) catch {};
    }
}

fn consumeOnceForTool(self: *App, name: []const u8, args: []const u8) void {
    if (std.mem.eql(u8, name, "permissions")) return;
    var required: std.ArrayList([]u8) = .empty;
    defer freeFolderList(self.gpa, &required);
    _ = collectToolFolders(self, name, args, &required) catch return;
    for (required.items) |req| {
        var i: usize = 0;
        while (i < self.once_folders.items.len) {
            if (folderCovers(self.once_folders.items[i], req)) {
                const removed = self.once_folders.orderedRemove(i);
                self.gpa.free(removed);
            } else {
                i += 1;
            }
        }
    }
}

fn permissionAlreadyText(gpa: std.mem.Allocator, folders: []const []u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w = &aw.writer;
    if (folders.len == 0) {
        try w.writeAll("Folder access is already allowed.");
        return aw.toOwnedSlice();
    }
    try w.writeAll("Folder access is already allowed for: ");
    for (folders, 0..) |folder, i| {
        if (i > 0) try w.writeAll(", ");
        try w.writeAll(folder);
    }
    return aw.toOwnedSlice();
}

fn isMutatingTool(name: []const u8) bool {
    return std.mem.eql(u8, name, "write_file") or std.mem.eql(u8, name, "move_file") or
        std.mem.eql(u8, name, "make_dir") or std.mem.eql(u8, name, "shell") or
        std.mem.eql(u8, name, "bash") or std.mem.eql(u8, name, "execute");
}

fn isSafeReadTool(name: []const u8) bool {
    return std.mem.eql(u8, name, "read_file") or std.mem.eql(u8, name, "list_dir") or
        std.mem.eql(u8, name, "glob") or std.mem.eql(u8, name, "grep") or
        std.mem.eql(u8, name, "webfetch") or std.mem.eql(u8, name, "skill");
}

fn denyPendingWith(self: *App, entry: usize, tool: usize, text: []const u8, status: ToolStatus, loop: anytype) void {
    const owned = self.gpa.dupe(u8, text) catch return;
    completePendingTool(self, entry, tool, owned, status, loop);
}

fn questionSetupActive(self: *App, q: *QuestionState) void {
    const item = q.current();
    q.selected = 0;
    q.checks.clearRetainingCapacity();
    for (item.options.items) |_| {
        q.checks.append(self.gpa, false) catch {};
    }
    q.custom.clear();
    if (q.custom_answer) |a| {
        self.gpa.free(a);
        q.custom_answer = null;
    }
    q.typing = item.options.items.len == 0 and item.required;
}

fn openApproval(self: *App, entry: usize, tool: usize, loop: anytype) void {
    if (entry >= self.entries.items.len) return;
    const ent = &self.entries.items[entry];
    if (ent.* != .assistant or tool >= ent.assistant.tools.items.len) return;
    const blk = ent.assistant.tools.items[tool];
    const name = self.gpa.dupe(u8, blk.name) catch return;
    errdefer self.gpa.free(name);
    const args = self.gpa.dupe(u8, blk.args) catch return;
    errdefer self.gpa.free(args);

    if (std.mem.eql(u8, name, "ask_user")) {
        // The question popup itself is the interaction; no generic approval.
        var parsed = tools_mod.parseAskUser(self.gpa, args) catch {
            self.gpa.free(name);
            self.gpa.free(args);
            executeResolvedTool(self, entry, tool, true, false, loop);
            return;
        };
        self.gpa.free(name);
        self.gpa.free(args);
        var state: QuestionState = .{
            .entry = entry,
            .tool = tool,
            .args = parsed,
        };
        parsed.questions = .empty;
        errdefer state.deinit(self.gpa);
        questionSetupActive(self, &state);
        closePopup(self);
        clearSelection(self);
        self.popup = .{ .question = state };
        return;
    }

    if (std.mem.eql(u8, name, "propose_plan")) {
        var parsed = tools_mod.parseProposePlan(self.gpa, args) catch {
            self.gpa.free(name);
            self.gpa.free(args);
            executeResolvedTool(self, entry, tool, true, false, loop);
            return;
        };
        defer parsed.deinit(self.gpa);
        if (self.policy == .deny_all) {
            self.gpa.free(name);
            self.gpa.free(args);
            denyPendingWith(self, entry, tool, "Blocked by deny-all policy; the tool was not executed.", .denied, loop);
            return;
        }
        if (self.policy == .skip_all) {
            self.plan_mode = false;
            const text = self.gpa.dupe(u8, "Plan approved. Edit tools are now allowed.") catch {
                self.gpa.free(name);
                self.gpa.free(args);
                return;
            };
            self.gpa.free(name);
            self.gpa.free(args);
            completePendingTool(self, entry, tool, text, .done, loop);
            return;
        }
        const plan_text = self.gpa.dupe(u8, parsed.plan) catch {
            self.gpa.free(name);
            self.gpa.free(args);
            return;
        };
        closePopup(self);
        clearSelection(self);
        self.popup = .{ .approval = .{
            .entry = entry,
            .tool = tool,
            .name = name,
            .args = args,
            .is_plan = true,
            .plan_text = plan_text,
        } };
        return;
    }

    var all_folders: std.ArrayList([]u8) = .empty;
    defer freeFolderList(self.gpa, &all_folders);
    const explicit = collectToolFolders(self, name, args, &all_folders) catch false;

    if (explicit and all_folders.items.len == 0) {
        // Invalid permissions call: let the tool report the validation error.
        self.gpa.free(name);
        self.gpa.free(args);
        executeResolvedTool(self, entry, tool, true, false, loop);
        return;
    }

    if (self.plan_mode and isMutatingTool(name)) {
        self.gpa.free(name);
        self.gpa.free(args);
        denyPendingWith(self, entry, tool, "Blocked by plan mode: approve a plan with propose_plan, or turn plan mode off with /plan.", .denied, loop);
        return;
    }

    if (self.policy == .deny_all) {
        self.gpa.free(name);
        self.gpa.free(args);
        denyPendingWith(self, entry, tool, "Blocked by deny-all policy; the tool was not executed.", .denied, loop);
        return;
    }

    if (self.policy == .skip_all) {
        if (explicit) {
            grantFolders(self, &self.allowed_folders, all_folders.items);
            const text = permissionGrantText(self.gpa, all_folders.items, true) catch {
                self.gpa.free(name);
                self.gpa.free(args);
                return;
            };
            self.gpa.free(name);
            self.gpa.free(args);
            completePendingTool(self, entry, tool, text, .done, loop);
            return;
        }
        self.gpa.free(name);
        self.gpa.free(args);
        executeResolvedTool(self, entry, tool, true, false, loop);
        return;
    }

    var needed: std.ArrayList([]u8) = .empty;
    defer freeFolderList(self.gpa, &needed);
    for (all_folders.items) |folder| {
        const covered = folderListCovers(self.allowed_folders.items, folder) or
            folderListCovers(self.once_folders.items, folder);
        if (covered) continue;
        const dup = self.gpa.dupe(u8, folder) catch return;
        needed.append(self.gpa, dup) catch {
            self.gpa.free(dup);
            return;
        };
    }

    if (self.policy == .read_only) {
        const safe = isSafeReadTool(name);
        if (!explicit and !safe) {
            self.gpa.free(name);
            self.gpa.free(args);
            denyPendingWith(self, entry, tool, "Blocked by read-only policy; the tool was not executed.", .denied, loop);
            return;
        }
        if (safe and (all_folders.items.len == 0 or needed.items.len == 0)) {
            self.gpa.free(name);
            self.gpa.free(args);
            executeResolvedTool(self, entry, tool, true, true, loop);
            return;
        }
    }

    if (explicit and needed.items.len == 0) {
        self.gpa.free(name);
        self.gpa.free(args);
        const text = permissionAlreadyText(self.gpa, all_folders.items) catch return;
        completePendingTool(self, entry, tool, text, .done, loop);
        return;
    }

    // In-project tool calls run automatically under every policy. Only access
    // to folders outside the project needs a permission prompt (except skip-all,
    // which already returned above).
    if (needed.items.len == 0) {
        self.gpa.free(name);
        self.gpa.free(args);
        executeResolvedTool(self, entry, tool, true, true, loop);
        return;
    }

    const reason = extractReason(self.gpa, args);
    var state: PermissionsState = .{
        .entry = entry,
        .tool = tool,
        .name = name,
        .args = args,
        .reason = reason,
        .explicit = explicit,
    };
    for (needed.items) |folder| {
        const dup = self.gpa.dupe(u8, folder) catch {
            state.deinit(self.gpa);
            return;
        };
        state.folders.append(self.gpa, dup) catch {
            self.gpa.free(dup);
            state.deinit(self.gpa);
            return;
        };
    }
    closePopup(self);
    clearSelection(self);
    self.popup = .{ .permissions = state };
}

fn setToolResult(self: *App, blk: *ToolBlock, text: []const u8, status: ToolStatus) void {
    const dup = self.gpa.dupe(u8, text) catch return;
    self.gpa.free(blk.output);
    blk.output = dup;
    blk.status = status;
}

fn advanceAfterTool(self: *App, loop: anytype) void {
    if (firstPendingTool(self)) |loc| {
        openApproval(self, loc.entry, loc.tool, loop);
    } else if (!self.streaming) {
        continueAfterTools(self, loop);
    }
}

fn completePendingTool(self: *App, entry: usize, tool: usize, output: []u8, status: ToolStatus, loop: anytype) void {
    if (entry >= self.entries.items.len) {
        self.gpa.free(output);
        return;
    }
    const ent = &self.entries.items[entry];
    if (ent.* != .assistant or tool >= ent.assistant.tools.items.len) {
        self.gpa.free(output);
        return;
    }
    const blk = &ent.assistant.tools.items[tool];
    if (blk.status != .pending) {
        self.gpa.free(output);
        return;
    }
    self.gpa.free(blk.output);
    blk.output = output;
    blk.status = status;
    saveSession(self);
    advanceAfterTool(self, loop);
}

fn executeBlock(self: *App, entry: usize, tool: usize, allow: bool, consume_once: bool) void {
    if (entry >= self.entries.items.len) return;
    const ent = &self.entries.items[entry];
    if (ent.* != .assistant or tool >= ent.assistant.tools.items.len) return;
    const blk = &ent.assistant.tools.items[tool];
    const name = self.gpa.dupe(u8, blk.name) catch return;
    defer self.gpa.free(name);
    const args = self.gpa.dupe(u8, blk.args) catch return;
    defer self.gpa.free(args);

    if (blk.status == .pending) {
        if (allow and !self.demo) {
            if (consume_once) consumeOnceForTool(self, name, args);
            const started_ms = nowMs(self.io);
            const res = tools_mod.executeWithEnvAndSkills(self.gpa, self.io, self.env, self.cwd, self.skills_dir, name, args);
            const elapsed = nowMs(self.io) - started_ms;
            blk.elapsed_ms = if (elapsed > 0) elapsed else 0;
            const sanitized = sanitizeToolOutput(self.gpa, res.output) catch null;
            self.gpa.free(blk.output);
            if (sanitized) |clean| {
                self.gpa.free(res.output);
                blk.output = clean;
            } else {
                blk.output = res.output;
            }
            blk.status = if (res.ok) .done else .failed;
        } else {
            setToolResult(self, blk, "Denied by the user; the tool was not executed.", .denied);
        }
        saveSession(self);
    }
}

fn executeResolvedTool(self: *App, entry: usize, tool: usize, allow: bool, consume_once: bool, loop: anytype) void {
    executeBlock(self, entry, tool, allow, consume_once);
    advanceAfterTool(self, loop);
}

/// Execute (or deny) the tool in the open approval popup, then move on to the
/// next pending tool or send the results back to the model.
fn resolveApproval(self: *App, allow: bool, loop: anytype) bool {
    if (self.popup == null or self.popup.? != .approval) return false;
    const a = self.popup.?.approval;
    const entry = a.entry;
    const tool = a.tool;
    const is_plan = a.is_plan;
    closePopup(self);
    if (is_plan) {
        if (allow) {
            self.plan_mode = false;
            const text = self.gpa.dupe(u8, "Plan approved. Edit tools are now allowed.") catch return true;
            completePendingTool(self, entry, tool, text, .done, loop);
        } else {
            const text = self.gpa.dupe(u8, "Plan not approved. Plan mode remains on; keep planning and propose a revised plan.") catch return true;
            completePendingTool(self, entry, tool, text, .denied, loop);
        }
        return true;
    }
    executeResolvedTool(self, entry, tool, allow, true, loop);
    return true;
}

fn permissionGrantText(gpa: std.mem.Allocator, folders: []const []u8, always: bool) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w = &aw.writer;
    if (folders.len == 0) {
        try w.writeAll("No folder was granted.");
        return aw.toOwnedSlice();
    }
    if (always) {
        try w.writeAll("Folder access allowed for this conversation: ");
    } else {
        try w.writeAll("Folder access allowed once for: ");
    }
    for (folders, 0..) |folder, i| {
        if (i > 0) try w.writeAll(", ");
        try w.writeAll(folder);
    }
    if (!always) try w.writeAll(". The next file tool using this folder will be allowed once.");
    return aw.toOwnedSlice();
}

const permission_options = [_][]const u8{
    "Allow Once",
    "Allow Always (for this conversation only)",
    "Deny",
};

fn permissionChoiceAt(selected: usize) PermissionChoice {
    return switch (selected) {
        0 => .allow_once,
        1 => .allow_always,
        else => .deny,
    };
}

fn resolvePermissions(self: *App, choice: PermissionChoice, loop: anytype) bool {
    if (self.popup == null or self.popup.? != .permissions) return false;
    const p = self.popup.?.permissions;
    const entry = p.entry;
    const tool = p.tool;
    const explicit = p.explicit;
    const allow = choice != .deny;

    if (explicit) {
        if (allow) {
            switch (choice) {
                .allow_once => grantFolders(self, &self.once_folders, p.folders.items),
                .allow_always => grantFolders(self, &self.allowed_folders, p.folders.items),
                .deny => unreachable,
            }
            const text = permissionGrantText(self.gpa, p.folders.items, choice == .allow_always) catch {
                closePopup(self);
                executeResolvedTool(self, entry, tool, false, false, loop);
                return true;
            };
            closePopup(self);
            completePendingTool(self, entry, tool, text, .done, loop);
            return true;
        }
        closePopup(self);
        executeResolvedTool(self, entry, tool, false, false, loop);
        return true;
    }

    if (choice == .allow_always) grantFolders(self, &self.allowed_folders, p.folders.items);
    closePopup(self);
    executeResolvedTool(self, entry, tool, allow, true, loop);
    return true;
}

fn permissionsKey(self: *App, p: *PermissionsState, key: vaxis.Key, loop: anytype) void {
    const count = permission_options.len;
    if (key.matches(vaxis.Key.up, .{})) {
        p.selected = if (p.selected == 0) count - 1 else p.selected - 1;
        return;
    }
    if (key.matches(vaxis.Key.down, .{})) {
        p.selected = (p.selected + 1) % count;
        return;
    }
    if (isEnter(key, false)) {
        _ = resolvePermissions(self, permissionChoiceAt(p.selected), loop);
        return;
    }
    if (key.matches('1', .{})) {
        _ = resolvePermissions(self, .allow_once, loop);
    } else if (key.matches('2', .{})) {
        _ = resolvePermissions(self, .allow_always, loop);
    } else if (key.matches('3', .{}) or key.matches('n', .{}) or key.matches('N', .{})) {
        _ = resolvePermissions(self, .deny, loop);
    }
}

fn questionRows(q: *const QuestionState) usize {
    const item = q.currentConst();
    return item.options.items.len + 1 + (if (item.required) @as(usize, 0) else 1);
}

fn questionSummaryText(gpa: std.mem.Allocator, q: *const QuestionState) ![]u8 {
    if (q.args.questions.items.len == 1) {
        if (q.answers.items.len > 0) {
            if (q.answers.items[0]) |answer| {
                return std.fmt.allocPrint(gpa, "User answered: {s}", .{answer});
            }
        }
        return gpa.dupe(u8, "User skipped the question.");
    }
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("User answers:\n");
    for (q.args.questions.items, 0..) |item, i| {
        const answer: []const u8 = if (i < q.answers.items.len)
            (q.answers.items[i] orelse "(skipped)")
        else
            "(no answer)";
        try w.print("{d}. {s}: {s}", .{ i + 1, item.question, answer });
        if (i + 1 < q.args.questions.items.len) try w.writeAll("\n");
    }
    return aw.toOwnedSlice();
}

fn questionAdvance(self: *App, q: *QuestionState, answer: ?[]const u8, loop: anytype) void {
    const owned: ?[]u8 = if (answer) |a|
        self.gpa.dupe(u8, a) catch return
    else
        null;
    q.answers.append(self.gpa, owned) catch {
        if (owned) |o| self.gpa.free(o);
        return;
    };
    if (q.index + 1 >= q.args.questions.items.len) {
        const text = questionSummaryText(self.gpa, q) catch return;
        const entry = q.entry;
        const tool = q.tool;
        closePopup(self);
        completePendingTool(self, entry, tool, text, .done, loop);
        return;
    }
    q.index += 1;
    questionSetupActive(self, q);
}

fn questionMultiAnswer(self: *App, q: *const QuestionState) ?[]u8 {
    const item = q.currentConst();
    var aw: std.Io.Writer.Allocating = .init(self.gpa);
    defer aw.deinit();
    const w = &aw.writer;
    var wrote = false;
    for (item.options.items, 0..) |opt, i| {
        if (i >= q.checks.items.len or !q.checks.items[i]) continue;
        if (wrote) w.writeAll(", ") catch return null;
        w.writeAll(opt) catch return null;
        wrote = true;
    }
    if (q.custom_answer) |custom| {
        const trimmed = std.mem.trim(u8, custom, " \t\r\n");
        if (trimmed.len > 0) {
            if (wrote) w.writeAll(", ") catch return null;
            w.writeAll(trimmed) catch return null;
            wrote = true;
        }
    }
    if (!wrote) return null;
    return aw.toOwnedSlice() catch null;
}

fn questionConfirmMulti(self: *App, q: *QuestionState, loop: anytype) void {
    const item = q.current();
    const answer = questionMultiAnswer(self, q);
    if (answer) |a| {
        defer self.gpa.free(a);
        questionAdvance(self, q, a, loop);
        return;
    }
    if (!item.required) questionAdvance(self, q, null, loop);
}

fn questionToggleMulti(q: *QuestionState, idx: usize) void {
    if (idx >= q.checks.items.len) return;
    q.checks.items[idx] = !q.checks.items[idx];
}

fn questionStartTyping(self: *App, q: *QuestionState) void {
    if (q.custom_answer) |a| {
        q.custom.set(self.gpa, a) catch {};
    }
    q.typing = true;
    q.custom.cursor = q.custom.buf.items.len;
}

fn questionRowActivate(self: *App, q: *QuestionState, row: usize, loop: anytype) void {
    const item = q.current();
    if (row < item.options.items.len) {
        if (item.multi_select) {
            questionToggleMulti(q, row);
        } else {
            questionAdvance(self, q, item.options.items[row], loop);
        }
        return;
    }
    if (row == item.options.items.len) {
        questionStartTyping(self, q);
        return;
    }
    // Skip row (only present for optional questions).
    questionAdvance(self, q, null, loop);
}

fn questionSubmitCustom(self: *App, q: *QuestionState, loop: anytype) void {
    const item = q.current();
    const answer = std.mem.trim(u8, q.custom.buf.items, " \t\r\n");
    if (answer.len == 0) return;
    if (item.multi_select) {
        if (q.custom_answer) |old| self.gpa.free(old);
        q.custom_answer = self.gpa.dupe(u8, answer) catch null;
        q.typing = false;
        return;
    }
    questionAdvance(self, q, answer, loop);
}

fn questionCancel(self: *App, q: *QuestionState, loop: anytype) void {
    const text = self.gpa.dupe(u8, "User cancelled the question without answering.") catch return;
    const entry = q.entry;
    const tool = q.tool;
    closePopup(self);
    completePendingTool(self, entry, tool, text, .denied, loop);
}

fn questionKey(self: *App, q: *QuestionState, key: vaxis.Key, loop: anytype) void {
    const total = questionRows(q);
    const item = q.current();
    if (q.typing) {
        if (isEnter(key, false)) {
            questionSubmitCustom(self, q, loop);
            return;
        }
        _ = editTextInput(self.gpa, &q.custom, key, false);
        return;
    }

    if (key.matches(vaxis.Key.up, .{})) {
        q.selected = if (q.selected == 0) total - 1 else q.selected - 1;
        return;
    }
    if (key.matches(vaxis.Key.down, .{})) {
        q.selected = (q.selected + 1) % total;
        return;
    }
    if (item.multi_select and key.matches(' ', .{})) {
        if (q.selected < item.options.items.len) questionToggleMulti(q, q.selected);
        return;
    }
    if (isEnter(key, false)) {
        if (item.multi_select) {
            if (q.selected < item.options.items.len) {
                questionConfirmMulti(self, q, loop);
            } else if (q.selected == item.options.items.len) {
                if (q.custom_answer != null) {
                    questionConfirmMulti(self, q, loop);
                } else {
                    questionStartTyping(self, q);
                }
            } else {
                questionAdvance(self, q, null, loop);
            }
        } else {
            questionRowActivate(self, q, q.selected, loop);
        }
        return;
    }
    if (key.mods.ctrl or key.mods.alt or key.mods.super or key.mods.meta) return;
    // Letter shortcuts: A/B/C… choose or toggle an option, custom or skip row.
    var idx: usize = 0;
    while (idx < total and idx < 26) : (idx += 1) {
        const upper: u21 = @intCast('A' + idx);
        const lower: u21 = @intCast('a' + idx);
        if (key.matches(upper, .{}) or key.matches(lower, .{})) {
            q.selected = idx;
            questionRowActivate(self, q, idx, loop);
            return;
        }
    }
    // Number shortcuts 1..9 map to the first nine rows.
    var n: u21 = '1';
    while (n <= '9') : (n += 1) {
        if (key.matches(n, .{})) {
            const ni: usize = @intCast(n - '1');
            if (ni < total) {
                q.selected = ni;
                questionRowActivate(self, q, ni, loop);
            }
            return;
        }
    }
}

fn continueAfterTools(self: *App, loop: anytype) void {
    if (self.streaming) return;
    startChatRequest(self, loop);
}

fn approvalKey(self: *App, key: vaxis.Key, loop: anytype) void {
    if (key.matches(vaxis.Key.enter, .{}) or key.matches(vaxis.Key.kp_enter, .{})) {
        _ = resolveApproval(self, true, loop);
    } else if (key.matches('y', .{}) or key.matches('Y', .{})) {
        _ = resolveApproval(self, true, loop);
    } else if (key.matches('n', .{}) or key.matches('N', .{})) {
        _ = resolveApproval(self, false, loop);
    }
}

// ---------------------------------------------------------------------------
// Context compaction
// ---------------------------------------------------------------------------

/// Default soft trigger: 65% of the active model's context cap.
const compaction_default_percent: u64 = 65;
/// Most recent user turns always kept verbatim (4-6 range).
const compaction_keep_turns: usize = 5;

fn resolveSoftLimit(cap: ?u64, override: ?u64) ?u64 {
    if (override) |v| {
        if (v > 0) return v;
    }
    const c = cap orelse return null;
    if (c == 0) return null;
    return @max(@as(u64, 1), c * compaction_default_percent / 100);
}

pub fn providerContextLimit(self: *const App) ?u64 {
    return self.context_length orelse self.config.context_length;
}

fn resolveContextLimit(provider_limit: ?u64, override: ?u64) u64 {
    if (provider_limit) |max| {
        if (override) |ov| {
            if (ov > 0 and ov <= max) return ov;
        }
        return max;
    }
    if (override) |ov| {
        if (ov > 0) return ov;
    }
    return config.default_context_length;
}

/// Context cap for the active model, falling back when the provider omits it.
pub fn contextLimit(self: *const App) u64 {
    return resolveContextLimit(providerContextLimit(self), self.config.context_override);
}

fn effectiveSoftLimit(self: *const App) ?u64 {
    return resolveSoftLimit(contextLimit(self), self.config.soft_context_limit);
}

fn estimateTextTokens(len: usize) u64 {
    return @intCast((len + 3) / 4);
}

fn historyTokens(msgs: []const provider.ChatMessage) u64 {
    var total: u64 = 0;
    for (msgs) |m| {
        total += 6 + estimateTextTokens(m.content.len) + estimateTextTokens(m.tool_call_id.len);
        for (m.tool_calls) |c| {
            total += 8 + estimateTextTokens(c.id.len + c.name.len + c.arguments.len);
        }
    }
    return total;
}

fn entryIsContext(e: Entry) bool {
    return switch (e) {
        .user => |m| m.content.items.len > 0,
        .assistant => |m| m.content.items.len > 0 or m.tools.items.len > 0,
        .summary => |t| t.len > 0,
        else => false,
    };
}

fn estimateEntryTokens(e: Entry) u64 {
    return switch (e) {
        .user => |m| 6 + estimateTextTokens(m.content.items.len),
        .assistant => |m| blk: {
            var t: u64 = 6 + estimateTextTokens(m.content.items.len);
            for (m.tools.items) |tool| {
                if (tool.id.len == 0 or tool.status == .pending) continue;
                t += 10 + estimateTextTokens(tool.name.len + tool.args.len + tool.output.len);
            }
            break :blk t;
        },
        .summary => |t| 8 + estimateTextTokens(t.len),
        else => 0,
    };
}

fn estimateEntriesTokens(self: *const App) u64 {
    var total: u64 = 0;
    for (self.entries.items) |e| total += estimateEntryTokens(e);
    return total;
}

/// Tokens currently counted toward the context display. Uses the provider's
/// reported usage when available, otherwise a rough estimate of the transcript.
pub fn contextUsed(self: *const App) ?u64 {
    if (self.context_tokens) |t| return t;
    var any = false;
    for (self.entries.items) |e| {
        if (entryIsContext(e)) {
            any = true;
            break;
        }
    }
    if (!any) return null;
    return estimateEntriesTokens(self);
}

fn cleanupCompaction(self: *App) void {
    for (self.compaction_queue.items) |chunk| self.gpa.free(chunk);
    self.compaction_queue.deinit(self.gpa);
    self.compaction_queue = .empty;
    self.compaction_text.deinit(self.gpa);
    self.compaction_text = .empty;
    if (self.compaction_prev) |p| self.gpa.free(p);
    self.compaction_prev = null;
    self.compaction_next = 0;
    self.compaction_keep_from = 0;
    self.compaction_prefix_count = 0;
    self.compacting = false;
    self.compaction_manual = false;
}

fn safePrefixLen(text: []const u8, cap: usize) usize {
    if (text.len <= cap) return text.len;
    var n = cap;
    while (n > 0 and (text[n] & 0xC0) == 0x80) n -= 1;
    return n;
}

/// Render the entries being folded away as plain text for the summarizer.
fn renderCompactionText(a: std.mem.Allocator, entries: []const Entry) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    for (entries) |e| {
        switch (e) {
            .user => |m| try w.print("User:\n{s}\n\n", .{m.content.items}),
            .assistant => |m| {
                if (m.content.items.len > 0) try w.print("Assistant:\n{s}\n\n", .{m.content.items});
                for (m.tools.items) |t| {
                    if (t.status == .pending) continue;
                    try w.print("[Tool call] {s} {s}\n", .{ t.name, t.args });
                    const out = try sanitizeToolOutput(a, t.output);
                    if (out.len == 0) {
                        try w.print("[Tool result ({s})]: (empty)\n\n", .{t.status.label()});
                    } else {
                        const n = safePrefixLen(out, 4000);
                        try w.print("[Tool result ({s})]:\n{s}", .{ t.status.label(), out[0..n] });
                        if (n < out.len) try w.writeAll("\n[... output truncated ...]");
                        try w.writeAll("\n\n");
                    }
                }
            },
            else => {},
        }
    }
    return aw.toOwnedSlice();
}

/// Split the rendered text into chunks that each fit comfortably inside the
/// model's window so summarization never overflows on very long histories.
fn buildCompactionChunks(self: *App, text: []const u8, limit: u64) bool {
    const chunk_tokens: u64 = std.math.clamp(limit / 4, @as(u64, 800), @as(u64, 12000));
    const max_chars: usize = @intCast(chunk_tokens * 3);
    var pos: usize = 0;
    while (pos < text.len) {
        var end = @min(pos + max_chars, text.len);
        if (end < text.len) {
            const min_cut = pos + max_chars / 2;
            if (std.mem.lastIndexOfScalar(u8, text[min_cut..end], '\n')) |rel| {
                end = min_cut + rel + 1;
            } else {
                while (end > pos and (text[end] & 0xC0) == 0x80) end -= 1;
            }
        }
        const dup = self.gpa.dupe(u8, text[pos..end]) catch return false;
        self.compaction_queue.append(self.gpa, dup) catch {
            self.gpa.free(dup);
            return false;
        };
        pos = end;
    }
    return self.compaction_queue.items.len > 0;
}

/// Decide what to compact and start the summarization job. Returns true when
/// compaction is now running (the caller must not send its request yet).
fn beginCompaction(self: *App, limit: u64, loop: anytype) bool {
    const n = self.entries.items.len;
    if (n < 2) return false;

    // Always preserve the most recent user turns verbatim; only the older
    // middle slice is summarized. The static system prompt and pinned state
    // live outside `entries`, so they are preserved automatically.
    var user_turns: usize = 0;
    for (self.entries.items) |e| {
        if (e == .user) user_turns += 1;
    }
    if (user_turns <= compaction_keep_turns) return false;
    const drop_turns = user_turns - compaction_keep_turns;
    var split: usize = n;
    var seen_users: usize = 0;
    for (self.entries.items, 0..) |e, i| {
        if (e == .user) {
            if (seen_users == drop_turns) {
                split = i;
                break;
            }
            seen_users += 1;
        }
    }
    if (split == 0 or split >= n) return false;

    var prefix_ctx: usize = 0;
    for (self.entries.items[0..split]) |e| {
        if (entryIsContext(e)) prefix_ctx += 1;
    }
    if (prefix_ctx == 0) return false;

    var arena = std.heap.ArenaAllocator.init(self.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const text = renderCompactionText(a, self.entries.items[0..split]) catch return false;
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) return false;

    cleanupCompaction(self);
    // Carry any previous summary forward so it gets merged, not lost.
    for (self.entries.items[0..split]) |e| {
        if (e == .summary) {
            if (self.compaction_prev) |old| self.gpa.free(old);
            self.compaction_prev = self.gpa.dupe(u8, e.summary) catch null;
        }
    }
    if (!buildCompactionChunks(self, text, limit)) {
        cleanupCompaction(self);
        return false;
    }

    self.compaction_keep_from = split;
    self.compaction_prefix_count = prefix_ctx;
    self.compacting = true;
    self.streaming = true;
    self.stop_requested_ms = 0;
    self.chat_stop.store(false, .release);
    if (self.chat_future) |*f| {
        _ = f.cancel(self.io);
        self.chat_future = null;
    }
    if (!spawnCompactionStep(self, limit, loop)) {
        cleanupCompaction(self);
        self.streaming = false;
        return false;
    }
    return true;
}

fn spawnCompactionStep(self: *App, limit: u64, loop: anytype) bool {
    if (self.compaction_next >= self.compaction_queue.items.len) return false;
    var arena = std.heap.ArenaAllocator.init(self.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const summary_tokens: u64 = std.math.clamp(limit / 12, @as(u64, 200), @as(u64, 1200));
    const target_words: u64 = summary_tokens * 3 / 4;
    const sys = std.fmt.allocPrint(
        a,
        "You compact conversation history for a coding agent so it can keep working within a limited context window. " ++ "Merge the EXISTING SUMMARY (if any) with the new transcript into one updated summary. " ++ "Write a dense, accurate summary with EXACTLY these four section headings and no others:\n" ++ "Current Goal\nFiles Modified (and why)\nErrors Tried & Ruled Out\nPending Next Steps\n" ++ "Under each heading use short plain-text bullet points. Preserve: " ++ "the user's goals, requirements, preferences and corrections; " ++ "every file or folder path created, read or modified and why; " ++ "tools or commands run and their key results; " ++ "errors or approaches already tried and ruled out so they are not retried; " ++ "important decisions, constraints, versions and technical details; " ++ "what is done, what is in progress and the concrete next steps. " ++ "Drop small talk and duplicates. Never invent facts. " ++ "Reply with the updated summary only, under about {d} words.",
        .{target_words},
    ) catch return false;

    var uw: std.Io.Writer.Allocating = .init(a);
    const w = &uw.writer;
    const total = self.compaction_queue.items.len;
    const chunk = self.compaction_queue.items[self.compaction_next];
    if (self.compaction_prev) |prev| {
        w.print("EXISTING SUMMARY:\n{s}\n\n", .{prev}) catch return false;
    }
    if (total > 1) {
        w.print("TRANSCRIPT PART {d} OF {d}:\n{s}\n\n", .{ self.compaction_next + 1, total, chunk }) catch return false;
    } else {
        w.print("TRANSCRIPT:\n{s}\n\n", .{chunk}) catch return false;
    }
    w.writeAll("Reply with the updated summary only.") catch return false;
    const user = uw.toOwnedSlice() catch return false;

    const msgs = [_]provider.ChatMessage{
        .{ .role = "system", .content = sys },
        .{ .role = "user", .content = user },
    };
    // Summarization runs with tools off and reasoning off to stay cheap.
    const job = agent.makeChatJob(self.gpa, self.config.base_url, self.config.api_key, self.config.model, &msgs, .off, &self.chat_stop) catch return false;
    job.use_tools = false;
    self.compaction_text.clearRetainingCapacity();
    self.chat_future = agent.spawnChat(self.io, loop, job) catch {
        job.deinit();
        return false;
    };
    return true;
}

fn finishCompactionFailure(self: *App, loop: anytype, why: []const u8) void {
    const manual = self.compaction_manual;
    cleanupCompaction(self);
    self.streaming = false;
    self.stop_requested_ms = 0;
    self.just_compacted = !manual;
    if (manual) {
        addErrorFmt(self, "Could not compact context: {s}.", .{why});
        saveSession(self);
        return;
    }
    addErrorFmt(self, "Could not compact context: {s}. Sending the request without compaction.", .{why});
    startChatRequest(self, loop);
}

/// Install the finished summary in place of the folded prefix, then send the
/// request that was waiting on compaction. Takes ownership of `summary`.
fn commitCompaction(self: *App, summary: []u8, loop: anytype) void {
    const from = self.compaction_keep_from;
    const prefix_count = self.compaction_prefix_count;
    const manual = self.compaction_manual;
    if (from > self.entries.items.len) {
        self.gpa.free(summary);
        finishCompactionFailure(self, loop, "internal state mismatch");
        return;
    }
    const tail_len = self.entries.items.len - from;
    var nl: std.ArrayList(Entry) = .empty;
    nl.ensureTotalCapacity(self.gpa, 1 + tail_len) catch {
        self.gpa.free(summary);
        finishCompactionFailure(self, loop, "out of memory");
        return;
    };
    nl.appendAssumeCapacity(.{ .summary = summary });
    nl.appendSliceAssumeCapacity(self.entries.items[from..]);
    for (self.entries.items[0..from]) |*e| e.deinit(self.gpa);
    self.entries.deinit(self.gpa);
    self.entries = nl;

    cleanupCompaction(self);
    self.streaming = false;
    self.stop_requested_ms = 0;
    self.context_tokens = null;
    self.just_compacted = !manual;
    self.follow = true;
    addNoticeFmt(self, "Context compacted: {d} earlier message{s} summarized.", .{ prefix_count, if (prefix_count == 1) "" else "s" });
    saveSession(self);
    if (!manual) startChatRequest(self, loop);
}

fn handleCompactionEvent(self: *App, ev: *events.ChatEvent, loop: anytype) void {
    switch (ev.*) {
        .text => |text| {
            self.compaction_text.appendSlice(self.gpa, text) catch {};
        },
        .reasoning, .tool_call, .tool_output => {},
        .done => {
            awaitChatFuture(self);
            const limit: u64 = contextLimit(self);
            const trimmed = std.mem.trim(u8, self.compaction_text.items, " \t\r\n");
            if (trimmed.len == 0) {
                finishCompactionFailure(self, loop, "the model returned an empty summary");
                return;
            }
            const dup = self.gpa.dupe(u8, trimmed) catch {
                finishCompactionFailure(self, loop, "out of memory");
                return;
            };
            if (self.compaction_next + 1 < self.compaction_queue.items.len) {
                if (self.compaction_prev) |old| self.gpa.free(old);
                self.compaction_prev = dup;
                self.compaction_next += 1;
                if (!spawnCompactionStep(self, limit, loop)) {
                    finishCompactionFailure(self, loop, "could not start the next summarization step");
                }
                return;
            }
            commitCompaction(self, dup, loop);
        },
        .stopped => {
            const manual = self.compaction_manual;
            awaitChatFuture(self);
            cleanupCompaction(self);
            self.streaming = false;
            self.stop_requested_ms = 0;
            self.just_compacted = !manual;
            if (manual) {
                addNotice(self, "Context compaction cancelled.");
                saveSession(self);
                return;
            }
            addNotice(self, "Context compaction cancelled. Sending the request without compaction.");
            saveSession(self);
            startChatRequest(self, loop);
        },
        .failed => |msg| {
            const manual = self.compaction_manual;
            awaitChatFuture(self);
            const why = self.gpa.dupe(u8, msg) catch null;
            cleanupCompaction(self);
            self.streaming = false;
            self.stop_requested_ms = 0;
            self.just_compacted = !manual;
            if (manual) {
                addErrorFmt(self, "Could not compact context: {s}.", .{why orelse "request failed"});
                if (why) |x| self.gpa.free(x);
                saveSession(self);
                return;
            }
            addErrorFmt(self, "Could not compact context: {s}. Sending the request without compaction.", .{why orelse "request failed"});
            if (why) |x| self.gpa.free(x);
            startChatRequest(self, loop);
        },
    }
}

fn handleChatEvent(self: *App, ev: *events.ChatEvent, loop: anytype) void {
    if (self.compacting) {
        handleCompactionEvent(self, ev, loop);
        return;
    }
    const now = self.now_ms;
    switch (ev.*) {
        .reasoning => |text| {
            if (!self.streaming) return;
            if (self.entries.items.len > 0) {
                const last = &self.entries.items[self.entries.items.len - 1];
                if (last.* == .assistant) {
                    last.assistant.reasoning_seen = true;
                    last.assistant.reasoning.appendSlice(self.gpa, text) catch {};
                }
            }
        },
        .text => |text| {
            if (!self.streaming or text.len == 0) return;
            if (self.entries.items.len == 0) return;
            const last = &self.entries.items[self.entries.items.len - 1];
            if (last.* != .assistant) return;
            const msg = &last.assistant;
            msg.content.appendSlice(self.gpa, text) catch return;
            if (msg.first_token_ms == null) {
                msg.first_token_ms = now;
                msg.thought_secs = @as(f64, @floatFromInt(now - msg.started_ms)) / 1000.0;
                saveSession(self);
            } else if (now - self.last_save_ms >= 500) {
                saveSession(self);
            }
        },
        .tool_call => |cmd| {
            if (!self.streaming or self.entries.items.len == 0) return;
            const last = &self.entries.items[self.entries.items.len - 1];
            if (last.* != .assistant) return;
            const blk = makeToolBlock(self.gpa, "", cmd, "", "", .done) catch return;
            last.assistant.tools.append(self.gpa, blk) catch {
                var b = blk;
                b.deinit(self.gpa);
            };
        },
        .tool_output => |out| {
            if (!self.streaming or self.entries.items.len == 0) return;
            const last = &self.entries.items[self.entries.items.len - 1];
            if (last.* != .assistant) return;
            const tools = last.assistant.tools.items;
            if (tools.len == 0) return;
            const old = tools[tools.len - 1].output;
            const merged = std.mem.concat(self.gpa, u8, &.{ old, out }) catch return;
            self.gpa.free(old);
            tools[tools.len - 1].output = merged;
        },
        .done => |d| {
            awaitChatFuture(self);
            if (d.usage) |u| applyUsage(self, u);
            if (self.streaming) {
                if (d.reasoning_rejected) self.strength_na = true;
                if (d.tools_rejected) {
                    if (!self.tools_unavailable) {
                        addNotice(self, "This provider rejected the file tool definitions, so tools are off for this session.");
                    }
                    self.tools_unavailable = true;
                }
                const had_calls = d.tool_calls.len > 0;
                attachPendingToolCalls(self, d.tool_calls);
                finalizeStream(self);
                if (firstPendingTool(self)) |loc| {
                    openApproval(self, loc.entry, loc.tool, loop);
                } else if (had_calls) {
                    continueAfterTools(self, loop);
                }
            }
        },
        .stopped => {
            awaitChatFuture(self);
            if (self.streaming) finalizeStream(self);
        },
        .failed => |msg| {
            awaitChatFuture(self);
            if (self.streaming) finalizeStream(self);
            addError(self, msg);
            saveSession(self);
        },
    }
}

// ---------------------------------------------------------------------------
// Connect popup
// ---------------------------------------------------------------------------

fn openConnect(self: *App) void {
    closePopup(self);
    clearSelection(self);
    self.verify_gen +%= 1;
    self.popup = .{ .connect = .{ .provider_idx = 0 } };
}

fn chooseProvider(self: *App, c: *ConnectState, idx: usize) void {
    const kinds = config.ProviderKind.all();
    const i = @min(idx, kinds.len - 1);
    c.provider_idx = i;
    const kind = kinds[i];
    const default_url = kind.defaultBaseUrl();
    const prefill: []const u8 = if (default_url.len > 0)
        default_url
    else if (self.config.provider == .custom)
        self.config.base_url
    else
        "";
    c.base_url.set(self.gpa, prefill) catch {};
    if (c.error_msg) |m| {
        self.gpa.free(m);
        c.error_msg = null;
    }
    c.stage = .url;
}

fn connectSetError(self: *App, c: *ConnectState, msg: []const u8) void {
    if (c.error_msg) |m| self.gpa.free(m);
    c.error_msg = self.gpa.dupe(u8, msg) catch null;
}

fn connectUrlNext(self: *App, c: *ConnectState, loop: anytype) void {
    const kinds = config.ProviderKind.all();
    const kind = kinds[@min(c.provider_idx, kinds.len - 1)];
    const trimmed = std.mem.trim(u8, c.base_url.buf.items, " \t\r\n");
    const clean = std.mem.trimEnd(u8, trimmed, "/");
    if (clean.len == 0) {
        connectSetError(self, c, "Base URL is required.");
        return;
    }
    if (!std.mem.startsWith(u8, clean, "http://") and !std.mem.startsWith(u8, clean, "https://")) {
        connectSetError(self, c, "Base URL must start with http:// or https://");
        return;
    }
    c.base_url.set(self.gpa, clean) catch {};
    if (c.error_msg) |m| {
        self.gpa.free(m);
        c.error_msg = null;
    }
    if (kind.keyOptional()) {
        startVerify(self, c, loop, clean, "");
    } else {
        c.key.clear();
        c.stage = .key;
    }
}

fn startVerify(self: *App, c: *ConnectState, loop: anytype, base_url: []const u8, api_key: []const u8) void {
    c.verifying = true;
    if (c.error_msg) |m| {
        self.gpa.free(m);
        c.error_msg = null;
    }
    if (c.verified_url) |u| self.gpa.free(u);
    c.verified_url = self.gpa.dupe(u8, base_url) catch null;
    if (self.verify_future) |*f| {
        _ = f.cancel(self.io);
        self.verify_future = null;
    }
    self.verify_gen +%= 1;
    const kinds = config.ProviderKind.all();
    const kind = kinds[@min(c.provider_idx, kinds.len - 1)];
    self.verify_future = agent.spawnVerify(self.io, self.gpa, loop, kind, base_url, api_key, self.verify_gen) catch {
        c.verifying = false;
        connectSetError(self, c, "Could not start the request.");
        return;
    };
}

fn connectKey(self: *App, c: *ConnectState, key: vaxis.Key, loop: anytype) void {
    if (c.verifying) return;
    const kinds = config.ProviderKind.all();
    switch (c.stage) {
        .provider => {
            if (key.matches(vaxis.Key.up, .{}) or (key.matches(vaxis.Key.tab, .{}) and key.mods.shift)) {
                c.provider_idx = if (c.provider_idx == 0) kinds.len - 1 else c.provider_idx - 1;
            } else if (key.matches(vaxis.Key.down, .{}) or key.matches(vaxis.Key.tab, .{})) {
                c.provider_idx = (c.provider_idx + 1) % kinds.len;
            } else if (isEnter(key, false)) {
                chooseProvider(self, c, c.provider_idx);
            }
        },
        .url => {
            if (isEnter(key, false)) {
                connectUrlNext(self, c, loop);
                return;
            }
            if (editTextInput(self.gpa, &c.base_url, key, false)) {
                if (c.error_msg) |m| {
                    self.gpa.free(m);
                    c.error_msg = null;
                }
            }
        },
        .key => {
            if (isEnter(key, false)) {
                const k = std.mem.trim(u8, c.key.buf.items, " \t\r\n");
                startVerify(self, c, loop, c.base_url.buf.items, k);
                return;
            }
            if (key.matches(vaxis.Key.backspace, .{}) and c.key.buf.items.len == 0) {
                c.stage = .url;
                c.key.cursor = 0;
                return;
            }
            if (editTextInput(self.gpa, &c.key, key, false)) {
                if (c.error_msg) |m| {
                    self.gpa.free(m);
                    c.error_msg = null;
                }
            }
        },
    }
}

fn handleVerifyEvent(self: *App, ev: *events.VerifyEvent) void {
    const ours = blk: {
        if (self.popup) |*p| {
            if (p.* == .connect and p.connect.verifying and ev.gen == self.verify_gen) break :blk true;
        }
        break :blk false;
    };
    if (!ours) return;
    if (self.verify_future) |*f| {
        _ = f.await(self.io);
        self.verify_future = null;
    }
    switch (ev.outcome) {
        .ok => {
            const changed_url = !std.mem.eql(u8, self.config.base_url, ev.base_url);
            self.config.provider = ev.provider;
            self.config.setBaseUrl(self.gpa, ev.base_url) catch {};
            self.config.setApiKey(self.gpa, ev.api_key) catch {};
            if (changed_url) {
                self.config.setModel(self.gpa, "") catch {};
                self.config.context_length = null;
                self.config.context_override = null;
                self.context_length = null;
            }
            self.strength_na = false;
            saveConfig(self);
            const label = self.config.provider.label();
            if (self.config.model.len == 0) {
                const n = std.fmt.allocPrint(self.gpa, "Connected to {s}. Run /models to choose a model.", .{label}) catch null;
                if (n) |s| {
                    self.entries.append(self.gpa, .{ .notice = s }) catch self.gpa.free(s);
                }
            } else {
                const n = std.fmt.allocPrint(self.gpa, "Connected to {s} using {s}.", .{ label, self.config.model }) catch null;
                if (n) |s| {
                    self.entries.append(self.gpa, .{ .notice = s }) catch self.gpa.free(s);
                }
            }
            self.follow = true;
            closePopup(self);
        },
        .failed => |msg| {
            if (self.popup) |*p| {
                if (p.* == .connect) {
                    const c = &p.connect;
                    c.verifying = false;
                    connectSetError(self, c, msg);
                    c.stage = if (ev.provider.keyOptional()) .url else .key;
                }
            }
        },
    }
}

// ---------------------------------------------------------------------------
// Models popup
// ---------------------------------------------------------------------------

fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (needle.len > haystack.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var j: usize = 0;
        while (j < needle.len) : (j += 1) {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(needle[j])) break;
        }
        if (j == needle.len) return i;
    }
    return null;
}

fn rebuildModelFilter(self: *App, m: *ModelsState) void {
    m.filtered.clearRetainingCapacity();
    const q = std.mem.trim(u8, m.query.buf.items, " \t\r\n");
    for (m.items.items, 0..) |it, i| {
        if (q.len == 0 or indexOfIgnoreCase(it.id, q) != null) {
            m.filtered.append(self.gpa, i) catch {};
        }
    }
    if (m.filtered.items.len == 0) {
        m.selected = 0;
    } else if (m.selected >= m.filtered.items.len) {
        m.selected = m.filtered.items.len - 1;
    }
}

fn openModels(self: *App, loop: anytype) void {
    if (!self.config.isConnected()) {
        addError(self, "Not connected. Run /connect to add a provider first.");
        return;
    }
    if (self.models_future) |*f| {
        _ = f.cancel(self.io);
        self.models_future = null;
    }
    closePopup(self);
    clearSelection(self);
    self.models_gen +%= 1;
    self.popup = .{ .models = .{ .loading = true } };
    self.models_future = agent.spawnModels(self.io, self.gpa, loop, self.config.base_url, self.config.api_key, self.models_gen) catch {
        if (self.popup) |*p| {
            if (p.* == .models) {
                p.models.loading = false;
                p.models.loaded = true;
                p.models.error_msg = self.gpa.dupe(u8, "Could not start the request.") catch null;
            }
        }
        return;
    };
}

fn handleModelsEvent(self: *App, ev: *events.ModelsEvent) void {
    const ours = blk: {
        if (self.popup) |*p| {
            if (p.* == .models and p.models.loading and ev.gen == self.models_gen) break :blk true;
        }
        break :blk false;
    };
    if (!ours) return;
    if (self.models_future) |*f| {
        _ = f.await(self.io);
        self.models_future = null;
    }
    if (self.popup) |*p| {
        if (p.* != .models) return;
        const m = &p.models;
        m.loading = false;
        m.loaded = true;
        switch (ev.outcome) {
            .ok => |list| {
                for (list) |it| {
                    const id = self.gpa.dupe(u8, it.id) catch continue;
                    m.items.append(self.gpa, .{ .id = id, .context_length = it.context_length }) catch self.gpa.free(id);
                }
                rebuildModelFilter(self, m);
            },
            .failed => |msg| {
                if (m.error_msg) |old| self.gpa.free(old);
                m.error_msg = self.gpa.dupe(u8, msg) catch null;
            },
        }
    }
}

fn openStrengthPopup(self: *App) void {
    closePopup(self);
    clearSelection(self);
    self.popup = .{ .strength = .{ .selected = self.config.strength.indexOf() } };
}

fn openStrength(self: *App) void {
    if (!self.config.isConnected()) {
        addError(self, "Not connected. Run /connect to add a provider first.");
        return;
    }
    if (self.config.model.len == 0) {
        addError(self, "No model selected. Run /models to choose one.");
        return;
    }
    openStrengthPopup(self);
}

fn chooseStrength(self: *App, st: *StrengthState) void {
    const levels = config.Strength.all();
    if (st.selected >= levels.len) return;
    const picked = levels[st.selected];
    self.config.strength = picked;
    self.strength_na = false;
    saveConfig(self);
    const note = std.fmt.allocPrint(self.gpa, "Strength set to {s}.", .{picked.label()}) catch null;
    closePopup(self);
    if (note) |s| {
        self.entries.append(self.gpa, .{ .notice = s }) catch self.gpa.free(s);
        self.follow = true;
    }
}

fn strengthKey(self: *App, st: *StrengthState, key: vaxis.Key) void {
    const count = config.Strength.all().len;
    if (key.matches(vaxis.Key.up, .{})) {
        if (count > 0) st.selected = if (st.selected == 0) count - 1 else st.selected - 1;
        return;
    }
    if (key.matches(vaxis.Key.down, .{})) {
        if (count > 0) st.selected = (st.selected + 1) % count;
        return;
    }
    if (isEnter(key, false)) {
        chooseStrength(self, st);
    }
}

fn parseContextLimit(raw: []const u8) ?u64 {
    const t = std.mem.trim(u8, raw, " \t\r\n");
    if (t.len == 0) return null;
    var mult: u64 = 1;
    var digits = t;
    const last = t[t.len - 1];
    if (last == 'k' or last == 'K') {
        mult = 1000;
        digits = t[0 .. t.len - 1];
    } else if (last == 'm' or last == 'M') {
        mult = 1_000_000;
        digits = t[0 .. t.len - 1];
    }
    if (digits.len == 0) return null;
    for (digits) |ch| {
        if (ch < '0' or ch > '9') return null;
    }
    const n = std.fmt.parseInt(u64, digits, 10) catch return null;
    const value = std.math.mul(u64, n, mult) catch return null;
    if (value == 0) return null;
    return value;
}

fn contextSetError(self: *App, c: *ContextState, msg: []const u8) void {
    if (c.error_msg) |old| self.gpa.free(old);
    c.error_msg = self.gpa.dupe(u8, msg) catch null;
}

fn openContext(self: *App) void {
    if (!self.config.isConnected()) {
        addError(self, "Not connected. Run /connect to add a provider first.");
        return;
    }
    if (self.config.model.len == 0) {
        addError(self, "No model selected. Run /models to choose one.");
        return;
    }
    closePopup(self);
    clearSelection(self);
    self.popup = .{ .context = .{} };
}

fn submitContext(self: *App, c: *ContextState) void {
    const raw = std.mem.trim(u8, c.input.buf.items, " \t\r\n");
    if (raw.len == 0) {
        self.config.context_override = null;
        saveConfig(self);
        closePopup(self);
        addNotice(self, "Context limit reset to default.");
        self.follow = true;
        return;
    }
    const value = parseContextLimit(raw) orelse {
        contextSetError(self, c, "Enter a positive limit like 150k or 150000.");
        return;
    };
    if (self.providerContextLimit()) |max| {
        if (value > max) {
            var tbuf: [32]u8 = undefined;
            const max_s = ui.formatTokens(&tbuf, max);
            const msg = std.fmt.allocPrint(self.gpa, "Limit must be at most the provider limit ({s}).", .{max_s}) catch return;
            defer self.gpa.free(msg);
            contextSetError(self, c, msg);
            return;
        }
    }
    self.config.context_override = value;
    saveConfig(self);
    const had_unknown = self.providerContextLimit() == null;
    closePopup(self);
    var tbuf: [32]u8 = undefined;
    const val_s = ui.formatTokens(&tbuf, value);
    addNoticeFmt(self, "Context limit set to {s}.", .{val_s});
    if (had_unknown and value > config.default_context_length) {
        addNotice(self, "Warning: limits above 200k may cause context rot.");
    }
    self.follow = true;
}

fn contextKey(self: *App, c: *ContextState, key: vaxis.Key) void {
    if (isEnter(key, false)) {
        submitContext(self, c);
        return;
    }
    if (editTextInput(self.gpa, &c.input, key, false)) {
        if (c.error_msg) |old| {
            self.gpa.free(old);
            c.error_msg = null;
        }
    }
}

fn chooseModel(self: *App, m: *ModelsState) void {
    if (m.selected >= m.filtered.items.len) return;
    const fi = m.filtered.items[m.selected];
    if (fi >= m.items.items.len) return;
    const item = m.items.items[fi];
    const changed = !std.mem.eql(u8, self.config.model, item.id);
    self.config.setModel(self.gpa, item.id) catch return;
    if (changed) clearFolderLists(self);
    self.config.context_length = item.context_length;
    self.context_length = item.context_length;
    if (self.config.context_override) |ov| {
        if (item.context_length) |max| {
            if (ov > max) self.config.context_override = null;
        }
    }
    saveConfig(self);
    const note = std.fmt.allocPrint(self.gpa, "Model set to {s}.", .{item.id}) catch null;
    if (note) |s| {
        self.entries.append(self.gpa, .{ .notice = s }) catch self.gpa.free(s);
        self.follow = true;
    }
    closePopup(self);
    clearSelection(self);
    self.popup = .{ .strength = .{ .selected = self.config.strength.indexOf() } };
}

fn modelsKey(self: *App, m: *ModelsState, key: vaxis.Key) void {
    const count = m.filtered.items.len;
    const page: usize = 10;
    if (key.matches(vaxis.Key.up, .{})) {
        if (count > 0) m.selected = if (m.selected == 0) count - 1 else m.selected - 1;
        return;
    }
    if (key.matches(vaxis.Key.down, .{})) {
        if (count > 0) m.selected = (m.selected + 1) % count;
        return;
    }
    if (key.matches(vaxis.Key.page_up, .{})) {
        m.selected -|= page;
        return;
    }
    if (key.matches(vaxis.Key.page_down, .{})) {
        if (count > 0) m.selected = @min(m.selected + page, count - 1);
        return;
    }
    if (isEnter(key, false)) {
        chooseModel(self, m);
        return;
    }
    if (editTextInput(self.gpa, &m.query, key, false)) {
        rebuildModelFilter(self, m);
    }
}

// ---------------------------------------------------------------------------
// Sessions popup
// ---------------------------------------------------------------------------

fn runCompact(self: *App, loop: anytype) void {
    if (self.demo) {
        addError(self, "Compaction is not available in demo mode.");
        return;
    }
    if (!self.config.isConnected()) {
        addError(self, "Not connected. Run /connect to add a provider first.");
        return;
    }
    if (self.config.model.len == 0) {
        addError(self, "No model selected. Run /models to choose one.");
        return;
    }
    if (self.streaming or self.compacting) {
        addError(self, "Wait for the current response to finish before compacting.");
        return;
    }
    closePopup(self);
    const limit = contextLimit(self);
    if (!beginCompaction(self, limit, loop)) {
        addNotice(self, "Nothing to compact yet (the most recent 5 user turns are always kept).");
        self.follow = true;
        return;
    }
    self.compaction_manual = true;
}

fn openSessions(self: *App) void {
    closePopup(self);
    clearSelection(self);
    const metas = sessions.list(self.io, self.gpa, self.data_dir, self.cwd) catch {
        addError(self, "Could not read sessions for this folder.");
        return;
    };
    self.popup = .{ .sessions = .{ .items = metas, .selected = 0 } };
}

fn sessionsKey(self: *App, s: *SessionsState, key: vaxis.Key) void {
    const count = s.items.len;
    if (key.matches(vaxis.Key.up, .{})) {
        if (count > 0) s.selected = if (s.selected == 0) count - 1 else s.selected - 1;
        return;
    }
    if (key.matches(vaxis.Key.down, .{})) {
        if (count > 0) s.selected = (s.selected + 1) % count;
        return;
    }
    if (key.matches(vaxis.Key.page_up, .{})) {
        s.selected -|= 10;
        return;
    }
    if (key.matches(vaxis.Key.page_down, .{})) {
        if (count > 0) s.selected = @min(s.selected + 10, count - 1);
        return;
    }
    if (isEnter(key, false)) {
        if (s.selected < count) {
            const id = self.gpa.dupe(u8, s.items[s.selected].id) catch return;
            defer self.gpa.free(id);
            closePopup(self);
            resumeSession(self, id);
        }
    }
}

fn openSkills(self: *App) void {
    closePopup(self);
    clearSelection(self);
    const items = skills.loadAll(self.io, self.gpa, self.skills_dir) catch {
        addError(self, "Could not read installed skills.");
        return;
    };
    self.popup = .{ .skills = .{ .items = items, .selected = 0 } };
}

fn skillsKey(self: *App, s: *SkillsState, key: vaxis.Key) void {
    const count = s.items.len;
    if (key.matches(vaxis.Key.up, .{})) {
        if (count > 0) s.selected = if (s.selected == 0) count - 1 else s.selected - 1;
        return;
    }
    if (key.matches(vaxis.Key.down, .{})) {
        if (count > 0) s.selected = (s.selected + 1) % count;
        return;
    }
    if (key.matches(vaxis.Key.page_up, .{})) {
        s.selected -|= 10;
        return;
    }
    if (key.matches(vaxis.Key.page_down, .{})) {
        if (count > 0) s.selected = @min(s.selected + 10, count - 1);
        return;
    }
    if (isEnter(key, false)) {
        if (s.selected < count) chooseSkill(self, s.items[s.selected].name);
    }
}

fn chooseSkill(self: *App, name: []const u8) void {
    const dup = self.gpa.dupe(u8, name) catch return;
    defer self.gpa.free(dup);
    closePopup(self);
    insertSkillLink(self, dup);
}

fn isSpaceChar(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

/// Insert `@skill:<name>` at the prompt cursor, adding separating spaces so it
/// reads as a standalone token.
fn insertSkillLink(self: *App, name: []const u8) void {
    const items = self.input.buf.items;
    const at = @min(self.input.cursor, items.len);
    const need_before = at > 0 and !isSpaceChar(items[at - 1]);
    const need_after = at == items.len or !isSpaceChar(items[at]);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(self.gpa);
    if (need_before) buf.append(self.gpa, ' ') catch return;
    buf.appendSlice(self.gpa, "@skill:") catch return;
    buf.appendSlice(self.gpa, name) catch return;
    if (need_after) buf.append(self.gpa, ' ') catch return;
    self.input.insert(self.gpa, buf.items) catch {
        addError(self, "Out of memory");
    };
}

fn openSkillInstall(self: *App) void {
    closePopup(self);
    clearSelection(self);
    self.popup = .{ .skill_install = .{ .input = .{}, .selected = 0, .error_msg = null } };
}

fn setSkillInstallError(self: *App, st: *SkillInstallState, msg: []const u8) void {
    const dup = self.gpa.dupe(u8, msg) catch {
        st.clearError(self.gpa);
        return;
    };
    st.clearError(self.gpa);
    st.error_msg = dup;
}

fn finishSkillInstall(self: *App, st: *SkillInstallState, out: *skills.Outcome) void {
    defer out.deinit(self.gpa);
    switch (out.*) {
        .installed => |msg| {
            addNoticeFmt(self, "{s} Use /skill to link it to your prompt.", .{msg});
            closePopup(self);
        },
        .failed => |msg| setSkillInstallError(self, st, msg),
        .out_of_memory => setSkillInstallError(self, st, "Out of memory."),
    }
}

fn installSkillSource(self: *App, st: *SkillInstallState, source: []const u8) void {
    st.clearError(self.gpa);
    var out = skills.installFromSource(self.io, self.gpa, self.env, self.cwd, self.skills_dir, source);
    finishSkillInstall(self, st, &out);
}

fn installCuratedSkill(self: *App, st: *SkillInstallState, idx: usize) void {
    if (idx >= skills.curated.len) return;
    st.clearError(self.gpa);
    const text = skills.curatedText(self.gpa, idx) catch {
        setSkillInstallError(self, st, "Out of memory.");
        return;
    };
    defer self.gpa.free(text);
    var out = skills.installFromText(self.io, self.gpa, self.skills_dir, text, skills.curated[idx].name);
    finishSkillInstall(self, st, &out);
}

fn skillInstallKey(self: *App, st: *SkillInstallState, key: vaxis.Key) void {
    const count = skills.curated.len;
    if (key.matches(vaxis.Key.up, .{})) {
        if (count > 0) st.selected = if (st.selected == 0) count - 1 else st.selected - 1;
        return;
    }
    if (key.matches(vaxis.Key.down, .{})) {
        if (count > 0) st.selected = (st.selected + 1) % count;
        return;
    }
    if (key.matches(vaxis.Key.page_up, .{})) {
        st.selected -|= 10;
        return;
    }
    if (key.matches(vaxis.Key.page_down, .{})) {
        if (count > 0) st.selected = @min(st.selected + 10, count - 1);
        return;
    }
    if (key.matches(vaxis.Key.tab, .{})) return;
    if (isEnter(key, false)) {
        const source = std.mem.trim(u8, st.input.buf.items, " \t\r\n");
        if (source.len > 0) {
            const copy = self.gpa.dupe(u8, source) catch return;
            defer self.gpa.free(copy);
            installSkillSource(self, st, copy);
        } else {
            installCuratedSkill(self, st, st.selected);
        }
        return;
    }
    if (editTextInput(self.gpa, &st.input, key, false)) {
        st.clearError(self.gpa);
    }
}

// ---------------------------------------------------------------------------
// Popup routing, opening/closing
// ---------------------------------------------------------------------------

fn closePopup(self: *App) void {
    if (self.popup) |*p| {
        switch (p.*) {
            .connect => {
                if (self.verify_future) |*f| {
                    _ = f.cancel(self.io);
                    self.verify_future = null;
                }
                self.verify_gen +%= 1;
            },
            .models => {
                if (self.models_future) |*f| {
                    _ = f.cancel(self.io);
                    self.models_future = null;
                }
                self.models_gen +%= 1;
            },
            .strength => {},
            .context => {},
            .sessions => {},
            .approval => {},
            .permissions => {},
            .question => {},
            .skills => {},
            .skill_install => {},
        }
        deinitPopup(self, p);
        self.popup = null;
    }
}

fn deinitPopup(self: *App, p: *Popup) void {
    p.deinit(self.gpa);
}

fn popupKey(self: *App, key: vaxis.Key, loop: anytype) void {
    if (self.popup) |*p| {
        switch (p.*) {
            .connect => |*c| connectKey(self, c, key, loop),
            .models => |*m| modelsKey(self, m, key),
            .strength => |*st| strengthKey(self, st, key),
            .context => |*c| contextKey(self, c, key),
            .sessions => |*s| sessionsKey(self, s, key),
            .approval => approvalKey(self, key, loop),
            .permissions => |*perm| permissionsKey(self, perm, key, loop),
            .question => |*q| questionKey(self, q, key, loop),
            .skills => |*s| skillsKey(self, s, key),
            .skill_install => |*st| skillInstallKey(self, st, key),
        }
    }
}

fn popupWheel(self: *App, dir: i8) void {
    if (self.popup) |*p| {
        switch (p.*) {
            .models => |*m| {
                const count = m.filtered.items.len;
                if (count == 0) return;
                if (dir < 0) m.selected -|= 1 else if (m.selected + 1 < count) m.selected += 1;
            },
            .strength => |*st| {
                const count = config.Strength.all().len;
                if (dir < 0) st.selected = if (st.selected == 0) count - 1 else st.selected - 1 else st.selected = (st.selected + 1) % count;
            },
            .context => {},
            .sessions => |*s| {
                const count = s.items.len;
                if (count == 0) return;
                if (dir < 0) s.selected -|= 1 else if (s.selected + 1 < count) s.selected += 1;
            },
            .connect => |*c| {
                if (c.stage != .provider or c.verifying) return;
                const count = config.ProviderKind.all().len;
                if (dir < 0) c.provider_idx = if (c.provider_idx == 0) count - 1 else c.provider_idx - 1 else c.provider_idx = (c.provider_idx + 1) % count;
            },
            .approval => {},
            .permissions => |*perm| {
                const count = permission_options.len;
                if (dir < 0) perm.selected = if (perm.selected == 0) count - 1 else perm.selected - 1 else perm.selected = (perm.selected + 1) % count;
            },
            .question => |*q| {
                if (q.typing) return;
                const count = questionRows(q);
                if (dir < 0) {
                    q.selected = if (q.selected == 0) count - 1 else q.selected - 1;
                } else {
                    q.selected = (q.selected + 1) % count;
                }
            },
            .skills => |*s| {
                const count = s.items.len;
                if (count == 0) return;
                if (dir < 0) s.selected -|= 1 else if (s.selected + 1 < count) s.selected += 1;
            },
            .skill_install => |*st| {
                const count = skills.curated.len;
                if (count == 0) return;
                if (dir < 0) st.selected = if (st.selected == 0) count - 1 else st.selected - 1 else st.selected = (st.selected + 1) % count;
            },
        }
    }
}

fn popupClick(self: *App, col: i32, row: i32, loop: anytype) void {
    const g = if (self.lay.popup) |g| g else return;
    if (col < g.x or col >= g.x + g.w) return;
    if (row < g.y or row >= g.y + g.h) return;
    if (self.popup) |*p| {
        switch (p.*) {
            .connect => |*c| {
                if (c.verifying) return;
                if (g.kind == .connect_provider) {
                    const off = row - @as(i32, g.list_y);
                    if (off >= 0 and off < @as(i32, g.list_h)) {
                        const idx = g.first + @as(usize, @intCast(off));
                        if (idx < config.ProviderKind.all().len) chooseProvider(self, c, idx);
                    }
                }
            },
            .models => |*m| {
                if (g.kind != .models) return;
                const idx_off = row - @as(i32, g.list_y);
                if (idx_off < 0 or idx_off >= @as(i32, g.list_h)) return;
                const idx = g.first + @as(usize, @intCast(idx_off));
                if (idx >= m.filtered.items.len) return;
                if (idx == m.selected) {
                    chooseModel(self, m);
                } else {
                    m.selected = idx;
                }
            },
            .strength => |*st| {
                if (g.kind != .strength) return;
                const idx_off = row - @as(i32, g.list_y);
                if (idx_off < 0 or idx_off >= @as(i32, g.list_h)) return;
                const idx = g.first + @as(usize, @intCast(idx_off));
                if (idx >= config.Strength.all().len) return;
                if (idx == st.selected) {
                    chooseStrength(self, st);
                } else {
                    st.selected = idx;
                }
            },
            .context => {},
            .sessions => |*s| {
                if (g.kind != .sessions) return;
                const idx_off = row - @as(i32, g.list_y);
                if (idx_off < 0 or idx_off >= @as(i32, g.list_h)) return;
                const idx = g.first + @as(usize, @intCast(idx_off));
                if (idx >= s.items.len) return;
                if (idx == s.selected) {
                    const id = self.gpa.dupe(u8, s.items[idx].id) catch return;
                    defer self.gpa.free(id);
                    closePopup(self);
                    resumeSession(self, id);
                } else {
                    s.selected = idx;
                }
            },
            .approval => {},
            .permissions => |*perm| {
                if (g.kind != .permissions) return;
                const idx_off = row - @as(i32, g.list_y);
                if (idx_off < 0 or idx_off >= @as(i32, g.list_h)) return;
                const idx = g.first + @as(usize, @intCast(idx_off));
                if (idx >= permission_options.len) return;
                if (idx == perm.selected) {
                    _ = resolvePermissions(self, permissionChoiceAt(idx), loop);
                } else {
                    perm.selected = idx;
                }
            },
            .question => |*q| {
                if (g.kind != .question) return;
                const idx_off = row - @as(i32, g.list_y);
                if (idx_off < 0 or idx_off >= @as(i32, g.list_h)) return;
                const idx = g.first + @as(usize, @intCast(idx_off));
                const total = questionRows(q);
                if (idx >= total) return;
                const item = q.current();
                if (item.multi_select and idx < item.options.items.len) {
                    q.selected = idx;
                    q.typing = false;
                    questionToggleMulti(q, idx);
                } else if (idx == q.selected) {
                    questionRowActivate(self, q, idx, loop);
                } else {
                    q.selected = idx;
                    q.typing = false;
                }
            },
            .skills => |*s| {
                if (g.kind != .skills) return;
                const idx_off = row - @as(i32, g.list_y);
                if (idx_off < 0 or idx_off >= @as(i32, g.list_h)) return;
                const idx = g.first + @as(usize, @intCast(idx_off));
                if (idx >= s.items.len) return;
                if (idx == s.selected) {
                    chooseSkill(self, s.items[idx].name);
                } else {
                    s.selected = idx;
                }
            },
            .skill_install => |*st| {
                if (g.kind != .skill_install) return;
                const idx_off = row - @as(i32, g.list_y);
                if (idx_off < 0 or idx_off >= @as(i32, g.list_h)) return;
                const idx = g.first + @as(usize, @intCast(idx_off));
                if (idx >= skills.curated.len) return;
                if (idx == st.selected) {
                    installCuratedSkill(self, st, idx);
                } else {
                    st.selected = idx;
                }
            },
        }
    }
}

// ---------------------------------------------------------------------------
// Keyboard handling
// ---------------------------------------------------------------------------

pub fn handleEvent(
    self: *App,
    ev: events.Event,
    vx: *vaxis.Vaxis,
    tty_writer: *std.Io.Writer,
    loop: anytype,
) void {
    switch (ev) {
        .key_press => |key| handleKey(self, key, loop),
        .paste => |text| {
            handlePaste(self, text);
            self.gpa.free(text);
        },
        .mouse => |m| handleMouse(self, m, vx, tty_writer, loop),
        .chat => |ch| {
            var c = ch;
            handleChatEvent(self, &c, loop);
            c.deinit(self.gpa);
        },
        .models => |me| {
            var m = me;
            handleModelsEvent(self, &m);
            m.outcome.deinit(self.gpa);
        },
        .verify => |ve| {
            var v = ve;
            handleVerifyEvent(self, &v);
            v.deinit(self.gpa);
        },
        else => {},
    }
}

fn handleKey(self: *App, key: vaxis.Key, loop: anytype) void {
    if (key.matches('c', .{ .ctrl = true })) {
        quit(self);
        return;
    }
    if (key.matches(vaxis.Key.escape, .{})) {
        handleEscape(self, loop);
        return;
    }
    if (key.isModifier()) return;

    if (self.popup != null) {
        popupKey(self, key, loop);
        return;
    }

    const n_auto = autoCount(self);
    if (n_auto > 0) {
        if (key.matches(vaxis.Key.up, .{})) {
            self.auto_selected = if (self.auto_selected == 0) n_auto - 1 else self.auto_selected - 1;
            return;
        }
        if (key.matches(vaxis.Key.down, .{})) {
            self.auto_selected = (self.auto_selected + 1) % n_auto;
            return;
        }
        if (key.matches(vaxis.Key.tab, .{})) {
            if (autoCommandAt(self, self.auto_selected)) |cmd| {
                self.input.set(self.gpa, cmd) catch {};
                self.auto_selected = 0;
            }
            return;
        }
    }

    if (isEnter(key, true)) {
        self.input.insertSanitized(self.gpa, "\n", true) catch {};
        clampAuto(self);
        return;
    }
    if (isEnter(key, false)) {
        submit(self, loop);
        return;
    }
    if (key.matches(vaxis.Key.page_up, .{})) {
        scrollBy(self, -@as(isize, @intCast(self.view_rows)));
        return;
    }
    if (key.matches(vaxis.Key.page_down, .{})) {
        scrollBy(self, @intCast(self.view_rows));
        return;
    }
    if (key.matches(vaxis.Key.tab, .{})) return;

    if (editTextInput(self.gpa, &self.input, key, true)) {
        clampAuto(self);
    }
}

fn handlePaste(self: *App, text: []const u8) void {
    if (self.popup != null) {
        if (self.popup) |*p| {
            switch (p.*) {
                .connect => |*c| {
                    if (c.verifying) return;
                    var tmp: TextInput = .{};
                    tmp.insertSanitized(self.gpa, text, false) catch {
                        tmp.deinit(self.gpa);
                        return;
                    };
                    defer tmp.deinit(self.gpa);
                    switch (c.stage) {
                        .url => {
                            c.base_url.insert(self.gpa, tmp.buf.items) catch {};
                            if (c.error_msg) |m| {
                                self.gpa.free(m);
                                c.error_msg = null;
                            }
                        },
                        .key => {
                            c.key.insert(self.gpa, tmp.buf.items) catch {};
                            if (c.error_msg) |m| {
                                self.gpa.free(m);
                                c.error_msg = null;
                            }
                        },
                        .provider => {},
                    }
                },
                .models => |*m| {
                    m.query.insertSanitized(self.gpa, text, false) catch return;
                    rebuildModelFilter(self, m);
                },
                .strength => {},
                .context => |*c| {
                    c.input.insertSanitized(self.gpa, text, false) catch return;
                    if (c.error_msg) |old| {
                        self.gpa.free(old);
                        c.error_msg = null;
                    }
                },
                .sessions => {},
                .approval => {},
                .permissions => {},
                .question => |*q| {
                    q.custom.insertSanitized(self.gpa, text, false) catch return;
                    q.selected = q.current().options.items.len;
                    q.typing = true;
                },
                .skills => {},
                .skill_install => |*st| {
                    st.input.insertSanitized(self.gpa, text, false) catch return;
                    st.clearError(self.gpa);
                },
            }
        }
        return;
    }
    self.input.insertSanitized(self.gpa, text, true) catch return;
    clampAuto(self);
}

fn handleEscape(self: *App, loop: anytype) void {
    if (self.popup != null) {
        if (self.popup) |*p| {
            if (p.* == .approval) {
                // Esc denies the pending tool instead of silently dismissing.
                _ = resolveApproval(self, false, loop);
                return;
            }
            if (p.* == .permissions) {
                // Esc denies folder access instead of silently dismissing.
                _ = resolvePermissions(self, .deny, loop);
                return;
            }
            if (p.* == .question) {
                // Esc cancels the question without answering it.
                questionCancel(self, &p.question, loop);
                return;
            }
            if (p.* == .connect and p.connect.verifying) {
                // Esc cancels an in-flight verification and closes the popup.
                closePopup(self);
                return;
            }
        }
        closePopup(self);
        return;
    }
    if (autoCount(self) > 0) {
        self.input.clear();
        self.auto_selected = 0;
        return;
    }
    if (self.streaming) {
        if (self.last_esc_ms >= 0 and self.now_ms - self.last_esc_ms <= 500) {
            self.last_esc_ms = -1_000_000;
            self.esc_hint_until_ms = 0;
            requestStop(self);
        } else {
            self.last_esc_ms = self.now_ms;
            self.esc_hint_until_ms = self.now_ms + 500;
        }
        return;
    }
    self.last_esc_ms = -1_000_000;
    self.esc_hint_until_ms = 0;
    clearSelection(self);
}

// ---------------------------------------------------------------------------
// Mouse handling and selection
// ---------------------------------------------------------------------------

fn linesLen(self: *const App) usize {
    return if (self.has_lay) self.lay.lines.items.len else 0;
}

fn lineAtRow(self: *const App, row: i32) usize {
    const n = linesLen(self);
    if (n == 0) return 0;
    const ty: i32 = if (self.has_lay) self.lay.transcript_y else 0;
    var li: i32 = @as(i32, @intCast(self.lay.top_line)) + (row - ty);
    if (li < 0) li = 0;
    if (li >= @as(i32, @intCast(n))) li = @as(i32, @intCast(n)) - 1;
    return @intCast(li);
}

fn offAt(self: *const App, col: i32, li: usize) usize {
    if (!self.has_lay or li >= self.lay.lines.items.len) return 0;
    const vl = self.lay.lines.items[li];
    if (!vl.kind.selectable()) return 0;
    const text = vl.text;
    const margin: i32 = @intCast(self.lay.margin);
    const content_w: i32 = @intCast(self.lay.content_w);
    const inset: i32 = if (vl.kind == .user_line) 2 else 0;
    const x0: i32 = margin + inset;
    const cw: i32 = @max(content_w - inset, 0);
    if (col <= x0) return 0;
    const target = col - x0;
    if (target >= cw) return text.len;
    var cx: i32 = 0;
    var it = vaxis.unicode.graphemeIterator(text);
    while (it.next()) |g| {
        const gw: i32 = @intCast(ui.swidth(g.bytes(text), self.method));
        if (gw == 0) continue;
        if (cx + gw > target) return g.start;
        cx += gw;
    }
    return text.len;
}

fn updateSelectionFocus(self: *App, col: i32, row: i32) void {
    if (!self.has_lay) return;
    const ty: i32 = self.lay.transcript_y;
    const th: i32 = self.lay.transcript_h;
    const n = self.lay.lines.items.len;
    if (row < ty) {
        self.sel.focus_line = @min(self.lay.top_line, n -| 1);
        self.sel.focus_off = 0;
        self.sel.auto_dir = -1;
    } else if (row >= ty + th) {
        const last = @min(self.lay.top_line + self.lay.transcript_h, n);
        const li = last -| 1;
        self.sel.focus_line = li;
        self.sel.focus_off = if (n > 0) self.lay.lines.items[li].text.len else 0;
        self.sel.auto_dir = 1;
    } else {
        self.sel.auto_dir = 0;
        const li = lineAtRow(self, row);
        self.sel.focus_line = li;
        self.sel.focus_off = offAt(self, col, li);
    }
}

fn selectionAutoScroll(self: *App) void {
    if (!self.sel.active or self.sel.auto_dir == 0 or !self.has_lay) return;
    scrollBy(self, self.sel.auto_dir);
    const n = self.lay.lines.items.len;
    if (n == 0) return;
    if (self.sel.auto_dir < 0) {
        self.sel.focus_line = @min(self.lay.top_line, n - 1);
        self.sel.focus_off = 0;
    } else {
        const last = @min(self.lay.top_line + self.lay.transcript_h, n);
        const li = last -| 1;
        self.sel.focus_line = li;
        self.sel.focus_off = self.lay.lines.items[li].text.len;
    }
}

fn selectionText(self: *App) ?[]u8 {
    const r = selectionRange(self) orelse return null;
    if (!self.has_lay) return null;
    const lines = self.lay.lines.items;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(self.gpa);
    var wrote_any = false;
    var li = r.first_line;
    while (li <= r.last_line) : (li += 1) {
        if (li >= lines.len) break;
        const vl = lines[li];
        if (!vl.kind.selectable()) continue;
        const text = vl.text;
        var start: usize = 0;
        var end: usize = text.len;
        if (li == r.first_line) start = @min(r.first_off, text.len);
        if (li == r.last_line) end = @min(r.last_off, text.len);
        if (end < start) end = start;
        if (li != r.first_line and li == r.last_line and end == 0) break;
        if (!wrote_any) {
            out.appendSlice(self.gpa, text[start..end]) catch return null;
            wrote_any = true;
        } else {
            out.append(self.gpa, '\n') catch return null;
            out.appendSlice(self.gpa, text[start..end]) catch return null;
        }
    }
    if (!wrote_any) {
        out.deinit(self.gpa);
        return null;
    }
    return out.toOwnedSlice(self.gpa) catch {
        out.deinit(self.gpa);
        return null;
    };
}

fn toggleToolAt(self: *App, li: usize) bool {
    if (!self.has_lay or li >= self.lay.lines.items.len) return false;
    const vl = self.lay.lines.items[li];
    if (vl.tool == null) return false;
    if (vl.kind != .tool_group and vl.kind != .tool_row and vl.kind != .tool_out and vl.kind != .tool_hint) return false;
    if (vl.entry >= self.entries.items.len) return false;
    const entry = &self.entries.items[vl.entry];
    if (entry.* != .assistant) return false;
    const tools = entry.assistant.tools.items;
    const ti = vl.tool.?;
    if (ti >= tools.len) return false;
    if (vl.kind == .tool_group) {
        tools[ti].group_open = !tools[ti].group_open;
    } else {
        tools[ti].expanded = !tools[ti].expanded;
    }
    return true;
}

fn toggleThoughtAt(self: *App, li: usize) bool {
    if (!self.has_lay or li >= self.lay.lines.items.len) return false;
    const vl = self.lay.lines.items[li];
    if (vl.kind != .thought and vl.kind != .thought_text) return false;
    if (vl.entry >= self.entries.items.len) return false;
    const entry = &self.entries.items[vl.entry];
    if (entry.* != .assistant) return false;
    if (entry.assistant.reasoning.items.len == 0) return false;
    entry.assistant.thought_expanded = !entry.assistant.thought_expanded;
    return true;
}

fn handleMouse(
    self: *App,
    m: vaxis.Mouse,
    vx: *vaxis.Vaxis,
    tty_writer: *std.Io.Writer,
    loop: anytype,
) void {
    const col: i32 = m.col;
    const row: i32 = m.row;
    if (row < 0) return;

    if (m.type == .press) {
        switch (m.button) {
            .wheel_up => {
                if (self.popup != null) popupWheel(self, -1) else scrollBy(self, -3);
                return;
            },
            .wheel_down => {
                if (self.popup != null) popupWheel(self, 1) else scrollBy(self, 3);
                return;
            },
            else => {},
        }
    }

    if (self.popup != null) {
        if (m.type == .press and m.button == .left) popupClick(self, col, row, loop);
        return;
    }

    if (!self.has_lay) return;
    const lay = &self.lay;

    // Autocomplete list click: pick the command.
    if (lay.auto) |g| {
        if (m.type == .press and m.button == .left) {
            if (col >= g.x and col < g.x + g.w and row >= g.list_y and row < g.list_y + @as(i32, g.list_h)) {
                const idx: usize = @intCast(row - g.list_y);
                if (autoCommandAt(self, idx)) |cmd| {
                    self.input.clear();
                    self.auto_selected = 0;
                    runCommand(self, cmd, loop);
                }
                return;
            }
        }
    }

    if (m.type == .press and m.button == .left) {
        // Strength label in the header cycles reasoning effort.
        if (row == 0 and col >= lay.strength_x0 and col < lay.strength_x1) {
            cycleStrength(self);
            return;
        }
        if (row >= lay.transcript_y and row < lay.transcript_y + @as(i32, lay.transcript_h)) {
            const li = lineAtRow(self, row);
            self.sel = .{
                .active = true,
                .has = true,
                .anchor_line = li,
                .anchor_off = offAt(self, col, li),
                .focus_line = li,
                .focus_off = offAt(self, col, li),
                .auto_dir = 0,
            };
        } else {
            clearSelection(self);
        }
        return;
    }

    if (m.type == .drag or (m.type == .motion and self.sel.active)) {
        if (!self.sel.active) return;
        // Only track left-button drags.
        if (m.button != .left and m.button != .none) return;
        updateSelectionFocus(self, col, row);
        return;
    }

    if (m.type == .release and m.button == .left) {
        if (!self.sel.active) return;
        updateSelectionFocus(self, col, row);
        self.sel.active = false;
        self.sel.auto_dir = 0;
        const moved = self.sel.focus_line != self.sel.anchor_line or self.sel.focus_off != self.sel.anchor_off;
        if (moved) {
            if (selectionText(self)) |text| {
                defer self.gpa.free(text);
                if (text.len > 0) {
                    _ = clipboard.copy(self.io, self.gpa, vx, tty_writer, self.env, text);
                    self.copied_until_ms = self.now_ms + 1500;
                }
            }
        } else {
            const anchor = self.sel.anchor_line;
            const offset = anchor -| self.lay.top_line;
            const changed = toggleToolAt(self, anchor) or toggleThoughtAt(self, anchor);
            if (changed and self.has_lay) {
                // Keep the clicked line at the same screen row: expanding a
                // block grows the transcript and would otherwise scroll it away.
                rebuildLayout(self, self.lay.width, self.lay.height);
                const desired = anchor -| offset;
                self.scroll_top = @min(desired, self.lay.max_top);
                self.follow = self.scroll_top >= self.lay.max_top;
                self.lay.top_line = self.scroll_top;
            }
            clearSelection(self);
        }
    }
}

// ---------------------------------------------------------------------------
// Tick
// ---------------------------------------------------------------------------

pub fn tick(self: *App) void {
    self.now_ms = nowMs(self.io);
    if (self.demo) demoTick(self);
    if (self.streaming and !self.compacting and self.stop_requested_ms != 0 and self.now_ms - self.stop_requested_ms >= 400) {
        // Worker has not reported back yet; keep the partial text and stop waiting.
        finalizeStream(self);
    }
    if (self.sel.active and self.sel.auto_dir != 0) selectionAutoScroll(self);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "sanitizeToolOutput strips ANSI, progress bars and consecutive duplicates" {
    const gpa = std.testing.allocator;
    const raw = "\x1b[31mred\x1b[0m\r\n10%\r50%\r100%\nsame\nsame\nkeep\n\n\n";
    const clean = try sanitizeToolOutput(gpa, raw);
    defer gpa.free(clean);
    try std.testing.expectEqualStrings("red\n100%\nsame\nkeep\n", clean);
}

test "makeToolStub produces compact single-line summaries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const read = try makeToolStub(a, "read_file", "{\"path\":\"src/main.rs\"}", "1\ta\n2\tb\n3\tc\n", .done);
    try std.testing.expectEqualStrings("[Output truncated: read src/main.rs (3 lines)]", read);

    const grep = try makeToolStub(a, "grep", "{\"pattern\":\"foo\"}", "a.txt:1:x\na.txt:2:y\nb.txt:3:z\n", .done);
    try std.testing.expectEqualStrings("[grep \"foo\": 3 matches in 2 files]", grep);

    const test_out = try makeToolStub(a, "shell", "{\"command\":\"cargo test --quiet\"}", "lots of output\n", .done);
    try std.testing.expectEqualStrings("[cargo test passed]", test_out);
}

test "PinnedState render includes all four sections" {
    var ps: PinnedState = .{
        .goal = @constCast("fix context rot"),
        .files_modified = @constCast("src/app.zig: pruning"),
        .decisions = @constCast("no new dependencies"),
        .pending_steps = @constCast("run tests"),
    };
    const text = try ps.render(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "Goal: fix context rot") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Files modified (and why): src/app.zig: pruning") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Key constraints/decisions: no new dependencies") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Pending steps: run tests") != null);
}

test "resolveSoftLimit defaults to 65 percent and honors override" {
    try std.testing.expectEqual(@as(?u64, 130000), resolveSoftLimit(200000, null));
    try std.testing.expectEqual(@as(?u64, 100000), resolveSoftLimit(200000, 100000));
    try std.testing.expectEqual(@as(?u64, 50000), resolveSoftLimit(null, 50000));
    try std.testing.expectEqual(@as(?u64, null), resolveSoftLimit(null, null));
    try std.testing.expectEqual(@as(?u64, 1), resolveSoftLimit(1, null));
}

test "parseContextLimit parses k and M suffixes and rejects invalid input" {
    try std.testing.expectEqual(@as(?u64, 150000), parseContextLimit("150k"));
    try std.testing.expectEqual(@as(?u64, 150000), parseContextLimit(" 150K "));
    try std.testing.expectEqual(@as(?u64, 150000), parseContextLimit("150000"));
    try std.testing.expectEqual(@as(?u64, 1000000), parseContextLimit("1M"));
    try std.testing.expectEqual(@as(?u64, null), parseContextLimit(""));
    try std.testing.expectEqual(@as(?u64, null), parseContextLimit("0"));
    try std.testing.expectEqual(@as(?u64, null), parseContextLimit("abc"));
    try std.testing.expectEqual(@as(?u64, null), parseContextLimit("k"));
    try std.testing.expectEqual(@as(?u64, null), parseContextLimit("-5k"));
    try std.testing.expectEqual(@as(?u64, null), parseContextLimit("1.5m"));
}

test "resolveContextLimit honors provider caps and unknown-limit overrides" {
    try std.testing.expectEqual(@as(u64, 200000), resolveContextLimit(null, null));
    try std.testing.expectEqual(@as(u64, 1000000), resolveContextLimit(null, 1000000));
    try std.testing.expectEqual(@as(u64, 150000), resolveContextLimit(200000, 150000));
    try std.testing.expectEqual(@as(u64, 200000), resolveContextLimit(200000, 250000));
    try std.testing.expectEqual(@as(u64, 200000), resolveContextLimit(200000, null));
    try std.testing.expectEqual(@as(u64, 200000), resolveContextLimit(200000, 0));
}

test "folderCovers respects path boundaries" {
    try std.testing.expect(folderCovers("/etc", "/etc"));
    try std.testing.expect(folderCovers("/etc", "/etc/passwd"));
    try std.testing.expect(folderCovers("/etc", "/etc/ssl/certs"));
    try std.testing.expect(!folderCovers("/etc", "/etc2/passwd"));
    try std.testing.expect(!folderCovers("/etc", "/"));
    try std.testing.expect(folderCovers("/", "/etc/passwd"));
    try std.testing.expect(folderCovers("/tmp/a", "/tmp/a/sub/file"));
    try std.testing.expect(!folderCovers("/tmp/a", "/tmp/ab/file"));
}

test "permission choices map to the three popup rows" {
    try std.testing.expectEqual(PermissionChoice.allow_once, permissionChoiceAt(0));
    try std.testing.expectEqual(PermissionChoice.allow_always, permissionChoiceAt(1));
    try std.testing.expectEqual(PermissionChoice.deny, permissionChoiceAt(2));
    try std.testing.expectEqual(PermissionChoice.deny, permissionChoiceAt(99));
    try std.testing.expectEqualStrings("Allow Once", permission_options[0]);
    try std.testing.expectEqualStrings("Allow Always (for this conversation only)", permission_options[1]);
    try std.testing.expectEqualStrings("Deny", permission_options[2]);
}

test "collectToolFolders extracts outside paths, explicit requests and reasons" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const cwd = buf[0..n];
    const parent = std.fs.path.dirname(cwd).?;
    const outside_dir = try std.fs.path.join(gpa, &.{ parent, "zaid-perm-outside" });
    defer gpa.free(outside_dir);
    const outside_file = try std.fs.path.join(gpa, &.{ outside_dir, "secret.txt" });
    defer gpa.free(outside_file);

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("HOME", parent);

    var app: App = undefined;
    app.io = io;
    app.gpa = gpa;
    app.env = &env;
    app.cwd = @constCast(cwd);
    app.allowed_folders = .empty;
    app.once_folders = .empty;
    defer clearFolderLists(&app);

    // Inside-project file paths do not request folder permission.
    {
        var folders: std.ArrayList([]u8) = .empty;
        defer freeFolderList(gpa, &folders);
        const explicit = try collectToolFolders(&app, "read_file", "{\"path\":\"inside.txt\"}", &folders);
        try std.testing.expect(!explicit);
        try std.testing.expectEqual(@as(usize, 0), folders.items.len);
    }

    // Reading an outside file requests its parent folder.
    {
        var folders: std.ArrayList([]u8) = .empty;
        defer freeFolderList(gpa, &folders);
        const args = try std.fmt.allocPrint(gpa, "{{\"path\":\"{s}\"}}", .{outside_file});
        defer gpa.free(args);
        const explicit = try collectToolFolders(&app, "read_file", args, &folders);
        try std.testing.expect(!explicit);
        try std.testing.expectEqual(@as(usize, 1), folders.items.len);
        try std.testing.expectEqualStrings(outside_dir, folders.items[0]);
    }

    // Listing an outside folder requests that folder.
    {
        var folders: std.ArrayList([]u8) = .empty;
        defer freeFolderList(gpa, &folders);
        const args = try std.fmt.allocPrint(gpa, "{{\"path\":\"{s}\"}}", .{outside_dir});
        defer gpa.free(args);
        const explicit = try collectToolFolders(&app, "list_dir", args, &folders);
        try std.testing.expect(!explicit);
        try std.testing.expectEqual(@as(usize, 1), folders.items.len);
        try std.testing.expectEqualStrings(outside_dir, folders.items[0]);
    }

    // Moving from inside to outside requests only the outside destination parent.
    {
        var folders: std.ArrayList([]u8) = .empty;
        defer freeFolderList(gpa, &folders);
        const args = try std.fmt.allocPrint(gpa, "{{\"from\":\"inside.txt\",\"to\":\"{s}\"}}", .{outside_file});
        defer gpa.free(args);
        const explicit = try collectToolFolders(&app, "move_file", args, &folders);
        try std.testing.expect(!explicit);
        try std.testing.expectEqual(@as(usize, 1), folders.items.len);
        try std.testing.expectEqualStrings(outside_dir, folders.items[0]);
    }

    // Home-relative paths resolve against HOME, not the project folder.
    {
        var folders: std.ArrayList([]u8) = .empty;
        defer freeFolderList(gpa, &folders);
        const explicit = try collectToolFolders(&app, "read_file", "{\"path\":\"~/notes.txt\"}", &folders);
        try std.testing.expect(!explicit);
        try std.testing.expectEqual(@as(usize, 1), folders.items.len);
        try std.testing.expectEqualStrings(parent, folders.items[0]);
    }

    // Shell commands inside the project stay automatic; outside paths request folders.
    {
        var folders: std.ArrayList([]u8) = .empty;
        defer freeFolderList(gpa, &folders);
        _ = try collectToolFolders(&app, "shell", "{\"command\":\"ls src && cat README.md\"}", &folders);
        try std.testing.expectEqual(@as(usize, 0), folders.items.len);
    }
    {
        var folders: std.ArrayList([]u8) = .empty;
        defer freeFolderList(gpa, &folders);
        _ = try collectToolFolders(&app, "shell", "{\"command\":\"cat /etc/passwd 2>/dev/null\"}", &folders);
        try std.testing.expectEqual(@as(usize, 1), folders.items.len);
        try std.testing.expectEqualStrings("/etc", folders.items[0]);
    }
    {
        var folders: std.ArrayList([]u8) = .empty;
        defer freeFolderList(gpa, &folders);
        const args = try std.fmt.allocPrint(gpa, "{{\"command\":\"cat {s}\",\"timeout\":5}}", .{outside_file});
        defer gpa.free(args);
        _ = try collectToolFolders(&app, "bash", args, &folders);
        try std.testing.expectEqual(@as(usize, 1), folders.items.len);
        try std.testing.expectEqualStrings(outside_dir, folders.items[0]);
    }

    // Code Mode snippets also get checked for outside paths.
    {
        var folders: std.ArrayList([]u8) = .empty;
        defer freeFolderList(gpa, &folders);
        const args = try std.fmt.allocPrint(gpa, "{{\"code\":\"const x = \\\"inside.txt\\\"; await tools.read_file({{path: \\\"{s}\\\"}})\"}}", .{outside_file});
        defer gpa.free(args);
        _ = try collectToolFolders(&app, "execute", args, &folders);
        try std.testing.expectEqual(@as(usize, 1), folders.items.len);
        try std.testing.expectEqualStrings(outside_dir, folders.items[0]);
    }

    // Explicit permissions requests for the project folder itself are already allowed.
    {
        var folders: std.ArrayList([]u8) = .empty;
        defer freeFolderList(gpa, &folders);
        const explicit = try collectToolFolders(&app, "permissions", "{\"folders\":[\".\"]}", &folders);
        try std.testing.expect(explicit);
        try std.testing.expectEqual(@as(usize, 0), folders.items.len);
    }

    // Explicit permissions tool returns resolved folders and its reason.
    {
        var folders: std.ArrayList([]u8) = .empty;
        defer freeFolderList(gpa, &folders);
        const args = try std.fmt.allocPrint(gpa, "{{\"folders\":[\"{s}\",\"{s}\"],\"reason\":\"inspect config\"}}", .{ outside_dir, outside_file });
        defer gpa.free(args);
        const explicit = try collectToolFolders(&app, "permissions", args, &folders);
        try std.testing.expect(explicit);
        try std.testing.expectEqual(@as(usize, 2), folders.items.len);
        try std.testing.expectEqualStrings(outside_dir, folders.items[0]);
        try std.testing.expectEqualStrings(outside_file, folders.items[1]);
        const reason = extractReason(gpa, args).?;
        defer gpa.free(reason);
        try std.testing.expectEqualStrings("inspect config", reason);
    }
}

test "folder grants cover children and one-shot grants are consumed" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const cwd = buf[0..n];
    const parent = std.fs.path.dirname(cwd).?;
    const outside_dir = try std.fs.path.join(gpa, &.{ parent, "zaid-perm-grant" });
    defer gpa.free(outside_dir);
    const outside_file = try std.fs.path.join(gpa, &.{ outside_dir, "file.txt" });
    defer gpa.free(outside_file);
    const child_dir = try std.fs.path.join(gpa, &.{ outside_dir, "child" });
    defer gpa.free(child_dir);

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("HOME", parent);

    var app: App = undefined;
    app.io = io;
    app.gpa = gpa;
    app.env = &env;
    app.cwd = @constCast(cwd);
    app.allowed_folders = .empty;
    app.once_folders = .empty;
    defer clearFolderLists(&app);

    const always = [_][]u8{@constCast(outside_dir)};
    grantFolders(&app, &app.allowed_folders, &always);
    try std.testing.expect(folderListCovers(app.allowed_folders.items, outside_dir));
    try std.testing.expect(folderListCovers(app.allowed_folders.items, child_dir));
    try std.testing.expect(folderListCovers(app.allowed_folders.items, outside_file));

    const once = [_][]u8{@constCast(outside_dir)};
    grantFolders(&app, &app.once_folders, &once);
    try std.testing.expect(folderListCovers(app.once_folders.items, outside_dir));
    const args = try std.fmt.allocPrint(gpa, "{{\"path\":\"{s}\"}}", .{outside_file});
    defer gpa.free(args);
    consumeOnceForTool(&app, "read_file", args);
    try std.testing.expectEqual(@as(usize, 0), app.once_folders.items.len);
    // Already-allowed folders remain granted.
    try std.testing.expect(folderListCovers(app.allowed_folders.items, outside_dir));
}
