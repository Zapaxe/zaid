//! Tools the model can call: file tools (read_file, write_file, move_file,
//! list_dir, make_dir), search (glob, grep), command execution (shell/bash),
//! Code Mode JavaScript (execute), URL fetching (webfetch), and reusable
//! skills (skill). Every tool is executed synchronously on the UI thread after
//! the user approves it; paths are resolved relative to the session's working
//! directory. `declarations_json` is the OpenAI `tools` array sent with chat
//! requests.

const std = @import("std");
const Io = std.Io;
const skills = @import("skills.zig");

pub const declarations_json =
    \\[
    \\  {
    \\    "type": "function",
    \\    "function": {
    \\      "name": "read_file",
    \\      "description": "Read a text file. Paths are relative to the project folder unless absolute. Returns the file's lines with line numbers.",
    \\      "parameters": {
    \\        "type": "object",
    \\        "properties": {
    \\          "path": {"type": "string", "description": "File path to read"},
    \\          "start_line": {"type": "integer", "description": "First line to read (1-based, optional)"},
    \\          "max_lines": {"type": "integer", "description": "Maximum number of lines to return (optional, default 400)"}
    \\        },
    \\        "required": ["path"]
    \\      }
    \\    }
    \\  },
    \\  {
    \\    "type": "function",
    \\    "function": {
    \\      "name": "write_file",
    \\      "description": "Create or overwrite a text file with the given content. Parent folders are created if needed.",
    \\      "parameters": {
    \\        "type": "object",
    \\        "properties": {
    \\          "path": {"type": "string", "description": "File path to write"},
    \\          "content": {"type": "string", "description": "Full text content of the file"}
    \\        },
    \\        "required": ["path", "content"]
    \\      }
    \\    }
    \\  },
    \\  {
    \\    "type": "function",
    \\    "function": {
    \\      "name": "move_file",
    \\      "description": "Move or rename a file or folder to a new path. Parent folders of the destination are created if needed.",
    \\      "parameters": {
    \\        "type": "object",
    \\        "properties": {
    \\          "from": {"type": "string", "description": "Existing path to move"},
    \\          "to": {"type": "string", "description": "New path"}
    \\        },
    \\        "required": ["from", "to"]
    \\      }
    \\    }
    \\  },
    \\  {
    \\    "type": "function",
    \\    "function": {
    \\      "name": "list_dir",
    \\      "description": "Open a folder and list its files and subfolders. Use an empty path or \".\" for the project folder.",
    \\      "parameters": {
    \\        "type": "object",
    \\        "properties": {
    \\          "path": {"type": "string", "description": "Folder path to list (optional, default project folder)"}
    \\        }
    \\      }
    \\    }
    \\  },
    \\  {
    \\    "type": "function",
    \\    "function": {
    \\      "name": "make_dir",
    \\      "description": "Create a new folder, including any missing parent folders.",
    \\      "parameters": {
    \\        "type": "object",
    \\        "properties": {
    \\          "path": {"type": "string", "description": "Folder path to create"}
    \\        },
    \\        "required": ["path"]
    \\      }
    \\    }
    \\  },
    \\  {
    \\    "type": "function",
    \\    "function": {
    \\      "name": "glob",
    \\      "description": "Find files matching a glob pattern (for example \"**/*.zig\" or \"src/*.txt\"). Returns matching paths relative to the project folder. Defaults to 100 files max and a 30 second timeout.",
    \\      "parameters": {
    \\        "type": "object",
    \\        "properties": {
    \\          "pattern": {"type": "string", "description": "Glob pattern to match"},
    \\          "path": {"type": "string", "description": "Folder to search in (optional, default project folder)"},
    \\          "hidden": {"type": "boolean", "description": "Include hidden files and folders (optional, default false)"},
    \\          "limit": {"type": "integer", "description": "Maximum files to return (optional, default 100, max 1000)"}
    \\        },
    \\        "required": ["pattern"]
    \\      }
    \\    }
    \\  },
    \\  {
    \\    "type": "function",
    \\    "function": {
    \\      "name": "grep",
    \\      "description": "Search file contents using a regular expression or literal string. Returns matching file paths, line numbers, and preview lines. Defaults to 100 matches max.",
    \\      "parameters": {
    \\        "type": "object",
    \\        "properties": {
    \\          "pattern": {"type": "string", "description": "Regular expression or literal string to search for"},
    \\          "path": {"type": "string", "description": "File or folder to search (optional, default project folder)"},
    \\          "include": {"type": "string", "description": "Glob pattern for files to include, for example \"*.zig\" (optional)"},
    \\          "caseSensitive": {"type": "boolean", "description": "Match case sensitively (optional, default false)"},
    \\          "literal": {"type": "boolean", "description": "Treat pattern as a literal string instead of a regex (optional, default false)"},
    \\          "limit": {"type": "integer", "description": "Maximum matches to return (optional, default 100, max 1000)"}
    \\        },
    \\        "required": ["pattern"]
    \\      }
    \\    }
    \\  },
    \\  {
    \\    "type": "function",
    \\    "function": {
    \\      "name": "shell",
    \\      "description": "Run a shell command with bash in the project folder. Returns standard output and error, plus an exit code note when the command fails. Default timeout 120 seconds.",
    \\      "parameters": {
    \\        "type": "object",
    \\        "properties": {
    \\          "command": {"type": "string", "description": "Shell command to run"},
    \\          "timeout": {"type": "integer", "description": "Timeout in seconds (optional, default 120, max 600)"}
    \\        },
    \\        "required": ["command"]
    \\      }
    \\    }
    \\  },
    \\  {
    \\    "type": "function",
    \\    "function": {
    \\      "name": "bash",
    \\      "description": "Alias for shell: run a shell command with bash in the project folder.",
    \\      "parameters": {
    \\        "type": "object",
    \\        "properties": {
    \\          "command": {"type": "string", "description": "Shell command to run"},
    \\          "timeout": {"type": "integer", "description": "Timeout in seconds (optional, default 120, max 600)"}
    \\        },
    \\        "required": ["command"]
    \\      }
    \\    }
    \\  },
    \\  {
    \\    "type": "function",
    \\    "function": {
    \\      "name": "execute",
    \\      "description": "Run JavaScript in Code Mode. Call other tools with await tools.<name>({...}) and combine them in parallel with Promise.all without flooding the context with intermediate results. No direct filesystem access, imports, or timers; fetch is available for HTTP requests.",
    \\      "parameters": {
    \\        "type": "object",
    \\        "properties": {
    \\          "code": {"type": "string", "description": "JavaScript code to run; a single expression is returned, or use return inside statements"}
    \\        },
    \\        "required": ["code"]
    \\      }
    \\    }
    \\  },
    \\  {
    \\    "type": "function",
    \\    "function": {
    \\      "name": "webfetch",
    \\      "description": "Fetch a single HTTP/HTTPS URL. HTML is converted to Markdown by default; formats are markdown, text, or html. Plain text, JSON, and XML are returned as-is. Supports timeouts up to 120 seconds.",
    \\      "parameters": {
    \\        "type": "object",
    \\        "properties": {
    \\          "url": {"type": "string", "description": "HTTP or HTTPS URL to fetch"},
    \\          "format": {"type": "string", "enum": ["markdown", "text", "html"], "description": "Output format (optional, default markdown)"},
    \\          "timeout": {"type": "integer", "description": "Timeout in seconds (optional, default 30, max 120)"}
    \\        },
    \\        "required": ["url"]
    \\      }
    \\    }
    \\  },
    \\  {
    \\    "type": "function",
    \\    "function": {
    \\      "name": "skill",
    \\      "description": "Load a reusable skill's instructions by name, or list installed skills when name is omitted. Skills contain task-specific guidance the user installed; follow the loaded skill's instructions for the current task.",
    \\      "parameters": {
    \\        "type": "object",
    \\        "properties": {
    \\          "name": {"type": "string", "description": "Skill name to load (optional; omit to list available skills)"}
    \\        }
    \\      }
    \\    }
    \\  },
    \\  {
    \\    "type": "function",
    \\    "function": {
    \\      "name": "update_state",
    \\      "description": "Update the pinned working state kept outside chat history and injected before the latest user message. Use for the current goal, files modified and why, key constraints/decisions, and pending next steps. Omit fields to leave them unchanged; pass an empty string to clear a field.",
    \\      "parameters": {
    \\        "type": "object",
    \\        "properties": {
    \\          "goal": {"type": "string", "description": "Current goal"},
    \\          "files_modified": {"type": "string", "description": "Files modified and why"},
    \\          "decisions": {"type": "string", "description": "Key constraints and decisions"},
    \\          "pending_steps": {"type": "string", "description": "Pending next steps"}
    \\        }
    \\      }
    \\    }
    \\  },
    \\  {
    \\    "type": "function",
    \\    "function": {
    \\      "name": "ask_user",
    \\      "description": "Ask the user one or more questions when you need a decision, preference, or missing information. Provide concise options when useful; the user can always choose or type a custom answer. Supports multi-select options and optional questions that the user may skip.",
    \\      "parameters": {
    \\        "type": "object",
    \\        "properties": {
    \\          "question": {"type": "string", "description": "The question to ask the user (single-question shorthand)"},
    \\          "options": {
    \\            "type": "array",
    \\            "items": {"type": "string"},
    \\            "description": "Optional suggested answers for a single question (at most 16). The user can always type a custom answer."
    \\          },
    \\          "multi_select": {"type": "boolean", "description": "Allow choosing more than one option for the single question (optional, default false)"},
    \\          "required": {"type": "boolean", "description": "Whether the single question must be answered (optional, default true)"},
    \\          "questions": {
    \\            "type": "array",
    \\            "description": "Ask multiple questions in one call (1-8 items), in order.",
    \\            "items": {
    \\              "type": "object",
    \\              "properties": {
    \\                "question": {"type": "string", "description": "The question to ask the user"},
    \\                "options": {
    \\                  "type": "array",
    \\                  "items": {"type": "string"},
    \\                  "description": "Optional suggested answers (at most 16)"
    \\                },
    \\                "multi_select": {"type": "boolean", "description": "Allow choosing more than one option (optional, default false)"},
    \\                "required": {"type": "boolean", "description": "Whether the question must be answered (optional, default true)"}
    \\              },
    \\              "required": ["question"]
    \\            }
    \\          }
    \\        }
    \\      }
    \\    }
    \\  },
    \\  {
    \\    "type": "function",
    \\    "function": {
    \\      "name": "propose_plan",
    \\      "description": "Present a concrete plan for the user to approve. In plan mode, mutating tools stay blocked until the user approves a plan. Include the steps and, when useful, the files that will change.",
    \\      "parameters": {
    \\        "type": "object",
    \\        "properties": {
    \\          "plan": {"type": "string", "description": "The proposed plan, as concise steps"},
    \\          "files": {
    \\            "type": "array",
    \\            "items": {"type": "string"},
    \\            "description": "Files expected to change (optional)"
    \\          }
    \\        },
    \\        "required": ["plan"]
    \\      }
    \\    }
    \\  },
    \\  {
    \\    "type": "function",
    \\    "function": {
    \\      "name": "permissions",
    \\      "description": "Ask the user for permission to access one or more folders outside the project folder. The user can allow once, allow always for this conversation, or deny. File tools also prompt automatically when given an outside path.",
    \\      "parameters": {
    \\        "type": "object",
    \\        "properties": {
    \\          "folders": {
    \\            "type": "array",
    \\            "items": {"type": "string"},
    \\            "description": "Folder paths the model wants to access"
    \\          },
    \\          "reason": {"type": "string", "description": "Why access to these folders is needed (optional)"}
    \\        },
    \\        "required": ["folders"]
    \\      }
    \\    }
    \\  }
    \\]
;

pub const max_read_bytes: usize = 256 * 1024;
pub const max_write_bytes: usize = 4 * 1024 * 1024;
pub const default_read_lines: usize = 400;
pub const max_read_lines: usize = 2000;
pub const max_list_entries: usize = 500;
pub const default_glob_limit: usize = 100;
pub const max_glob_limit: usize = 1000;
pub const glob_timeout_seconds: u32 = 30;
pub const default_grep_limit: usize = 100;
pub const max_grep_limit: usize = 1000;
pub const grep_timeout_seconds: u32 = 30;
pub const shell_timeout_seconds: u32 = 120;
pub const max_shell_timeout_seconds: u32 = 600;
pub const max_shell_output: usize = 1024 * 1024;
pub const max_webfetch_bytes: usize = 2 * 1024 * 1024;
pub const default_webfetch_timeout: u32 = 30;
pub const max_webfetch_timeout: u32 = 120;
pub const max_question_options: usize = 16;
pub const max_questions: usize = 8;
pub const execute_timeout_seconds: u32 = 120;
pub const max_execute_result: usize = 200 * 1024;

pub const Result = struct {
    output: []u8,
    ok: bool,
};

fn oom() []u8 {
    return std.heap.page_allocator.dupe(u8, "Error: out of memory") catch unreachable;
}

fn failFmt(gpa: std.mem.Allocator, comptime fmt: []const u8, args: anytype) Result {
    const s = std.fmt.allocPrint(gpa, fmt, args) catch return .{ .output = oom(), .ok = false };
    return .{ .output = s, .ok = false };
}

fn okFmt(gpa: std.mem.Allocator, comptime fmt: []const u8, args: anytype) Result {
    const s = std.fmt.allocPrint(gpa, fmt, args) catch return .{ .output = oom(), .ok = false };
    return .{ .output = s, .ok = true };
}

fn errText(err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound => "not found",
        error.AccessDenied => "permission denied",
        error.IsDir => "is a folder",
        error.NotDir => "not a folder",
        error.PathAlreadyExists => "already exists",
        error.NameTooLong => "path too long",
        error.NoSpaceLeft => "no space left on device",
        error.ReadOnlyFileSystem => "read-only file system",
        error.DirNotEmpty => "folder is not empty",
        error.SymLinkLoop => "too many symbolic links",
        else => @errorName(err),
    };
}

fn strArg(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    if (v != .string) return null;
    return v.string;
}

fn intArg(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        else => null,
    };
}

fn boolArg(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .bool => |b| b,
        .string => |str| if (std.ascii.eqlIgnoreCase(str, "true") or std.mem.eql(u8, str, "1"))
            true
        else if (std.ascii.eqlIgnoreCase(str, "false") or std.mem.eql(u8, str, "0"))
            false
        else
            null,
        .integer => |i| i != 0,
        else => null,
    };
}

fn resolvePath(gpa: std.mem.Allocator, cwd: []const u8, raw: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return error.EmptyPath;
    // `resolve` keeps absolute paths as-is and joins relative ones onto cwd.
    return std.fs.path.resolve(gpa, &.{ cwd, trimmed });
}

fn displayPath(gpa: std.mem.Allocator, cwd: []const u8, abs: []const u8) []const u8 {
    if (std.mem.eql(u8, abs, cwd)) return ".";
    if (abs.len > cwd.len and std.mem.startsWith(u8, abs, cwd) and abs[cwd.len] == '/') {
        return abs[cwd.len + 1 ..];
    }
    _ = gpa;
    return abs;
}

