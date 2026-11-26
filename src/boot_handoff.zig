//! Handoff record the FSBL leaves for main Weir in DRAM.
//!
//! For a real root of trust, the FSBL measures the main firmware into PCR 0
//! before it runs, not Weir. The FSBL records the digest here. Main Weir then
//! logs that exact event into the TCG2 log, instead of measuring itself. A
//! self-measure would leave PCR 0 unaccounted for in the log.
//!
//! The FSBL also records the RAM size it found, which can be less than the
//! tree gives when the SPD of the module names a smaller size.
//!
//! The record lives in a page of the reserved firmware region, above Weir's
//! image and stacks, so neither stage clobbers it. layout.zig picks the page
//! from the tree RAM size and the hart count. The main and FSBL builds share it.

const layout = @import("layout.zig");

/// "WFS2" little-endian. Marks a valid FSBL handoff.
pub const MAGIC: u32 = 0x32534657;

/// Offset of the record from the RAM base.
pub fn offset(ram_size: u64, hart_count: usize) usize {
    return @intCast(layout.compute(ram_size, hart_count).handoff);
}

pub const Record = extern struct {
    magic: u32,
    pcr0_valid: u32,
    pcr0_digest: [32]u8,
    /// The RAM that the FSBL found and checked.
    ram_size: u64,
};

/// The least RAM that main Weir can run in, for a tree that gives `ram_size`.
pub const minRamSize = layout.minSize;

fn record(ram_base: usize, ram_size: u64, hart_count: usize) *volatile Record {
    return @ptrFromInt(ram_base + offset(ram_size, hart_count));
}

/// Write side. `tree_size` places the record, `found_size` is the RAM to use.
pub fn publish(ram_base: usize, tree_size: u64, hart_count: usize, found_size: u64, pcr0: ?[32]u8) void {
    const rec = record(ram_base, tree_size, hart_count);
    rec.ram_size = found_size;
    rec.pcr0_valid = @intFromBool(pcr0 != null);
    if (pcr0) |digest| for (digest, 0..) |b, i| {
        rec.pcr0_digest[i] = b;
    };
    // Write magic last so a reader never sees it before the rest of the record.
    rec.magic = MAGIC;
}

fn valid(ram_base: usize, ram_size: u64, hart_count: usize) ?*const volatile Record {
    const r = record(ram_base, ram_size, hart_count);
    return if (r.magic == MAGIC) r else null;
}

/// Read side. Return the FSBL's PCR 0 digest if it measured Weir, else null.
pub fn fsblPcr0(ram_base: usize, ram_size: u64, hart_count: usize) ?[32]u8 {
    const r = valid(ram_base, ram_size, hart_count) orelse return null;
    if (r.pcr0_valid == 0) return null;
    return r.pcr0_digest;
}

/// Read side. The RAM size that the FSBL found, or null with no FSBL.
pub fn fsblRamSize(ram_base: usize, ram_size: u64, hart_count: usize) ?u64 {
    const r = valid(ram_base, ram_size, hart_count) orelse return null;
    return r.ram_size;
}
