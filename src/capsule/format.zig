//! UEFI capsule and ESRT layouts, and the checks Weir does before it writes a
//! capsule image to flash. The module is pure, so host tests cover it.

const std = @import("std");

/// ESRT last attempt status values.
pub const Status = enum(u32) {
    success = 0,
    unsuccessful = 1,
    insufficient_resources = 2,
    incorrect_version = 3,
    invalid_format = 4,
    auth_error = 5,
};

pub const fmp_capsule_guid = guidFromText("6dcbd5ed-e82d-4c44-bda1-7194199ad92a");
pub const esrt_guid = guidFromText("b122a263-3661-4f68-9929-78f8b0d62180");
pub const uswid_offset = 0x108;
pub const uswid_slot = 0x200;

/// The uSWID magic. A test in uswid/blob.zig keeps it equal to the blob magic.
pub const uswid_magic = [16]u8{
    0x53, 0x42, 0x4f, 0x4d, 0xd6, 0xba, 0x2e, 0xac,
    0xa3, 0xe6, 0x7a, 0x52, 0xaa, 0xee, 0x3b, 0xaf,
};

pub const capsule_header_len = 28;
pub const fmp_header_len = 16;
pub const image_header_len = 48;

pub const Wcap = extern struct {
    magic: [4]u8 = "WCAP".*,
    fw_version: u32,
    length: u32,
    crc32: u32,
};

pub const Target = struct { fw_class: [16]u8, tag_id: [36]u8, max_image: usize };
pub const Checked = struct { image: []const u8, fw_version: u32 };
pub const Error = error{ NotFmp, WrongClass, InvalidFormat, TooBig, WrongBoard };

/// A GUID in text as 16 bytes in EFI order. Null when the text is not a GUID.
pub fn guidFromTextRuntime(text: *const [36]u8) ?[16]u8 {
    for (text, 0..) |c, i| {
        const dash = i == 8 or i == 13 or i == 18 or i == 23;
        if (dash != (c == '-') or (!dash and !std.ascii.isHex(c))) return null;
    }
    var out: [16]u8 = undefined;
    const d1 = std.fmt.parseInt(u32, text[0..8], 16) catch return null;
    const d2 = std.fmt.parseInt(u16, text[9..13], 16) catch return null;
    const d3 = std.fmt.parseInt(u16, text[14..18], 16) catch return null;
    std.mem.writeInt(u32, out[0..4], d1, .little);
    std.mem.writeInt(u16, out[4..6], d2, .little);
    std.mem.writeInt(u16, out[6..8], d3, .little);
    var tail: [16]u8 = undefined;
    tail[0..4].* = text[19..23].*;
    tail[4..16].* = text[24..36].*;
    for (0..8) |i| out[8 + i] = std.fmt.parseInt(u8, tail[i * 2 ..][0..2], 16) catch return null;
    return out;
}

pub fn guidFromText(comptime text: []const u8) [16]u8 {
    comptime {
        if (text.len != 36) @compileError("a GUID in text has 36 characters");
        return guidFromTextRuntime(text[0..36]) orelse @compileError("not a GUID: " ++ text);
    }
}

pub fn fwVersion(comptime v: std.SemanticVersion) u32 {
    if (v.major > 0xffff or v.minor > 0xff or v.patch > 0xff)
        @compileError("the firmware version does not fit the ESRT version");
    return @intCast(v.major << 16 | v.minor << 8 | v.patch);
}

fn readU32(b: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, b[off..][0..4], .little);
}