fn ensureParent(io: Io, abs: []const u8) !void {
    const parent = std.fs.path.dirname(abs) orelse return;
    const st = Io.Dir.cwd().statFile(io, parent, .{}) catch |err| switch (err) {
        error.FileNotFound => {
            _ = try Io.Dir.cwd().createDirPathStatus(io, parent, .fromMode(0o755));
            return;
        },
        else => return err,
    };
    if (st.kind != .directory) return error.NotDir;
}

fn looksBinary(data: []const u8) bool {
    const probe = data[0..@min(data.len, 4096)];
    for (probe) |c| {
        if (c == 0) return true;
    }
    return false;
}

/// Execute one tool call. `arguments` is the raw JSON argument string from the
/// model. The returned output is always allocated and is also what gets sent
/// back to the model; `ok` is false when the tool itself reported an error.
pub fn execute(gpa: std.mem.Allocator, io: Io, cwd: []const u8, name: []const u8, arguments: []const u8) Result {
    return executeWithEnv(gpa, io, null, cwd, name, arguments);
}

/// Like `execute`, but passes the session environment to subprocesses and
/// Code Mode tools. `env` may be null to inherit the process environment.
pub fn executeWithEnv(
    gpa: std.mem.Allocator,
    io: Io,
    env: ?*const std.process.Environ.Map,
    cwd: []const u8,
    name: []const u8,
    arguments: []const u8,
) Result {
    return executeWithEnvAndSkills(gpa, io, env, cwd, null, name, arguments);
}

/// Like `executeWithEnv`, but also exposes installed skills from `skills_dir`.
pub fn executeWithEnvAndSkills(
    gpa: std.mem.Allocator,
    io: Io,
    env: ?*const std.process.Environ.Map,
    cwd: []const u8,
    skills_dir: ?[]const u8,
    name: []const u8,
    arguments: []const u8,
) Result {
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, arguments, .{}) catch {
        return failFmt(gpa, "Error: invalid JSON arguments for {s}", .{name});
    };
    defer parsed.deinit();
    if (parsed.value != .object) return failFmt(gpa, "Error: arguments for {s} must be a JSON object", .{name});
    const obj = parsed.value.object;

    if (std.mem.eql(u8, name, "read_file")) return readFile(gpa, io, cwd, obj);
    if (std.mem.eql(u8, name, "write_file")) return writeFile(gpa, io, cwd, obj);
    if (std.mem.eql(u8, name, "move_file")) return moveFile(gpa, io, cwd, obj);
    if (std.mem.eql(u8, name, "list_dir")) return listDir(gpa, io, cwd, obj);
    if (std.mem.eql(u8, name, "make_dir")) return makeDir(gpa, io, cwd, obj);
    if (std.mem.eql(u8, name, "glob")) return globTool(gpa, io, cwd, obj);
    if (std.mem.eql(u8, name, "grep")) return grepTool(gpa, io, env, cwd, obj);
    if (std.mem.eql(u8, name, "shell") or std.mem.eql(u8, name, "bash")) return shellTool(gpa, io, env, cwd, obj);
    if (std.mem.eql(u8, name, "execute")) return executeTool(gpa, io, env, cwd, skills_dir, obj);
    if (std.mem.eql(u8, name, "webfetch")) return webFetchTool(gpa, io, env, cwd, obj);
    if (std.mem.eql(u8, name, "skill")) return skillTool(gpa, io, skills_dir, obj);
    if (std.mem.eql(u8, name, "permissions")) return permissionsTool(gpa, obj);
    if (std.mem.eql(u8, name, "ask_user")) return askUserTool(gpa, obj);
    if (std.mem.eql(u8, name, "propose_plan")) return proposePlanTool(gpa, obj);
    return failFmt(gpa, "Error: unknown tool \"{s}\"", .{name});
}

fn skillTool(
    gpa: std.mem.Allocator,
    io: Io,
    skills_dir: ?[]const u8,
    obj: std.json.ObjectMap,
) Result {
    const dir = skills_dir orelse return failFmt(gpa, "Error: skills directory is not available", .{});
    const raw_name = strArg(obj, "name");
    const requested = if (raw_name) |r| std.mem.trim(u8, r, " \t\r\n") else "";

    if (requested.len == 0) {
        const items = skills.loadAll(io, gpa, dir) catch |err| {
            return failFmt(gpa, "Error: could not list skills: {s}", .{errText(err)});
        };
        defer skills.freeSummaries(gpa, items);
        const text = skills.listingText(gpa, items) catch return .{ .output = oom(), .ok = false };
        return .{ .output = text, .ok = true };
    }

    if (!skills.isValidName(requested)) {
        return failFmt(gpa, "Error: invalid skill name \"{s}\"", .{requested});
    }
    const loaded = skills.readSkill(io, gpa, dir, requested) catch |err| {
        return failFmt(gpa, "Error: could not read skill \"{s}\": {s}", .{ requested, errText(err) });
    };
    if (loaded) |text| return .{ .output = text, .ok = true };

    const items = skills.loadAll(io, gpa, dir) catch |err| {
        return failFmt(gpa, "Error: skill \"{s}\" was not found: {s}", .{ requested, errText(err) });
    };
    defer skills.freeSummaries(gpa, items);
    if (items.len == 0) {
        return failFmt(gpa, "Error: skill \"{s}\" was not found. No skills are installed; the user can add one with /skill-install.", .{requested});
    }
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w = &aw.writer;
    w.print("Error: skill \"{s}\" was not found. Available skills:", .{requested}) catch return .{ .output = oom(), .ok = false };
    for (items) |s| {
        w.print(" {s},", .{s.name}) catch return .{ .output = oom(), .ok = false };
    }
    return .{ .output = aw.toOwnedSlice() catch oom(), .ok = false };
}

pub const AskQuestion = struct {
    question: []u8,
    options: std.ArrayList([]u8) = .empty,
    multi_select: bool = false,
    required: bool = true,

    pub fn deinit(self: *AskQuestion, gpa: std.mem.Allocator) void {
        gpa.free(self.question);
        for (self.options.items) |o| gpa.free(o);
        self.options.deinit(gpa);
        self.* = undefined;
    }
};

pub const AskUserArgs = struct {
    questions: std.ArrayList(AskQuestion) = .empty,

    pub fn deinit(self: *AskUserArgs, gpa: std.mem.Allocator) void {
        for (self.questions.items) |*q| q.deinit(gpa);
        self.questions.deinit(gpa);
        self.* = undefined;
    }
};

const QuestionParseError = error{
    InvalidQuestion,
    InvalidOptions,
    InvalidOption,
    TooManyOptions,
    InvalidQuestions,
    TooManyQuestions,
    InvalidQuestionObject,
    InvalidRequired,
    InvalidMultiSelect,
    InvalidMultiSelectOptions,
    ConflictingQuestionArgs,
    OutOfMemory,
};

fn parseQuestionOptions(gpa: std.mem.Allocator, obj: std.json.ObjectMap, out: *std.ArrayList([]u8)) QuestionParseError!void {
    const ov = obj.get("options") orelse return;
    if (ov == .null) return;
    if (ov != .array) return error.InvalidOptions;
    if (ov.array.items.len > max_question_options) return error.TooManyOptions;
    for (ov.array.items) |item| {
        if (item != .string) return error.InvalidOption;
        const trimmed = std.mem.trim(u8, item.string, " \t\r\n");
        if (trimmed.len == 0) return error.InvalidOption;
        const dup = gpa.dupe(u8, trimmed) catch return error.OutOfMemory;
        out.append(gpa, dup) catch {
            gpa.free(dup);
            return error.OutOfMemory;
        };
    }
}

fn parseBoolField(obj: std.json.ObjectMap, key: []const u8, default_value: bool, err: QuestionParseError) QuestionParseError!bool {
    const v = obj.get(key) orelse return default_value;
    return switch (v) {
        .bool => |b| b,
        else => err,
    };
}

fn parseAskQuestion(gpa: std.mem.Allocator, obj: std.json.ObjectMap) QuestionParseError!AskQuestion {
    const raw_q = strArg(obj, "question") orelse return error.InvalidQuestionObject;
    const q = std.mem.trim(u8, raw_q, " \t\r\n");
    if (q.len == 0) return error.InvalidQuestionObject;
    var item: AskQuestion = .{ .question = gpa.dupe(u8, q) catch return error.OutOfMemory };
    errdefer item.deinit(gpa);
    try parseQuestionOptions(gpa, obj, &item.options);
    item.multi_select = try parseBoolField(obj, "multi_select", false, error.InvalidMultiSelect);
    item.required = try parseBoolField(obj, "required", true, error.InvalidRequired);
    if (item.multi_select and item.options.items.len == 0) return error.InvalidMultiSelectOptions;
    return item;
}

fn parseAskUserObject(gpa: std.mem.Allocator, obj: std.json.ObjectMap) QuestionParseError!AskUserArgs {
    var out: AskUserArgs = .{};
    errdefer out.deinit(gpa);

    if (obj.get("questions")) |qv| {
        if (obj.get("question") != null or obj.get("options") != null or
            obj.get("multi_select") != null or obj.get("required") != null)
        {
            return error.ConflictingQuestionArgs;
        }
        if (qv != .array) return error.InvalidQuestions;
        const items = qv.array.items;
        if (items.len == 0) return error.InvalidQuestions;
        if (items.len > max_questions) return error.TooManyQuestions;
        for (items) |it| {
            if (it != .object) return error.InvalidQuestionObject;
            const item = try parseAskQuestion(gpa, it.object);
            out.questions.append(gpa, item) catch return error.OutOfMemory;
        }
        return out;
    }

    const raw_q = strArg(obj, "question") orelse return error.InvalidQuestion;
    const q = std.mem.trim(u8, raw_q, " \t\r\n");
    if (q.len == 0) return error.InvalidQuestion;
    var item: AskQuestion = .{ .question = gpa.dupe(u8, q) catch return error.OutOfMemory };
    errdefer item.deinit(gpa);
    try parseQuestionOptions(gpa, obj, &item.options);
    item.multi_select = try parseBoolField(obj, "multi_select", false, error.InvalidMultiSelect);
    item.required = try parseBoolField(obj, "required", true, error.InvalidRequired);
    if (item.multi_select and item.options.items.len == 0) return error.InvalidMultiSelectOptions;
    out.questions.append(gpa, item) catch return error.OutOfMemory;
    return out;
}

/// Parse and validate an `ask_user` tool call. The returned strings are owned
/// by the caller.
pub fn parseAskUser(gpa: std.mem.Allocator, arguments: []const u8) !AskUserArgs {
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, arguments, .{}) catch return error.InvalidJson;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidArguments;
    return parseAskUserObject(gpa, parsed.value.object);
}

fn askUserTool(gpa: std.mem.Allocator, obj: std.json.ObjectMap) Result {
    var parsed = parseAskUserObject(gpa, obj) catch |err| switch (err) {
        error.InvalidQuestion => return failFmt(gpa, "Error: ask_user needs a non-empty \"question\" string", .{}),
        error.InvalidOptions => return failFmt(gpa, "Error: ask_user \"options\" must be an array of strings", .{}),
        error.InvalidOption => return failFmt(gpa, "Error: ask_user \"options\" must contain non-empty strings", .{}),
        error.TooManyOptions => return failFmt(gpa, "Error: ask_user supports at most {d} options", .{max_question_options}),
        error.InvalidQuestions => return failFmt(gpa, "Error: ask_user \"questions\" must be a non-empty array of question objects", .{}),
        error.TooManyQuestions => return failFmt(gpa, "Error: ask_user supports at most {d} questions", .{max_questions}),
        error.InvalidQuestionObject => return failFmt(gpa, "Error: ask_user each question must be an object with a non-empty \"question\" string", .{}),
        error.InvalidRequired => return failFmt(gpa, "Error: ask_user \"required\" must be a boolean", .{}),
        error.InvalidMultiSelect => return failFmt(gpa, "Error: ask_user \"multi_select\" must be a boolean", .{}),
        error.InvalidMultiSelectOptions => return failFmt(gpa, "Error: ask_user multi_select questions need at least one option", .{}),
        error.ConflictingQuestionArgs => return failFmt(gpa, "Error: ask_user cannot combine \"questions\" with top-level \"question\", \"options\", \"multi_select\" or \"required\"", .{}),
        error.OutOfMemory => return .{ .output = oom(), .ok = false },
    };
    parsed.deinit(gpa);
    return failFmt(gpa, "Error: ask_user can only be answered interactively by the user", .{});
}

pub const ProposePlanArgs = struct {
    plan: []u8,
    files: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *ProposePlanArgs, gpa: std.mem.Allocator) void {
        gpa.free(self.plan);
        for (self.files.items) |f| gpa.free(f);
        self.files.deinit(gpa);
        self.* = undefined;
    }
};

fn parseProposePlanObject(gpa: std.mem.Allocator, obj: std.json.ObjectMap) !ProposePlanArgs {
    const raw = strArg(obj, "plan") orelse return error.InvalidPlan;
    const plan = std.mem.trim(u8, raw, " \t\r\n");
    if (plan.len == 0) return error.InvalidPlan;
    var out: ProposePlanArgs = .{ .plan = try gpa.dupe(u8, plan) };
    errdefer out.deinit(gpa);
    if (obj.get("files")) |fv| {
        if (fv == .null) return out;
        if (fv != .array) return error.InvalidPlanFiles;
        for (fv.array.items) |item| {
            if (item != .string) return error.InvalidPlanFile;
            const trimmed = std.mem.trim(u8, item.string, " \t\r\n");
            if (trimmed.len == 0) return error.InvalidPlanFile;
            const dup = try gpa.dupe(u8, trimmed);
            out.files.append(gpa, dup) catch {
                gpa.free(dup);
                return error.OutOfMemory;
            };
        }
    }
    return out;
}

pub fn parseProposePlan(gpa: std.mem.Allocator, arguments: []const u8) !ProposePlanArgs {
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, arguments, .{}) catch return error.InvalidJson;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidArguments;
    return parseProposePlanObject(gpa, parsed.value.object);
}

fn proposePlanTool(gpa: std.mem.Allocator, obj: std.json.ObjectMap) Result {
    var parsed = parseProposePlanObject(gpa, obj) catch |err| switch (err) {
        error.InvalidPlan => return failFmt(gpa, "Error: propose_plan needs a non-empty \"plan\" string", .{}),
        error.InvalidPlanFiles => return failFmt(gpa, "Error: propose_plan \"files\" must be an array of strings", .{}),
        error.InvalidPlanFile => return failFmt(gpa, "Error: propose_plan \"files\" must contain non-empty strings", .{}),
        error.OutOfMemory => return .{ .output = oom(), .ok = false },
    };
    parsed.deinit(gpa);
    return failFmt(gpa, "Error: propose_plan can only be approved interactively by the user", .{});
}

