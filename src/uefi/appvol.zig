//! The embedded apps image as a read-only EFI volume. UEFI applications see it
//! as a Simple File System, and LoadImage reads files from it through `read`.

const std = @import("std");
const uefi = std.os.uefi;
const format = @import("../apps/format.zig");
const handledb = @import("handledb.zig");

const Status = uefi.Status;
const ok = @backingInt(Status.success);
const File = uefi.protocol.File;
const SimpleFileSystem = uefi.protocol.SimpleFileSystem;

const MAX_OPEN = 16;
const label = std.unicode.utf8ToUtf16LeStringLiteral("WEIR");
const info_header = 80;

pub const apps_guid = uefi.Guid{
    .time_low = 0xa0052214,
    .time_mid = 0x7a62,
    .time_high_and_version = 0x431d,
    .clock_seq_high_and_reserved = 0x9d,
    .clock_seq_low = 0x55,
    .node = .{ 0x8a, 0x21, 0xb3, 0x57, 0xef, 0xa6 },
};

comptime {
    if (!std.mem.eql(u8, &std.mem.toBytes(apps_guid), &@import("../boot/load_option.zig").apps_guid))
        @compileError("the apps volume GUID of the boot options is not the one of the volume");
}

const device_path_guid = uefi.Guid{
    .time_low = 0x09576e91,
    .time_mid = 0x6d3f,
    .time_high_and_version = 0x11d2,
    .clock_seq_high_and_reserved = 0x8e,
    .clock_seq_low = 0x39,
    .node = .{ 0x00, 0xa0, 0xc9, 0x69, 0x72, 0x3b },
};

const dev_path = [_]u8{ 0x04, 0x03, 20, 0 } ++ std.mem.toBytes(apps_guid) ++ [_]u8{ 0x7f, 0xff, 4, 0 };

const Handle = struct {
    // proto must be the first field: a *File aliases a *Handle. alloc() sets it.
    proto: File = undefined, // zippy:ignore unsafe_undefined
    used: bool = false,
    is_dir: bool = false,
    position: u64 = 0, // file byte offset, or directory entry index
    path: [format.max_path]u8 = undefined, // zippy:ignore unsafe_undefined
    path_len: usize = 0,
};

var handles: [MAX_OPEN]Handle = undefined;
var volume: format.Volume = undefined; // zippy:ignore unsafe_undefined
var sfs: SimpleFileSystem = undefined; // zippy:ignore unsafe_undefined

/// The device path of the volume handle: Media/Vendor with `apps_guid`, then End.
pub fn devicePath() []const u8 {
    return &dev_path;
}

var installed: ?*handledb.Handle = null;

/// Parses `image` and installs Simple File System and the device path on a new
/// handle. A second call gives the first handle and keeps its open files.
/// Returns null when the image or the handle database fails.
pub fn install(image: []const u8) ?*handledb.Handle {
    if (installed) |h| return h;
    if (!mount(image)) return null;
    const h = handledb.install(null, &device_path_guid, @ptrCast(@constCast(&dev_path))) orelse return null;
    if (handledb.install(h, &SimpleFileSystem.guid, @ptrCast(&sfs)) == null) {
        handledb.destroy(h);
        return null;
    }
    installed = h;
    return h;
}

/// Forget the volume handle. Call after a handle database reset.
pub fn reset() void {
    installed = null;
}

fn mount(image: []const u8) bool {
    volume = format.parse(image) catch return false;
    for (&handles) |*h| h.used = false;
    sfs = .{ .revision = 0x00010000, ._open_volume = @ptrFromInt(@intFromPtr(&openVolume)) };
    return true;
}

/// Gives the bytes of the file at `path`, for LoadImage. The path may start
/// with `\`.
pub fn read(path: []const u8, out: *[]const u8) bool {
    var buf: [format.max_path]u8 = undefined;
    const full = resolve("", path, &buf) orelse return false;
    out.* = volume.find(full) orelse return false;
    return true;
}