pub fn check(capsule: []const u8, target: Target) Error!Checked {
    if (capsule.len < capsule_header_len) return error.InvalidFormat;
    if (!std.mem.eql(u8, capsule[0..16], &fmp_capsule_guid)) return error.NotFmp;
    const header_size = readU32(capsule, 16);
    const total = readU32(capsule, 24);
    if (total > capsule.len or header_size < capsule_header_len or header_size > total) return error.InvalidFormat;
    const c = capsule[0..total];
    if (c.len - header_size < fmp_header_len) return error.InvalidFormat;
    const fmp = c[header_size..];
    if (readU32(fmp, 0) != 1) return error.InvalidFormat;
    if (std.mem.readInt(u16, fmp[4..6], .little) != 0) return error.InvalidFormat;
    if (std.mem.readInt(u16, fmp[6..8], .little) != 1) return error.InvalidFormat;
    const item = std.mem.readInt(u64, fmp[8..16], .little);
    if (item < fmp_header_len or item > fmp.len or fmp.len - item < image_header_len) return error.InvalidFormat;
    const ih = fmp[@intCast(item)..];
    if (readU32(ih, 0) != 3) return error.InvalidFormat;
    if (!std.mem.eql(u8, ih[4..20], &target.fw_class)) return error.WrongClass;
    const size = readU32(ih, 24);
    if (ih.len - image_header_len < size) return error.InvalidFormat;
    const body = ih[image_header_len..][0..size];
    if (body.len < @sizeOf(Wcap)) return error.InvalidFormat;
    const w = std.mem.bytesToValue(Wcap, body[0..@sizeOf(Wcap)]);
    if (!std.mem.eql(u8, &w.magic, "WCAP")) return error.InvalidFormat;
    if (body.len - @sizeOf(Wcap) < w.length) return error.InvalidFormat;
    const image = body[@sizeOf(Wcap)..][0..w.length];
    if (std.hash.Crc32.hash(image) != w.crc32) return error.InvalidFormat;
    if (image.len < 8 or !std.mem.eql(u8, image[0..4], "WEIR")) return error.InvalidFormat;
    if (readU32(image, 4) != image.len - 8) return error.InvalidFormat;
    if (image.len > target.max_image) return error.TooBig;
    const tag = tagIdIn(image) orelse return error.WrongBoard;
    if (!std.mem.eql(u8, &tag, &target.tag_id)) return error.WrongBoard;
    return .{ .image = image, .fw_version = w.fw_version };
}

pub fn statusOf(err: Error) Status {
    return switch (err) {
        error.NotFmp, error.WrongClass, error.InvalidFormat => .invalid_format,
        error.TooBig => .insufficient_resources,
        error.WrongBoard => .incorrect_version,
    };
}

/// The tag-id is the first 36 byte CBOR text in the uSWID slot.
pub fn tagIdIn(image: []const u8) ?[36]u8 {
    if (image.len < uswid_offset + uswid_slot) return null;
    const slot = image[uswid_offset..][0..uswid_slot];
    if (!std.mem.eql(u8, slot[0..16], &uswid_magic)) return null;
    const at = std.mem.indexOf(u8, slot, &.{ 0x78, 36 }) orelse return null;
    if (slot.len - at - 2 < 36) return null;
    return slot[at + 2 ..][0..36].*;
}

pub fn esrt(fw_class: [16]u8, fw_version: u32, last_version: u32, last_status: Status) [56]u8 {
    var out: [56]u8 = @splat(0);
    std.mem.writeInt(u32, out[0..4], 1, .little);
    std.mem.writeInt(u32, out[4..8], 1, .little);
    std.mem.writeInt(u64, out[8..16], 1, .little);
    out[16..32].* = fw_class;
    std.mem.writeInt(u32, out[32..36], 1, .little);
    std.mem.writeInt(u32, out[36..40], fw_version, .little);
    std.mem.writeInt(u32, out[48..52], last_version, .little);
    std.mem.writeInt(u32, out[52..56], @backingInt(last_status), .little);
    return out;
}

pub const LastResult = struct { version: u32, status: Status };

/// The `WeirCapsuleResult` data: version and status, each a u32 LE, with NV and BS
/// access. Other data gives version 0 and success, as when there is no result.
pub fn lastResultOf(attributes: u32, data: []const u8) LastResult {
    const none: LastResult = .{ .version = 0, .status = .success };
    if (data.len != 8 or attributes != 0x3) return none;
    const status = std.enums.fromInt(Status, readU32(data, 4)) orelse return none;
    return .{ .version = readU32(data, 0), .status = status };
}

const test_class = guidFromText("11111111-2222-3333-4455-66778899aabb");
const test_tag = "8c0e1d2a-0000-5000-8000-000000000001".*;
const test_version = 0x100;

