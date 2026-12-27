//! The WAPP volume: a read-only image of files that the firmware embeds and
//! shows to UEFI applications as a file system. The image is a header, a
//! table of entries sorted by path, and the file data. This file has no
//! platform imports, so it builds for the host and for the firmware.

const std = @import("std");
const builtin = @import("builtin");
const flate = std.compress.flate;

comptime {
    std.debug.assert(builtin.cpu.arch.endian() == .little);
}

pub const magic = "WAPP".*;
pub const version: u16 = 1;
pub const max_path = 64;
/// The file data is a raw deflate stream. With this bit clear, the data is the
/// file itself.
pub const flag_deflate: u32 = 1;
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
    /// The length of the file after inflate.
    size: u32,
    /// The length of the file data in the image.
    stored: u32,
    flags: u32,
};

comptime {
    std.debug.assert(@sizeOf(Header) == 16);
    std.debug.assert(@sizeOf(Entry) == 80);
}

pub const Error = error{ BadMagic, BadVersion, Truncated, EntryPastEnd, Unsorted, BadPath, BadFlags };

pub const Child = struct { name: []const u8, is_dir: bool, size: u32 };

pub const File = struct { path: []const u8, data: []const u8 };

pub const PackOptions = struct { compress: bool };

/// A file in the volume. `index` is its position in the entry table.
pub const Ref = struct { index: usize, stored: []const u8, size: u32, deflate: bool };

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

    /// The file at `path`. The path uses `\` and has no leading `\`. The
    /// match ignores ASCII case.
    pub fn lookup(v: Volume, path: []const u8) ?Ref {
        for (v.entries, 0..) |*entry, i| {
            if (!pathEql(entryPath(entry), path)) continue;
            return .{
                .index = i,
                .stored = v.image[entry.offset..][0..entry.stored],
                .size = entry.size,
                .deflate = entry.flags & flag_deflate != 0,
            };
        }
        return null;
    }

    /// The bytes of the file at `path`, or null when it is missing or
    /// deflated.
    pub fn find(v: Volume, path: []const u8) ?[]const u8 {
        const ref = v.lookup(path) orelse return null;
        if (ref.deflate) return null;
        return ref.stored;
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
        const end = @as(u64, entry.offset) + entry.stored;
        if (entry.offset < table_end or end > header.size) return error.EntryPastEnd;
        if (entry.flags & ~flag_deflate != 0) return error.BadFlags;
        if (entry.flags & flag_deflate == 0 and entry.stored != entry.size) return error.BadFlags;
        if (i != 0 and !pathLess(entryPath(&entries[i - 1]), path)) return error.Unsorted;
    }
    return .{ .image = image[0..header.size], .entries = entries };
}