/// Joins `name` to `dir` and removes `.` and `..`. A leading separator starts
/// at the root. The result has no leading or trailing separator. Null when a
/// unit is not ASCII or the path is too long.
fn resolve(dir: []const u8, name: anytype, out: *[format.max_path]u8) ?[]const u8 {
    var len = dir.len;
    @memcpy(out[0..len], dir);
    if (name.len != 0 and (name[0] == '\\' or name[0] == '/')) len = 0;
    var i: usize = 0;
    while (i < name.len) {
        const start = i;
        while (i < name.len and name[i] != '\\' and name[i] != '/') : (i += 1) {
            if (name[i] >= 0x80) return null;
        }
        const comp = name[start..i];
        i += 1;
        if (comp.len == 0) continue;
        if (comp.len == 1 and comp[0] == '.') continue;
        if (comp.len == 2 and comp[0] == '.' and comp[1] == '.') {
            len = std.mem.findScalarLast(u8, out[0..len], '\\') orelse 0;
            continue;
        }
        const sep: usize = if (len == 0) 0 else 1;
        if (len + sep + comp.len > out.len) return null;
        if (sep == 1) out[len] = '\\';
        for (comp, out[len + sep ..][0..comp.len]) |c, *o| o.* = @intCast(c);
        len += sep + comp.len;
    }
    return out[0..len];
}

fn vtable() File {
    return .{
        .revision = 0x00010000,
        ._open = @ptrFromInt(@intFromPtr(&fileOpen)),
        ._close = @ptrFromInt(@intFromPtr(&fileClose)),
        ._delete = @ptrFromInt(@intFromPtr(&fileDelete)),
        ._read = @ptrFromInt(@intFromPtr(&fileRead)),
        ._write = @ptrFromInt(@intFromPtr(&fileWrite)),
        ._get_position = @ptrFromInt(@intFromPtr(&fileGetPosition)),
        ._set_position = @ptrFromInt(@intFromPtr(&fileSetPosition)),
        ._get_info = @ptrFromInt(@intFromPtr(&fileGetInfo)),
        ._set_info = @ptrFromInt(@intFromPtr(&fileSetInfo)),
        ._flush = @ptrFromInt(@intFromPtr(&fileFlush)),
    };
}

fn alloc(path: []const u8, is_dir: bool) ?*Handle {
    for (&handles) |*h| {
        if (h.used) continue;
        h.* = .{ .used = true, .is_dir = is_dir, .path_len = path.len };
        h.proto = vtable();
        @memcpy(h.path[0..path.len], path);
        return h;
    }
    return null;
}

fn openVolume(self: *const SimpleFileSystem, out: **File) callconv(.c) usize {
    _ = self;
    const h = alloc("", true) orelse return @backingInt(Status.out_of_resources);
    out.* = &h.proto;
    return ok;
}

fn fileOpen(
    self: *File,
    new: **File,
    name: [*:0]const u16,
    mode: u64,
    attr: u64,
) callconv(.c) usize {
    _ = attr;
    const h: *Handle = @ptrCast(self);
    const bits: File.OpenMode.Bits = @bitCast(mode);
    if (bits.write or bits.create) return @backingInt(Status.write_protected);
    if (!h.is_dir) return @backingInt(Status.not_found);

    var buf: [format.max_path]u8 = undefined;
    const full = resolve(h.path[0..h.path_len], std.mem.span(name), &buf) orelse
        return @backingInt(Status.not_found);
    const is_dir = volume.find(full) == null;
    if (is_dir and !volume.isDir(full)) return @backingInt(Status.not_found);
    const nh = alloc(full, is_dir) orelse return @backingInt(Status.out_of_resources);
    new.* = &nh.proto;
    return ok;
}

fn fileClose(self: *File) callconv(.c) usize {
    const h: *Handle = @ptrCast(self);
    h.used = false;
    return ok;
}

