//! Wrap a packed firmware image in a UEFI firmware management capsule.
//!
//! Usage: mkcapsule <packed.bin> <out.cap> <fw_version>
//!   fw_version : the ESRT version as a decimal number
//! The capsule class is the tag-id of the uSWID blob in the image.

const std = @import("std");
const format = @import("format");

const Error = error{ NoTagId, BadTagId, TooLarge } || std.mem.Allocator.Error;

pub fn wrap(gpa: std.mem.Allocator, image: []const u8, fw_version: u32) Error![]u8 {
    const tag = format.tagIdIn(image) orelse return error.NoTagId;
    const fw_class = format.guidFromTextRuntime(&tag) orelse return error.BadTagId;
    const body_len = @sizeOf(format.Wcap) + image.len;
    const total = format.capsule_header_len + format.fmp_header_len + format.image_header_len + body_len;
    if (total > std.math.maxInt(u32)) return error.TooLarge;

    const out = try gpa.alloc(u8, total);
    @memset(out, 0);
    const fmp_at = format.capsule_header_len;
    const ih_at = fmp_at + format.fmp_header_len;
    const body_at = ih_at + format.image_header_len;

    out[0..16].* = format.fmp_capsule_guid;
    std.mem.writeInt(u32, out[16..20], format.capsule_header_len, .little);
    std.mem.writeInt(u32, out[24..28], @intCast(total), .little);

    std.mem.writeInt(u32, out[fmp_at..][0..4], 1, .little);
    std.mem.writeInt(u16, out[fmp_at + 6 ..][0..2], 1, .little);
    std.mem.writeInt(u64, out[fmp_at + 8 ..][0..8], format.fmp_header_len, .little);

    std.mem.writeInt(u32, out[ih_at..][0..4], 3, .little);
    out[ih_at + 4 ..][0..16].* = fw_class;
    out[ih_at + 20] = 1;
    std.mem.writeInt(u32, out[ih_at + 24 ..][0..4], @intCast(body_len), .little);

    const wcap: format.Wcap = .{
        .fw_version = fw_version,
        .length = @intCast(image.len),
        .crc32 = std.hash.Crc32.hash(image),
    };
    out[body_at..][0..@sizeOf(format.Wcap)].* = std.mem.asBytes(&wcap).*;
    @memcpy(out[body_at + @sizeOf(format.Wcap) ..][0..image.len], image);
    return out;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    var args = try init.minimal.args.iterateAllocator(gpa);
    defer args.deinit();
    _ = args.skip(); // zippy:ignore discarded_error -- the tool ignores the program name arg
    const in_path = args.next() orelse return error.Usage;
    const out_path = args.next() orelse return error.Usage;
    const version_text = args.next() orelse return error.Usage;
    const fw_version = try std.fmt.parseInt(u32, version_text, 10);

    const image = try std.Io.Dir.cwd().readFileAlloc(io, in_path, gpa, .unlimited);
    defer gpa.free(image);

    const capsule = wrap(gpa, image, fw_version) catch |err| {
        var buf: [128]u8 = undefined;
        var w = std.Io.File.stderr().writer(io, &buf);
        w.interface.print("mkcapsule: {s}: {t}\n", .{ in_path, err }) catch {}; // zippy:ignore discarded_error -- the exit code reports the failure
        w.interface.flush() catch {}; // zippy:ignore discarded_error -- the exit code reports the failure
        std.process.exit(1);
    };
    defer gpa.free(capsule);

    const out = try std.Io.Dir.cwd().createFile(io, out_path, .{});
    defer out.close(io);
    try out.writePositionalAll(io, capsule, 0);
}

fn sampleImage(buf: *[0x400]u8, tag: ?[36]u8) []const u8 {
    @memset(buf, 0xa5);
    buf[0..4].* = "WEIR".*;
    std.mem.writeInt(u32, buf[4..8], 0x3f8, .little);
    @memset(buf[format.uswid_offset..][0..format.uswid_slot], 0);
    if (tag) |t| {
        buf[format.uswid_offset..][0..16].* = format.uswid_magic;
        buf[format.uswid_offset + 0x20 - 2 ..][0..2].* = .{ 0x78, 36 };
        buf[format.uswid_offset + 0x20 ..][0..36].* = t;
    }
    return buf;
}

test "a wrapped image passes the capsule check" {
    const tag = "8c0e1d2a-0000-5000-8000-000000000001".*;
    var ib: [0x400]u8 = undefined;
    const image = sampleImage(&ib, tag);
    const capsule = try wrap(std.testing.allocator, image, 0x100);
    defer std.testing.allocator.free(capsule);
    const ok = try format.check(capsule, .{
        .fw_class = format.guidFromTextRuntime(&tag).?,
        .tag_id = tag,
        .max_image = 0x400,
    });
    try std.testing.expectEqualSlices(u8, image, ok.image);
    try std.testing.expectEqual(@as(u32, 0x100), ok.fw_version);
}

test "an image without a tag-id has no capsule" {
    var ib: [0x400]u8 = undefined;
    const image = sampleImage(&ib, null);
    try std.testing.expectError(error.NoTagId, wrap(std.testing.allocator, image, 1));
}

test "a tag-id that is not a guid has no capsule" {
    var ib: [0x400]u8 = undefined;
    const image = sampleImage(&ib, "zzzzzzzz-zzzz-zzzz-zzzz-zzzzzzzzzzzz".*);
    try std.testing.expectError(error.BadTagId, wrap(std.testing.allocator, image, 1));
}