fn permissionsTool(gpa: std.mem.Allocator, obj: std.json.ObjectMap) Result {
    var count: usize = 0;
    if (obj.get("folders")) |v| {
        if (v != .array) return failFmt(gpa, "Error: permissions \"folders\" must be an array of folder paths", .{});
        for (v.array.items) |item| {
            if (item != .string or std.mem.trim(u8, item.string, " \t\r\n").len == 0) {
                return failFmt(gpa, "Error: permissions \"folders\" must contain non-empty folder paths", .{});
            }
            count += 1;
        }
    } else if (strArg(obj, "folder") orelse strArg(obj, "path")) |p| {
        if (std.mem.trim(u8, p, " \t\r\n").len == 0) {
            return failFmt(gpa, "Error: permissions needs at least one folder path", .{});
        }
        count = 1;
    }
    if (count == 0) return failFmt(gpa, "Error: permissions needs a \"folders\" array", .{});
    return okFmt(gpa, "Permission request for {d} folder{s} was handled by the user.", .{ count, if (count == 1) "" else "s" });
}

fn readFile(gpa: std.mem.Allocator, io: Io, cwd: []const u8, obj: std.json.ObjectMap) Result {
    const raw_path = strArg(obj, "path") orelse return failFmt(gpa, "Error: read_file needs a \"path\" string", .{});
    const abs = resolvePath(gpa, cwd, raw_path) catch |err| {
        return failFmt(gpa, "Error: cannot resolve path: {s}", .{errText(err)});
    };
    defer gpa.free(abs);
    const disp = displayPath(gpa, cwd, abs);

    const st = Io.Dir.cwd().statFile(io, abs, .{}) catch |err| {
        return failFmt(gpa, "Error: {s}: {s}", .{ disp, errText(err) });
    };
    if (st.kind == .directory) return failFmt(gpa, "Error: {s} is a folder (use list_dir to open it)", .{disp});
    if (st.kind != .file) return failFmt(gpa, "Error: {s} is not a regular file", .{disp});

    var file = Io.Dir.cwd().openFile(io, abs, .{ .mode = .read_only }) catch |err| {
        return failFmt(gpa, "Error: {s}: {s}", .{ disp, errText(err) });
    };
    defer file.close(io);
    var rbuf: [16 * 1024]u8 = undefined;
    var reader = file.reader(io, &rbuf);
    // Read one byte past the cap so we can tell whether the file was cut off.
    const buf = reader.interface.allocRemaining(gpa, .limited(max_read_bytes + 1)) catch |err| {
        return failFmt(gpa, "Error: {s}: {s}", .{ disp, errText(err) });
    };
    defer gpa.free(buf);
    const truncated_bytes = buf.len > max_read_bytes;
    const content = buf[0..@min(buf.len, max_read_bytes)];

    if (looksBinary(content)) {
        return okFmt(gpa, "[{s} is a binary file, {d} bytes; not shown]", .{ disp, st.size });
    }

    const start_line: usize = blk: {
        const n = intArg(obj, "start_line") orelse 1;
        break :blk if (n > 0) @as(usize, @intCast(n)) else 1;
    };
    const max_lines: usize = blk: {
        const n = intArg(obj, "max_lines") orelse @as(i64, @intCast(default_read_lines));
        if (n <= 0) break :blk default_read_lines;
        break :blk @min(@as(usize, @intCast(n)), max_read_lines);
    };

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w = &aw.writer;

    var line_no: usize = 0;
    var shown: usize = 0;
    var last_line_end: usize = 0;
    var total_lines: usize = 0;
    var pos: usize = 0;
    while (pos < content.len or (pos == 0 and content.len == 0)) {
        const nl = std.mem.indexOfScalarPos(u8, content, pos, '\n');
        const end = nl orelse content.len;
        line_no += 1;
        const line = content[pos..end];
        if (line_no >= start_line and shown < max_lines) {
            const clean = if (line.len > 0 and line[line.len - 1] == '\r') line[0 .. line.len - 1] else line;
            w.print("{d:>5}\t{s}\n", .{ line_no, clean }) catch return .{ .output = oom(), .ok = false };
            shown += 1;
            last_line_end = line_no;
        }
        total_lines = line_no;
        if (nl) |i| {
            pos = i + 1;
            if (pos >= content.len) break; // trailing newline: no extra empty line
        } else break;
    }

    if (shown == 0) {
        if (truncated_bytes) {
            return okFmt(gpa, "[{s}: no lines at or after line {d} (file truncated at {d} bytes)]", .{ disp, start_line, max_read_bytes });
        }
        return okFmt(gpa, "[{s} is empty]", .{disp});
    }
    if (truncated_bytes) {
        w.print("[file truncated at {d} bytes]\n", .{max_read_bytes}) catch {};
    }
    if (last_line_end < total_lines and shown >= max_lines) {
        w.print("[showing lines {d}-{d} of {d}; use start_line to read more]\n", .{ start_line, last_line_end, total_lines }) catch {};
    } else if (truncated_bytes) {
        w.print("[read up to line {d}]\n", .{last_line_end}) catch {};
    }
    const owned = aw.toOwnedSlice() catch return .{ .output = oom(), .ok = false };
    return .{ .output = owned, .ok = true };
}

fn writeFile(gpa: std.mem.Allocator, io: Io, cwd: []const u8, obj: std.json.ObjectMap) Result {
    const raw_path = strArg(obj, "path") orelse return failFmt(gpa, "Error: write_file needs a \"path\" string", .{});
    const content = strArg(obj, "content") orelse return failFmt(gpa, "Error: write_file needs a \"content\" string", .{});
    if (content.len > max_write_bytes) {
        return failFmt(gpa, "Error: content is too large ({d} bytes, limit {d})", .{ content.len, max_write_bytes });
    }
    const abs = resolvePath(gpa, cwd, raw_path) catch |err| {
        return failFmt(gpa, "Error: cannot resolve path: {s}", .{errText(err)});
    };
    defer gpa.free(abs);
    const disp = displayPath(gpa, cwd, abs);

    if (Io.Dir.cwd().statFile(io, abs, .{})) |st| {
        if (st.kind == .directory) return failFmt(gpa, "Error: {s} is a folder", .{disp});
    } else |_| {}
    ensureParent(io, abs) catch |err| return failFmt(gpa, "Error: cannot create parent folder: {s}", .{errText(err)});

    var file = Io.Dir.cwd().createFile(io, abs, .{}) catch |err| {
        return failFmt(gpa, "Error: {s}: {s}", .{ disp, errText(err) });
    };
    defer file.close(io);
    file.writeStreamingAll(io, content) catch |err| {
        return failFmt(gpa, "Error writing {s}: {s}", .{ disp, errText(err) });
    };
    return okFmt(gpa, "Wrote {d} byte{s} to {s}.", .{ content.len, if (content.len == 1) "" else "s", disp });
}

fn moveFile(gpa: std.mem.Allocator, io: Io, cwd: []const u8, obj: std.json.ObjectMap) Result {
    const raw_from = strArg(obj, "from") orelse strArg(obj, "source") orelse strArg(obj, "src") orelse
        return failFmt(gpa, "Error: move_file needs a \"from\" path", .{});
    const raw_to = strArg(obj, "to") orelse strArg(obj, "destination") orelse strArg(obj, "dest") orelse
        return failFmt(gpa, "Error: move_file needs a \"to\" path", .{});
    const abs_from = resolvePath(gpa, cwd, raw_from) catch |err| {
        return failFmt(gpa, "Error: cannot resolve source path: {s}", .{errText(err)});
    };
    defer gpa.free(abs_from);
    const abs_to = resolvePath(gpa, cwd, raw_to) catch |err| {
        return failFmt(gpa, "Error: cannot resolve destination path: {s}", .{errText(err)});
    };
    defer gpa.free(abs_to);
    const disp_from = displayPath(gpa, cwd, abs_from);
    const disp_to = displayPath(gpa, cwd, abs_to);

    _ = Io.Dir.cwd().statFile(io, abs_from, .{}) catch |err| {
        return failFmt(gpa, "Error: {s}: {s}", .{ disp_from, errText(err) });
    };
    if (std.mem.eql(u8, abs_from, abs_to)) return failFmt(gpa, "Error: source and destination are the same path ({s})", .{disp_to});
    ensureParent(io, abs_to) catch |err| return failFmt(gpa, "Error: cannot create destination folder: {s}", .{errText(err)});

    Io.Dir.cwd().rename(abs_from, Io.Dir.cwd(), abs_to, io) catch |err| {
        return failFmt(gpa, "Error moving {s} to {s}: {s}", .{ disp_from, disp_to, errText(err) });
    };
    return okFmt(gpa, "Moved {s} to {s}.", .{ disp_from, disp_to });
}

fn listDir(gpa: std.mem.Allocator, io: Io, cwd: []const u8, obj: std.json.ObjectMap) Result {
    const raw_path = strArg(obj, "path") orelse ".";
    const abs = if (std.mem.trim(u8, raw_path, " \t\r\n").len == 0)
        gpa.dupe(u8, cwd) catch return .{ .output = oom(), .ok = false }
    else
        resolvePath(gpa, cwd, raw_path) catch |err| {
            return failFmt(gpa, "Error: cannot resolve path: {s}", .{errText(err)});
        };
    defer gpa.free(abs);
    const disp = displayPath(gpa, cwd, abs);

    var dir = Io.Dir.cwd().openDir(io, abs, .{ .iterate = true }) catch |err| {
        return failFmt(gpa, "Error: {s}: {s}", .{ disp, errText(err) });
    };
    defer dir.close(io);

    const Entry = struct { name: []u8, kind: std.Io.File.Kind, size: u64 };
    var entries: std.ArrayList(Entry) = .empty;
    defer {
        for (entries.items) |e| gpa.free(e.name);
        entries.deinit(gpa);
    }

    var it = dir.iterate();
    var total: usize = 0;
    while (it.next(io) catch |err| return failFmt(gpa, "Error listing {s}: {s}", .{ disp, errText(err) })) |ent| {
        total += 1;
        var kind = ent.kind;
        var size: u64 = 0;
        // Some filesystems report .unknown from the directory entry; stat it.
        if (kind == .unknown) {
            const full = std.fs.path.join(gpa, &.{ abs, ent.name }) catch return .{ .output = oom(), .ok = false };
            defer gpa.free(full);
            if (Io.Dir.cwd().statFile(io, full, .{})) |st| {
                kind = st.kind;
                size = st.size;
            } else |_| {}
        } else if (kind == .file) {
            const full = std.fs.path.join(gpa, &.{ abs, ent.name }) catch return .{ .output = oom(), .ok = false };
            defer gpa.free(full);
            if (Io.Dir.cwd().statFile(io, full, .{})) |st| size = st.size else |_| {}
        }
        if (entries.items.len >= max_list_entries and kind != .directory) continue;
        const dup = gpa.dupe(u8, ent.name) catch return .{ .output = oom(), .ok = false };
        entries.append(gpa, .{ .name = dup, .kind = kind, .size = size }) catch {
            gpa.free(dup);
            return .{ .output = oom(), .ok = false };
        };
    }

    const Sorter = struct {
        fn less(_: void, a: Entry, b: Entry) bool {
            const a_dir = a.kind == .directory;
            const b_dir = b.kind == .directory;
            if (a_dir != b_dir) return a_dir;
            return std.mem.lessThan(u8, a.name, b.name);
        }
    };
    std.mem.sort(Entry, entries.items, {}, Sorter.less);

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w = &aw.writer;
    w.print("Folder: {s}\n", .{disp}) catch return .{ .output = oom(), .ok = false };
    if (entries.items.len == 0) {
        w.print("(empty folder)\n", .{}) catch {};
    }
    var shown: usize = 0;
    for (entries.items) |e| {
        if (shown >= max_list_entries) break;
        shown += 1;
        if (e.kind == .directory) {
            w.print("d  {s}/\n", .{e.name}) catch return .{ .output = oom(), .ok = false };
        } else if (e.kind == .sym_link) {
            w.print("l  {s}\n", .{e.name}) catch return .{ .output = oom(), .ok = false };
        } else {
            w.print("-  {s} ({d} bytes)\n", .{ e.name, e.size }) catch return .{ .output = oom(), .ok = false };
        }
    }
    if (entries.items.len > max_list_entries or total > max_list_entries) {
        if (total > max_list_entries) {
            w.print("[showing first {d} of {d} entries]\n", .{ shown, total }) catch {};
        }
    }
    const owned = aw.toOwnedSlice() catch return .{ .output = oom(), .ok = false };
    return .{ .output = owned, .ok = true };
}

fn makeDir(gpa: std.mem.Allocator, io: Io, cwd: []const u8, obj: std.json.ObjectMap) Result {
    const raw_path = strArg(obj, "path") orelse return failFmt(gpa, "Error: make_dir needs a \"path\" string", .{});
    const abs = resolvePath(gpa, cwd, raw_path) catch |err| {
        return failFmt(gpa, "Error: cannot resolve path: {s}", .{errText(err)});
    };
    defer gpa.free(abs);
    const disp = displayPath(gpa, cwd, abs);
    const status = Io.Dir.cwd().createDirPathStatus(io, abs, .fromMode(0o755)) catch |err| {
        return failFmt(gpa, "Error: {s}: {s}", .{ disp, errText(err) });
    };
    switch (status) {
        .existed => return okFmt(gpa, "Folder {s} already exists.", .{disp}),
        else => return okFmt(gpa, "Created folder {s}.", .{disp}),
    }
}

// ---------------------------------------------------------------------------
// glob / grep / shell
// ---------------------------------------------------------------------------

fn matchSegment(pat: []const u8, name: []const u8) bool {
    if (pat.len == 0) return name.len == 0;
    switch (pat[0]) {
        '*' => {
            var p: usize = 1;
            while (p < pat.len and pat[p] == '*') p += 1;
            if (p == pat.len) return true;
            var n: usize = 0;
            while (n <= name.len) : (n += 1) {
                if (matchSegment(pat[p..], name[n..])) return true;
            }
            return false;
        },
        '?' => {
            if (name.len == 0) return false;
            return matchSegment(pat[1..], name[1..]);
        },
        '[' => {
            if (name.len == 0) return false;
            var p: usize = 1;
            var negate = false;
            if (p < pat.len and (pat[p] == '!' or pat[p] == '^')) {
                negate = true;
                p += 1;
            }
            var matched = false;
            var first = true;
            var close: ?usize = null;
            while (p < pat.len) {
                if (pat[p] == ']' and !first) {
                    close = p;
                    break;
                }
                first = false;
                if (p + 2 < pat.len and pat[p + 1] == '-' and pat[p + 2] != ']') {
                    const lo = pat[p];
                    const hi = pat[p + 2];
                    const c = name[0];
                    if (c >= lo and c <= hi) matched = true;
                    p += 3;
                } else {
                    if (pat[p] == name[0]) matched = true;
                    p += 1;
                }
            }
            const end = close orelse return false;
            if (matched == negate) return false;
            return matchSegment(pat[end + 1 ..], name[1..]);
        },
        '\\' => {
            if (pat.len < 2 or name.len == 0) return false;
            if (pat[1] != name[0]) return false;
            return matchSegment(pat[2..], name[1..]);
        },
        else => {
            if (name.len == 0 or pat[0] != name[0]) return false;
            return matchSegment(pat[1..], name[1..]);
        },
    }
}