fn fileDelete(self: *File) callconv(.c) usize {
    const h: *Handle = @ptrCast(self);
    h.used = false;
    return @backingInt(Status.write_protected);
}

fn fileRead(self: *File, buffer_size: *usize, buffer: [*]u8) callconv(.c) usize {
    const h: *Handle = @ptrCast(self);
    if (h.is_dir) {
        const entry = volume.child(h.path[0..h.path_len], @intCast(h.position)) orelse {
            buffer_size.* = 0;
            return ok;
        };
        const st = writeFileInfo(buffer[0..buffer_size.*], buffer_size, entry.name, entry.size, entry.is_dir);
        if (st == ok) h.position += 1;
        return st;
    }
    const data = volume.find(h.path[0..h.path_len]).?;
    const at: usize = @intCast(@min(h.position, data.len));
    const n = @min(buffer_size.*, data.len - at);
    @memcpy(buffer[0..n], data[at..][0..n]);
    h.position += n;
    buffer_size.* = n;
    return ok;
}

fn fileWrite(self: *File, buffer_size: *usize, buffer: [*]const u8) callconv(.c) usize {
    _ = self;
    _ = buffer_size;
    _ = buffer;
    return @backingInt(Status.write_protected);
}

fn fileGetPosition(self: *const File, pos: *u64) callconv(.c) usize {
    const h: *const Handle = @ptrCast(self);
    if (h.is_dir) return @backingInt(Status.unsupported);
    pos.* = h.position;
    return ok;
}

fn fileSetPosition(self: *File, pos: u64) callconv(.c) usize {
    const h: *Handle = @ptrCast(self);
    if (h.is_dir) {
        if (pos != 0) return @backingInt(Status.unsupported);
        h.position = 0;
        return ok;
    }
    // All ones means the end of the file.
    const size = volume.find(h.path[0..h.path_len]).?.len;
    h.position = if (pos == std.math.maxInt(u64)) size else pos;
    return ok;
}

/// `path` with the letter case that the volume stores.
fn storedPath(path: []const u8) []const u8 {
    for (volume.entries) |*entry| {
        const len = std.mem.findScalar(u8, &entry.path, 0) orelse entry.path.len;
        if (len < path.len) continue;
        if (len != path.len and entry.path[path.len] != '\\') continue;
        if (std.ascii.eqlIgnoreCase(entry.path[0..path.len], path)) return entry.path[0..path.len];
    }
    return path;
}

fn fileGetInfo(
    self: *const File,
    guid: *align(8) const uefi.Guid,
    size: *usize,
    buffer: ?[*]u8,
) callconv(.c) usize {
    const h: *const Handle = @ptrCast(self);
    const buf: []u8 = if (buffer) |b| b[0..size.*] else &.{};
    const want = std.mem.asBytes(guid);
    if (std.mem.eql(u8, want, std.mem.asBytes(&File.Info.File.guid))) {
        const path = h.path[0..h.path_len];
        const stored = storedPath(path);
        const name = stored[if (std.mem.findScalarLast(u8, stored, '\\')) |i| i + 1 else 0..];
        const file_size: u64 = if (h.is_dir) 0 else volume.find(path).?.len;
        return writeFileInfo(buf, size, name, file_size, h.is_dir);
    }
    if (std.mem.eql(u8, want, std.mem.asBytes(&File.Info.FileSystem.guid))) {
        return writeSystemInfo(buf, size);
    }
    if (std.mem.eql(u8, want, std.mem.asBytes(&File.Info.VolumeLabel.guid))) {
        return writeLabelInfo(buf, size);
    }
    return @backingInt(Status.unsupported);
}

fn fileSetInfo(
    self: *File,
    guid: *align(8) const uefi.Guid,
    size: usize,
    buffer: [*]const u8,
) callconv(.c) usize {
    _ = self;
    _ = guid;
    _ = size;
    _ = buffer;
    return @backingInt(Status.write_protected);
}

