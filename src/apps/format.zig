//! The WAPP volume: a read-only image of files that the firmware embeds and
//! shows to UEFI applications as a file system. The image is a header, a
//! table of entries sorted by path, and the file data. This file has no
//! platform imports, so it builds for the host and for the firmware.

const std = @import("std");
const builtin = @import("builtin");

comptime {
    std.debug.assert(builtin.cpu.arch.endian() == .little);
}

pub const magic = "WAPP".*;
pub const version: u16 = 1;
pub const max_path = 64;
const data_align = 8;

pub const Header = extern struct {
    magic: [4]u8,
    version: u16,
    count: u16,
    /// The length of the whole image.
    size: u32,
    reserved: u32,
};

pub const Entry = extern struct {
    /// UTF-8 with zero padding, `\` separators and no leading `\`.
    path: [max_path]u8,
    /// The position of the file data from the start of the image.
    offset: u32,
    size: u32,
    reserved: u64,
};

comptime {
    std.debug.assert(@sizeOf(Header) == 16);
    std.debug.assert(@sizeOf(Entry) == 80);
}

pub const Error = error{ BadMagic, BadVersion, Truncated, EntryPastEnd, Unsorted, BadPath };

pub const Child = struct { name: []const u8, is_dir: bool, size: u32 };

pub const File = struct { path: []const u8, data: []const u8 };

/// Orders paths by their ASCII lower-case bytes. A prefix sorts first.
pub fn pathLess(a: []const u8, b: []const u8) bool {
    return compare(a, b) == .lt;
}

fn compare(a: []const u8, b: []const u8) std.math.Order {
    const len = @min(a.len, b.len);
    for (a[0..len], b[0..len]) |x, y| {
        const lx = std.ascii.toLower(x);
        const ly = std.ascii.toLower(y);
        if (lx != ly) return std.math.order(lx, ly);
    }
    return std.math.order(a.len, b.len);
}

fn pathEql(a: []const u8, b: []const u8) bool {
    return compare(a, b) == .eq;
}

fn entryPath(entry: *align(1) const Entry) []const u8 {
    const len = std.mem.indexOfScalar(u8, &entry.path, 0) orelse max_path;
    return entry.path[0..len];
}

fn trimDir(dir: []const u8) []const u8 {
    if (dir.len != 0 and dir[dir.len - 1] == '\\') return dir[0 .. dir.len - 1];
    return dir;
}

/// The part of `path` after `dir` and its separator, or null when `path` is
/// not inside `dir`. An empty `dir` is the root.
fn inside(path: []const u8, dir: []const u8) ?[]const u8 {
    if (dir.len == 0) return path;
    if (path.len <= dir.len + 1) return null;
    if (path[dir.len] != '\\') return null;
    if (!pathEql(path[0..dir.len], dir)) return null;
    return path[dir.len + 1 ..];
}

pub const Volume = struct {
    image: []const u8,
    entries: []align(1) const Entry,

    /// The bytes of the file at `path`. The path uses `\` and has no leading
    /// `\`. The match ignores ASCII case.
    pub fn find(v: Volume, path: []const u8) ?[]const u8 {
        for (v.entries) |*entry| {
            if (!pathEql(entryPath(entry), path)) continue;
            return v.image[entry.offset..][0..entry.size];
        }
        return null;
    }

    /// True when a file lies inside `path`. The empty path is the root.
    pub fn isDir(v: Volume, path: []const u8) bool {
        const dir = trimDir(path);
        if (dir.len == 0) return true;
        for (v.entries) |*entry| {
            const rest = inside(entryPath(entry), dir) orelse continue;
            if (rest.len != 0) return true;
        }
        return false;
    }

    /// The `index`-th direct child of `dir`, in table order. A directory
    /// shows once, at its first file.
    pub fn child(v: Volume, dir: []const u8, index: usize) ?Child {
        const base = trimDir(dir);
        var seen: usize = 0;
        for (v.entries, 0..) |*entry, i| {
            const rest = inside(entryPath(entry), base) orelse continue;
            const slash = std.mem.indexOfScalar(u8, rest, '\\');
            const name = rest[0 .. slash orelse rest.len];
            if (v.seenBefore(base, name, i)) continue;
            if (seen == index) return .{
                .name = name,
                .is_dir = slash != null,
                .size = if (slash == null) entry.size else 0,
            };
            seen += 1;
        }
        return null;
    }

    fn seenBefore(v: Volume, dir: []const u8, name: []const u8, end: usize) bool {
        for (v.entries[0..end]) |*entry| {
            const rest = inside(entryPath(entry), dir) orelse continue;
            const slash = std.mem.indexOfScalar(u8, rest, '\\');
            if (pathEql(rest[0 .. slash orelse rest.len], name)) return true;
        }
        return false;
    }
};

