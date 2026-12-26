//! The header of a Linux riscv boot image, from the Linux file
//! Documentation/arch/riscv/boot-image-header.rst. All fields are little endian.

const std = @import("std");

pub const header_len = 64;
/// "RSC\x05" at offset 0x38.
pub const magic2: u32 = 0x0543_5352;
/// The longest `\EFI\BOOT\cmdline` file in bytes.
pub const cmdline_max = 1024;

// A larger load range is an error in the header, not a large kernel.
const span_max: u64 = 1 << 40;

pub const Error = error{ TooShort, BadMagic, SizeBelowFile, TooLarge };

pub const Layout = struct {
    /// The offset of the entry from the 2 MiB aligned load base.
    text_offset: u64,
    /// The bytes that the kernel uses from its entry. It is not less than the file size.
    image_size: u64,
};

/// Reads the header in `head`, the first bytes of a file of `file_size` bytes.
pub fn parse(head: []const u8, file_size: u64) Error!Layout {
    if (head.len < header_len or file_size < header_len) return error.TooShort;
    if (std.mem.readInt(u32, head[0x38..0x3c], .little) != magic2) return error.BadMagic;
    const text_offset = std.mem.readInt(u64, head[0x08..0x10], .little);
    const stated = std.mem.readInt(u64, head[0x10..0x18], .little);
    // Old images have an image size of 0.
    const image_size = if (stated == 0) file_size else stated;
    if (image_size < file_size) return error.SizeBelowFile;
    if (text_offset > span_max or image_size > span_max - text_offset) return error.TooLarge;
    return .{ .text_offset = text_offset, .image_size = image_size };
}

/// The kernel command line in the text of a `\EFI\BOOT\cmdline` file, with
/// one line end at the end dropped. Text with a NUL or a second line gives null.
pub fn cmdline(text: []const u8) ?[]const u8 {
    var line = text;
    if (std.mem.endsWith(u8, line, "\n")) line = line[0 .. line.len - 1];
    if (std.mem.endsWith(u8, line, "\r")) line = line[0 .. line.len - 1];
    if (std.mem.indexOfAny(u8, line, "\x00\r\n") != null) return null;
    return line;
}

const testing = std.testing;

fn testHeader(text_offset: u64, image_size: u64, magic: u32) [header_len]u8 {
    var head: [header_len]u8 = @splat(0);
    std.mem.writeInt(u64, head[0x08..0x10], text_offset, .little);
    std.mem.writeInt(u64, head[0x10..0x18], image_size, .little);
    std.mem.writeInt(u32, head[0x38..0x3c], magic, .little);
    return head;
}

test "a good header gives its text offset and image size" {
    const head = testHeader(0x20_0000, 0x10_0000, magic2);
    const layout = try parse(&head, 0x8_0000);
    try testing.expectEqual(@as(u64, 0x20_0000), layout.text_offset);
    try testing.expectEqual(@as(u64, 0x10_0000), layout.image_size);
}

test "a header without the RSC magic is refused" {
    const head = testHeader(0, 0x10_0000, 0x0543_5353);
    try testing.expectError(error.BadMagic, parse(&head, 0x8_0000));
}

test "an image size below the file size is refused" {
    const head = testHeader(0, 0x1000, magic2);
    try testing.expectError(error.SizeBelowFile, parse(&head, 0x2000));
}

test "an image size of 0 takes the file size" {
    const head = testHeader(0, 0, magic2);
    const layout = try parse(&head, 0x2345);
    try testing.expectEqual(@as(u64, 0x2345), layout.image_size);
}

test "a file under 64 bytes is refused" {
    const head = testHeader(0, 0, magic2);
    try testing.expectError(error.TooShort, parse(head[0..32], 32));
    try testing.expectError(error.TooShort, parse(&head, 40));
}

test "a load range past 1 TiB is refused" {
    const head = testHeader(std.math.maxInt(u64), 0x1000, magic2);
    try testing.expectError(error.TooLarge, parse(&head, 0x1000));
}

test "the cmdline drops one line end" {
    try testing.expectEqualStrings("console=hvc0", cmdline("console=hvc0\n").?);
    try testing.expectEqualStrings("console=hvc0", cmdline("console=hvc0\r\n").?);
    try testing.expectEqualStrings("console=hvc0", cmdline("console=hvc0").?);
    try testing.expectEqualStrings("", cmdline("").?);
}

test "a cmdline with a NUL or a second line is refused" {
    try testing.expect(cmdline("a\x00b") == null);
    try testing.expect(cmdline("a\nb\n") == null);
    try testing.expect(cmdline("a\n\n") == null);
}