fn fileFlush(self: *File) callconv(.c) usize {
    _ = self;
    return ok;
}

/// Writes an EFI_FILE_INFO into `buf`. The attributes are read only, plus
/// directory for a directory. The times stay zero.
fn writeFileInfo(buf: []u8, size: *usize, name: []const u8, file_size: u64, is_dir: bool) usize {
    const needed = info_header + (name.len + 1) * 2;
    size.* = needed;
    if (buf.len < needed) return @backingInt(Status.buffer_too_small);
    @memset(buf[0..needed], 0);
    std.mem.writeInt(u64, buf[0..8], needed, .little);
    std.mem.writeInt(u64, buf[8..16], file_size, .little);
    std.mem.writeInt(u64, buf[16..24], file_size, .little);
    const attr: File.Attributes = .{ .read_only = true, .directory = is_dir };
    std.mem.writeInt(u64, buf[72..80], @bitCast(attr), .little);
    for (name, 0..) |c, i| std.mem.writeInt(u16, buf[info_header + i * 2 ..][0..2], c, .little);
    return ok;
}

const system_header = 36;

fn writeSystemInfo(buf: []u8, size: *usize) usize {
    const needed = system_header + (label.len + 1) * 2;
    size.* = needed;
    if (buf.len < needed) return @backingInt(Status.buffer_too_small);
    @memset(buf[0..needed], 0);
    std.mem.writeInt(u64, buf[0..8], needed, .little);
    buf[8] = 1; // read only
    std.mem.writeInt(u64, buf[16..24], volume.image.len, .little);
    std.mem.writeInt(u32, buf[32..36], 512, .little);
    for (label, 0..) |c, i| std.mem.writeInt(u16, buf[system_header + i * 2 ..][0..2], c, .little);
    return ok;
}

fn writeLabelInfo(buf: []u8, size: *usize) usize {
    const needed = (label.len + 1) * 2;
    size.* = needed;
    if (buf.len < needed) return @backingInt(Status.buffer_too_small);
    @memset(buf[0..needed], 0);
    for (label, 0..) |c, i| std.mem.writeInt(u16, buf[i * 2 ..][0..2], c, .little);
    return ok;
}

const testing = std.testing;

fn testImage() ![]u8 {
    return format.pack(testing.allocator, &.{
        .{ .path = "EFI\\apps\\shell.efi", .data = "0123456789" },
        .{ .path = "EFI\\apps\\hello.efi", .data = "hi" },
        .{ .path = "readme", .data = "r" },
    }, .{ .compress = false });
}

fn openRoot() !*File {
    var root: *File = undefined;
    try testing.expectEqual(ok, openVolume(&sfs, &root));
    return root;
}

fn openPath(from: *File, comptime path: []const u8, mode: u64) struct { usize, *File } {
    var f: *File = undefined;
    const st = fileOpen(from, &f, std.unicode.utf8ToUtf16LeStringLiteral(path), mode, 0);
    return .{ st, f };
}

test "a file reads in three parts" {
    const image = try testImage();
    defer testing.allocator.free(image);
    try testing.expect(mount(image));
    const root = try openRoot();
    const st, const f = openPath(root, "\\EFI\\apps\\shell.efi", 1);
    try testing.expectEqual(ok, st);
    var buf: [4]u8 = undefined;
    var out: [10]u8 = undefined;
    var got: usize = 0;
    for ([_]usize{ 4, 4, 4 }) |want| {
        var n = want;
        try testing.expectEqual(ok, fileRead(f, &n, &buf));
        @memcpy(out[got..][0..n], buf[0..n]);
        got += n;
    }
    try testing.expectEqual(@as(usize, 10), got);
    try testing.expectEqualStrings("0123456789", &out);
    var n: usize = 4;
    try testing.expectEqual(ok, fileRead(f, &n, &buf));
    try testing.expectEqual(@as(usize, 0), n);
}

