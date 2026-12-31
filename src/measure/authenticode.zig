//! The Authenticode hash of a PE image, the value that pesign and signtool
//! give. It leaves out the checksum, the certificate table entry and the
//! certificates, so a signature does not change it.

const std = @import("std");

const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Error = error{BadImage};

const section_len = 40;
const max_sections = 96;

const Pe = struct {
    checksum: usize,
    cert_entry: usize,
    headers_end: usize,
    sections: usize,
    section_count: u16,
    cert_size: usize,
    subsystem: u16,
};

fn readU16(image: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, image[at..][0..2], .little);
}

fn readU32(image: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, image[at..][0..4], .little);
}

fn parse(image: []const u8) Error!Pe {
    if (image.len < 0x40 or !std.mem.eql(u8, image[0..2], "MZ")) return error.BadImage;
    const pe_at: usize = readU32(image, 0x3c);
    const coff = pe_at + 4;
    if (coff + 20 > image.len or !std.mem.eql(u8, image[pe_at..][0..4], "PE\x00\x00")) return error.BadImage;
    const section_count = readU16(image, coff + 2);
    const optional_size = readU16(image, coff + 16);
    const opt = coff + 20;
    if (optional_size < 2 or opt + optional_size > image.len) return error.BadImage;
    const dirs: usize = switch (readU16(image, opt)) {
        0x10b => 96,
        0x20b => 112,
        else => return error.BadImage,
    };
    // The certificate table is data directory entry 4.
    const cert_entry = opt + dirs + 4 * 8;
    if (cert_entry + 8 > opt + optional_size) return error.BadImage;
    const headers_end: usize = readU32(image, opt + 60);
    const sections = opt + optional_size;
    const cert_size: usize = readU32(image, cert_entry + 4);
    if (headers_end < cert_entry + 8 or headers_end > image.len) return error.BadImage;
    if (section_count > max_sections or sections + @as(usize, section_count) * section_len > image.len) return error.BadImage;
    if (cert_size > image.len) return error.BadImage;
    return .{
        .checksum = opt + 64,
        .cert_entry = cert_entry,
        .headers_end = headers_end,
        .sections = sections,
        .section_count = section_count,
        .cert_size = cert_size,
        .subsystem = readU16(image, opt + 68),
    };
}

const Order = struct {
    image: []const u8,
    sections: usize,

    fn rawAt(self: Order, i: u16) u32 {
        return readU32(self.image, self.sections + @as(usize, i) * section_len + 20);
    }

    fn less(self: Order, a: u16, b: u16) bool {
        return self.rawAt(a) < self.rawAt(b);
    }
};

pub fn hash(image: []const u8, out: *[32]u8) Error!void {
    const pe = try parse(image);
    var h = Sha256.init(.{});
    h.update(image[0..pe.checksum]);
    h.update(image[pe.checksum + 4 .. pe.cert_entry]);
    h.update(image[pe.cert_entry + 8 .. pe.headers_end]);

    // The sections go in the order of their file offsets.
    var order: [max_sections]u16 = undefined;
    const sorted = order[0..pe.section_count];
    for (sorted, 0..) |*o, i| o.* = @intCast(i);
    const by_offset: Order = .{ .image = image, .sections = pe.sections };
    std.mem.sort(u16, sorted, by_offset, Order.less);
    var hashed = pe.headers_end;
    for (sorted) |i| {
        const s = pe.sections + @as(usize, i) * section_len;
        const raw_size: usize = readU32(image, s + 16);
        const raw_at: usize = readU32(image, s + 20);
        if (raw_size == 0) continue;
        if (raw_at + raw_size > image.len) return error.BadImage;
        h.update(image[raw_at .. raw_at + raw_size]);
        hashed += raw_size;
    }

    // The data after the sections, with no certificates.
    if (image.len > hashed + pe.cert_size) h.update(image[hashed .. image.len - pe.cert_size]);
    h.final(out);
}

/// The PE subsystem: 10 is an application, 11 a boot services driver and 12 a
/// runtime driver. Gives null when the bytes are not a PE image.
pub fn subsystem(image: []const u8) ?u16 {
    const pe = parse(image) catch return null;
    return pe.subsystem;
}
