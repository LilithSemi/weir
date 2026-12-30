//! Reads the ACPI tables of the firmware and prints the interrupt controllers
//! of the MADT and the DSDT. Then it shuts down.

const std = @import("std");
const uefi = @import("uefi");

pub const std_options = uefi.std_options;
pub const panic = uefi.panic;

const efi = std.os.uefi;

const acpi20_guid: efi.Guid = .{
    .time_low = 0x8868e871,
    .time_mid = 0xe4f1,
    .time_high_and_version = 0x11d3,
    .clock_seq_high_and_reserved = 0xbc,
    .clock_seq_low = 0x22,
    .node = .{ 0x00, 0x80, 0xc7, 0x3c, 0x88, 0x81 },
};

pub fn main() efi.Status {
    const out = uefi.init();
    check(out) catch |err| out.print("acpi: {t}\n", .{err}) catch {};
    out.writeAll("acpi: done\n") catch {};
    efi.system_table.runtime_services.resetSystem(.shutdown, .success, null);
}

fn table(addr: u64) []const u8 {
    const p: [*]const u8 = @ptrFromInt(addr);
    return p[0..std.mem.readInt(u32, p[4..8], .little)];
}

fn check(out: *std.Io.Writer) !void {
    const st = efi.system_table;
    const rsdp: [*]const u8 = for (st.configuration_table[0..st.number_of_table_entries]) |e| {
        if (e.vendor_guid.eql(acpi20_guid)) break @ptrCast(e.vendor_table);
    } else return error.NoAcpi;
    const xsdt = table(std.mem.readInt(u64, rsdp[24..32], .little));
    var dsdt_table: ?[]const u8 = null;
    var i: usize = 36;
    while (i + 8 <= xsdt.len) : (i += 8) {
        const t = table(std.mem.readInt(u64, xsdt[i..][0..8], .little));
        if (std.mem.eql(u8, t[0..4], "APIC")) try madt(out, t);
        if (std.mem.eql(u8, t[0..4], "FACP")) dsdt_table = table(std.mem.readInt(u64, t[140..148], .little));
    }
    if (dsdt_table) |t| try dsdt(out, t);
}

fn madt(out: *std.Io.Writer, t: []const u8) !void {
    var plics: usize = 0;
    var off: usize = 44;
    while (off + 2 <= t.len) {
        const len = t[off + 1];
        if (len < 2 or off + len > t.len) return error.BadMadt;
        const r = t[off..][0..len];
        switch (r[0]) {
            0x18 => try out.print("acpi: rintc hart {d} imsic {x} size {x}\n", .{
                std.mem.readInt(u64, r[8..16], .little),
                std.mem.readInt(u64, r[24..32], .little),
                std.mem.readInt(u32, r[32..36], .little),
            }),
            0x19 => try out.print("acpi: imsic ids {d} guest ids {d} guest bits {d} hart bits {d} group bits {d} shift {d}\n", .{
                std.mem.readInt(u16, r[8..10], .little),
                std.mem.readInt(u16, r[10..12], .little),
                r[12],
                r[13],
                r[14],
                r[15],
            }),
            0x1a => try out.print("acpi: aplic {s} idcs {d} sources {d} gsi {d} @{x} size {x}\n", .{
                r[8..16],
                std.mem.readInt(u16, r[16..18], .little),
                std.mem.readInt(u16, r[18..20], .little),
                std.mem.readInt(u32, r[20..24], .little),
                std.mem.readInt(u64, r[24..32], .little),
                std.mem.readInt(u32, r[32..36], .little),
            }),
            0x1b => plics += 1,
            else => {},
        }
        off += len;
    }
    try out.print("acpi: plic records {d}\n", .{plics});
}

fn dsdt(out: *std.Io.Writer, t: []const u8) !void {
    const gsb = if (std.mem.indexOf(u8, t, "_GSB")) |at| integer(t[at + 4 ..]) else null;
    try out.print("acpi: dsdt rscv0001 {d} rscv0002 {d} imsics {d} gsb {?d}\n", .{
        std.mem.count(u8, t, "RSCV0001"),
        std.mem.count(u8, t, "RSCV0002"),
        std.mem.count(u8, t, "riscv,imsics"),
        gsb,
    });
}

/// An AML integer: ZeroOp, OneOp, or a byte, word or dword prefix.
fn integer(b: []const u8) ?u32 {
    if (b.len == 0) return null;
    return switch (b[0]) {
        0x00 => 0,
        0x01 => 1,
        0x0a => if (b.len >= 2) b[1] else null,
        0x0b => if (b.len >= 3) std.mem.readInt(u16, b[1..3], .little) else null,
        0x0c => if (b.len >= 5) std.mem.readInt(u32, b[1..5], .little) else null,
        else => null,
    };
}