test "a read after a seek past the end gives no bytes" {
    const image = try testImage();
    defer testing.allocator.free(image);
    try testing.expect(mount(image));
    const root = try openRoot();
    _, const f = openPath(root, "EFI\\apps\\shell.efi", 1);
    try testing.expectEqual(ok, fileSetPosition(f, 100));
    var buf: [4]u8 = undefined;
    var n: usize = buf.len;
    try testing.expectEqual(ok, fileRead(f, &n, &buf));
    try testing.expectEqual(@as(usize, 0), n);
}

test "a directory read gives one record per call, then zero" {
    const image = try testImage();
    defer testing.allocator.free(image);
    try testing.expect(mount(image));
    const root = try openRoot();
    const st, const d = openPath(root, "\\EFI\\apps", 1);
    try testing.expectEqual(ok, st);
    var buf: [200]u8 align(8) = undefined;
    var names: [2][5]u8 = undefined;
    for (&names) |*name| {
        var n: usize = 8; // too small first
        try testing.expectEqual(@backingInt(Status.buffer_too_small), fileRead(d, &n, &buf));
        try testing.expectEqual(@as(usize, info_header + 20), n);
        n = buf.len;
        try testing.expectEqual(ok, fileRead(d, &n, &buf));
        try testing.expectEqual(@as(usize, info_header + 20), n);
        const attr: File.Attributes = @bitCast(std.mem.readInt(u64, buf[72..80], .little));
        try testing.expect(attr.read_only and !attr.directory);
        for (name, 0..) |*c, i| c.* = buf[info_header + i * 2];
    }
    try testing.expectEqualStrings("hello", &names[0]);
    try testing.expectEqualStrings("shell", &names[1]);
    var n: usize = buf.len;
    try testing.expectEqual(ok, fileRead(d, &n, &buf));
    try testing.expectEqual(@as(usize, 0), n);
}

test "a directory entry that is a directory has the directory attribute" {
    const image = try testImage();
    defer testing.allocator.free(image);
    try testing.expect(mount(image));
    const root = try openRoot();
    var buf: [200]u8 align(8) = undefined;
    var n: usize = buf.len;
    try testing.expectEqual(ok, fileRead(root, &n, &buf));
    const attr: File.Attributes = @bitCast(std.mem.readInt(u64, buf[72..80], .little));
    try testing.expect(attr.read_only and attr.directory);
}

test "write, delete and a write mode open give write protected" {
    const image = try testImage();
    defer testing.allocator.free(image);
    try testing.expect(mount(image));
    const root = try openRoot();
    const wp = @backingInt(Status.write_protected);
    const st, const f = openPath(root, "\\readme", 1);
    try testing.expectEqual(ok, st);
    var n: usize = 1;
    try testing.expectEqual(wp, fileWrite(f, &n, "x"));
    try testing.expectEqual(wp, fileSetInfo(f, &File.Info.File.guid, 0, "x"));
    try testing.expectEqual(wp, openPath(root, "\\readme", 3)[0]);
    try testing.expectEqual(wp, openPath(root, "\\new", 0x8000000000000003)[0]);
    try testing.expectEqual(wp, fileDelete(f));
}

test "paths resolve dots, case and missing names" {
    const image = try testImage();
    defer testing.allocator.free(image);
    try testing.expect(mount(image));
    const root = try openRoot();
    const nf = @backingInt(Status.not_found);
    try testing.expectEqual(ok, openPath(root, "efi\\.\\apps\\..\\apps\\SHELL.EFI", 1)[0]);
    try testing.expectEqual(ok, openPath(root, "..\\..", 1)[0]);
    try testing.expectEqual(nf, openPath(root, "\\missing", 1)[0]);
    try testing.expectEqual(nf, openPath(root, "\\EFI\\caf\u{e9}", 1)[0]);
    _, const apps = openPath(root, "EFI\\apps", 1);
    try testing.expectEqual(ok, openPath(apps, "shell.efi", 1)[0]);
    try testing.expectEqual(ok, openPath(apps, "..\\..\\readme", 1)[0]);
    var bytes: []const u8 = &.{};
    try testing.expect(read("\\EFI\\apps\\shell.efi", &bytes));
    try testing.expectEqualStrings("0123456789", bytes);
    try testing.expect(!read("\\EFI\\apps", &bytes));
}

