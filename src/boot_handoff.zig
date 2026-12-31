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

pub const Reason = enum { no_record, bad_ram_size, bad_pcr0_flag };

// The record comes from code that nobody trusts, and DMA can change it in
// place. Weir reads it one time and uses only this copy.
var taken: ?Record = null;

/// Gives null when every field of `r` is good for a tree of `tree_size`.
pub fn check(r: Record, tree_size: u64) ?Reason {
    if (r.magic != MAGIC) return .no_record;
    if (r.ram_size % 4096 != 0 or r.ram_size > tree_size or r.ram_size < minRamSize(tree_size))
        return .bad_ram_size;
    if (r.pcr0_valid > 1) return .bad_pcr0_flag;
    return null;
}

/// Copies the record and checks the copy. Call it one time, after the .bss
/// clear and before any read of the record.
pub fn take(ram_base: usize, tree_size: u64, hart_count: usize) ?Reason {
    const snapshot: Record = record(ram_base, tree_size, hart_count).*;
    if (check(snapshot, tree_size)) |reason| return reason;
    taken = snapshot;
    return null;
}

/// The FSBL's PCR 0 digest if it measured Weir, else null.
pub fn fsblPcr0() ?[32]u8 {
    const r = taken orelse return null;
    return if (r.pcr0_valid == 1) r.pcr0_digest else null;
}

/// The RAM size that the FSBL found, or null with no good record.
pub fn fsblRamSize() ?u64 {
    const r = taken orelse return null;
    return r.ram_size;
}

/// The copy of the record, or null with no good record.
pub fn copy() ?Record {
    return taken;
}

/// Offset of the dma region from the RAM base. The FSBL keeps the manifest
/// below it.
pub fn dmaOffset(ram_size: u64, hart_count: usize) usize {
    return @intCast(layout.compute(ram_size, hart_count).dma);
}

const testing = @import("std").testing;

fn good() Record {
    return .{ .magic = MAGIC, .pcr0_valid = 1, .pcr0_digest = @splat(7), .ram_size = 1 << 30 };
}

test "a good record passes" {
    try testing.expectEqual(@as(?Reason, null), check(good(), 1 << 30));
}

test "a record with a bad field is refused" {
    var r = good();
    r.magic = 0;
    try testing.expectEqual(@as(?Reason, .no_record), check(r, 1 << 30));
    r = good();
    r.ram_size = (1 << 30) + 1;
    try testing.expectEqual(@as(?Reason, .bad_ram_size), check(r, 1 << 30));
    r = good();
    r.ram_size = 2 << 30;
    try testing.expectEqual(@as(?Reason, .bad_ram_size), check(r, 1 << 30));
    r = good();
    r.ram_size = 64 << 20;
    try testing.expectEqual(@as(?Reason, .bad_ram_size), check(r, 1 << 30));
    r = good();
    r.pcr0_valid = 2;
    try testing.expectEqual(@as(?Reason, .bad_pcr0_flag), check(r, 1 << 30));
}