fn matchSegments(pat: []const u8, path: []const u8) bool {
    if (pat.len == 0) return path.len == 0;
    const slash = std.mem.indexOfScalar(u8, pat, '/');
    const seg = if (slash) |s| pat[0..s] else pat;
    const rest_pat = if (slash) |s| pat[s + 1 ..] else "";
    if (std.mem.eql(u8, seg, "**")) {
        if (matchSegments(rest_pat, path)) return true;
        if (path.len == 0) return false;
        const pslash = std.mem.indexOfScalar(u8, path, '/');
        const rest_path = if (pslash) |s| path[s + 1 ..] else "";
        return matchSegments(pat, rest_path);
    }
    if (path.len == 0) return false;
    const pslash = std.mem.indexOfScalar(u8, path, '/');
    const name = if (pslash) |s| path[0..s] else path;
    const rest_path = if (pslash) |s| path[s + 1 ..] else "";
    if (!matchSegment(seg, name)) return false;
    return matchSegments(rest_pat, rest_path);
}

fn patternHasDotSegment(pat: []const u8) bool {
    var it = std.mem.splitScalar(u8, pat, '/');
    while (it.next()) |seg| {
        if (seg.len > 0 and seg[0] == '.') return true;
    }
    return false;
}

const GlobWalk = struct {
    gpa: std.mem.Allocator,
    io: Io,
    base_abs: []const u8,
    base_disp: []const u8,
    pattern: []const u8,
    match_basename: bool,
    include_hidden: bool,
    limit: usize,
    start_ms: i64,
    results: std.ArrayList([]u8) = .empty,
    stopped_limit: bool = false,
    timed_out: bool = false,

    fn timedOut(self: *GlobWalk) bool {
        if (self.timed_out) return true;
        const now = Io.Clock.awake.now(self.io).toMilliseconds();
        if (now - self.start_ms >= @as(i64, glob_timeout_seconds) * 1000) {
            self.timed_out = true;
            return true;
        }
        return false;
    }

    fn add(self: *GlobWalk, rel: []const u8) !void {
        if (self.results.items.len >= self.limit) {
            self.stopped_limit = true;
            return;
        }
        const disp = if (std.mem.eql(u8, self.base_disp, ".") or self.base_disp.len == 0)
            try self.gpa.dupe(u8, rel)
        else
            try std.fmt.allocPrint(self.gpa, "{s}/{s}", .{ self.base_disp, rel });
        self.results.append(self.gpa, disp) catch |err| {
            self.gpa.free(disp);
            return err;
        };
    }

    fn walk(self: *GlobWalk, abs_dir: []const u8, rel: []const u8, depth: usize) !void {
        if (depth > 64) return;
        if (self.stopped_limit or self.timedOut()) return;
        var dir = Io.Dir.cwd().openDir(self.io, abs_dir, .{ .iterate = true }) catch return;
        defer dir.close(self.io);
        var it = dir.iterate();
        while (true) {
            const maybe = it.next(self.io) catch break;
            const ent = maybe orelse break;
            if (self.stopped_limit or self.timedOut()) break;
            if (ent.name.len == 0) continue;
            const hidden = ent.name[0] == '.';
            if (hidden and !self.include_hidden) continue;

            var kind = ent.kind;
            if (kind == .unknown) {
                const full = std.fs.path.join(self.gpa, &.{ abs_dir, ent.name }) catch return error.OutOfMemory;
                defer self.gpa.free(full);
                if (Io.Dir.cwd().statFile(self.io, full, .{})) |st| {
                    kind = st.kind;
                } else |_| {}
            }
            const child_rel = if (rel.len == 0)
                try self.gpa.dupe(u8, ent.name)
            else
                try std.fmt.allocPrint(self.gpa, "{s}/{s}", .{ rel, ent.name });
            defer self.gpa.free(child_rel);

            if (kind == .directory) {
                // Do not follow symlinks; only recurse into real directories.
                const child_abs = std.fs.path.join(self.gpa, &.{ abs_dir, ent.name }) catch return error.OutOfMemory;
                defer self.gpa.free(child_abs);
                try self.walk(child_abs, child_rel, depth + 1);
                continue;
            }
            const matches = matchSegments(self.pattern, child_rel);
            if (matches) try self.add(child_rel);
        }
    }
};

