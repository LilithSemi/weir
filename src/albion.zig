//! Values that the FSBL and main Weir share for the Albion enclave: the boot
//! status port, the header of signed main firmware, and the PMP values that
//! close mailbox channel 0.

const std = @import("std");
const asp_mailbox = @import("conduit").driver.asp_mailbox;

pub const Result = enum(u32) {
    none = 0x00,
    verified = 0x3A,
    not_verified = 0x5C,
    failed = 0x69,
    _,
};

pub fn resultText(result: Result) []const u8 {
    return switch (result) {
        .none => "no check",
        .verified => "verified",
        .not_verified => "not verified (dev board)",
        .failed => "failed",
        _ => "unknown result",
    };
}

/// Offsets in the read only boot status port.
pub const port = struct {
    pub const result = 0x0;
    pub const entry = 0x4;
    pub const status = 0x8;
    pub const security = 0xC;
};

/// The enclave sets bit 24 of the security port until the hashes of the ROM
/// and the FSBL are good.
pub fn integrityError(security: u32) bool {
    return security & (1 << 24) != 0;
}

pub const Status = packed struct(u32) {
    dram_on: bool,
    harts_held: bool,
    regions_settled: bool,
    guard_open: bool,
    strict: bool,
    reserved: u27,
};

pub const manifest_len = asp_mailbox.protocol.manifest_len;
const header_len = 64;
const page = 4096;

pub const Header = struct {
    data_size: u32,
    /// From the load address.
    entry: u32,
    load_address: u32,
    /// The data and the zeros after it.
    memory_size: u32,
};

pub const HeaderError = error{ Short, BadMagic, BadFormat, BadHeaderSize, BadSize, BadEntry, BadAlignment, OutsideRam };

/// Reads the header of signed main firmware. The checks keep the copy of the
/// FSBL inside `ram_base` to `ram_end`. The enclave does the real checks.
pub fn parseHost(manifest: []const u8, ram_base: u64, ram_end: u64) HeaderError!Header {
    if (manifest.len < manifest_len) return error.Short;
    if (!std.mem.eql(u8, manifest[0..4], "AHF1")) return error.BadMagic;
    if (std.mem.readInt(u16, manifest[4..6], .little) != 1) return error.BadFormat;
    if (std.mem.readInt(u16, manifest[6..8], .little) != header_len) return error.BadHeaderSize;
    const header: Header = .{
        .data_size = std.mem.readInt(u32, manifest[8..12], .little),
        .entry = std.mem.readInt(u32, manifest[12..16], .little),
        .load_address = std.mem.readInt(u32, manifest[16..20], .little),
        .memory_size = std.mem.readInt(u32, manifest[56..60], .little),
    };
    if (header.data_size == 0 or header.data_size % 4 != 0) return error.BadSize;
    if (header.memory_size < header.data_size) return error.BadSize;
    if (header.entry % 2 != 0 or header.entry >= header.data_size) return error.BadEntry;
    if (header.load_address % page != 0) return error.BadAlignment;
    if (header.load_address < ram_base) return error.OutsideRam;
    if (rangeEnd(header) > ram_end) return error.OutsideRam;
    return header;
}

/// The end of the range that the enclave closes to DMA, rounded up to a page.
/// The FSBL puts the manifest here.
pub fn rangeEnd(header: Header) u64 {
    return std.mem.alignForward(u64, @as(u64, header.load_address) + header.memory_size, page);
}

pub const Pmp = struct { addr0: u64, addr1: u64, cfg0: u64 };

/// Entry 0 takes all access to channel 0 from S-mode and U-mode. Entry 1
/// gives them all other memory. M-mode keeps its access.
pub fn pmpClose(mailbox_base: u64) Pmp {
    const napot = 3 << 3;
    const rwx = 0x7;
    return .{
        .addr0 = (mailbox_base >> 2) | ((asp_mailbox.channel_stride >> 3) - 1),
        .addr1 = 0x3fff_ffff_ffff_ffff,
        .cfg0 = napot | ((napot | rwx) << 8),
    };
}

