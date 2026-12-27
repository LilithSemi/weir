//! The capsule test app of the QEMU scripts. It holds the firmware capsule of
//! the same build and gives it to UpdateCapsule from the Weir Shell:
//!   capsuletest query   QueryCapsuleCapabilities of the capsule
//!   capsuletest bad     UpdateCapsule of the capsule with its last byte changed
//!   capsuletest good    UpdateCapsule of the capsule
//!   capsuletest esrt    the first ESRT entry

const std = @import("std");
const uefi = @import("uefi");
const capsule = @import("capsule");

pub const std_options = uefi.std_options;
pub const panic = uefi.panic;

const efi = std.os.uefi;
const Status = efi.Status;
const CapsuleHeader = efi.tables.CapsuleHeader;

const ShellParameters = extern struct {
    argv: [*]const [*:0]const u16,
    argc: usize,
    stdin: ?efi.FileHandle,
    stdout: ?efi.FileHandle,
    stderr: ?efi.FileHandle,

    pub const guid align(8) = efi.protocol.ShellParameters.guid;
};

const esrt_guid: efi.Guid = .{
    .time_low = 0xb122a263,
    .time_mid = 0x3661,
    .time_high_and_version = 0x4f68,
    .clock_seq_high_and_reserved = 0x99,
    .clock_seq_low = 0x29,
    .node = .{ 0x78, 0xf8, 0xb0, 0xd6, 0x21, 0x80 },
};

var text_buf: [16]u8 = undefined;

pub fn main() Status {
    const out = uefi.init();
    const bs = efi.system_table.boot_services orelse return .aborted;
    const params = (bs.handleProtocol(ShellParameters, efi.handle) catch null) orelse return .invalid_parameter;
    const status = run(out, bs, params.argv[0..params.argc]);
    if (status != .success) out.print("capsuletest: {s}\n", .{std.enums.tagName(Status, status) orelse "unknown"}) catch {};
    return status;
}

fn run(out: *std.Io.Writer, bs: *efi.tables.BootServices, args: []const [*:0]const u16) Status {
    if (args.len != 2) return .invalid_parameter;
    const op = ascii(std.mem.span(args[1]), &text_buf) orelse return .invalid_parameter;
    if (std.mem.eql(u8, op, "esrt")) return esrt(out);
    const bad = std.mem.eql(u8, op, "bad");
    if (!bad and !std.mem.eql(u8, op, "good") and !std.mem.eql(u8, op, "query")) return .invalid_parameter;

    // The header must be aligned, and the embedded bytes are not.
    const copy = bs.allocatePool(.loader_data, capsule.bytes.len) catch return .out_of_resources;
    defer bs.freePool(copy.ptr) catch {};
    @memcpy(copy, capsule.bytes);
    if (bad) copy[copy.len - 1] ^= 0xff;
    const list = [_]*const CapsuleHeader{@ptrCast(copy.ptr)};
    const rs = efi.system_table.runtime_services;

    if (std.mem.eql(u8, op, "query")) {
        var max: u64 = 0;
        var reset: efi.tables.ResetType = undefined;
        const status = rs._queryCapsuleCapabilities(@constCast(&list), list.len, &max, &reset);
        if (status != .success) return status;
        out.print("max {x} reset {d}\n", .{ max, @backingInt(reset) }) catch {};
        return .success;
    }
    const status = rs._updateCapsule(@constCast(&list), list.len, 0);
    out.print("update {s}\n", .{std.enums.tagName(Status, status) orelse "unknown"}) catch {};
    return .success;
}

fn esrt(out: *std.Io.Writer) Status {
    const st = efi.system_table;
    for (st.configuration_table[0..st.number_of_table_entries]) |entry| {
        if (!entry.vendor_guid.eql(esrt_guid)) continue;
        const table: [*]const u8 = @ptrCast(entry.vendor_table);
        const count = std.mem.readInt(u32, table[0..4], .little);
        if (count == 0) return .not_found;
        const e = table[16..56];
        out.print("esrt version {x} last {x} status {d}\n", .{
            std.mem.readInt(u32, e[20..24], .little),
            std.mem.readInt(u32, e[32..36], .little),
            std.mem.readInt(u32, e[36..40], .little),
        }) catch {};
        return .success;
    }
    return .not_found;
}

fn ascii(units: []const u16, out: []u8) ?[]const u8 {
    if (units.len > out.len) return null;
    for (units, 0..) |u, i| out[i] = std.math.cast(u8, u) orelse return null;
    return out[0..units.len];
}