fn globTool(gpa: std.mem.Allocator, io: Io, cwd: []const u8, obj: std.json.ObjectMap) Result {
    const raw_pat = strArg(obj, "pattern") orelse return failFmt(gpa, "Error: glob needs a \"pattern\" string", .{});
    var pat = std.mem.trim(u8, raw_pat, " \t\r\n");
    while (std.mem.startsWith(u8, pat, "./")) pat = pat[2..];
    while (pat.len > 0 and pat[0] == '/') pat = pat[1..];
    while (pat.len > 1 and pat[pat.len - 1] == '/') pat = pat[0 .. pat.len - 1];
    if (pat.len == 0) return failFmt(gpa, "Error: glob needs a non-empty \"pattern\"", .{});

    const raw_path = strArg(obj, "path") orelse ".";
    const trimmed_path = if (std.mem.trim(u8, raw_path, " \t\r\n").len == 0) "." else raw_path;
    const abs = resolvePath(gpa, cwd, trimmed_path) catch |err| {
        return failFmt(gpa, "Error: cannot resolve path: {s}", .{errText(err)});
    };
    defer gpa.free(abs);
    const st = Io.Dir.cwd().statFile(io, abs, .{}) catch |err| {
        return failFmt(gpa, "Error: {s}: {s}", .{ trimmed_path, errText(err) });
    };
    if (st.kind != .directory) return failFmt(gpa, "Error: {s} is not a folder", .{trimmed_path});

    const limit: usize = blk: {
        const n = intArg(obj, "limit") orelse @as(i64, @intCast(default_glob_limit));
        if (n <= 0) break :blk 1;
        break :blk @min(@as(usize, @intCast(n)), max_glob_limit);
    };
    const hidden_arg = boolArg(obj, "hidden") orelse false;
    const disp = displayPath(gpa, cwd, abs);

    var walker = GlobWalk{
        .gpa = gpa,
        .io = io,
        .base_abs = abs,
        .base_disp = disp,
        .pattern = pat,
        .match_basename = std.mem.indexOfScalar(u8, pat, '/') == null,
        .include_hidden = hidden_arg or patternHasDotSegment(pat),
        .limit = limit,
        .start_ms = Io.Clock.awake.now(io).toMilliseconds(),
    };
    defer {
        for (walker.results.items) |p| gpa.free(p);
        walker.results.deinit(gpa);
    }

    walker.walk(abs, "", 0) catch |err| {
        return failFmt(gpa, "Error: glob failed: {s}", .{@errorName(err)});
    };

    std.mem.sort([]u8, walker.results.items, {}, struct {
        fn less(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w = &aw.writer;
    if (walker.timed_out) {
        w.print("Error: glob search timed out after {d}s\n", .{glob_timeout_seconds}) catch return .{ .output = oom(), .ok = false };
    }
    if (walker.results.items.len == 0) {
        if (!walker.timed_out) {
            w.print("No files matched pattern \"{s}\" in {s}.\n", .{ pat, disp }) catch return .{ .output = oom(), .ok = false };
        }
    } else {
        for (walker.results.items) |p| {
            w.print("{s}\n", .{p}) catch return .{ .output = oom(), .ok = false };
        }
        if (walker.stopped_limit) {
            w.print("[limit reached: showing first {d} matches]\n", .{limit}) catch {};
        }
    }
    const owned = aw.toOwnedSlice() catch return .{ .output = oom(), .ok = false };
    return .{ .output = owned, .ok = !walker.timed_out };
}

fn truncatePreview(s: []const u8, max: usize) struct { text: []const u8, cut: bool } {
    if (s.len <= max) return .{ .text = s, .cut = false };
    var end = max;
    while (end > 0 and (s[end] & 0xC0) == 0x80) end -= 1;
    return .{ .text = s[0..end], .cut = true };
}

fn grepTool(
    gpa: std.mem.Allocator,
    io: Io,
    env: ?*const std.process.Environ.Map,
    cwd: []const u8,
    obj: std.json.ObjectMap,
) Result {
    const pattern = strArg(obj, "pattern") orelse return failFmt(gpa, "Error: grep needs a \"pattern\" string", .{});
    if (pattern.len == 0) return failFmt(gpa, "Error: grep needs a non-empty \"pattern\"", .{});
    const raw_path = strArg(obj, "path") orelse ".";
    const path = if (std.mem.trim(u8, raw_path, " \t\r\n").len == 0) "." else std.mem.trim(u8, raw_path, " \t\r\n");
    const include_arg: ?[]const u8 = blk: {
        const inc = strArg(obj, "include") orelse break :blk null;
        if (inc.len == 0) break :blk null;
        break :blk std.fmt.allocPrint(gpa, "--include={s}", .{inc}) catch return .{ .output = oom(), .ok = false };
    };
    defer if (include_arg) |a| gpa.free(a);

    const abs = resolvePath(gpa, cwd, path) catch |err| {
        return failFmt(gpa, "Error: cannot resolve path: {s}", .{errText(err)});
    };
    defer gpa.free(abs);
    _ = Io.Dir.cwd().statFile(io, abs, .{}) catch |err| {
        return failFmt(gpa, "Error: {s}: {s}", .{ path, errText(err) });
    };

    const case_sensitive = boolArg(obj, "caseSensitive") orelse false;
    const literal = boolArg(obj, "literal") orelse false;
    const limit: usize = blk: {
        const n = intArg(obj, "limit") orelse @as(i64, @intCast(default_grep_limit));
        if (n <= 0) break :blk 1;
        break :blk @min(@as(usize, @intCast(n)), max_grep_limit);
    };

    var argv_buf: [24][]const u8 = undefined;
    var argc: usize = 0;
    argv_buf[argc] = "grep";
    argc += 1;
    argv_buf[argc] = "-r";
    argc += 1;
    argv_buf[argc] = "-n";
    argc += 1;
    argv_buf[argc] = "-H";
    argc += 1;
    argv_buf[argc] = "-I";
    argc += 1;
    argv_buf[argc] = if (literal) "-F" else "-E";
    argc += 1;
    if (!case_sensitive) {
        argv_buf[argc] = "-i";
        argc += 1;
    }
    if (include_arg) |inc| {
        argv_buf[argc] = inc;
        argc += 1;
    }
    argv_buf[argc] = "--exclude-dir=.git";
    argc += 1;
    argv_buf[argc] = "-e";
    argc += 1;
    argv_buf[argc] = pattern;
    argc += 1;
    argv_buf[argc] = "--";
    argc += 1;
    argv_buf[argc] = path;
    argc += 1;

    const run = std.process.run(gpa, io, .{
        .argv = argv_buf[0..argc],
        .cwd = .{ .path = cwd },
        .environ_map = env,
        .stdout_limit = .limited(8 * 1024 * 1024),
        .stderr_limit = .limited(64 * 1024),
        .reserve_amount = 8192,
        .timeout = .{ .duration = .{ .raw = Io.Duration.fromSeconds(grep_timeout_seconds), .clock = .awake } },
    }) catch |err| switch (err) {
        error.Timeout => return failFmt(gpa, "Error: grep timed out after {d}s", .{grep_timeout_seconds}),
        error.StreamTooLong => return failFmt(gpa, "Error: grep produced too much output", .{}),
        else => return failFmt(gpa, "Error: could not run grep: {s}", .{@errorName(err)}),
    };
    defer gpa.free(run.stdout);
    defer gpa.free(run.stderr);

    const err_trim = std.mem.trim(u8, run.stderr, " \t\r\n");
    const exit_code: ?u8 = switch (run.term) {
        .exited => |c| c,
        else => null,
    };
    if (exit_code) |code| {
        if (code == 1) {
            if (err_trim.len > 0) return failFmt(gpa, "Error: grep failed: {s}", .{truncatePreview(err_trim, 2000).text});
            return okFmt(gpa, "No matches found for \"{s}\" in {s}.", .{ pattern, path });
        }
        if (code != 0) {
            const msg = if (err_trim.len > 0) truncatePreview(err_trim, 2000).text else "search error";
            return failFmt(gpa, "Error: grep failed (exit code {d}): {s}", .{ code, msg });
        }
    } else {
        return failFmt(gpa, "Error: grep terminated unexpectedly", .{});
    }

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w = &aw.writer;
    var lines = std.mem.splitScalar(u8, run.stdout, '\n');
    var total: usize = 0;
    var shown: usize = 0;
    while (lines.next()) |raw_line| {
        var line = raw_line;
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        if (line.len == 0) continue;
        total += 1;
        if (shown < limit) {
            if (std.mem.startsWith(u8, line, "./")) line = line[2..];
            const pv = truncatePreview(line, 400);
            w.print("{s}{s}\n", .{ pv.text, if (pv.cut) "..." else "" }) catch return .{ .output = oom(), .ok = false };
            shown += 1;
        }
    }
    if (total == 0) {
        if (err_trim.len > 0) {
            return okFmt(gpa, "No matches found for \"{s}\" in {s}.\n[stderr]\n{s}", .{ pattern, path, truncatePreview(err_trim, 2000).text });
        }
        return okFmt(gpa, "No matches found for \"{s}\" in {s}.", .{ pattern, path });
    }
    if (total > shown) {
        w.print("[showing first {d} of {d} matches]\n", .{ shown, total }) catch {};
    }
    if (err_trim.len > 0) {
        w.print("[stderr]\n{s}\n", .{truncatePreview(err_trim, 2000).text}) catch {};
    }
    const owned = aw.toOwnedSlice() catch return .{ .output = oom(), .ok = false };
    return .{ .output = owned, .ok = true };
}

fn shellTool(
    gpa: std.mem.Allocator,
    io: Io,
    env: ?*const std.process.Environ.Map,
    cwd: []const u8,
    obj: std.json.ObjectMap,
) Result {
    const command = strArg(obj, "command") orelse return failFmt(gpa, "Error: shell needs a \"command\" string", .{});
    if (std.mem.trim(u8, command, " \t\r\n").len == 0) return failFmt(gpa, "Error: shell needs a non-empty \"command\"", .{});
    const timeout: u32 = blk: {
        const n = intArg(obj, "timeout") orelse @as(i64, @intCast(shell_timeout_seconds));
        if (n <= 0) break :blk shell_timeout_seconds;
        break :blk @intCast(@min(@as(i64, @intCast(max_shell_timeout_seconds)), n));
    };

    const run = std.process.run(gpa, io, .{
        .argv = &.{ "bash", "-c", command },
        .cwd = .{ .path = cwd },
        .environ_map = env,
        .stdout_limit = .limited(max_shell_output),
        .stderr_limit = .limited(max_shell_output),
        .reserve_amount = 8192,
        .timeout = .{ .duration = .{ .raw = Io.Duration.fromSeconds(timeout), .clock = .awake } },
    }) catch |err| switch (err) {
        error.Timeout => return failFmt(gpa, "Error: command timed out after {d}s", .{timeout}),
        error.StreamTooLong => return failFmt(gpa, "Error: command output exceeded {d} bytes", .{max_shell_output}),
        else => return failFmt(gpa, "Error: could not run shell command: {s}", .{@errorName(err)}),
    };
    defer gpa.free(run.stdout);
    defer gpa.free(run.stderr);

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w = &aw.writer;
    if (run.stdout.len > 0) w.writeAll(run.stdout) catch return .{ .output = oom(), .ok = false };
    if (run.stderr.len > 0) {
        if (aw.written().len > 0 and aw.written()[aw.written().len - 1] != '\n') {
            w.writeByte('\n') catch return .{ .output = oom(), .ok = false };
        }
        w.writeAll(run.stderr) catch return .{ .output = oom(), .ok = false };
    }
    const ok = switch (run.term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (!ok) {
        if (aw.written().len > 0 and aw.written()[aw.written().len - 1] != '\n') {
            w.writeByte('\n') catch return .{ .output = oom(), .ok = false };
        }
        switch (run.term) {
            .exited => |c| w.print("[exit code {d}]\n", .{c}) catch return .{ .output = oom(), .ok = false },
            .signal => |sig| w.print("[terminated by signal {d}]\n", .{@backingInt(sig)}) catch return .{ .output = oom(), .ok = false },
            .stopped => |sig| w.print("[stopped by signal {d}]\n", .{@backingInt(sig)}) catch return .{ .output = oom(), .ok = false },
            .unknown => w.writeAll("[terminated unexpectedly]\n") catch return .{ .output = oom(), .ok = false },
        }
    } else if (aw.written().len == 0) {
        w.writeAll("Command completed with no output.\n") catch return .{ .output = oom(), .ok = false };
    }
    const owned = aw.toOwnedSlice() catch return .{ .output = oom(), .ok = false };
    return .{ .output = owned, .ok = ok };
}

// ---------------------------------------------------------------------------
// webfetch + HTML conversion
// ---------------------------------------------------------------------------

const HtmlMode = enum { markdown, text };

const Entity = struct { cp: u21, len: usize };

fn isHtmlSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0b or c == 0x0c;
}

fn decodeEntityAt(s: []const u8, start: usize) ?Entity {
    const semi = std.mem.indexOfScalarPos(u8, s, start + 1, ';') orelse return null;
    if (semi - start > 12 or semi <= start + 1) return null;
    const body = s[start + 1 .. semi];
    const len = semi - start + 1;
    if (body[0] == '#') {
        var cp: u32 = 0;
        if (body.len >= 3 and (body[1] == 'x' or body[1] == 'X')) {
            cp = std.fmt.parseInt(u32, body[2..], 16) catch return null;
        } else {
            if (body.len < 2) return null;
            cp = std.fmt.parseInt(u32, body[1..], 10) catch return null;
        }
        if (cp == 0 or cp > 0x10FFFF) return null;
        if (cp >= 0xD800 and cp <= 0xDFFF) return null;
        return .{ .cp = @intCast(cp), .len = len };
    }
    const named = [_]struct { name: []const u8, cp: u21 }{
        .{ .name = "amp", .cp = '&' },
        .{ .name = "lt", .cp = '<' },
        .{ .name = "gt", .cp = '>' },
        .{ .name = "quot", .cp = '"' },
        .{ .name = "apos", .cp = '\'' },
        .{ .name = "nbsp", .cp = ' ' },
        .{ .name = "mdash", .cp = 0x2014 },
        .{ .name = "ndash", .cp = 0x2013 },
        .{ .name = "hellip", .cp = 0x2026 },
        .{ .name = "lsquo", .cp = 0x2018 },
        .{ .name = "rsquo", .cp = 0x2019 },
        .{ .name = "ldquo", .cp = 0x201C },
        .{ .name = "rdquo", .cp = 0x201D },
        .{ .name = "copy", .cp = 0x00A9 },
        .{ .name = "reg", .cp = 0x00AE },
        .{ .name = "trade", .cp = 0x2122 },
        .{ .name = "times", .cp = 0x00D7 },
        .{ .name = "rarr", .cp = 0x2192 },
        .{ .name = "larr", .cp = 0x2190 },
        .{ .name = "middot", .cp = 0x00B7 },
        .{ .name = "bull", .cp = 0x2022 },
        .{ .name = "deg", .cp = 0x00B0 },
        .{ .name = "euro", .cp = 0x20AC },
        .{ .name = "pound", .cp = 0x00A3 },
    };
    for (named) |e| {
        if (std.mem.eql(u8, body, e.name)) return .{ .cp = e.cp, .len = len };
    }
    return null;
}

const HtmlConv = struct {
    w: *std.Io.Writer,
    md: bool,
    pre: bool = false,
    pending_space: bool = false,
    at_line_start: bool = true,
    out_any: bool = false,
    nl_run: usize = 0,
    active_href: ?[]const u8 = null,
    href_open: bool = false,

    fn rawAppend(self: *HtmlConv, s: []const u8) std.Io.Writer.Error!void {
        if (s.len == 0) return;
        try self.w.writeAll(s);
        self.out_any = true;
        self.at_line_start = s[s.len - 1] == '\n';
        var n: usize = 0;
        var i = s.len;
        while (i > 0 and s[i - 1] == '\n' and n < 2) : (i -= 1) n += 1;
        self.nl_run = n;
    }

    fn ensureSpace(self: *HtmlConv) std.Io.Writer.Error!void {
        if (self.pending_space) {
            self.pending_space = false;
            if (!self.at_line_start and self.out_any) {
                try self.w.writeByte(' ');
                self.out_any = true;
                self.at_line_start = false;
                self.nl_run = 0;
            }
        }
    }

    fn space(self: *HtmlConv) void {
        if (self.out_any and !self.at_line_start) self.pending_space = true;
    }

    fn newline(self: *HtmlConv) std.Io.Writer.Error!void {
        self.pending_space = false;
        if (self.out_any and self.nl_run == 0) {
            try self.w.writeByte('\n');
            self.nl_run = 1;
        }
        self.at_line_start = true;
    }

    fn blankline(self: *HtmlConv) std.Io.Writer.Error!void {
        self.pending_space = false;
        if (!self.out_any) return;
        if (self.nl_run == 0) {
            try self.w.writeByte('\n');
            self.nl_run = 1;
        }
        if (self.nl_run < 2) {
            try self.w.writeByte('\n');
            self.nl_run = 2;
        }
        self.at_line_start = true;
    }

    fn emitPiece(self: *HtmlConv, piece: []const u8) std.Io.Writer.Error!void {
        if (self.pre) {
            try self.rawAppend(piece);
            return;
        }
        try self.ensureSpace();
        try self.rawAppend(piece);
    }

    fn text(self: *HtmlConv, raw: []const u8) std.Io.Writer.Error!void {
        var i: usize = 0;
        while (i < raw.len) {
            const c = raw[i];
            if (c == '&') {
                if (decodeEntityAt(raw, i)) |ent| {
                    if (ent.cp == ' ' or ent.cp == '\t' or ent.cp == '\n' or ent.cp == '\r') {
                        if (self.pre) {
                            try self.rawAppend(" ");
                        } else {
                            self.space();
                        }
                    } else {
                        var ebuf: [4]u8 = undefined;
                        const n = std.unicode.utf8Encode(ent.cp, &ebuf) catch 0;
                        if (n > 0) try self.emitPiece(ebuf[0..n]);
                    }
                    i += ent.len;
                    continue;
                }
                try self.emitPiece("&");
                i += 1;
                continue;
            }
            if (self.pre) {
                var j = i;
                while (j < raw.len and raw[j] != '&') j += 1;
                try self.rawAppend(raw[i..j]);
                i = j;
            } else {
                if (isHtmlSpace(c)) {
                    self.space();
                    i += 1;
                    continue;
                }
                var j = i;
                while (j < raw.len and raw[j] != '&' and !isHtmlSpace(raw[j])) j += 1;
                try self.emitPiece(raw[i..j]);
                i = j;
            }
        }
    }
};

fn findTagEnd(html: []const u8, start: usize) ?usize {
    var quote: u8 = 0;
    var i = start + 1;
    while (i < html.len) : (i += 1) {
        const c = html[i];
        if (quote != 0) {
            if (c == quote) quote = 0;
        } else if (c == '"' or c == '\'') {
            quote = c;
        } else if (c == '>') {
            return i;
        }
    }
    return null;
}

fn findClosingTag(html: []const u8, start: usize, tag: []const u8) ?usize {
    var pos = start;
    while (std.ascii.findIgnoreCasePos(html, pos, "</")) |p| {
        const after = p + 2;
        if (after + tag.len <= html.len and std.ascii.eqlIgnoreCase(html[after .. after + tag.len], tag)) {
            const next_idx = after + tag.len;
            const c: u8 = if (next_idx < html.len) html[next_idx] else '>';
            if (c == '>' or isHtmlSpace(c)) {
                const gt = std.mem.indexOfScalarPos(u8, html, next_idx, '>') orelse return html.len;
                return gt + 1;
            }
        }
        pos = p + 2;
    }
    return null;
}

fn findAttr(rest: []const u8, want: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < rest.len) {
        while (i < rest.len and (isHtmlSpace(rest[i]) or rest[i] == '/' or rest[i] == '>')) i += 1;
        if (i >= rest.len) break;
        const start = i;
        while (i < rest.len and !isHtmlSpace(rest[i]) and rest[i] != '=' and rest[i] != '/' and rest[i] != '>') i += 1;
        const name = rest[start..i];
        while (i < rest.len and isHtmlSpace(rest[i])) i += 1;
        var val: []const u8 = "";
        var has_val = false;
        if (i < rest.len and rest[i] == '=') {
            has_val = true;
            i += 1;
            while (i < rest.len and isHtmlSpace(rest[i])) i += 1;
            if (i < rest.len and (rest[i] == '"' or rest[i] == '\'')) {
                const q = rest[i];
                i += 1;
                const vstart = i;
                while (i < rest.len and rest[i] != q) i += 1;
                val = rest[vstart..i];
                if (i < rest.len) i += 1;
            } else {
                const vstart = i;
                while (i < rest.len and !isHtmlSpace(rest[i]) and rest[i] != '>') i += 1;
                val = rest[vstart..i];
            }
        } else if (i == start) {
            i += 1;
        }
        if (std.ascii.eqlIgnoreCase(name, want)) return if (has_val) val else "";
    }
    return null;
}

fn headingLevel(tag: []const u8) ?usize {
    if (tag.len == 2 and (tag[0] == 'h' or tag[0] == 'H') and tag[1] >= '1' and tag[1] <= '6') {
        return tag[1] - '0';
    }
    return null;
}

fn tagEq(tag: []const u8, want: []const u8) bool {
    return std.ascii.eqlIgnoreCase(tag, want);
}

fn isBlockTag(tag: []const u8) bool {
    const blocks = [_][]const u8{
        "div",  "section",    "article", "header", "footer", "main",    "aside", "nav",
        "form", "ul",         "ol",      "table",  "figure", "details", "dl",    "dt",
        "dd",   "figcaption",
    };
    for (blocks) |b| {
        if (tagEq(tag, b)) return true;
    }
    return false;
}

fn isVoidTag(tag: []const u8) bool {
    const voids = [_][]const u8{
        "br",   "hr",  "img",   "meta",  "link",  "input", "source", "area",
        "base", "col", "embed", "param", "track", "wbr",
    };
    for (voids) |v| {
        if (tagEq(tag, v)) return true;
    }
    return false;
}

fn htmlTo(gpa: std.mem.Allocator, html: []const u8, mode: HtmlMode) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var conv = HtmlConv{ .w = &aw.writer, .md = mode == .markdown };
    var skip_tag: ?[]const u8 = null;
    var i: usize = 0;

    while (i < html.len) {
        if (skip_tag) |st| {
            if (findClosingTag(html, i, st)) |after| {
                i = after;
                skip_tag = null;
                continue;
            }
            break;
        }
        const lt = std.mem.indexOfScalarPos(u8, html, i, '<') orelse {
            try conv.text(html[i..]);
            break;
        };
        if (lt > i) try conv.text(html[i..lt]);
        if (std.mem.startsWith(u8, html[lt..], "<!--")) {
            const end = std.mem.indexOfPos(u8, html, lt + 4, "-->") orelse break;
            i = end + 3;
            continue;
        }
        if (lt + 1 < html.len and (html[lt + 1] == '!' or html[lt + 1] == '?')) {
            const end = std.mem.indexOfScalarPos(u8, html, lt + 2, '>') orelse break;
            i = end + 1;
            continue;
        }
        const end = findTagEnd(html, lt) orelse break;
        const content = html[lt + 1 .. end];

        var ci: usize = 0;
        var closing = false;
        if (content.len > 0 and content[0] == '/') {
            closing = true;
            ci = 1;
        }
        while (ci < content.len and isHtmlSpace(content[ci])) ci += 1;
        const name_start = ci;
        while (ci < content.len and (std.ascii.isAlphanumeric(content[ci]) or content[ci] == '-' or content[ci] == ':' or content[ci] == '_')) ci += 1;
        const tag = content[name_start..ci];
        if (tag.len == 0 or !std.ascii.isAlphabetic(tag[0])) {
            try conv.text("<");
            i = lt + 1;
            continue;
        }
        const rest = content[ci..];
        const trimmed_rest = std.mem.trim(u8, rest, " \t\r\n");
        const self_closing = trimmed_rest.len > 0 and trimmed_rest[trimmed_rest.len - 1] == '/';
        i = end + 1;

        if (closing) {
            if (tagEq(tag, "title") or headingLevel(tag) != null) {
                try conv.blankline();
            } else if (tagEq(tag, "p") or tagEq(tag, "blockquote")) {
                try conv.blankline();
            } else if (isBlockTag(tag) or tagEq(tag, "li") or tagEq(tag, "tr")) {
                try conv.newline();
            } else if (tagEq(tag, "td") or tagEq(tag, "th")) {
                try conv.ensureSpace();
            } else if (tagEq(tag, "pre")) {
                conv.pre = false;
                try conv.blankline();
            } else if (tagEq(tag, "a")) {
                if (conv.href_open) {
                    if (conv.md) {
                        const href = conv.active_href orelse "";
                        try conv.rawAppend("](");
                        try conv.rawAppend(href);
                        try conv.rawAppend(")");
                    }
                    conv.href_open = false;
                    conv.active_href = null;
                }
            }
            continue;
        }

        if (self_closing and (tagEq(tag, "script") or tagEq(tag, "style") or tagEq(tag, "noscript") or tagEq(tag, "svg"))) {
            continue;
        }
        if (tagEq(tag, "script") or tagEq(tag, "style") or tagEq(tag, "noscript") or tagEq(tag, "svg") or tagEq(tag, "template")) {
            skip_tag = tag;
            continue;
        }

        if (headingLevel(tag)) |lvl| {
            try conv.blankline();
            if (conv.md) {
                var k: usize = 0;
                while (k < lvl) : (k += 1) try conv.rawAppend("#");
                try conv.rawAppend(" ");
            }
        } else if (tagEq(tag, "title")) {
            try conv.blankline();
            if (conv.md) try conv.rawAppend("# ");
        } else if (tagEq(tag, "p") or tagEq(tag, "blockquote")) {
            try conv.blankline();
        } else if (isBlockTag(tag) or tagEq(tag, "tr")) {
            try conv.newline();
        } else if (tagEq(tag, "li")) {
            try conv.newline();
            try conv.rawAppend("- ");
        } else if (tagEq(tag, "td") or tagEq(tag, "th")) {
            if (!conv.at_line_start and conv.nl_run == 0) try conv.rawAppend(" | ");
        } else if (tagEq(tag, "br")) {
            try conv.newline();
        } else if (tagEq(tag, "hr")) {
            try conv.blankline();
            if (conv.md) try conv.rawAppend("---");
            try conv.blankline();
        } else if (tagEq(tag, "pre")) {
            try conv.blankline();
            conv.pre = true;
        } else if (tagEq(tag, "a")) {
            if (!conv.href_open) {
                if (findAttr(rest, "href")) |href| {
                    if (href.len > 0) {
                        conv.active_href = href;
                        conv.href_open = true;
                        if (conv.md) {
                            try conv.ensureSpace();
                            try conv.rawAppend("[");
                        }
                    }
                }
            }
        } else if (tagEq(tag, "img")) {
            const src = findAttr(rest, "src") orelse "";
            const alt = findAttr(rest, "alt") orelse "";
            if (conv.md and src.len > 0) {
                try conv.ensureSpace();
                try conv.rawAppend("![");
                try conv.rawAppend(alt);
                try conv.rawAppend("](");
                try conv.rawAppend(src);
                try conv.rawAppend(")");
            } else if (alt.len > 0 and !conv.pre) {
                try conv.emitPiece(alt);
            }
        }
        _ = isVoidTag(tag);
    }

    const trimmed = std.mem.trimEnd(u8, aw.written(), " \t\r\n");
    if (trimmed.len == 0) return gpa.dupe(u8, "(no readable text)\n");
    const out = try gpa.alloc(u8, trimmed.len + 1);
    @memcpy(out[0..trimmed.len], trimmed);
    out[trimmed.len] = '\n';
    return out;
}

fn startsWithIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    return haystack.len >= needle.len and std.ascii.eqlIgnoreCase(haystack[0..needle.len], needle);
}

