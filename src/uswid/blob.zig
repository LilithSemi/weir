//! The uSWID blob that fwupd reads to find the installed firmware version.
//! It is a uSWID header (version 3) and one coSWID tag (RFC 9393) in CBOR.

const std = @import("std");
const cbor = @import("cbor.zig");

/// The uSWID magic, the GUID 4d4f4253-bad6-ac2e-a3e6-7a52aaee3baf as fwupd stores it.
pub const magic = [16]u8{
    0x53, 0x42, 0x4f, 0x4d, 0xd6, 0xba, 0x2e, 0xac,
    0xa3, 0xe6, 0x7a, 0x52, 0xaa, 0xee, 0x3b, 0xaf,
};

/// The bytes the linker keeps for the blob in the image.
pub const slot_size = 0x200;

const header_version = 3;
const header_size = 25;

/// The namespace of the tag IDs. It must not change, or each board gets a new tag ID.
const tag_namespace = [16]u8{
    0xeb, 0x85, 0x88, 0x31, 0x0c, 0x1c, 0x40, 0x50,
    0x99, 0x44, 0xe0, 0x32, 0x00, 0xa8, 0xb6, 0xe0,
};

const key = struct {
    const tag_id = 0;
    const software_name = 1;
    const entity = 2;
    const software_meta = 5;
    const tag_version = 12;
    const software_version = 13;
    const version_scheme = 14;
    const entity_name = 31;
    const reg_id = 32;
    const role = 33;
    const summary = 55;
};

const role_tag_creator = 1;
const role_software_creator = 2;
const scheme_semver = 16384;

pub const Identity = struct {
    /// The SMBIOS type 1 product. It gives the tag ID.
    product: []const u8,
    major: u64,
    minor: u64,
    patch: u64,
    /// The full version of the build, with its prerelease and build parts.
    build: []const u8,
};

/// A name-based UUID (RFC 9562 version 5) as lower case text.
pub fn uuid5(comptime namespace: [16]u8, comptime name: []const u8) [36]u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        var digest: [std.crypto.hash.Sha1.digest_length]u8 = undefined;
        std.crypto.hash.Sha1.hash(&namespace ++ name, &digest, .{});
        var uuid = digest[0..16].*;
        uuid[6] = (uuid[6] & 0x0f) | 0x50;
        uuid[8] = (uuid[8] & 0x3f) | 0x80;
        const hex = std.fmt.bytesToHex(uuid, .lower);
        return (hex[0..8] ++ "-" ++ hex[8..12] ++ "-" ++ hex[12..16] ++ "-" ++ hex[16..20] ++ "-" ++ hex[20..32]).*;
    }
}

/// The tag ID of a product. It does not change with the version.
pub fn tagId(comptime product: []const u8) [36]u8 {
    return uuid5(tag_namespace, product);
}

fn payload(comptime id: Identity) []const u8 {
    const version = std.fmt.comptimePrint("{d}.{d}.{d}", .{ id.major, id.minor, id.patch });
    return cbor.map(&.{
        .{ .key = key.tag_id, .value = cbor.text(&tagId(id.product)) },
        .{ .key = key.tag_version, .value = cbor.uint(0) },
        .{ .key = key.software_name, .value = cbor.text("Weir") },
        .{ .key = key.software_version, .value = cbor.text(version) },
        .{ .key = key.version_scheme, .value = cbor.uint(scheme_semver) },
        .{ .key = key.entity, .value = cbor.map(&.{
            .{ .key = key.entity_name, .value = cbor.text("Lilith Semiconductor") },
            .{ .key = key.reg_id, .value = cbor.text("lilithsemi.com") },
            .{ .key = key.role, .value = cbor.array(&.{ cbor.uint(role_tag_creator), cbor.uint(role_software_creator) }) },
        }) },
        .{ .key = key.software_meta, .value = cbor.map(&.{
            .{ .key = key.summary, .value = cbor.text(id.build) },
        }) },
    });
}

