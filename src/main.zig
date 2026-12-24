const std = @import("std");
const vaxis = @import("vaxis");
const Io = std.Io;

const config = @import("config.zig");
const app_mod = @import("app.zig");
const ui = @import("ui.zig");
const events = @import("events.zig");
const agent = @import("agent.zig");
const clipboard = @import("clipboard.zig");

pub const panic = vaxis.panic_handler;

fn onSignal(sig: std.posix.SIG) callconv(.c) void {
    vaxis.recover();
    std.process.exit(128 + @as(u8, @intCast(@backingInt(sig))));
}

fn installSignals() void {
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = onSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.TERM, &act, null);
    std.posix.sigaction(.HUP, &act, null);
    std.posix.sigaction(.INT, &act, null);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const env = init.environ_map;

    var demo = false;
    var skip_all_permissions = false;
    var args_it = std.process.Args.Iterator.init(init.minimal.args);
    _ = args_it.next();
    while (args_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--demo")) demo = true;
        if (std.mem.eql(u8, arg, "--skip-all-permissions")) skip_all_permissions = true;
    }

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try Io.Dir.cwd().realPath(io, &cwd_buf);
    const cwd = cwd_buf[0..cwd_len];

    const cfg_dir = try config.configDir(gpa, env);
    defer gpa.free(cfg_dir);
    const config_path = try std.fs.path.join(gpa, &.{ cfg_dir, "config.json" });
    defer gpa.free(config_path);
    const data_dir = try config.dataDir(gpa, env);
    defer gpa.free(data_dir);

    var app = try app_mod.init(io, gpa, env, cwd, config_path, data_dir, demo, skip_all_permissions);
    defer app_mod.deinit(&app);

    var tty_buffer: [1024]u8 = undefined;
    var tty = try vaxis.Tty.init(io, &tty_buffer);
    defer tty.deinit();

    var vx = try vaxis.init(io, gpa, env, .{
        .kitty_keyboard_flags = .{},
        .system_clipboard_allocator = gpa,
    });
    defer vx.deinit(gpa, tty.writer());

    installSignals();

    var loop: vaxis.Loop(events.Event) = .init(io, &tty, &vx);
    try loop.start();
    defer loop.stop();
    try loop.installResizeHandler();
    defer loop.uninstallResizeHandler();

    try vx.enterAltScreen(tty.writer());
    vx.queryTerminal(tty.writer(), .fromSeconds(1)) catch {};
    try vx.setMouseMode(tty.writer(), true);
    try vx.setBracketedPaste(tty.writer(), true);
    app.method = vx.caps.unicode;

    if (tty.getWinsize()) |ws| {
        app_mod.rebuildLayout(&app, ws.cols, ws.rows);
    } else |_| {
        app_mod.rebuildLayout(&app, 80, 24);
    }

    while (app.running) {
        app_mod.tick(&app);

        while (true) {
            const ev = loop.tryEvent() catch break;
            if (ev) |e| {
                switch (e) {
                    .winsize => |ws| {
                        vx.resize(gpa, tty.writer(), ws) catch {};
                        app_mod.rebuildLayout(&app, ws.cols, ws.rows);
                    },
                    else => {
                        app_mod.handleEvent(&app, e, &vx, tty.writer(), &loop);
                    },
                }
                if (!app.running) break;
            } else break;
        }
        if (!app.running) break;

        const win = vx.window();
        app_mod.rebuildLayout(&app, win.width, win.height);
        ui.draw(&app, &app.lay, win);
        try vx.render(tty.writer());
        io.sleep(Io.Duration.fromMilliseconds(10), .real) catch {};
    }
}

test {
    _ = @import("sse.zig");
    _ = @import("markdown.zig");
    _ = @import("config.zig");
    _ = @import("sessions.zig");
    _ = @import("skills.zig");
    _ = @import("provider.zig");
    _ = @import("tools.zig");
    _ = agent;
    _ = clipboard;
    _ = events;
    _ = ui;
    _ = app_mod;
}