fn packedImage(buf: *[0x400]u8, tag: [36]u8) []const u8 {
    @memset(buf, 0xa5);
    buf[0..4].* = "WEIR".*;
    std.mem.writeInt(u32, buf[4..8], 0x3f8, .little);
    @memset(buf[uswid_offset..][0..uswid_slot], 0);
    buf[uswid_offset..][0..16].* = uswid_magic;
    buf[uswid_offset + 0x20 - 2 ..][0..2].* = .{ 0x78, 36 };
    buf[uswid_offset + 0x20 ..][0..36].* = tag;
    return buf;
}

fn build(buf: []u8, fw_class: [16]u8, image: []const u8, fw_version: u32) []u8 {
    const fmp_at = capsule_header_len;
    const ih_at = fmp_at + fmp_header_len;
    const body_at = ih_at + image_header_len;
    const w_len = @sizeOf(Wcap);
    const total = body_at + w_len + image.len;
    @memset(buf[0..total], 0);
    buf[0..16].* = fmp_capsule_guid;
    std.mem.writeInt(u32, buf[16..20], capsule_header_len, .little);
    std.mem.writeInt(u32, buf[24..28], @intCast(total), .little);
    std.mem.writeInt(u32, buf[fmp_at..][0..4], 1, .little);
    std.mem.writeInt(u16, buf[fmp_at + 6 ..][0..2], 1, .little);
    std.mem.writeInt(u64, buf[fmp_at + 8 ..][0..8], fmp_header_len, .little);
    std.mem.writeInt(u32, buf[ih_at..][0..4], 3, .little);
    buf[ih_at + 4 ..][0..16].* = fw_class;
    buf[ih_at + 20] = 1;
    std.mem.writeInt(u32, buf[ih_at + 24 ..][0..4], @intCast(w_len + image.len), .little);
    const w: Wcap = .{ .fw_version = fw_version, .length = @intCast(image.len), .crc32 = std.hash.Crc32.hash(image) };
    buf[body_at..][0..w_len].* = std.mem.asBytes(&w).*;
    @memcpy(buf[body_at + w_len ..][0..image.len], image);
    return buf[0..total];
}

const test_target: Target = .{ .fw_class = test_class, .tag_id = test_tag, .max_image = 0x400 };

const Offsets = struct {
    const fmp = capsule_header_len;
    const ih = fmp + fmp_header_len;
    const body = ih + image_header_len;
    const image = body + @sizeOf(Wcap);
};

test "a guid in text gives the EFI byte order" {
    try std.testing.expectEqualSlices(u8, &.{ 0x63, 0xa2, 0x22, 0xb1, 0x61, 0x36, 0x68, 0x4f, 0x99, 0x29, 0x78, 0xf8, 0xb0, 0xd6, 0x21, 0x80 }, &esrt_guid);
    try std.testing.expectEqualSlices(u8, &.{ 0xed, 0xd5, 0xcb, 0x6d, 0x2d, 0xe8, 0x44, 0x4c, 0xbd, 0xa1, 0x71, 0x94, 0x19, 0x9a, 0xd9, 0x2a }, &fmp_capsule_guid);
}

test "the ESRT version packs major, minor and patch" {
    try std.testing.expectEqual(@as(u32, 0x00010203), fwVersion(.{ .major = 1, .minor = 2, .patch = 3 }));
}

test "a good capsule gives its image and version" {
    var ib: [0x400]u8 = undefined;
    const image = packedImage(&ib, test_tag);
    var cb: [0x600]u8 = undefined;
    const c = build(&cb, test_class, image, test_version);
    const ok = try check(c, test_target);
    try std.testing.expectEqual(@as(usize, 0x400), ok.image.len);
    try std.testing.expectEqual(@as(u32, 0x00000100), ok.fw_version);
    try std.testing.expectEqualSlices(u8, image, ok.image);
}

