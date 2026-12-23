const std = @import("std");
const Io = std.Io;

pub const Strength = enum {
    off,
    low,
    medium,
    high,

    pub fn next(self: Strength) Strength {
        return switch (self) {
            .off => .low,
            .low => .medium,
            .medium => .high,
            .high => .off,
        };
    }

    pub fn label(self: Strength) []const u8 {
        return @tagName(self);
    }

    pub fn parse(s: []const u8) Strength {
        return std.meta.stringToEnum(Strength, s) orelse .off;
    }

    pub fn all() []const Strength {
        return &.{ .off, .low, .medium, .high };
    }

    pub fn indexOf(self: Strength) usize {
        for (all(), 0..) |s, i| {
            if (s == self) return i;
        }
        return 0;
    }
};

pub const ProviderKind = enum {
    openai,
    anthropic,
    gemini,
    deepseek,
    nvidia,
    openrouter,
    groq,
    mistral,
    xai,
    together,
    fireworks,
    ollama,
    lmstudio,
    custom,

    pub fn label(self: ProviderKind) []const u8 {
        return switch (self) {
            .openai => "OpenAI",
            .anthropic => "Anthropic (Claude)",
            .gemini => "Google Gemini",
            .deepseek => "DeepSeek",
            .nvidia => "NVIDIA NIM",
            .openrouter => "OpenRouter",
            .groq => "Groq",
            .mistral => "Mistral",
            .xai => "xAI (Grok)",
            .together => "Together AI",
            .fireworks => "Fireworks AI",
            .ollama => "Ollama",
            .lmstudio => "LM Studio",
            .custom => "Custom",
        };
    }

    pub fn defaultBaseUrl(self: ProviderKind) []const u8 {
        return switch (self) {
            .openai => "https://api.openai.com/v1",
            .anthropic => "https://api.anthropic.com/v1",
            .gemini => "https://generativelanguage.googleapis.com/v1beta/openai",
            .deepseek => "https://api.deepseek.com/v1",
            .nvidia => "https://integrate.api.nvidia.com/v1",
            .openrouter => "https://openrouter.ai/api/v1",
            .groq => "https://api.groq.com/openai/v1",
            .mistral => "https://api.mistral.ai/v1",
            .xai => "https://api.x.ai/v1",
            .together => "https://api.together.xyz/v1",
            .fireworks => "https://api.fireworks.ai/inference/v1",
            .ollama => "http://localhost:11434/v1",
            .lmstudio => "http://localhost:1234/v1",
            .custom => "",
        };
    }

    pub fn keyOptional(self: ProviderKind) bool {
        return self == .ollama or self == .lmstudio;
    }

    pub fn parse(s: []const u8) ?ProviderKind {
        return std.meta.stringToEnum(ProviderKind, s);
    }

    pub fn all() []const ProviderKind {
        return &.{
            .openai,     .anthropic, .gemini,   .deepseek, .nvidia,
            .openrouter, .groq,      .mistral,  .xai,      .together,
            .fireworks,  .ollama,    .lmstudio, .custom,
        };
    }
};

/// Fallback context cap when the provider does not report one for the model.
pub const default_context_length: u64 = 200_000;

pub const Config = struct {
    provider: ProviderKind = .openai,
    base_url: []const u8 = "",
    api_key: []const u8 = "",
    model: []const u8 = "",
    context_length: ?u64 = null,
    /// User-chosen context limit from `/context`. Kept separate from the
    /// provider-reported `context_length` so it can be validated against it.
    context_override: ?u64 = null,
    /// Auto-compaction trigger as an estimated token count. Null means 65% of
    /// the active model's context cap.
    soft_context_limit: ?u64 = null,
    strength: Strength = .off,

    pub fn deinit(self: *Config, gpa: std.mem.Allocator) void {
        freeStr(gpa, self.base_url);
        freeStr(gpa, self.api_key);
        freeStr(gpa, self.model);
        self.* = .{};
    }

    pub fn duplicate(self: Config, gpa: std.mem.Allocator) !Config {
        var out: Config = self;
        out.base_url = "";
        out.api_key = "";
        out.model = "";
        errdefer out.deinit(gpa);
        try out.setBaseUrl(gpa, self.base_url);
        try out.setApiKey(gpa, self.api_key);
        try out.setModel(gpa, self.model);
        return out;
    }

    pub fn setBaseUrl(self: *Config, gpa: std.mem.Allocator, value: []const u8) !void {
        try replaceStr(gpa, &self.base_url, value);
    }

    pub fn setApiKey(self: *Config, gpa: std.mem.Allocator, value: []const u8) !void {
        try replaceStr(gpa, &self.api_key, value);
    }

    pub fn setModel(self: *Config, gpa: std.mem.Allocator, value: []const u8) !void {
        try replaceStr(gpa, &self.model, value);
    }

    pub fn isConnected(self: Config) bool {
        return self.base_url.len > 0;
    }

    pub fn providerLabel(self: Config) []const u8 {
        if (!self.isConnected()) return "Not connected";
        return self.provider.label();
    }

    pub fn load(gpa: std.mem.Allocator, io: Io, path: []const u8) Config {
        const data = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20)) catch return .{};
        defer gpa.free(data);

        var parsed = std.json.parseFromSlice(DiskConfig, gpa, data, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = true,
        }) catch return .{};
        defer parsed.deinit();
        const d = parsed.value;

        var out: Config = .{
            .provider = ProviderKind.parse(d.provider) orelse .openai,
            .context_length = d.context_length,
            .context_override = d.context_override,
            .soft_context_limit = d.soft_context_limit,
            .strength = Strength.parse(d.strength),
        };
        out.setBaseUrl(gpa, d.base_url) catch {
            out.deinit(gpa);
            return .{};
        };
        out.setApiKey(gpa, d.api_key) catch {
            out.deinit(gpa);
            return .{};
        };
        out.setModel(gpa, d.model) catch {
            out.deinit(gpa);
            return .{};
        };
        return out;
    }

    pub fn save(self: Config, io: Io, gpa: std.mem.Allocator, path: []const u8) !void {
        const disk: DiskConfig = .{
            .provider = @tagName(self.provider),
            .base_url = self.base_url,
            .api_key = self.api_key,
            .model = self.model,
            .context_length = self.context_length,
            .context_override = self.context_override,
            .soft_context_limit = self.soft_context_limit,
            .strength = @tagName(self.strength),
        };
        const data = try std.json.Stringify.valueAlloc(gpa, disk, .{ .whitespace = .indent_2 });
        defer gpa.free(data);
        try writePrivateFile(io, path, data);
    }
};

