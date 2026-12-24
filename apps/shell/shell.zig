//! The state and the main loop of the Weir Shell.

const std = @import("std");
const efi = std.os.uefi;

const cmds = @import("cmds.zig");
const env_mod = @import("env.zig");
const Env = env_mod.Env;
const Line = @import("line.zig").Line;
const line_mod = @import("line.zig");
const parse = @import("parse.zig");
const path = @import("path.zig");
const run = @import("run.zig");

const Status = efi.Status;
const File = efi.protocol.File;

pub const max_maps = 16;

pub const Map = struct {
    is_block: bool,
    /// The N of fsN or blkN.
    index: usize,
    handle: efi.Handle,
    fs: ?*efi.protocol.SimpleFileSystem,
    bio: ?*efi.protocol.BlockIo,
};

/// A path on one volume.
pub const Target = struct {
    map: usize,
    buf: [path.max_path]u16,
    len: usize,

    pub fn text(self: *const Target) []const u16 {
        return self.buf[0..self.len];
    }
};

/// The echo of the line editor. It writes UCS-2 text to the console.
pub const Echo = struct {
    con: *efi.protocol.SimpleTextOutput,

    pub fn writeAll(self: *Echo, text: []const u16) void {
        var buf: [65:0]u16 = undefined;
        var rest = text;
        while (rest.len != 0) {
            const n = @min(rest.len, 64);
            @memcpy(buf[0..n], rest[0..n]);
            buf[n] = 0;
            _ = self.con.outputString(&buf) catch {};
            rest = rest[n..];
        }
    }

    pub fn back(self: *Echo, n: usize) void {
        self.repeat(0x08, n);
    }

    pub fn redraw(self: *Echo, tail: []const u16, clear: usize) void {
        self.writeAll(tail);
        self.repeat(' ', clear);
        self.back(tail.len + clear);
    }

    fn repeat(self: *Echo, c: u16, n: usize) void {
        const chunk: [32]u16 = @splat(c);
        var left = n;
        while (left != 0) {
            const k = @min(left, chunk.len);
            self.writeAll(chunk[0..k]);
            left -= k;
        }
    }
};