test "each broken header is invalid format" {
    var ib: [0x400]u8 = undefined;
    const image = packedImage(&ib, test_tag);
    var cb: [0x600]u8 = undefined;
    const good = build(&cb, test_class, image, test_version);
    var mb: [0x600]u8 = undefined;

    const Case = struct { off: usize, len: usize, value: u64 };
    const cases = [_]Case{
        .{ .off = 24, .len = 4, .value = good.len + 1 },
        .{ .off = 16, .len = 4, .value = 0 },
        .{ .off = Offsets.fmp, .len = 4, .value = 2 },
        .{ .off = Offsets.fmp + 4, .len = 2, .value = 1 },
        .{ .off = Offsets.fmp + 6, .len = 2, .value = 2 },
        .{ .off = Offsets.fmp + 8, .len = 8, .value = 0x10000 },
        .{ .off = Offsets.ih, .len = 4, .value = 2 },
        .{ .off = Offsets.ih + 24, .len = 4, .value = 0x10000 },
        .{ .off = Offsets.body, .len = 1, .value = 'X' },
        .{ .off = Offsets.body + 8, .len = 4, .value = 0x10000 },
        .{ .off = Offsets.body + 12, .len = 4, .value = std.hash.Crc32.hash(image) ^ 1 },
        .{ .off = Offsets.image, .len = 1, .value = 'X' },
        .{ .off = Offsets.image + 4, .len = 4, .value = 0x3f7 },
    };
    for (cases) |case| {
        const m = mb[0..good.len];
        @memcpy(m, good);
        switch (case.len) {
            1 => m[case.off] = @intCast(case.value),
            2 => std.mem.writeInt(u16, m[case.off..][0..2], @intCast(case.value), .little),
            4 => std.mem.writeInt(u32, m[case.off..][0..4], @intCast(case.value), .little),
            8 => std.mem.writeInt(u64, m[case.off..][0..8], case.value, .little),
            else => unreachable,
        }
        try std.testing.expectError(error.InvalidFormat, check(m, test_target));
    }
    try std.testing.expectError(error.InvalidFormat, check(good[0..27], test_target));
}

test "another capsule guid is not fmp" {
    var ib: [0x400]u8 = undefined;
    var cb: [0x600]u8 = undefined;
    const c = build(&cb, test_class, packedImage(&ib, test_tag), test_version);
    c[0] ^= 0xff;
    try std.testing.expectError(error.NotFmp, check(c, test_target));
}

test "another image type id is the wrong class" {
    var ib: [0x400]u8 = undefined;
    var cb: [0x600]u8 = undefined;
    const c = build(&cb, esrt_guid, packedImage(&ib, test_tag), test_version);
    try std.testing.expectError(error.WrongClass, check(c, test_target));
}

test "an image larger than the partition is too big" {
    var ib: [0x400]u8 = undefined;
    var cb: [0x600]u8 = undefined;
    const c = build(&cb, test_class, packedImage(&ib, test_tag), test_version);
    var t = test_target;
    t.max_image = 0x3ff;
    try std.testing.expectError(error.TooBig, check(c, t));
}

test "another board tag is the wrong board" {
    var ib: [0x400]u8 = undefined;
    var cb: [0x600]u8 = undefined;
    const other = "8c0e1d2a-0000-5000-8000-000000000002".*;
    const c = build(&cb, test_class, packedImage(&ib, other), test_version);
    try std.testing.expectError(error.WrongBoard, check(c, test_target));
}

test "every prefix of a good capsule is rejected without a crash" {
    var ib: [0x400]u8 = undefined;
    var cb: [0x600]u8 = undefined;
    const c = build(&cb, test_class, packedImage(&ib, test_tag), test_version);
    var mb: [0x600]u8 = undefined;
    for (0..c.len) |n| {
        const m = mb[0..c.len];
        @memcpy(m, c);
        std.mem.writeInt(u32, m[24..28], @intCast(n), .little);
        try std.testing.expect(std.meta.isError(check(m[0..n], test_target)));
    }
}