const DiskConfig = struct {
    provider: []const u8 = "openai",
    base_url: []const u8 = "",
    api_key: []const u8 = "",
    model: []const u8 = "",
    context_length: ?u64 = null,
    context_override: ?u64 = null,
    soft_context_limit: ?u64 = null,
    strength: []const u8 = "off",
};

fn freeStr(gpa: std.mem.Allocator, s: []const u8) void {
    if (s.len > 0) gpa.free(s);
}

fn replaceStr(gpa: std.mem.Allocator, slot: *[]const u8, value: []const u8) !void {
    if (value.len == 0) {
        freeStr(gpa, slot.*);
        slot.* = "";
        return;
    }
    const dup = try gpa.dupe(u8, value);
    freeStr(gpa, slot.*);
    slot.* = dup;
}

/// Create parent directories (0700) and atomically write `data` with mode 0600.
pub fn writePrivateFile(io: Io, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |dir_path| {
        if (dir_path.len > 0) {
            _ = try Io.Dir.cwd().createDirPathStatus(io, dir_path, .fromMode(0o700));
        }
    }
    var af = try Io.Dir.cwd().createFileAtomic(io, path, .{
        .permissions = .fromMode(0o600),
        .replace = true,
    });
    defer af.deinit(io);
    try af.file.writeStreamingAll(io, data);
    try af.replace(io);
}

pub fn homeDir(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) ![]u8 {
    if (env.get("HOME")) |h| return gpa.dupe(u8, h);
    return error.NoHomeDir;
}

pub fn configDir(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) ![]u8 {
    if (env.get("XDG_CONFIG_HOME")) |x| {
        if (x.len > 0) return std.fs.path.join(gpa, &.{ x, "zaid" });
    }
    const home = try homeDir(gpa, env);
    defer gpa.free(home);
    return std.fs.path.join(gpa, &.{ home, ".config", "zaid" });
}

pub fn dataDir(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) ![]u8 {
    if (env.get("XDG_DATA_HOME")) |x| {
        if (x.len > 0) return std.fs.path.join(gpa, &.{ x, "zaid" });
    }
    const home = try homeDir(gpa, env);
    defer gpa.free(home);
    return std.fs.path.join(gpa, &.{ home, ".local", "share", "zaid" });
}

test "strength cycle" {
    try std.testing.expectEqual(Strength.low, Strength.off.next());
    try std.testing.expectEqual(Strength.medium, Strength.low.next());
    try std.testing.expectEqual(Strength.high, Strength.medium.next());
    try std.testing.expectEqual(Strength.off, Strength.high.next());
}

test "config save and load roundtrip with 0600 mode" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const path = try std.fs.path.join(gpa, &.{ buf[0..n], "conf", "config.json" });
    defer gpa.free(path);

    var cfg: Config = .{
        .provider = .openrouter,
        .context_length = 128000,
        .context_override = 96000,
        .soft_context_limit = 64000,
        .strength = .high,
    };
    defer cfg.deinit(gpa);
    try cfg.setBaseUrl(gpa, "https://openrouter.ai/api/v1");
    try cfg.setApiKey(gpa, "sk-secret-123");
    try cfg.setModel(gpa, "some/model");
    try cfg.save(io, gpa, path);

    var loaded = Config.load(gpa, io, path);
    defer loaded.deinit(gpa);
    try std.testing.expectEqual(ProviderKind.openrouter, loaded.provider);
    try std.testing.expectEqualStrings("https://openrouter.ai/api/v1", loaded.base_url);
    try std.testing.expectEqualStrings("sk-secret-123", loaded.api_key);
    try std.testing.expectEqualStrings("some/model", loaded.model);
    try std.testing.expectEqual(@as(?u64, 128000), loaded.context_length);
    try std.testing.expectEqual(@as(?u64, 96000), loaded.context_override);
    try std.testing.expectEqual(@as(?u64, 64000), loaded.soft_context_limit);
    try std.testing.expectEqual(Strength.high, loaded.strength);

    const st = try Io.Dir.cwd().statFile(io, path, .{});
    try std.testing.expectEqual(@as(u32, 0o600), st.permissions.toMode() & 0o777);
}

test "missing config returns defaults" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var cfg = Config.load(gpa, io, "/nonexistent/zaid/config.json");
    defer cfg.deinit(gpa);
    try std.testing.expect(!cfg.isConnected());
    try std.testing.expectEqual(ProviderKind.openai, cfg.provider);
}