/// The header and the tag. A blob larger than its slot fails the build.
pub fn build(comptime id: Identity) []const u8 {
    comptime {
        const body = payload(id);
        const out = magic ++ [1]u8{header_version} ++
            std.mem.toBytes(std.mem.nativeToLittle(u16, header_size)) ++
            std.mem.toBytes(std.mem.nativeToLittle(u32, body.len)) ++
            [2]u8{ 0, 0 } ++ body[0..body.len].*;
        if (out.len > slot_size) @compileError(std.fmt.comptimePrint("uswid: the blob is {d} bytes, the slot holds {d}", .{ out.len, slot_size }));
        return &out;
    }
}

const test_id: Identity = .{ .product = "Estuary V1 (KC705)", .major = 0, .minor = 1, .patch = 0, .build = "0.1.0-unstable" };

test "a name-based UUID matches the RFC 9562 example for python.org" {
    const dns = [16]u8{ 0x6b, 0xa7, 0xb8, 0x10, 0x9d, 0xad, 0x11, 0xd1, 0x80, 0xb4, 0x00, 0xc0, 0x4f, 0xd4, 0x30, 0xc8 };
    try std.testing.expectEqualStrings("886313e1-3b8a-5372-9b90-0c9aee199e5d", &comptime uuid5(dns, "python.org"));
}

test "the header has version 3, its own size and the payload size" {
    const blob = comptime build(test_id);
    try std.testing.expectEqualSlices(u8, &magic, blob[0..16]);
    try std.testing.expectEqual(@as(u8, 3), blob[16]);
    try std.testing.expectEqual(@as(u16, 25), std.mem.readInt(u16, blob[17..19], .little));
    try std.testing.expectEqual(@as(u32, blob.len - 25), std.mem.readInt(u32, blob[19..23], .little));
    try std.testing.expectEqual(@as(u8, 0), blob[23]); // flags: no compression
    try std.testing.expectEqual(@as(u8, 0), blob[24]); // compression
}

test "the tag ID depends on the product and not on the version" {
    const next: Identity = .{ .product = test_id.product, .major = 2, .minor = 0, .patch = 7, .build = "2.0.7" };
    const other: Identity = .{ .product = "Estuary V1 (Arty)", .major = 0, .minor = 1, .patch = 0, .build = "0.1.0" };
    const id_bytes = comptime build(test_id)[29..][0..36];
    try std.testing.expectEqualSlices(u8, id_bytes, comptime build(next)[29..][0..36]);
    try std.testing.expect(!std.mem.eql(u8, id_bytes, comptime build(other)[29..][0..36]));
}

test "the payload is one coSWID map with the version and the vendor" {
    const expected =
        "\xa7" ++ // map of 7 entries
        "\x00\x78\x24" ++ "9509ed6a-9bb4-5d4e-9fb3-9db0deb951bd" ++ // tag-id
        "\x0c\x00" ++ // tag-version 0
        "\x01\x64" ++ "Weir" ++ // software-name
        "\x0d\x65" ++ "0.1.0" ++ // software-version
        "\x0e\x19\x40\x00" ++ // version-scheme semver
        "\x02\xa3" ++ // entity, map of 3 entries
        "\x18\x1f\x74" ++ "Lilith Semiconductor" ++ // entity-name
        "\x18\x20\x6e" ++ "lilithsemi.com" ++ // reg-id
        "\x18\x21\x82\x01\x02" ++ // role: tag-creator, software-creator
        "\x05\xa1" ++ // software-meta, map of 1 entry
        "\x18\x37\x6e" ++ "0.1.0-unstable"; // summary
    try std.testing.expectEqualSlices(u8, expected, comptime build(test_id)[25..]);
}

test "the capsule checks read the magic, the slot and the tag ID of this blob" {
    const capsule = @import("capsule_format");
    try std.testing.expectEqualSlices(u8, &magic, &capsule.uswid_magic);
    try std.testing.expectEqual(slot_size, capsule.uswid_slot);
    var image: [capsule.uswid_offset + slot_size]u8 = @splat(0);
    const blob = comptime build(test_id);
    @memcpy(image[capsule.uswid_offset..][0..blob.len], blob);
    try std.testing.expectEqualSlices(u8, &comptime tagId(test_id.product), &capsule.tagIdIn(&image).?);
}