/// Checks the header, the entry table and every entry, then returns a view
/// of `image`. The view borrows `image`.
pub fn parse(image: []const u8) Error!Volume {
    if (image.len < @sizeOf(Header)) return error.Truncated;
    const header = std.mem.bytesToValue(Header, image[0..@sizeOf(Header)]);
    if (!std.mem.eql(u8, &header.magic, &magic)) return error.BadMagic;
    if (header.version != version) return error.BadVersion;
    if (header.size > image.len) return error.Truncated;
    const table_end = @sizeOf(Header) + @as(usize, header.count) * @sizeOf(Entry);
    if (table_end > header.size) return error.Truncated;

    const bytes = image[@sizeOf(Header)..table_end];
    const entries: []align(1) const Entry = std.mem.bytesAsSlice(Entry, bytes);
    for (entries, 0..) |*entry, i| {
        if (std.mem.indexOfScalar(u8, &entry.path, 0) == null) return error.BadPath;
        const path = entryPath(entry);
        if (path.len == 0) return error.BadPath;
        const end = @as(u64, entry.offset) + entry.size;
        if (entry.offset < table_end or end > header.size) return error.EntryPastEnd;
        if (i != 0 and !pathLess(entryPath(&entries[i - 1]), path)) return error.Unsorted;
    }
    return .{ .image = image[0..header.size], .entries = entries };
}

/// Builds an image from `files`. The caller owns the result. The input may
/// have any order.
pub fn pack(gpa: std.mem.Allocator, files: []const File) ![]u8 {
    if (files.len > std.math.maxInt(u16)) return error.TooManyFiles;
    const sorted = try gpa.dupe(File, files);
    defer gpa.free(sorted);
    std.mem.sortUnstable(File, sorted, {}, fileLess);

    for (sorted, 0..) |file, i| {
        if (file.path.len == 0) return error.EmptyPath;
        if (file.path.len >= max_path) return error.PathTooLong;
        if (i != 0 and pathEql(sorted[i - 1].path, file.path)) return error.DuplicatePath;
    }

    const table_end = @sizeOf(Header) + sorted.len * @sizeOf(Entry);
    var total: usize = table_end;
    for (sorted) |file| {
        total = std.mem.alignForward(usize, total, data_align) + file.data.len;
    }
    if (total > std.math.maxInt(u32)) return error.ImageTooLarge;

    const image = try gpa.alloc(u8, total);
    errdefer gpa.free(image);
    @memset(image, 0);

    const header: Header = .{
        .magic = magic,
        .version = version,
        .count = @intCast(sorted.len),
        .size = @intCast(total),
        .reserved = 0,
    };
    image[0..@sizeOf(Header)].* = std.mem.toBytes(header);

    var cursor: usize = table_end;
    for (sorted, 0..) |file, i| {
        cursor = std.mem.alignForward(usize, cursor, data_align);
        var entry: Entry = .{
            .path = @splat(0),
            .offset = @intCast(cursor),
            .size = @intCast(file.data.len),
            .reserved = 0,
        };
        @memcpy(entry.path[0..file.path.len], file.path);
        const at = @sizeOf(Header) + i * @sizeOf(Entry);
        image[at..][0..@sizeOf(Entry)].* = std.mem.toBytes(entry);
        @memcpy(image[cursor..][0..file.data.len], file.data);
        cursor += file.data.len;
    }
    return image;
}

fn fileLess(_: void, a: File, b: File) bool {
    return pathLess(a.path, b.path);
}

const testing = std.testing;

const sample = [_]File{
    .{ .path = "startup.nsh", .data = "echo hi\n" },
    .{ .path = "EFI\\apps\\shell.efi", .data = "SHELL" },
    .{ .path = "EFI\\apps\\argtest.efi", .data = "ARG" },
};

fn sampleImage() ![]u8 {
    return pack(testing.allocator, &sample);
}

test "pack and parse round trip" {
    const image = try sampleImage();
    defer testing.allocator.free(image);
    const vol = try parse(image);
    try testing.expectEqual(@as(usize, 3), vol.entries.len);
    try testing.expectEqualStrings("echo hi\n", vol.find("startup.nsh").?);
    try testing.expectEqualStrings("SHELL", vol.find("EFI\\apps\\shell.efi").?);
    try testing.expectEqualStrings("ARG", vol.find("efi\\APPS\\ArgTest.EFI").?);
    try testing.expect(vol.find("EFI\\apps\\missing.efi") == null);
    try testing.expect(vol.find("EFI") == null);
}