test "huge header size and item offset are rejected" {
    var ib: [0x400]u8 = undefined;
    var cb: [0x600]u8 = undefined;
    const c = build(&cb, test_class, packedImage(&ib, test_tag), test_version);
    var mb: [0x600]u8 = undefined;
    const m = mb[0..c.len];

    @memcpy(m, c);
    std.mem.writeInt(u32, m[16..20], 0xffffffff, .little);
    try std.testing.expectError(error.InvalidFormat, check(m, test_target));

    for ([_]u64{ 0xffff_ffff_ffff_fff0, 0xffffffff, 8 }) |item| {
        @memcpy(m, c);
        std.mem.writeInt(u64, m[Offsets.fmp + 8 ..][0..8], item, .little);
        try std.testing.expectError(error.InvalidFormat, check(m, test_target));
    }

    @memcpy(m, c);
    const fmp_len = c.len - Offsets.fmp;
    std.mem.writeInt(u64, m[Offsets.fmp + 8 ..][0..8], fmp_len - image_header_len + 1, .little);
    try std.testing.expectError(error.InvalidFormat, check(m, test_target));

    @memcpy(m, c);
    std.mem.writeInt(u32, m[Offsets.ih + 24 ..][0..4], 8, .little);
    try std.testing.expectError(error.InvalidFormat, check(m, test_target));
}

test "a packed image shorter than its header is invalid format" {
    var cb: [0x600]u8 = undefined;
    const c = build(&cb, test_class, "WEIR", test_version);
    try std.testing.expectError(error.InvalidFormat, check(c, test_target));
}

test "a capsule without the uSWID magic is the wrong board" {
    var ib: [0x400]u8 = undefined;
    const image = packedImage(&ib, test_tag);
    @memset(ib[uswid_offset..][0..16], 0);
    var cb: [0x600]u8 = undefined;
    const c = build(&cb, test_class, image, test_version);
    try std.testing.expectError(error.WrongBoard, check(c, test_target));
}

test "errors give the ESRT status" {
    try std.testing.expectEqual(Status.invalid_format, statusOf(error.NotFmp));
    try std.testing.expectEqual(Status.invalid_format, statusOf(error.WrongClass));
    try std.testing.expectEqual(Status.invalid_format, statusOf(error.InvalidFormat));
    try std.testing.expectEqual(Status.insufficient_resources, statusOf(error.TooBig));
    try std.testing.expectEqual(Status.incorrect_version, statusOf(error.WrongBoard));
}

test "the ESRT bytes" {
    const got = esrt(test_class, 0x10203, 0x10200, .incorrect_version);
    const want = [_]u8{
        1,    0,    0,    0,    1,    0,    0,    0,    1,    0,    0,    0,    0,    0,    0,    0,
        0x11, 0x11, 0x11, 0x11, 0x22, 0x22, 0x33, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb,
        1,    0,    0,    0,    3,    2,    1,    0,    0,    0,    0,    0,    0,    0,    0,    0,
        0,    2,    1,    0,    3,    0,    0,    0,
    };
    try std.testing.expectEqualSlices(u8, &want, &got);
}

test "a runtime guid parse gives the comptime bytes and rejects bad text" {
    try std.testing.expectEqualSlices(u8, &fmp_capsule_guid, &guidFromTextRuntime("6dcbd5ed-e82d-4c44-bda1-7194199ad92a").?);
    try std.testing.expectEqual(@as(?[16]u8, null), guidFromTextRuntime("6dcbd5ed_e82d-4c44-bda1-7194199ad92a"));
    try std.testing.expectEqual(@as(?[16]u8, null), guidFromTextRuntime("6dcbd5ed-e82d-4c44-bda1-7194199ad92g"));
    try std.testing.expectEqual(@as(?[16]u8, null), guidFromTextRuntime("+dcbd5ed-e82d-4c44-bda1-7194199ad92a"));
}

test "a stored result gives its version and status" {
    var data: [8]u8 = undefined;
    std.mem.writeInt(u32, data[0..4], 0x100, .little);
    std.mem.writeInt(u32, data[4..8], 4, .little);
    try std.testing.expectEqual(LastResult{ .version = 0x100, .status = .invalid_format }, lastResultOf(0x3, &data));
}

test "a stored result with other attributes, size or status gives none" {
    const none: LastResult = .{ .version = 0, .status = .success };
    var data: [8]u8 = undefined;
    std.mem.writeInt(u32, data[0..4], 0x100, .little);
    std.mem.writeInt(u32, data[4..8], 4, .little);
    try std.testing.expectEqual(none, lastResultOf(0x7, &data));
    try std.testing.expectEqual(none, lastResultOf(0x3, data[0..7]));
    std.mem.writeInt(u32, data[4..8], 6, .little);
    try std.testing.expectEqual(none, lastResultOf(0x3, &data));
}