const FetchFormat = enum { markdown, text, html };

fn webFetchTool(
    gpa: std.mem.Allocator,
    io: Io,
    env: ?*const std.process.Environ.Map,
    cwd: []const u8,
    obj: std.json.ObjectMap,
) Result {
    const raw_url = strArg(obj, "url") orelse return failFmt(gpa, "Error: webfetch needs a \"url\" string", .{});
    const url = std.mem.trim(u8, raw_url, " \t\r\n");
    if (!startsWithIgnoreCase(url, "http://") and !startsWithIgnoreCase(url, "https://")) {
        return failFmt(gpa, "Error: webfetch only supports http:// and https:// URLs", .{});
    }
    for (url) |c| {
        if (c <= 0x20 or c == 0x7f) return failFmt(gpa, "Error: URL contains whitespace or control characters", .{});
    }
    var format: FetchFormat = .markdown;
    if (strArg(obj, "format")) |f| {
        const ft = std.mem.trim(u8, f, " \t\r\n");
        if (ft.len == 0 or std.ascii.eqlIgnoreCase(ft, "markdown") or std.ascii.eqlIgnoreCase(ft, "md")) {
            format = .markdown;
        } else if (std.ascii.eqlIgnoreCase(ft, "text") or std.ascii.eqlIgnoreCase(ft, "txt")) {
            format = .text;
        } else if (std.ascii.eqlIgnoreCase(ft, "html")) {
            format = .html;
        } else {
            return failFmt(gpa, "Error: webfetch format must be markdown, text, or html", .{});
        }
    }
    const timeout: u32 = blk: {
        const n = intArg(obj, "timeout") orelse @as(i64, @intCast(default_webfetch_timeout));
        if (n <= 0) break :blk default_webfetch_timeout;
        break :blk @intCast(@min(@as(i64, @intCast(max_webfetch_timeout)), n));
    };
    const connect_timeout = @min(timeout, 15);

    var tbuf: [24]u8 = undefined;
    const timeout_arg = std.fmt.bufPrint(&tbuf, "{d}", .{timeout}) catch unreachable;
    var cbuf: [24]u8 = undefined;
    const connect_arg = std.fmt.bufPrint(&cbuf, "{d}", .{connect_timeout}) catch unreachable;
    var mbuf: [24]u8 = undefined;
    const max_size_arg = std.fmt.bufPrint(&mbuf, "{d}", .{max_webfetch_bytes}) catch unreachable;

    const run = std.process.run(gpa, io, .{
        .argv = &.{
            "curl",
            "-sS",
            "-L",
            "--compressed",
            "--max-time",
            timeout_arg,
            "--connect-timeout",
            connect_arg,
            "--proto",
            "=http,https",
            "--proto-redir",
            "=http,https",
            "--max-redirs",
            "5",
            "--max-filesize",
            max_size_arg,
            "-A",
            "Zaid/1.0 (terminal agent; webfetch)",
            "-H",
            "Accept: text/html, text/markdown, text/plain, application/json, application/xml;q=0.9, */*;q=0.1",
            "-w",
            "\n__ZAID_META__%{http_code}|%{content_type}|%{url_effective}",
            "--",
            url,
        },
        .cwd = .{ .path = cwd },
        .environ_map = env,
        .stdout_limit = .limited(max_webfetch_bytes + 16 * 1024),
        .stderr_limit = .limited(64 * 1024),
        .reserve_amount = 16384,
        .timeout = .{ .duration = .{ .raw = Io.Duration.fromSeconds(@as(i64, timeout) + 5), .clock = .awake } },
    }) catch |err| switch (err) {
        error.Timeout => return failFmt(gpa, "Error: webfetch timed out after {d}s", .{timeout}),
        error.StreamTooLong => return failFmt(gpa, "Error: response too large (limit {d} bytes)", .{max_webfetch_bytes}),
        else => return failFmt(gpa, "Error: could not run curl: {s}", .{@errorName(err)}),
    };
    defer gpa.free(run.stdout);
    defer gpa.free(run.stderr);

    const err_trim = std.mem.trim(u8, run.stderr, " \t\r\n");
    const exit_code: ?u8 = switch (run.term) {
        .exited => |c| c,
        else => null,
    };
    if (exit_code) |code| {
        if (code != 0) {
            if (code == 28) return failFmt(gpa, "Error: webfetch timed out after {d}s", .{timeout});
            if (code == 63) return failFmt(gpa, "Error: response too large (limit {d} bytes)", .{max_webfetch_bytes});
            const msg = if (err_trim.len > 0) truncatePreview(err_trim, 1000).text else "request failed";
            return failFmt(gpa, "Error: webfetch failed: {s}", .{msg});
        }
    } else {
        return failFmt(gpa, "Error: webfetch terminated unexpectedly", .{});
    }

    const marker = "\n__ZAID_META__";
    const marker_pos = std.mem.lastIndexOf(u8, run.stdout, marker) orelse {
        return failFmt(gpa, "Error: unexpected response from curl", .{});
    };
    var content = run.stdout[0..marker_pos];
    if (content.len > 0 and content[content.len - 1] == '\n') content = content[0 .. content.len - 1];
    const meta = run.stdout[marker_pos + marker.len ..];
    const bar1 = std.mem.indexOfScalar(u8, meta, '|') orelse {
        return failFmt(gpa, "Error: unexpected response from curl", .{});
    };
    const http_code = std.fmt.parseInt(u16, meta[0..bar1], 10) catch 0;
    const after_code = meta[bar1 + 1 ..];
    const content_type = if (std.mem.indexOfScalar(u8, after_code, '|')) |b| after_code[0..b] else after_code;

    if (http_code < 200 or http_code >= 300) {
        return failFmt(gpa, "Error: webfetch failed with HTTP {d}", .{http_code});
    }

    if (format == .html) {
        if (content.len == 0) return okFmt(gpa, "(empty response)", .{});
        return .{ .output = gpa.dupe(u8, content) catch return .{ .output = oom(), .ok = false }, .ok = true };
    }

    const ct_trim = std.mem.trim(u8, content_type, " \t\r\n");
    var is_html = std.ascii.findIgnoreCase(ct_trim, "html") != null;
    if (!is_html and (ct_trim.len == 0 or std.ascii.findIgnoreCase(ct_trim, "text/plain") != null)) {
        const probe = std.mem.trimStart(u8, content, " \t\r\n");
        if (startsWithIgnoreCase(probe, "<!doctype html") or startsWithIgnoreCase(probe, "<html")) is_html = true;
    }
    if (!is_html) {
        if (content.len == 0) return okFmt(gpa, "(empty response)", .{});
        return .{ .output = gpa.dupe(u8, content) catch return .{ .output = oom(), .ok = false }, .ok = true };
    }
    const converted = htmlTo(gpa, content, if (format == .text) .text else .markdown) catch {
        return failFmt(gpa, "Error: could not convert HTML response", .{});
    };
    return .{ .output = converted, .ok = true };
}

// ---------------------------------------------------------------------------
// execute (Code Mode)
// ---------------------------------------------------------------------------

const code_tool_names = [_][]const u8{
    "read_file", "write_file", "move_file", "list_dir", "make_dir",
    "glob",      "grep",       "shell",     "bash",     "webfetch",
    "skill",
};