test "data starts 8-byte aligned" {
    const image = try sampleImage();
    defer testing.allocator.free(image);
    const vol = try parse(image);
    for (vol.entries) |entry| try testing.expectEqual(@as(u32, 0), entry.offset % 8);
}

test "directories and children" {
    const image = try sampleImage();
    defer testing.allocator.free(image);
    const vol = try parse(image);
    try testing.expect(vol.isDir(""));
    try testing.expect(vol.isDir("EFI"));
    try testing.expect(vol.isDir("efi\\apps\\"));
    try testing.expect(!vol.isDir("startup.nsh"));
    try testing.expect(!vol.isDir("nothing"));

    const apps = vol.child("EFI", 0).?;
    try testing.expectEqualStrings("apps", apps.name);
    try testing.expect(apps.is_dir);
    try testing.expect(vol.child("EFI", 1) == null);

    const first = vol.child("", 0).?;
    try testing.expectEqualStrings("EFI", first.name);
    try testing.expect(first.is_dir);
    const second = vol.child("", 1).?;
    try testing.expectEqualStrings("startup.nsh", second.name);
    try testing.expect(!second.is_dir);
    try testing.expectEqual(@as(u32, 8), second.size);
    try testing.expect(vol.child("", 2) == null);

    const shell = vol.child("EFI\\apps", 1).?;
    try testing.expectEqualStrings("shell.efi", shell.name);
    try testing.expectEqual(@as(u32, 5), shell.size);
}

test "pack sorts its input and rejects bad paths" {
    const image = try sampleImage();
    defer testing.allocator.free(image);
    const vol = try parse(image);
    try testing.expectEqualStrings("EFI\\apps\\argtest.efi", entryPath(&vol.entries[0]));

    const dup = [_]File{ .{ .path = "A.txt", .data = "" }, .{ .path = "a.TXT", .data = "" } };
    try testing.expectError(error.DuplicatePath, pack(testing.allocator, &dup));
    const empty = [_]File{.{ .path = "", .data = "" }};
    try testing.expectError(error.EmptyPath, pack(testing.allocator, &empty));
    const long = [_]File{.{ .path = &@as([64]u8, @splat('x')), .data = "" }};
    try testing.expectError(error.PathTooLong, pack(testing.allocator, &long));
    const fits = [_]File{.{ .path = &@as([63]u8, @splat('x')), .data = "" }};
    testing.allocator.free(try pack(testing.allocator, &fits));
}

test "parse rejects bad images" {
    const image = try sampleImage();
    defer testing.allocator.free(image);

    try testing.expectError(error.Truncated, parse(image[0..8]));
    try testing.expectError(error.Truncated, parse(image[0 .. @sizeOf(Header) + @sizeOf(Entry)]));
    try testing.expectError(error.Truncated, parse(image[0 .. image.len - 1]));

    const copy = try testing.allocator.dupe(u8, image);
    defer testing.allocator.free(copy);

    copy[0] = 'X';
    try testing.expectError(error.BadMagic, parse(copy));
    copy[0] = 'W';

    copy[4] = 2;
    try testing.expectError(error.BadVersion, parse(copy));
    copy[4] = 1;

    const entry0 = @sizeOf(Header);
    const size0 = entry0 + max_path + 4;
    const saved = std.mem.readInt(u32, copy[size0..][0..4], .little);
    std.mem.writeInt(u32, copy[size0..][0..4], @intCast(image.len), .little);
    try testing.expectError(error.EntryPastEnd, parse(copy));
    std.mem.writeInt(u32, copy[size0..][0..4], saved, .little);

    var swap: [@sizeOf(Entry)]u8 = undefined;
    const entry1 = entry0 + @sizeOf(Entry);
    @memcpy(&swap, copy[entry0..][0..@sizeOf(Entry)]);
    @memcpy(copy[entry0..][0..@sizeOf(Entry)], copy[entry1..][0..@sizeOf(Entry)]);
    @memcpy(copy[entry1..][0..@sizeOf(Entry)], &swap);
    try testing.expectError(error.Unsorted, parse(copy));
    @memcpy(&swap, copy[entry0..][0..@sizeOf(Entry)]);
    @memcpy(copy[entry0..][0..@sizeOf(Entry)], copy[entry1..][0..@sizeOf(Entry)]);
    @memcpy(copy[entry1..][0..@sizeOf(Entry)], &swap);

    @memset(copy[entry0..][0..max_path], 'a');
    try testing.expectError(error.BadPath, parse(copy));
}

test "an empty volume parses" {
    const image = try pack(testing.allocator, &.{});
    defer testing.allocator.free(image);
    const vol = try parse(image);
    try testing.expect(vol.child("", 0) == null);
    try testing.expect(vol.find("x") == null);
}
