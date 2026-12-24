//! Runs EFI apps and scripts from the shell.

const std = @import("std");
const efi = std.os.uefi;

const info = @import("info.zig");
const line_mod = @import("line.zig");
const parse = @import("parse.zig");
const path = @import("path.zig");
const shell_mod = @import("shell.zig");
const start_image = @import("start");
const text = @import("text.zig");

const Shell = shell_mod.Shell;
const Target = shell_mod.Target;
const Status = efi.Status;

const apps_dir = std.unicode.utf8ToUtf16LeStringLiteral("\\EFI\\apps\\");
const startup = std.unicode.utf8ToUtf16LeStringLiteral("\\startup.nsh");
const max_script = 8192;

pub const ShellParameters = start_image.ShellParameters;

// One app runs at a time, so these buffers are not on the stack.
var args: [1024 + parse.max_args]u16 = undefined;
var argv: [parse.max_args][*:0]const u16 = undefined;
var options: [line_mod.max_line:0]u16 = undefined;
var script_bytes: [max_script]u8 = undefined;
var script_units: [max_script]u16 = undefined;

/// Runs the app that `words[0]` names. Returns false when no file has that
/// name. The app gets `line` as its load options.
pub fn app(sh: *Shell, line: []const u16, words: []const []const u16) bool {
    const t = find(sh, words[0]) orelse return false;
    if (start(sh, &t, line, words)) |status| {
        sh.lasterror = status;
    } else |err| {
        sh.fail(words[0], shell_mod.statusOf(err));
    }
    return true;
}

fn find(sh: *Shell, name: []const u16) ?Target {
    var buf: [path.max_path]u16 = undefined;
    const efi_ext = std.unicode.utf8ToUtf16LeStringLiteral(".efi");
    const ext = if (path.hasExtension(name)) &[_]u16{} else efi_ext;
    if (name.len + ext.len > buf.len) return null;
    @memcpy(buf[0..name.len], name);
    @memcpy(buf[name.len..][0..ext.len], ext);
    const file = buf[0 .. name.len + ext.len];

    if (sh.target(file)) |t| {
        if (exists(sh, &t)) return t;
    } else |_| {}
    if (!path.isBareName(name)) return null;
    const home = sh.homeMap() orelse return null;
    if (apps_dir.len + file.len > path.max_path) return null;
    var t: Target = .{ .map = home, .buf = undefined, .len = apps_dir.len + file.len };
    @memcpy(t.buf[0..apps_dir.len], apps_dir);
    @memcpy(t.buf[apps_dir.len..][0..file.len], file);
    return if (exists(sh, &t)) t else null;
}

fn exists(sh: *Shell, t: *const Target) bool {
    const f = sh.open(t, .read) catch return false;
    defer f.close() catch {};
    return !(info.isDir(f) catch return false);
}

/// Gives the status of the app, or an error when the app does not start.
fn start(sh: *Shell, t: *const Target, line: []const u16, words: []const []const u16) !Status {
    if (line.len > options.len) return error.BufferTooSmall;
    const dp = try start_image.filePath(sh.bs, sh.maps[t.map].handle, t.text());
    @memcpy(options[0..line.len], line);
    options[line.len] = 0;
    var used: usize = 0;
    for (words, 0..) |w, i| {
        @memcpy(args[used..][0..w.len], w);
        args[used + w.len] = 0;
        argv[i] = args[used .. used + w.len :0].ptr;
        used += w.len + 1;
    }
    var params: ShellParameters = .{
        .argv = &argv,
        .argc = words.len,
        .stdin = null,
        .stdout = null,
        .stderr = null,
    };
    // The options with their terminator.
    const option_bytes = @as([*]const u8, @ptrCast(&options))[0 .. (line.len + 1) * 2];
    return start_image.run(sh.bs, dp, .{ .load_options = option_bytes, .params = &params });
}

/// Runs `\startup.nsh` of the shell volume, then the one on the first other
/// file system that has it. The firmware gives the shell no device for the
/// boot ESP, so the first such file system stands in for it. ESC skips the
/// second script, as in EDK2.
pub fn startupScripts(sh: *Shell) void {
    const home = sh.homeMap();
    if (home) |m| _ = script(sh, m, false);
    for (0..sh.map_count) |m| {
        if (m == home or sh.maps[m].is_block) continue;
        if (script(sh, m, true)) break;
    }
}

/// Runs `\startup.nsh` of map `m`. Returns false when the file is not there.
fn script(sh: *Shell, m: usize, ask: bool) bool {
    var t: Target = .{ .map = m, .buf = undefined, .len = startup.len };
    @memcpy(t.buf[0..startup.len], startup);
    const f = sh.open(&t, .read) catch return false;
    if (ask) {
        sh.out.print("Press ESC in 1 s to skip fs{d}:\\startup.nsh\n", .{sh.maps[m].index}) catch {};
        if (escPressed(sh)) {
            f.close() catch {};
            return true;
        }
    }
    const name = std.unicode.utf8ToUtf16LeStringLiteral("startup.nsh");
    const units = read(f) catch |err| {
        sh.fail(name, shell_mod.statusOf(err));
        return true;
    };
    var pos: usize = 0;
    while (text.nextLine(units, &pos)) |line| {
        if (sh.stop) break;
        sh.execute(line);
    }
    return true;
}

/// Waits 1 s for ESC. Other keys wait for the prompt.
fn escPressed(sh: *Shell) bool {
    const timer = sh.bs.createEvent(.{ .timer = true }, .{}) catch return false;
    defer sh.bs.closeEvent(timer) catch {};
    sh.bs.setTimer(timer, .relative, 10_000_000) catch return false;
    const wait = [_]efi.Event{ timer, sh.con_in.wait_for_key };
    while (true) {
        const got = sh.bs.waitForEvent(&wait) catch return false;
        if (got[1] == 0) return false;
        while (sh.con_in.readKeyStroke()) |key| {
            if (key.scan_code == 0x17 or key.unicode_char == 0x1b) return true;
            if (sh.ahead_len < sh.ahead.len) {
                sh.ahead[sh.ahead_len] = key;
                sh.ahead_len += 1;
            }
        } else |_| {}
    }
}

fn read(f: *efi.protocol.File) ![]const u16 {
    defer f.close() catch {};
    var len: usize = 0;
    while (len < script_bytes.len) {
        const n = try f.read(script_bytes[len..]);
        if (n == 0) break;
        len += n;
    } else {
        var probe: [1]u8 = undefined;
        if (try f.read(&probe) != 0) return error.BufferTooSmall;
    }
    return text.decode(script_bytes[0..len], &script_units);
}
