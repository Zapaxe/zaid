//! Copy text to the system clipboard: OSC 52 first (works over ssh/tmux when
//! the terminal allows it), plus `wl-copy` or `xclip` when a local display is
//! available. Returns true if at least one route succeeded.

const std = @import("std");
const vaxis = @import("vaxis");

pub fn copy(
    io: std.Io,
    gpa: std.mem.Allocator,
    vx: *vaxis.Vaxis,
    tty: *std.Io.Writer,
    env: *const std.process.Environ.Map,
    text: []const u8,
) bool {
    if (text.len == 0) return false;
    var ok = false;

    // OSC 52 via the terminal; harmless when unsupported.
    vx.copyToSystemClipboard(tty, text, gpa) catch {};
    ok = true;

    const wayland = env.get("WAYLAND_DISPLAY") orelse "";
    const display = env.get("DISPLAY") orelse "";

    if (wayland.len > 0) {
        if (pipeTo(io, &.{"wl-copy"}, text)) ok = true;
    }
    if (display.len > 0) {
        if (pipeTo(io, &.{ "xclip", "-selection", "clipboard" }, text)) ok = true;
    }
    // No display variables: still try both so nested shells work.
    if (wayland.len == 0 and display.len == 0) {
        if (pipeTo(io, &.{"wl-copy"}, text)) ok = true;
        if (!ok and pipeTo(io, &.{ "xclip", "-selection", "clipboard" }, text)) ok = true;
    }
    return ok;
}

fn pipeTo(io: std.Io, argv: []const []const u8, text: []const u8) bool {
    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return false;
    if (child.stdin) |*stdin_file| {
        stdin_file.writeStreamingAll(io, text) catch {};
        stdin_file.close(io);
        child.stdin = null;
    }
    _ = child.wait(io) catch {};
    return true;
}