/// Builds an image from `files`. The caller owns the result. The input may
/// have any order. With `compress`, a file is deflated when that makes it
/// shorter.
pub fn pack(gpa: std.mem.Allocator, files: []const File, opts: PackOptions) ![]u8 {
    if (files.len > std.math.maxInt(u16)) return error.TooManyFiles;
    const sorted = try gpa.dupe(File, files);
    defer gpa.free(sorted);
    std.mem.sortUnstable(File, sorted, {}, fileLess);

    for (sorted, 0..) |file, i| {
        if (file.path.len == 0) return error.EmptyPath;
        if (file.path.len >= max_path) return error.PathTooLong;
        if (file.data.len > std.math.maxInt(u32)) return error.FileTooLarge;
        if (i != 0 and pathEql(sorted[i - 1].path, file.path)) return error.DuplicatePath;
    }

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bodies = try arena.alloc(Body, sorted.len);
    for (sorted, bodies) |file, *body| {
        body.* = .{ .data = file.data, .flags = 0 };
        if (!opts.compress) continue;
        const packed_data = try deflate(arena, file.data);
        if (packed_data.len < file.data.len) body.* = .{ .data = packed_data, .flags = flag_deflate };
    }

    const table_end = @sizeOf(Header) + sorted.len * @sizeOf(Entry);
    var total: usize = table_end;
    for (bodies) |body| {
        total = std.mem.alignForward(usize, total, data_align) + body.data.len;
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
    for (sorted, bodies, 0..) |file, body, i| {
        cursor = std.mem.alignForward(usize, cursor, data_align);
        var entry: Entry = .{
            .path = @splat(0),
            .offset = @intCast(cursor),
            .size = @intCast(file.data.len),
            .stored = @intCast(body.data.len),
            .flags = body.flags,
        };
        @memcpy(entry.path[0..file.path.len], file.path);
        const at = @sizeOf(Header) + i * @sizeOf(Entry);
        image[at..][0..@sizeOf(Entry)].* = std.mem.toBytes(entry);
        @memcpy(image[cursor..][0..body.data.len], body.data);
        cursor += body.data.len;
    }
    return image;
}

const Body = struct { data: []const u8, flags: u32 };

fn deflate(arena: std.mem.Allocator, data: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = try .initCapacity(arena, 64);
    const window = try arena.alloc(u8, flate.max_window_len);
    const compress = try arena.create(flate.Compress);
    compress.* = try flate.Compress.init(&out.writer, window, .raw, .best);
    try compress.writer.writeAll(data);
    try compress.finish();
    return out.written();
}

/// Inflates the raw deflate stream `stored` into `out`. Returns true only when
/// the stream ends after exactly `out.len` bytes. `window` holds the history
/// and is at least `flate.max_window_len` bytes.
pub fn inflate(stored: []const u8, out: []u8, window: []u8) bool {
    std.debug.assert(window.len >= flate.max_window_len);
    var in: std.Io.Reader = .fixed(stored);
    var decompress: flate.Decompress = .init(&in, .raw, window);
    decompress.reader.readSliceAll(out) catch return false;
    _ = decompress.reader.takeByte() catch |err| return err == error.EndOfStream;
    return false;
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
    return pack(testing.allocator, &sample, .{ .compress = false });
}

test "pack and parse round trip" {
    const image = try sampleImage();
    defer testing.allocator.free(image);
    const vol = try parse(image);
    try testing.expectEqual(@as(usize, 3), vol.entries.len);
    try testing.expectEqualStrings("echo hi\n", vol.lookup("startup.nsh").?.stored);
    try testing.expectEqualStrings("SHELL", vol.lookup("EFI\\apps\\shell.efi").?.stored);
    try testing.expectEqualStrings("ARG", vol.lookup("efi\\APPS\\ArgTest.EFI").?.stored);
    try testing.expect(vol.lookup("EFI\\apps\\missing.efi") == null);
    try testing.expect(vol.lookup("EFI") == null);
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
    try testing.expectError(error.DuplicatePath, pack(testing.allocator, &dup, .{ .compress = false }));
    const empty = [_]File{.{ .path = "", .data = "" }};
    try testing.expectError(error.EmptyPath, pack(testing.allocator, &empty, .{ .compress = false }));
    const long = [_]File{.{ .path = &@as([64]u8, @splat('x')), .data = "" }};
    try testing.expectError(error.PathTooLong, pack(testing.allocator, &long, .{ .compress = false }));
    const fits = [_]File{.{ .path = &@as([63]u8, @splat('x')), .data = "" }};
    testing.allocator.free(try pack(testing.allocator, &fits, .{ .compress = false }));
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
    const stored0 = entry0 + @offsetOf(Entry, "stored");
    const saved = std.mem.readInt(u32, copy[stored0..][0..4], .little);
    std.mem.writeInt(u32, copy[stored0..][0..4], @intCast(image.len), .little);
    try testing.expectError(error.EntryPastEnd, parse(copy));
    std.mem.writeInt(u32, copy[stored0..][0..4], saved, .little);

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
    const image = try pack(testing.allocator, &.{}, .{ .compress = false });
    defer testing.allocator.free(image);
    const vol = try parse(image);
    try testing.expect(vol.child("", 0) == null);
    try testing.expect(vol.lookup("x") == null);
}

const Mixed = struct {
    text: []u8,
    noise: [64]u8,

    fn init() !Mixed {
        const line = "Weir reads this line many times over.\n";
        const text = try testing.allocator.alloc(u8, 64 * 1024);
        for (text, 0..) |*b, i| b.* = line[i % line.len];
        var noise: [64]u8 = undefined;
        var prng: std.Random.DefaultPrng = .init(0x5eed);
        prng.random().bytes(&noise);
        return .{ .text = text, .noise = noise };
    }

    fn deinit(m: *Mixed) void {
        testing.allocator.free(m.text);
    }

    fn build(m: *const Mixed, opts: PackOptions) ![]u8 {
        return pack(testing.allocator, &.{
            .{ .path = "text.txt", .data = m.text },
            .{ .path = "noise.bin", .data = &m.noise },
            .{ .path = "empty", .data = "" },
        }, opts);
    }
};

test "pack deflates only the files that shrink" {
    var m: Mixed = try .init();
    defer m.deinit();
    const image = try m.build(.{ .compress = true });
    defer testing.allocator.free(image);
    const vol = try parse(image);

    const text = vol.lookup("text.txt").?;
    try testing.expect(text.deflate);
    try testing.expectEqual(@as(u32, 64 * 1024), text.size);
    try testing.expect(text.stored.len < text.size);
    try testing.expectEqual(flag_deflate, vol.entries[text.index].flags);

    const noise = vol.lookup("noise.bin").?;
    try testing.expect(!noise.deflate);
    try testing.expectEqualSlices(u8, &m.noise, noise.stored);
    const empty = vol.lookup("empty").?;
    try testing.expect(!empty.deflate);
    try testing.expectEqual(@as(usize, 0), empty.stored.len);

    const window = try testing.allocator.alloc(u8, std.compress.flate.max_window_len);
    defer testing.allocator.free(window);
    const out = try testing.allocator.alloc(u8, text.size);
    defer testing.allocator.free(out);
    try testing.expect(inflate(text.stored, out, window));
    try testing.expectEqualSlices(u8, m.text, out);
    try testing.expectEqual(@as(u32, 64 * 1024), vol.child("", 2).?.size);
}

test "pack without compress stores every file" {
    var m: Mixed = try .init();
    defer m.deinit();
    const image = try m.build(.{ .compress = false });
    defer testing.allocator.free(image);
    const vol = try parse(image);
    for (vol.entries) |entry| {
        try testing.expectEqual(@as(u32, 0), entry.flags);
        try testing.expectEqual(entry.size, entry.stored);
    }
    try testing.expectEqualSlices(u8, m.text, vol.find("text.txt").?);
}

test "parse rejects bad flags" {
    const image = try sampleImage();
    defer testing.allocator.free(image);
    const flags0 = @sizeOf(Header) + @offsetOf(Entry, "flags");
    const stored0 = @sizeOf(Header) + @offsetOf(Entry, "stored");

    std.mem.writeInt(u32, image[flags0..][0..4], 2, .little);
    try testing.expectError(error.BadFlags, parse(image));
    std.mem.writeInt(u32, image[flags0..][0..4], 0, .little);
    _ = try parse(image);

    const stored = std.mem.readInt(u32, image[stored0..][0..4], .little);
    std.mem.writeInt(u32, image[stored0..][0..4], stored - 1, .little);
    try testing.expectError(error.BadFlags, parse(image));
}

test "inflate rejects short, damaged and wrong-length streams" {
    var m: Mixed = try .init();
    defer m.deinit();
    const image = try m.build(.{ .compress = true });
    defer testing.allocator.free(image);
    const text = (try parse(image)).lookup("text.txt").?;

    const window = try testing.allocator.alloc(u8, std.compress.flate.max_window_len);
    defer testing.allocator.free(window);
    const out = try testing.allocator.alloc(u8, text.size + 1);
    defer testing.allocator.free(out);

    for (0..text.stored.len) |len| {
        try testing.expect(!inflate(text.stored[0..len], out[0..text.size], window));
    }
    try testing.expect(!inflate(text.stored, out[0 .. text.size - 1], window));
    try testing.expect(!inflate(text.stored, out, window));

    const damaged = try testing.allocator.dupe(u8, text.stored);
    defer testing.allocator.free(damaged);
    damaged[damaged.len / 2] ^= 0xff;
    try testing.expect(!inflate(damaged, out[0..text.size], window));
}

test "inflate rejects a stream with no final block" {
    const data = "a stream that stops after a sync flush";
    var out: std.Io.Writer.Allocating = try .initCapacity(testing.allocator, 64);
    defer out.deinit();
    const window = try testing.allocator.alloc(u8, flate.max_window_len);
    defer testing.allocator.free(window);
    const compress = try testing.allocator.create(flate.Compress);
    defer testing.allocator.destroy(compress);
    compress.* = try flate.Compress.init(&out.writer, window, .raw, .best);
    try compress.writer.writeAll(data);
    try compress.writer.flush();

    var plain: [data.len]u8 = undefined;
    const history = try testing.allocator.alloc(u8, flate.max_window_len);
    defer testing.allocator.free(history);
    try testing.expect(!inflate(out.written(), &plain, history));
}