pub const Shell = struct {
    maps: [max_maps]Map = undefined,
    map_count: usize = 0,
    cur: usize = 0,
    cwd: [max_maps][path.max_path]u16 = undefined,
    cwd_len: [max_maps]usize = @splat(0),
    env: Env = .{},
    lasterror: Status = .success,
    stop: bool = false,
    /// Text output through the uefi package, UTF-8 in.
    out: *std.Io.Writer = undefined,
    echo: Echo = undefined,
    con_in: *efi.protocol.SimpleTextInput = undefined,
    /// Keys that a Ctrl-C poll read ahead. The line editor takes them first.
    ahead: [64]efi.protocol.SimpleTextInput.Key.Input = undefined,
    ahead_len: usize = 0,
    bs: *efi.tables.BootServices = undefined,
    /// The volume that the shell loaded from.
    home: ?efi.Handle = null,

    /// Builds the maps. The file systems come first in handle order, then the
    /// block devices that have no file system.
    pub fn buildMaps(sh: *Shell) void {
        sh.map_count = 0;
        var fs_count: usize = 0;
        const fs_handles = sh.bs.locateHandleBuffer(.{ .by_protocol = &efi.protocol.SimpleFileSystem.guid }) catch null;
        defer sh.freeHandles(fs_handles);
        for (fs_handles orelse &.{}) |h| {
            const fs = (sh.bs.handleProtocol(efi.protocol.SimpleFileSystem, h) catch null) orelse continue;
            if (sh.map_count == max_maps) break;
            sh.addMap(.{ .is_block = false, .index = fs_count, .handle = h, .fs = fs, .bio = null });
            fs_count += 1;
        }
        var blk_count: usize = 0;
        const bio_handles = sh.bs.locateHandleBuffer(.{ .by_protocol = &efi.protocol.BlockIo.guid }) catch null;
        defer sh.freeHandles(bio_handles);
        for (bio_handles orelse &.{}) |h| {
            if ((sh.bs.handleProtocol(efi.protocol.SimpleFileSystem, h) catch null) != null) continue;
            const bio = (sh.bs.handleProtocol(efi.protocol.BlockIo, h) catch null) orelse continue;
            if (sh.map_count == max_maps) break;
            sh.addMap(.{ .is_block = true, .index = blk_count, .handle = h, .fs = null, .bio = bio });
            blk_count += 1;
        }
        sh.cur = 0;
    }

    fn freeHandles(sh: *Shell, handles: ?[]efi.Handle) void {
        const list = handles orelse return;
        sh.bs.freePool(@ptrCast(@alignCast(list.ptr))) catch {};
    }

    fn addMap(sh: *Shell, map: Map) void {
        sh.maps[sh.map_count] = map;
        sh.cwd[sh.map_count][0] = '\\';
        sh.cwd_len[sh.map_count] = 1;
        sh.map_count += 1;
    }

    pub fn findMap(sh: *const Shell, is_block: bool, index: usize) ?usize {
        for (sh.maps[0..sh.map_count], 0..) |m, i| {
            if (m.is_block == is_block and m.index == index) return i;
        }
        return null;
    }

    /// The map of the shell volume, or fs0 when the shell volume has no map.
    pub fn homeMap(sh: *const Shell) ?usize {
        for (sh.maps[0..sh.map_count], 0..) |m, i| {
            if (!m.is_block and m.handle == sh.home) return i;
        }
        return sh.findMap(false, 0);
    }

    pub fn cwdText(sh: *const Shell, map: usize) []const u16 {
        return sh.cwd[map][0..sh.cwd_len[map]];
    }

    pub fn setCwd(sh: *Shell, t: *const Target) void {
        @memcpy(sh.cwd[t.map][0..t.len], t.text());
        sh.cwd_len[t.map] = t.len;
        sh.cur = t.map;
    }

    /// Reads `arg` as a path with an optional `fsN:` prefix.
    pub fn target(sh: *const Shell, arg: []const u16) error{ NotFound, Unsupported, InvalidParameter }!Target {
        var map = sh.cur;
        var rest = arg;
        if (path.splitVolume(arg)) |v| {
            if (v.is_block) return error.Unsupported;
            map = sh.findMap(false, v.index) orelse return error.NotFound;
            rest = v.rest;
        }
        if (map >= sh.map_count or sh.maps[map].is_block) return error.NotFound;
        var t: Target = .{ .map = map, .buf = undefined, .len = 0 };
        const resolved = path.resolve(sh.cwdText(map), rest, &t.buf) catch return error.InvalidParameter;
        t.len = resolved.len;
        return t;
    }

    pub fn open(sh: *const Shell, t: *const Target, mode: File.OpenMode) !*File {
        const fs = sh.maps[t.map].fs.?;
        const root = try fs.openVolume();
        defer root.close() catch {};
        var name: [path.max_path:0]u16 = undefined;
        @memcpy(name[0..t.len], t.text());
        name[t.len] = 0;
        return root.open(&name, mode, .{});
    }

    pub fn writeWide(sh: *Shell, text: []const u16) !void {
        try sh.out.print("{f}", .{std.unicode.fmtUtf16Le(text)});
    }

    /// Reads every waiting key. Returns true when one is Ctrl-C. The other
    /// keys wait in order for the next prompt.
    pub fn ctrlC(sh: *Shell) bool {
        var found = false;
        while (sh.con_in.readKeyStroke()) |key| {
            if (key.unicode_char == 3) {
                found = true;
            } else if (sh.ahead_len < sh.ahead.len) {
                sh.ahead[sh.ahead_len] = key;
                sh.ahead_len += 1;
            }
        } else |_| {}
        return found;
    }

    fn nextKey(sh: *Shell) efi.protocol.SimpleTextInput.Key.Input {
        while (true) {
            if (sh.ahead_len != 0) {
                const key = sh.ahead[0];
                sh.ahead_len -= 1;
                std.mem.copyForwards(@TypeOf(key), sh.ahead[0..sh.ahead_len], sh.ahead[1..][0..sh.ahead_len]);
                return key;
            }
            return sh.con_in.readKeyStroke() catch {
                _ = sh.bs.waitForEvent(&.{sh.con_in.wait_for_key}) catch {};
                continue;
            };
        }
    }

    fn prompt(sh: *Shell) void {
        if (sh.cur < sh.map_count and !sh.maps[sh.cur].is_block) {
            sh.out.print("fs{d}:", .{sh.maps[sh.cur].index}) catch {};
            sh.writeWide(sh.cwdText(sh.cur)) catch {};
        } else {
            sh.out.writeAll("fs?:\\") catch {};
        }
        sh.out.writeAll("> ") catch {};
    }

    fn readLine(sh: *Shell, line: *Line) []const u16 {
        while (true) {
            const key = sh.nextKey();
            const k = line_mod.keyFromInput(key.scan_code, key.unicode_char) orelse continue;
            if (line.feed(k, &sh.echo)) |text| {
                sh.echo.writeAll(std.unicode.utf8ToUtf16LeStringLiteral("\r\n"));
                return text;
            }
        }
    }

    pub fn loop(sh: *Shell, line: *Line) void {
        while (!sh.stop) {
            sh.prompt();
            sh.execute(sh.readLine(line));
        }
    }

    /// Prints `<cmd>: <status name>` and keeps the status as lasterror.
    pub fn fail(sh: *Shell, cmd: []const u16, status: Status) void {
        sh.lasterror = status;
        sh.writeWide(cmd) catch {};
        sh.out.print(": {s}\n", .{std.enums.tagName(Status, status) orelse "unknown"}) catch {};
    }

    pub fn execute(sh: *Shell, text: []const u16) void {
        var words: [parse.max_args][]const u16 = undefined;
        var scratch: [1024]u16 = undefined;
        var vars: Vars = .{ .sh = sh };
        const count = parse.split(text, &words, &scratch, &vars) catch {
            sh.fail(std.unicode.utf8ToUtf16LeStringLiteral("parse"), .invalid_parameter);
            return;
        };
        if (count == 0) return;
        const name = words[0];

        if (count == 1) {
            if (path.splitVolume(name)) |v| if (v.rest.len == 0) {
                sh.changeVolume(name, v);
                return;
            };
        }

        const command = for (&cmds.table) |*c| {
            if (cmds.nameMatches(c.name, name)) break c;
        } else {
            if (!run.app(sh, text, words[0..count])) sh.fail(name, .not_found);
            return;
        };
        command.run(sh, words[1..count]) catch |err| {
            sh.fail(name, statusOf(err));
            return;
        };
        if (!sh.stop) sh.lasterror = .success;
    }

    fn changeVolume(sh: *Shell, name: []const u16, v: path.Volume) void {
        if (v.is_block) return sh.fail(name, .unsupported);
        const map = sh.findMap(false, v.index) orelse return sh.fail(name, .not_found);
        sh.cur = map;
        sh.lasterror = .success;
    }
};

/// The variables of a line: the shell variables, and `lasterror` in hex as
/// EDK2 gives it.
const Vars = struct {
    sh: *const Shell,
    buf: [18]u16 = undefined,

    pub fn get(self: *Vars, name: []const u16) ?[]const u16 {
        if (!env_mod.eqlIgnoreCase(name, std.unicode.utf8ToUtf16LeStringLiteral("lasterror"))) return self.sh.env.get(name);
        var digits: [18]u8 = undefined;
        const hex = std.fmt.bufPrint(&digits, "0x{x}", .{@backingInt(self.sh.lasterror)}) catch unreachable;
        for (hex, 0..) |c, i| self.buf[i] = c;
        return self.buf[0..hex.len];
    }
};

/// Gives the EFI status of an error. An error that has no status of its own
/// counts as a device error.
pub fn statusOf(err: anyerror) Status {
    inline for (@typeInfo(Status.Error).error_set.error_names.?) |e| {
        if (err == @field(Status.Error, e)) return Status.fromError(@field(Status.Error, e));
    }
    return .device_error;
}
