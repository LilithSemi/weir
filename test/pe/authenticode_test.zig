//! The Authenticode hash against `pesign --hash` on the files in this directory.

const std = @import("std");
const authenticode = @import("authenticode");

const testing = std.testing;

const pesign: [32]u8 = blk: {
    var b: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&b, "7437734e5918bb1d9019a7d5ceb2c775a017157952c3a5bf27ec8c3d86b589b8") catch unreachable;
    break :blk b;
};

test "authenticode hash is the pesign value" {
    var digest: [32]u8 = undefined;
    try authenticode.hash(@embedFile("tiny.efi"), &digest);
    try testing.expectEqualSlices(u8, &pesign, &digest);
}

test "authenticode hash does not change with a signature" {
    var digest: [32]u8 = undefined;
    try authenticode.hash(@embedFile("tiny-signed.efi"), &digest);
    try testing.expectEqualSlices(u8, &pesign, &digest);
}

const tiny = @embedFile("tiny.efi");
const coff_at = std.mem.readInt(u32, tiny[0x3c..][0..4], .little) + 4;
const opt_at = coff_at + 20;
const sections_at = opt_at + std.mem.readInt(u16, tiny[coff_at + 16 ..][0..2], .little);
const cert_entry_at = opt_at + @as(usize, if (std.mem.readInt(u16, tiny[opt_at..][0..2], .little) == 0x20b) 112 else 96) + 4 * 8;

fn expectBadImage(image: []const u8) !void {
    var digest: [32]u8 = undefined;
    try testing.expectError(error.BadImage, authenticode.hash(image, &digest));
}

fn writeU32(image: []u8, at: usize, value: u32) void {
    std.mem.writeInt(u32, image[at..][0..4], value, .little);
}

test "authenticode refuses a truncated header" {
    try expectBadImage(tiny[0 .. opt_at + 8]);
    try expectBadImage(tiny[0 .. sections_at + 8]);
}

test "authenticode refuses a section past the end of the file" {
    var copy = tiny.*;
    writeU32(&copy, sections_at + 16, 0x200);
    writeU32(&copy, sections_at + 20, tiny.len);
    try expectBadImage(&copy);
}

test "authenticode refuses a certificate table past the end of the file" {
    var copy = tiny.*;
    writeU32(&copy, cert_entry_at + 4, tiny.len + 1);
    try expectBadImage(&copy);
}

test "authenticode refuses a header size past the end of the file" {
    var copy = tiny.*;
    writeU32(&copy, opt_at + 60, tiny.len + 1);
    try expectBadImage(&copy);
}

test "authenticode refuses bytes that are not a PE image" {
    var digest: [32]u8 = undefined;
    try testing.expectError(error.BadImage, authenticode.hash("not a pe image at all, only some text bytes here ok", &digest));
}

test "the subsystem of an application, a boot driver and a runtime driver" {
    const app = @embedFile("tiny.efi");
    try testing.expectEqual(@as(?u16, 10), authenticode.subsystem(app));
    var copy: [app.len]u8 = undefined;
    @memcpy(&copy, app);
    const opt = std.mem.readInt(u32, copy[0x3c..][0..4], .little) + 4 + 20;
    std.mem.writeInt(u16, copy[opt + 68 ..][0..2], 11, .little);
    try testing.expectEqual(@as(?u16, 11), authenticode.subsystem(&copy));
    std.mem.writeInt(u16, copy[opt + 68 ..][0..2], 12, .little);
    try testing.expectEqual(@as(?u16, 12), authenticode.subsystem(&copy));
    try testing.expectEqual(@as(?u16, null), authenticode.subsystem("not a pe image at all, only some text bytes here ok"));
}