const testing = std.testing;

fn testManifest(data_size: u32, entry: u32, load: u32, memory: u32) [manifest_len]u8 {
    var bytes: [manifest_len]u8 = @splat(0);
    @memcpy(bytes[0..4], "AHF1");
    std.mem.writeInt(u16, bytes[4..6], 1, .little);
    std.mem.writeInt(u16, bytes[6..8], header_len, .little);
    std.mem.writeInt(u32, bytes[8..12], data_size, .little);
    std.mem.writeInt(u32, bytes[12..16], entry, .little);
    std.mem.writeInt(u32, bytes[16..20], load, .little);
    std.mem.writeInt(u32, bytes[56..60], memory, .little);
    return bytes;
}

const test_ram_base = 0x8000_0000;
const test_ram_end = 0xC000_0000;

test "a good header gives its fields and a page rounded range" {
    const bytes = testManifest(0xD_0000, 0, 0x8000_0000, 0xE_0123);
    const header = try parseHost(&bytes, test_ram_base, test_ram_end);
    try testing.expectEqual(@as(u32, 0xD_0000), header.data_size);
    try testing.expectEqual(@as(u32, 0x8000_0000), header.load_address);
    try testing.expectEqual(@as(u64, 0x800E_1000), rangeEnd(header));
}

test "the header checks refuse bad fields" {
    var bytes = testManifest(0x1000, 0, 0x8000_0000, 0x2000);
    bytes[3] = '2';
    try testing.expectError(error.BadMagic, parseHost(&bytes, test_ram_base, test_ram_end));
    bytes = testManifest(0x1000, 0, 0x8000_0000, 0x2000);
    bytes[4] = 2;
    try testing.expectError(error.BadFormat, parseHost(&bytes, test_ram_base, test_ram_end));
    bytes = testManifest(0x1001, 0, 0x8000_0000, 0x2000);
    try testing.expectError(error.BadSize, parseHost(&bytes, test_ram_base, test_ram_end));
    bytes = testManifest(0x1000, 0, 0x8000_0000, 0x800);
    try testing.expectError(error.BadSize, parseHost(&bytes, test_ram_base, test_ram_end));
    bytes = testManifest(0x1000, 0x1000, 0x8000_0000, 0x2000);
    try testing.expectError(error.BadEntry, parseHost(&bytes, test_ram_base, test_ram_end));
    bytes = testManifest(0x1000, 0, 0x8000_0800, 0x2000);
    try testing.expectError(error.BadAlignment, parseHost(&bytes, test_ram_base, test_ram_end));
    bytes = testManifest(0x1000, 0, 0x7000_0000, 0x2000);
    try testing.expectError(error.OutsideRam, parseHost(&bytes, test_ram_base, test_ram_end));
    bytes = testManifest(0x1000, 0, 0xBFFF_F000, 0x2000);
    try testing.expectError(error.OutsideRam, parseHost(&bytes, test_ram_base, test_ram_end));
    try testing.expectError(error.Short, parseHost(bytes[0..100], test_ram_base, test_ram_end));
}

test "the pmp values close the 8 KiB of channel 0" {
    const pmp = pmpClose(0x1002_0000);
    try testing.expectEqual(@as(u64, 0x0400_83FF), pmp.addr0);
    try testing.expectEqual(@as(u64, 0x3fff_ffff_ffff_ffff), pmp.addr1);
    try testing.expectEqual(@as(u64, 0x1F18), pmp.cfg0);
}

test "the status bits are in the documented order" {
    const status: Status = @bitCast(@as(u32, 0b10001));
    try testing.expect(status.dram_on and status.strict and !status.harts_held);
}

test "bit 24 of the security port is the integrity error" {
    try testing.expect(integrityError(1 << 24));
    try testing.expect(!integrityError(0));
    try testing.expect(!integrityError(~@as(u32, 1 << 24)));
}