fn isCodeModeTool(name: []const u8) bool {
    for (code_tool_names) |n| {
        if (std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

const execute_harness =
    \\const fs = require('fs');
    \\const vm = require('vm');
    \\const readline = require('readline');
    \\
    \\const writeLine = (obj) => { fs.writeSync(1, JSON.stringify(obj) + '\n'); };
    \\const pending = new Map();
    \\let nextId = 1;
    \\let allowedTools = new Set();
    \\let started = false;
    \\let finished = false;
    \\
    \\function finish(ok, output, error) {
    \\  if (finished) return;
    \\  finished = true;
    \\  try {
    \\    writeLine({ type: 'result', ok: !!ok, output: output == null ? '' : String(output), error: error == null ? '' : String(error) });
    \\  } catch (e) {}
    \\  process.exit(0);
    \\}
    \\
    \\function callTool(name, args) {
    \\  return new Promise((resolve) => {
    \\    if (!allowedTools.has(name)) {
    \\      resolve('Error: unknown or disallowed tool "' + name + '"');
    \\      return;
    \\    }
    \\    const id = nextId++;
    \\    let payload;
    \\    try {
    \\      let a = args;
    \\      if (a === undefined || a === null) a = {};
    \\      if (typeof a !== 'object' && typeof a !== 'function') {
    \\        throw new Error('tool arguments must be an object');
    \\      }
    \\      payload = JSON.stringify({ type: 'tool', id: id, name: name, args: a });
    \\    } catch (e) {
    \\      resolve('Error: tool arguments are not JSON-serializable');
    \\      return;
    \\    }
    \\    pending.set(id, { resolve: resolve });
    \\    try {
    \\      fs.writeSync(1, payload + '\n');
    \\    } catch (e) {
    \\      pending.delete(id);
    \\      resolve('Error: could not send tool request');
    \\    }
    \\  });
    \\}
    \\
    \\function formatValue(v) {
    \\  if (typeof v === 'string') return v;
    \\  if (v === undefined) return '';
    \\  if (v === null) return 'null';
    \\  if (typeof v === 'bigint') return v.toString() + 'n';
    \\  if (typeof v === 'number') return Object.is(v, -0) ? '-0' : String(v);
    \\  if (typeof v === 'boolean') return String(v);
    \\  if (typeof v === 'function') return '[Function ' + (v.name || 'anonymous') + ']';
    \\  if (typeof v === 'symbol') return v.toString();
    \\  if (v && typeof v === 'object' && typeof v.stack === 'string' && typeof v.message === 'string') return String(v.stack);
    \\  try {
    \\    const s = JSON.stringify(v, null, 2);
    \\    return s === undefined ? String(v) : s;
    \\  } catch (e) {
    \\    return String(v);
    \\  }
    \\}
    \\
    \\function formatLogPart(v) {
    \\  if (typeof v === 'string') return v;
    \\  return formatValue(v);
    \\}
    \\
    \\async function run(msg) {
    \\  allowedTools = new Set(Array.isArray(msg.tools) ? msg.tools.map(String) : []);
    \\  const timeoutMs = Number(msg.timeout_ms) > 0 ? Number(msg.timeout_ms) : 110000;
    \\  const logs = [];
    \\  const pushLog = (...parts) => { logs.push(parts.map(formatLogPart).join(' ')); };
    \\  const consoleObj = {
    \\    log: pushLog, info: pushLog, warn: pushLog, error: pushLog,
    \\    debug: pushLog, dir: pushLog, table: pushLog
    \\  };
    \\  const toolsObj = {};
    \\  for (const name of allowedTools) {
    \\    toolsObj[name] = (args) => callTool(name, args);
    \\  }
    \\  Object.defineProperty(toolsObj, 'call', {
    \\    value: (name, args) => callTool(String(name), args),
    \\    enumerable: false
    \\  });
    \\  const sandbox = {
    \\    tools: Object.freeze(toolsObj),
    \\    fetch: (input, init) => fetch(input, init),
    \\    URL: URL,
    \\    URLSearchParams: URLSearchParams,
    \\    TextEncoder: TextEncoder,
    \\    TextDecoder: TextDecoder,
    \\    AbortController: AbortController,
    \\    Headers: Headers,
    \\    Request: Request,
    \\    Response: Response,
    \\    console: Object.freeze(consoleObj)
    \\  };
    \\  const context = vm.createContext(sandbox, { codeGeneration: { strings: false, wasm: false } });
    \\  const code = typeof msg.code === 'string' ? msg.code : '';
    \\  let script;
    \\  try {
    \\    script = new vm.Script('(async () => (' + code + '\n))()', { filename: 'zaid-execute.js' });
    \\  } catch (exprErr) {
    \\    try {
    \\      script = new vm.Script('(async () => {\n' + code + '\n})()', { filename: 'zaid-execute.js' });
    \\    } catch (stmtErr) {
    \\      const m = stmtErr && stmtErr.message ? stmtErr.message : String(stmtErr);
    \\      finish(false, '', 'SyntaxError: ' + m);
    \\      return;
    \\    }
    \\  }
    \\  let promise;
    \\  try {
    \\    promise = script.runInContext(context, { timeout: 30000 });
    \\  } catch (err) {
    \\    const m = err && err.message ? String(err.message) : String(err);
    \\    finish(false, '', m);
    \\    return;
    \\  }
    \\  let timer;
    \\  const timeoutPromise = new Promise((_, reject) => {
    \\    timer = setTimeout(() => reject(new Error('Code execution timed out after ' + Math.ceil(timeoutMs / 1000) + 's')), timeoutMs);
    \\  });
    \\  let value;
    \\  try {
    \\    value = await Promise.race([Promise.resolve(promise), timeoutPromise]);
    \\    clearTimeout(timer);
    \\  } catch (err) {
    \\    clearTimeout(timer);
    \\    const m = err && err.message ? String(err.message) : String(err);
    \\    finish(false, '', m);
    \\    return;
    \\  }
    \\  let out = '';
    \\  if (logs.length) out = logs.join('\n');
    \\  const fv = formatValue(value);
    \\  if (fv !== '') {
    \\    if (out !== '') out += '\n';
    \\    out += fv;
    \\  }
    \\  if (out === '') out = '(no result)';
    \\  if (out.length > 200000) {
    \\    out = out.slice(0, 200000) + '\n[output truncated at 200000 characters]';
    \\  }
    \\  finish(true, out, '');
    \\}
    \\
    \\const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
    \\rl.on('line', (line) => {
    \\  if (!line) return;
    \\  let msg;
    \\  try { msg = JSON.parse(line); } catch (e) { return; }
    \\  if (!msg || typeof msg !== 'object') return;
    \\  if (msg.type === 'tool_result') {
    \\    const p = pending.get(msg.id);
    \\    if (p) {
    \\      pending.delete(msg.id);
    \\      const out = typeof msg.output === 'string' ? msg.output : (msg.output == null ? '' : String(msg.output));
    \\      p.resolve(out);
    \\    }
    \\  } else if (msg.type === 'run' && !started) {
    \\    started = true;
    \\    run(msg).catch((err) => {
    \\      const m = err && err.message ? String(err.stack || err.message) : String(err);
    \\      finish(false, '', m);
    \\    });
    \\  }
    \\});
;

fn executeTool(
    gpa: std.mem.Allocator,
    io: Io,
    env: ?*const std.process.Environ.Map,
    cwd: []const u8,
    skills_dir: ?[]const u8,
    obj: std.json.ObjectMap,
) Result {
    const code = strArg(obj, "code") orelse return failFmt(gpa, "Error: execute needs a \"code\" string", .{});
    const internal_timeout_ms: u32 = (execute_timeout_seconds - 5) * 1000;
    const init = .{
        .type = "run",
        .code = code,
        .tools = code_tool_names[0..],
        .timeout_ms = internal_timeout_ms,
    };
    const init_line = std.json.Stringify.valueAlloc(gpa, init, .{}) catch return .{ .output = oom(), .ok = false };
    defer gpa.free(init_line);

    var tbuf: [24]u8 = undefined;
    const timeout_arg = std.fmt.bufPrint(&tbuf, "{d}s", .{execute_timeout_seconds}) catch unreachable;

    var child = std.process.spawn(io, .{
        .argv = &.{ "timeout", "--kill-after=2s", timeout_arg, "node", "-e", execute_harness },
        .cwd = .{ .path = cwd },
        .environ_map = env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch |err| {
        return failFmt(gpa, "Error: could not start Code Mode (node): {s}", .{@errorName(err)});
    };
    defer child.kill(io);
    if (child.stdin == null or child.stdout == null or child.stderr == null) {
        return failFmt(gpa, "Error: could not open Code Mode pipes", .{});
    }

    child.stdin.?.writeStreamingAll(io, init_line) catch {
        return failFmt(gpa, "Error: could not send code to Code Mode", .{});
    };
    child.stdin.?.writeStreamingAll(io, "\n") catch {
        return failFmt(gpa, "Error: could not send code to Code Mode", .{});
    };

    const rbuf = gpa.alloc(u8, 4 * 1024 * 1024) catch return .{ .output = oom(), .ok = false };
    defer gpa.free(rbuf);
    var reader = child.stdout.?.readerStreaming(io, rbuf);

    var final_ok: ?bool = null;
    var final_output: ?[]u8 = null;
    defer if (final_output) |s| gpa.free(s);
    var final_error: ?[]u8 = null;
    defer if (final_error) |s| gpa.free(s);
    var read_failed: ?[]const u8 = null;
    var pipe_failed = false;

    while (true) {
        const maybe_line = reader.interface.takeDelimiter('\n') catch |err| {
            read_failed = @errorName(err);
            break;
        };
        const raw_line = maybe_line orelse break;
        var line = raw_line;
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        if (line.len == 0) continue;
        var parsed = std.json.parseFromSlice(std.json.Value, gpa, line, .{}) catch continue;
        defer parsed.deinit();
        if (parsed.value != .object) continue;
        const m = parsed.value.object;
        const tval = m.get("type") orelse continue;
        if (tval != .string) continue;

        if (std.mem.eql(u8, tval.string, "tool")) {
            const idv = m.get("id") orelse continue;
            const id: i64 = if (idv == .integer) idv.integer else 0;
            const namev = m.get("name") orelse continue;
            const tname = if (namev == .string) namev.string else "";

            var res: Result = undefined;
            if (!isCodeModeTool(tname)) {
                res = failFmt(gpa, "Error: tool \"{s}\" is not available in Code Mode", .{tname});
            } else {
                const args_val = m.get("args");
                const args_str = if (args_val) |av|
                    (std.json.Stringify.valueAlloc(gpa, av, .{}) catch {
                        pipe_failed = true;
                        break;
                    })
                else
                    (gpa.dupe(u8, "{}") catch {
                        pipe_failed = true;
                        break;
                    });
                defer gpa.free(args_str);
                res = executeWithEnvAndSkills(gpa, io, env, cwd, skills_dir, tname, args_str);
            }
            defer gpa.free(res.output);
            const resp = .{ .type = "tool_result", .id = id, .ok = res.ok, .output = res.output };
            const resp_line = std.json.Stringify.valueAlloc(gpa, resp, .{}) catch {
                pipe_failed = true;
                break;
            };
            defer gpa.free(resp_line);
            child.stdin.?.writeStreamingAll(io, resp_line) catch {
                pipe_failed = true;
                break;
            };
            child.stdin.?.writeStreamingAll(io, "\n") catch {
                pipe_failed = true;
                break;
            };
        } else if (std.mem.eql(u8, tval.string, "result")) {
            const okv = m.get("ok");
            final_ok = if (okv != null and okv.? == .bool) okv.?.bool else false;
            if (m.get("output")) |ov| {
                if (ov == .string) {
                    if (final_output) |old| gpa.free(old);
                    final_output = gpa.dupe(u8, ov.string) catch return .{ .output = oom(), .ok = false };
                }
            }
            if (m.get("error")) |ev| {
                if (ev == .string) {
                    if (final_error) |old| gpa.free(old);
                    final_error = gpa.dupe(u8, ev.string) catch return .{ .output = oom(), .ok = false };
                }
            }
            break;
        }
    }

    if (final_ok == null) {
        if (pipe_failed) return failFmt(gpa, "Error: Code Mode communication failed", .{});
        var sbuf: [8192]u8 = undefined;
        var stderr_data: []u8 = &.{};
        var stderr_temp: ?[]u8 = null;
        defer if (stderr_temp) |sd| gpa.free(sd);
        if (child.stderr) |sf| {
            var sr = sf.reader(io, &sbuf);
            if (sr.interface.allocRemaining(gpa, .limited(64 * 1024))) |data| {
                stderr_data = data;
                stderr_temp = data;
            } else |_| {}
        }
        const term = child.wait(io) catch std.process.Child.Term{ .unknown = 0 };
        if (read_failed) |rf| return failFmt(gpa, "Error: Code Mode read failed: {s}", .{rf});
        switch (term) {
            .exited => |c| {
                if (c == 124 or c == 137) return failFmt(gpa, "Error: Code Mode timed out after {d}s", .{execute_timeout_seconds});
            },
            else => {},
        }
        const e_trim = std.mem.trim(u8, stderr_data, " \t\r\n");
        if (e_trim.len > 0) {
            return failFmt(gpa, "Error: Code Mode failed: {s}", .{truncatePreview(e_trim, 2000).text});
        }
        return failFmt(gpa, "Error: Code Mode exited without a result", .{});
    }

    _ = child.wait(io) catch {};
    if (!final_ok.?) {
        const emsg = if (final_error) |e| e else "script failed";
        if (std.mem.startsWith(u8, emsg, "Error:")) {
            return .{ .output = gpa.dupe(u8, emsg) catch return .{ .output = oom(), .ok = false }, .ok = false };
        }
        return failFmt(gpa, "Error: {s}", .{emsg});
    }
    const out_raw = final_output orelse "";
    const out = if (out_raw.len > max_execute_result) blk: {
        const prefix = out_raw[0..max_execute_result];
        break :blk std.fmt.allocPrint(gpa, "{s}\n[output truncated at {d} bytes]", .{ prefix, max_execute_result }) catch return .{ .output = oom(), .ok = false };
    } else gpa.dupe(u8, out_raw) catch return .{ .output = oom(), .ok = false };
    return .{ .output = out, .ok = true };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "declarations_json is valid JSON with expected tools" {
    const gpa = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, declarations_json, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .array);
    const arr = parsed.value.array.items;
    try std.testing.expectEqual(@as(usize, 16), arr.len);
    const expected = [_][]const u8{
        "read_file",   "write_file", "move_file",    "list_dir", "make_dir",
        "glob",        "grep",       "shell",        "bash",     "execute",
        "webfetch",    "skill",      "update_state", "ask_user", "propose_plan",
        "permissions",
    };
    for (expected, 0..) |name, idx| {
        try std.testing.expectEqualStrings(name, arr[idx].object.get("function").?.object.get("name").?.string);
        const params = arr[idx].object.get("function").?.object.get("parameters").?;
        try std.testing.expect(params == .object);
    }
}

test "skill tool lists and loads installed skills" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const cwd = buf[0..n];
    const dir = try std.fs.path.join(gpa, &.{ cwd, "skills" });
    defer gpa.free(dir);

    // No skills directory yet: listing still succeeds with a hint.
    {
        const r = executeWithEnvAndSkills(gpa, io, null, cwd, dir, "skill", "{}");
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "No skills are installed") != null);
    }
    // Missing skills_dir is an error, not a crash.
    {
        const r = executeWithEnvAndSkills(gpa, io, null, cwd, null, "skill", "{}");
        defer gpa.free(r.output);
        try std.testing.expect(!r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "skills directory") != null);
    }

    const text =
        \\---
        \\name: demo
        \\description: Demo skill instructions
        \\---
        \\
        \\Always answer with the secret word BANANA.
        \\
    ;
    var out = skills.installFromText(io, gpa, dir, text, "ignored");
    defer out.deinit(gpa);
    switch (out) {
        .installed => {},
        .failed, .out_of_memory => return error.TestUnexpectedResult,
    }

    {
        const r = executeWithEnvAndSkills(gpa, io, null, cwd, dir, "skill", "{}");
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "demo") != null);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "Demo skill instructions") != null);
    }
    {
        const r = executeWithEnvAndSkills(gpa, io, null, cwd, dir, "skill", "{\"name\":\"demo\"}");
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "Skill: demo") != null);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "BANANA") != null);
    }
    {
        const r = executeWithEnvAndSkills(gpa, io, null, cwd, dir, "skill", "{\"name\":\"missing\"}");
        defer gpa.free(r.output);
        try std.testing.expect(!r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "not found") != null);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "demo") != null);
    }
    {
        const r = executeWithEnvAndSkills(gpa, io, null, cwd, dir, "skill", "{\"name\":\"../evil\"}");
        defer gpa.free(r.output);
        try std.testing.expect(!r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "invalid skill name") != null);
    }
    // Skill tool is also reachable from Code Mode.
    {
        const r = executeWithEnvAndSkills(gpa, io, null, cwd, dir, "execute", "{\"code\":\"return await tools.call('skill', {name:'demo'});\"}");
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "BANANA") != null);
    }
}

test "ask_user parser accepts options and custom-only questions" {
    const gpa = std.testing.allocator;
    {
        var a = try parseAskUser(gpa, "{\"question\":\"Pick a color\",\"options\":[\"Blue\",\" Red \",\"Cyan\"]}");
        defer a.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 1), a.questions.items.len);
        try std.testing.expectEqualStrings("Pick a color", a.questions.items[0].question);
        try std.testing.expectEqual(@as(usize, 3), a.questions.items[0].options.items.len);
        try std.testing.expectEqualStrings("Red", a.questions.items[0].options.items[1]);
    }
    {
        var a = try parseAskUser(gpa, "{\"question\":\"Name?\"}");
        defer a.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 0), a.questions.items[0].options.items.len);
    }
    try std.testing.expectError(error.InvalidQuestion, parseAskUser(gpa, "{\"question\":\"  \"}"));
    try std.testing.expectError(error.InvalidOptions, parseAskUser(gpa, "{\"question\":\"Q\",\"options\":\"Blue\"}"));
    try std.testing.expectError(error.InvalidOption, parseAskUser(gpa, "{\"question\":\"Q\",\"options\":[\"Blue\",1]}"));
    try std.testing.expectError(error.InvalidJson, parseAskUser(gpa, "{nope"));
}

test "ask_user parser handles multiple, optional, and multi-select questions" {
    const gpa = std.testing.allocator;
    {
        var a = try parseAskUser(gpa,
            \\{"questions":[
            \\  {"question":"Which ones?","options":["A","B","C"],"multi_select":true},
            \\  {"question":"Notes?","required":false}
            \\]}
        );
        defer a.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 2), a.questions.items.len);
        try std.testing.expect(a.questions.items[0].multi_select);
        try std.testing.expect(a.questions.items[0].required);
        try std.testing.expect(a.questions.items[1].multi_select == false);
        try std.testing.expect(a.questions.items[1].required == false);
    }
    try std.testing.expectError(error.InvalidQuestions, parseAskUser(gpa, "{\"questions\":[]}"));
    try std.testing.expectError(error.InvalidQuestions, parseAskUser(gpa, "{\"questions\":\"nope\"}"));
    try std.testing.expectError(error.InvalidQuestionObject, parseAskUser(gpa, "{\"questions\":[{\"question\":\" \"}]}"));
    try std.testing.expectError(error.InvalidRequired, parseAskUser(gpa, "{\"question\":\"Q\",\"required\":\"no\"}"));
    try std.testing.expectError(error.InvalidMultiSelectOptions, parseAskUser(gpa, "{\"question\":\"Q\",\"multi_select\":true}"));
    try std.testing.expectError(error.ConflictingQuestionArgs, parseAskUser(gpa, "{\"question\":\"Q\",\"questions\":[{\"question\":\"R\"}]}"));
    {
        var too_many: std.ArrayList(u8) = .empty;
        defer too_many.deinit(gpa);
        try too_many.appendSlice(gpa, "{\"questions\":[");
        for (0..9) |i| {
            if (i > 0) try too_many.append(gpa, ',');
            try too_many.appendSlice(gpa, "{\"question\":\"Q\"}");
        }
        try too_many.appendSlice(gpa, "]}");
        try std.testing.expectError(error.TooManyQuestions, parseAskUser(gpa, too_many.items));
    }
}