test "file system info has the label and the volume size" {
    const image = try testImage();
    defer testing.allocator.free(image);
    try testing.expect(mount(image));
    const root = try openRoot();
    var buf: [64]u8 align(8) = undefined;
    var n: usize = 4;
    try testing.expectEqual(@backingInt(Status.buffer_too_small), fileGetInfo(root, &File.Info.FileSystem.guid, &n, &buf));
    try testing.expectEqual(@as(usize, 46), n);
    n = buf.len;
    try testing.expectEqual(ok, fileGetInfo(root, &File.Info.FileSystem.guid, &n, &buf));
    try testing.expectEqual(@as(u8, 1), buf[8]);
    try testing.expectEqual(@as(u64, image.len), std.mem.readInt(u64, buf[16..24], .little));
    try testing.expectEqual(@as(u64, 0), std.mem.readInt(u64, buf[24..32], .little));
    try testing.expectEqual(@as(u32, 512), std.mem.readInt(u32, buf[32..36], .little));
    for ("WEIR", 0..) |c, i| try testing.expectEqual(c, buf[36 + i * 2]);
    n = buf.len;
    try testing.expectEqual(ok, fileGetInfo(root, &File.Info.VolumeLabel.guid, &n, &buf));
    try testing.expectEqual(@as(usize, 10), n);
    try testing.expectEqual(@as(u8, 'W'), buf[0]);
}

test "the device path is a vendor node and an end node" {
    const dp = devicePath();
    try testing.expectEqual(@as(usize, 24), dp.len);
    try testing.expectEqual(@as(u8, 0x04), dp[0]);
    try testing.expectEqual(@as(u8, 0x03), dp[1]);
    try testing.expectEqual(@as(u8, 20), dp[2]);
    try testing.expectEqualSlices(u8, std.mem.asBytes(&apps_guid), dp[4..20]);
    try testing.expectEqual(@as(u8, 0x7f), dp[20]);
}

test "install fails on a bad image" {
    installed = null;
    try testing.expectEqual(@as(?*handledb.Handle, null), install("not a wapp image"));
}

test "a second install keeps the first handle and its open files" {
    installed = null;
    const image = try testImage();
    defer testing.allocator.free(image);
    const first = install(image).?;
    const root = try openRoot();
    _, const f = openPath(root, "\\readme", 1);
    try testing.expectEqual(first, install(image).?);
    var buf: [1]u8 = undefined;
    var n: usize = 1;
    try testing.expectEqual(ok, fileRead(f, &n, &buf));
    try testing.expectEqual(@as(u8, 'r'), buf[0]);
    installed = null;
    handledb.destroy(first);
}

test "file info names use the case of the volume" {
    const image = try testImage();
    defer testing.allocator.free(image);
    try testing.expect(mount(image));
    const root = try openRoot();
    _, const f = openPath(root, "efi\\APPS\\Shell.EFI", 1);
    var buf: [200]u8 align(8) = undefined;
    var n: usize = buf.len;
    try testing.expectEqual(ok, fileGetInfo(f, &File.Info.File.guid, &n, &buf));
    for ("shell.efi", 0..) |c, i| try testing.expectEqual(c, buf[info_header + i * 2]);
    _, const d = openPath(root, "EFI\\APPS", 1);
    var pos: u64 = 0;
    try testing.expectEqual(@backingInt(Status.unsupported), fileGetPosition(d, &pos));
}
