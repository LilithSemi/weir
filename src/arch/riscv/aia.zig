//! The M-mode setup of an APLIC in MSI mode. The root domain gives each
//! delegated source to its child domain, and gets the MSI addresses of the
//! machine and supervisor IMSIC files, as OpenSBI does.

const std = @import("std");
const soc = @import("soc");
const console = @import("../../console/console.zig");

const reg_domaincfg = 0x0000;
const reg_sourcecfg = 0x0004;
const reg_mmsiaddrcfg = 0x1bc0;
const reg_mmsiaddrcfgh = 0x1bc4;
const reg_smsiaddrcfg = 0x1bc8;
const reg_smsiaddrcfgh = 0x1bcc;

const domaincfg_dm: u32 = 1 << 2;
const sourcecfg_d: u32 = 1 << 10;
const msiaddrcfgh_l: u32 = 1 << 31;

pub const Words = struct { m_lo: u32, m_hi: u32, s_lo: u32, s_hi: u32 };

/// The four msiaddrcfg words, with L clear.
pub fn words(m_base: u64, s_base: u64, hart_index_bits: u32, s_guest_bits: u32) Words {
    const m_ppn = m_base >> 12;
    const s_ppn = s_base >> 12;
    return .{
        .m_lo = @truncate(m_ppn),
        .m_hi = @as(u32, @truncate(m_ppn >> 32)) & 0xfff | (hart_index_bits & 0xf) << 12,
        .s_lo = @truncate(s_ppn),
        .s_hi = @as(u32, @truncate(s_ppn >> 32)) & 0xfff | (s_guest_bits & 0x7) << 20,
    };
}

pub fn init() void {
    const info = &(soc.aia orelse return);
    const root = info.root() orelse return;
    const parent = root.msi_parent orelse return;
    const m = info.imsicByPhandle(parent).?;
    const s = info.supervisorImsic() orelse return;
    const base: usize = @intCast(root.base);

    write(base, reg_domaincfg, domaincfg_dm);
    var delegated: u32 = 0;
    for (root.delegations[0..root.delegation_count]) |d| {
        const child = root.childIndex(d.child) orelse continue;
        var i = @max(d.first, 1);
        while (i <= @min(d.last, root.num_sources)) : (i += 1) {
            write(base, reg_sourcecfg + 4 * (i - 1), sourcecfg_d | child);
            delegated += 1;
        }
    }

    const want = words(m.base, s.base, m.hartIndexBits(), s.guest_index_bits);
    const locked = read(base, reg_mmsiaddrcfgh) & msiaddrcfgh_l != 0;
    if (!locked) {
        write(base, reg_mmsiaddrcfg, want.m_lo);
        write(base, reg_mmsiaddrcfgh, want.m_hi);
        write(base, reg_smsiaddrcfg, want.s_lo);
        write(base, reg_smsiaddrcfgh, want.s_hi);
        write(base, reg_mmsiaddrcfgh, want.m_hi | msiaddrcfgh_l);
    }
    const got: Words = .{
        .m_lo = read(base, reg_mmsiaddrcfg),
        .m_hi = read(base, reg_mmsiaddrcfgh) & ~msiaddrcfgh_l,
        .s_lo = read(base, reg_smsiaddrcfg),
        .s_hi = read(base, reg_smsiaddrcfgh),
    };
    if (!std.meta.eql(got, want)) console.out.print(
        "[aia] aplic msi address {s}: got {x} {x} {x} {x}, want {x} {x} {x} {x}\n",
        .{
            if (locked) "is locked from reset" else "reads back different",
            got.m_lo,
            got.m_hi,
            got.s_lo,
            got.s_hi,
            want.m_lo,
            want.m_hi,
            want.s_lo,
            want.s_hi,
        },
    ) catch {};
    console.out.print(
        "[aia] aplic @{x}: {d} sources delegated, msi to imsic @{x} and @{x}\n",
        .{ root.base, delegated, m.base, s.base },
    ) catch {};
}

fn read(base: usize, off: usize) u32 {
    return @as(*const volatile u32, @ptrFromInt(base + off)).*;
}

fn write(base: usize, off: usize, value: u32) void {
    @as(*volatile u32, @ptrFromInt(base + off)).* = value;
}