test "propose_plan parser accepts a plan and optional files" {
    const gpa = std.testing.allocator;
    {
        var p = try parseProposePlan(gpa, "{\"plan\":\"Do the thing\",\"files\":[\"src/a.zig\"]}");
        defer p.deinit(gpa);
        try std.testing.expectEqualStrings("Do the thing", p.plan);
        try std.testing.expectEqual(@as(usize, 1), p.files.items.len);
    }
    try std.testing.expectError(error.InvalidPlan, parseProposePlan(gpa, "{\"plan\":\"  \"}"));
    try std.testing.expectError(error.InvalidPlanFiles, parseProposePlan(gpa, "{\"plan\":\"P\",\"files\":\"x\"}"));
    try std.testing.expectError(error.InvalidPlanFile, parseProposePlan(gpa, "{\"plan\":\"P\",\"files\":[1]}"));
}

test "ask_user execute returns validation errors and never answers" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    {
        const r = execute(gpa, io, ".", "ask_user", "{\"question\":\"\"}");
        defer gpa.free(r.output);
        try std.testing.expect(!r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "non-empty") != null);
    }
    {
        const r = execute(gpa, io, ".", "ask_user", "{\"question\":\"Pick\",\"options\":[\"A\",\"B\"]}");
        defer gpa.free(r.output);
        try std.testing.expect(!r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "interactively") != null);
    }
}

test "file tools write, read, list, move and make folders" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const cwd = buf[0..n];

    // make_dir + write_file
    {
        const r = execute(gpa, io, cwd, "make_dir", "{\"path\":\"sub/deep\"}");
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "Created folder sub/deep") != null);
    }
    {
        const r = execute(gpa, io, cwd, "write_file", "{\"path\":\"sub/deep/notes.txt\",\"content\":\"alpha\\nbeta\\ngamma\\n\"}");
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "Wrote 17 bytes to sub/deep/notes.txt") != null);
    }

    // read_file returns numbered lines and respects start_line/max_lines
    {
        const r = execute(gpa, io, cwd, "read_file", "{\"path\":\"sub/deep/notes.txt\"}");
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "1\talpha\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "3\tgamma\n") != null);
    }
    {
        const r = execute(gpa, io, cwd, "read_file", "{\"path\":\"sub/deep/notes.txt\",\"start_line\":2,\"max_lines\":1}");
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "beta") != null);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "alpha") == null);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "gamma") == null);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "showing lines 2-2 of 3") != null);
    }
    // missing file is an error result
    {
        const r = execute(gpa, io, cwd, "read_file", "{\"path\":\"nope.txt\"}");
        defer gpa.free(r.output);
        try std.testing.expect(!r.ok);
        try std.testing.expect(std.mem.startsWith(u8, r.output, "Error: nope.txt: not found"));
    }

    // list_dir
    {
        const r = execute(gpa, io, cwd, "list_dir", "{}");
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "Folder: .") != null);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "d  sub/") != null);
    }
    {
        const r = execute(gpa, io, cwd, "list_dir", "{\"path\":\"sub/deep\"}");
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "-  notes.txt (17 bytes)") != null);
    }

    // move_file
    {
        const r = execute(gpa, io, cwd, "move_file", "{\"from\":\"sub/deep/notes.txt\",\"to\":\"moved/renamed.txt\"}");
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "Moved sub/deep/notes.txt to moved/renamed.txt") != null);
    }
    {
        const r = execute(gpa, io, cwd, "read_file", "{\"path\":\"moved/renamed.txt\"}");
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "alpha") != null);
    }
    {
        const r = execute(gpa, io, cwd, "move_file", "{\"from\":\"missing\",\"to\":\"x\"}");
        defer gpa.free(r.output);
        try std.testing.expect(!r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "not found") != null);
    }

    // unknown tool and invalid arguments
    {
        const r = execute(gpa, io, cwd, "delete_everything", "{}");
        defer gpa.free(r.output);
        try std.testing.expect(!r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "unknown tool") != null);
    }
    {
        const r = execute(gpa, io, cwd, "read_file", "not json");
        defer gpa.free(r.output);
        try std.testing.expect(!r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "invalid JSON") != null);
    }

    // reading a folder is rejected; absolute paths work
    {
        const r = execute(gpa, io, cwd, "read_file", "{\"path\":\"sub\"}");
        defer gpa.free(r.output);
        try std.testing.expect(!r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "is a folder") != null);
    }
    {
        const abs_args = try std.fmt.allocPrint(gpa, "{{\"path\":\"{s}/moved/renamed.txt\"}}", .{cwd});
        defer gpa.free(abs_args);
        const r = execute(gpa, io, cwd, "read_file", abs_args);
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "beta") != null);
    }
}

test "glob tool matches files and honors hidden, path and limit" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const cwd = buf[0..n];

    inline for (.{ "a.txt", "b.log", "sub/c.txt", "sub/deep/d.txt", ".hidden.txt", "sub/.secret.txt" }) |path| {
        const args = try std.fmt.allocPrint(gpa, "{{\"path\":\"{s}\",\"content\":\"x\"}}", .{path});
        defer gpa.free(args);
        const r = execute(gpa, io, cwd, "write_file", args);
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
    }

    {
        const r = execute(gpa, io, cwd, "glob", "{\"pattern\":\"*.txt\"}");
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
        try std.testing.expectEqualStrings("a.txt\n", r.output);
    }
    {
        const r = execute(gpa, io, cwd, "glob", "{\"pattern\":\"**/*.txt\"}");
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
        try std.testing.expectEqualStrings("a.txt\nsub/c.txt\nsub/deep/d.txt\n", r.output);
    }
    {
        const r = execute(gpa, io, cwd, "glob", "{\"pattern\":\"**/*.txt\",\"hidden\":true}");
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, ".hidden.txt\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "sub/.secret.txt\n") != null);
    }
    {
        const r = execute(gpa, io, cwd, "glob", "{\"pattern\":\"*.txt\",\"path\":\"sub\"}");
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
        try std.testing.expectEqualStrings("sub/c.txt\n", r.output);
    }
    {
        const r = execute(gpa, io, cwd, "glob", "{\"pattern\":\"**/*\",\"limit\":2}");
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "[limit reached: showing first 2 matches]") != null);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "[") != null);
    }
    {
        const r = execute(gpa, io, cwd, "glob", "{\"pattern\":\"*.zzz\"}");
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "No files matched") != null);
    }
    {
        const r = execute(gpa, io, cwd, "glob", "{\"pattern\":\"*\"}");
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
        // Directories are not returned as file matches.
        try std.testing.expect(std.mem.indexOf(u8, r.output, "sub\n") == null);
    }
    {
        const r = execute(gpa, io, cwd, "glob", "{\"pattern\":\"*\",\"path\":\"nope\"}");
        defer gpa.free(r.output);
        try std.testing.expect(!r.ok);
        try std.testing.expect(std.mem.startsWith(u8, r.output, "Error:"));
    }
}

test "grep tool finds regex and literal matches with options" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const cwd = buf[0..n];

    inline for (.{
        .{ "plain.txt", "Hello world\\nsecond line\\n" },
        .{ "code.zig", "const x = 1;\\nhello there\\n" },
    }) |spec| {
        const args = try std.fmt.allocPrint(gpa, "{{\"path\":\"{s}\",\"content\":\"{s}\"}}", .{ spec[0], spec[1] });
        defer gpa.free(args);
        const r = execute(gpa, io, cwd, "write_file", args);
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
    }

    {
        const r = execute(gpa, io, cwd, "grep", "{\"pattern\":\"hello\"}");
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "plain.txt:1:Hello world") != null);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "code.zig:2:hello there") != null);
    }
    {
        const r = execute(gpa, io, cwd, "grep", "{\"pattern\":\"HELLO\",\"caseSensitive\":true}");
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "No matches found") != null);
    }
    {
        const r = execute(gpa, io, cwd, "grep", "{\"pattern\":\"hello\",\"caseSensitive\":true}");
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "plain.txt") == null);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "code.zig:2:hello there") != null);
    }
    {
        const r = execute(gpa, io, cwd, "grep", "{\"pattern\":\"const\",\"include\":\"*.zig\"}");
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "code.zig:1:const x = 1;") != null);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "plain.txt") == null);
    }
    {
        const r = execute(gpa, io, cwd, "grep", "{\"pattern\":\"x = 1;\",\"literal\":true}");
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "code.zig:1:const x = 1;") != null);
    }
    {
        const r = execute(gpa, io, cwd, "grep", "{\"pattern\":\"(unclosed\"}");
        defer gpa.free(r.output);
        try std.testing.expect(!r.ok);
    }
    {
        const r = execute(gpa, io, cwd, "grep", "{\"pattern\":\"e\",\"limit\":1}");
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "[showing first 1 of ") != null);
    }
}

test "shell tool runs commands and reports exit codes" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const cwd = buf[0..n];

    {
        const r = execute(gpa, io, cwd, "shell", "{\"command\":\"printf 'hi\\\\n'\"}");
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
        try std.testing.expectEqualStrings("hi\n", r.output);
    }
    {
        const r = execute(gpa, io, cwd, "bash", "{\"command\":\"pwd\"}");
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
        try std.testing.expectEqualStrings(cwd, std.mem.trimEnd(u8, r.output, "\n"));
    }
    {
        const r = execute(gpa, io, cwd, "shell", "{\"command\":\"echo oops >&2; exit 3\"}");
        defer gpa.free(r.output);
        try std.testing.expect(!r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "oops") != null);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "exit code 3") != null);
    }
    {
        const r = execute(gpa, io, cwd, "shell", "{\"command\":\"sleep 5\",\"timeout\":1}");
        defer gpa.free(r.output);
        try std.testing.expect(!r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "timed out") != null);
    }
}

test "htmlTo converts markup to markdown and text" {
    const gpa = std.testing.allocator;
    const html =
        "<!doctype html><html><head><title>T</title><style>x{}</style></head><body>" ++
        "<h1>Hello &amp; Bye</h1><p>This is <a href=\"https://e.com\">a link</a>.</p>" ++
        "<ul><li>one</li><li>two</li></ul><pre>a  b\nc</pre>" ++
        "<script>bad()</script><img src=\"/i.png\" alt=\"pic\">" ++
        "<table><tr><th>A</th><th>B</th></tr><tr><td>1</td><td>2</td></tr></table></body></html>";
    const md = try htmlTo(gpa, html, .markdown);
    defer gpa.free(md);
    try std.testing.expect(std.mem.indexOf(u8, md, "# Hello & Bye") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "[a link](https://e.com)") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "- one") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "- two") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "a  b\nc") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "bad()") == null);
    try std.testing.expect(std.mem.indexOf(u8, md, "![pic](/i.png)") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "A") != null and std.mem.indexOf(u8, md, "2") != null);

    const txt = try htmlTo(gpa, "<p>plain <b>bold</b> &lt;tag&gt;</p><script>no</script>", .text);
    defer gpa.free(txt);
    try std.testing.expectEqualStrings("plain bold <tag>\n", txt);

    const empty = try htmlTo(gpa, "<script>only()</script>", .markdown);
    defer gpa.free(empty);
    try std.testing.expectEqualStrings("(no readable text)\n", empty);
}

test "execute tool runs JavaScript in Code Mode" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const cwd = buf[0..n];
    {
        const r = execute(gpa, io, cwd, "write_file", "{\"path\":\"note.txt\",\"content\":\"hello code mode\\n\"}");
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
    }

    // Expression result.
    {
        const r = execute(gpa, io, cwd, "execute", "{\"code\":\"1 + 2\"}");
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
        try std.testing.expectEqualStrings("3", r.output);
    }
    // Statements with return and console output.
    {
        const r = execute(gpa, io, cwd, "execute", "{\"code\":\"console.log('start'); const xs = [1,2,3]; return xs.length;\"}");
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
        try std.testing.expectEqualStrings("start\n3", r.output);
    }
    // Tools can be called from Code Mode, including in parallel.
    {
        const r = execute(gpa, io, cwd, "execute", "{\"code\":\"const [f, d] = await Promise.all([tools.read_file({path:'note.txt'}), tools.list_dir({})]); return f.trim() + ' || ' + d.includes('note.txt');\"}");
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "hello code mode") != null);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "|| true") != null);
    }
    // tools.call dispatches by name.
    {
        const r = execute(gpa, io, cwd, "execute", "{\"code\":\"return await tools.call('read_file', {path:'note.txt'});\"}");
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "hello code mode") != null);
    }
    // Sandbox does not expose node internals or timers, but does expose fetch.
    {
        const r = execute(gpa, io, cwd, "execute", "{\"code\":\"return [typeof require, typeof process, typeof setTimeout, typeof setInterval, typeof fetch].join(',');\"}");
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
        try std.testing.expectEqualStrings("undefined,undefined,undefined,undefined,function", r.output);
    }
    // Disallowed nested execute and filesystem access via require.
    {
        const r = execute(gpa, io, cwd, "execute", "{\"code\":\"return await tools.call('execute', {code:'1'});\"}");
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "unknown or disallowed tool \"execute\"") != null);
    }
    {
        const r = execute(gpa, io, cwd, "execute", "{\"code\":\"return require('fs').readFileSync('note.txt','utf8');\"}");
        defer gpa.free(r.output);
        try std.testing.expect(!r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "require") != null);
    }
    // Runtime and syntax errors are reported.
    {
        const r = execute(gpa, io, cwd, "execute", "{\"code\":\"throw new Error('boom')\"}");
        defer gpa.free(r.output);
        try std.testing.expect(!r.ok);
        try std.testing.expectEqualStrings("Error: boom", r.output);
    }
    {
        const r = execute(gpa, io, cwd, "execute", "{\"code\":\"function (\"}");
        defer gpa.free(r.output);
        try std.testing.expect(!r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "SyntaxError") != null);
    }
    // fetch is usable for HTTP requests.
    {
        const r = execute(gpa, io, cwd, "execute", "{\"code\":\"try { await fetch('http://127.0.0.1:1/', {signal: AbortSignal.timeout(200)}); return 'unexpected'; } catch (e) { return 'fetch-error'; }\"}");
        defer gpa.free(r.output);
        try std.testing.expect(r.ok);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "fetch-error") != null or std.mem.indexOf(u8, r.output, "AbortSignal") != null);
    }
}
