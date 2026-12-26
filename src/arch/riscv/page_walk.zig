//! The page walk of the RISC-V Sv39, Sv48 and Sv57 modes, with the checks of
//! the hardware. The M-mode trap handler uses it to find the memory of an access
//! that it emulates for S-mode or U-mode. It sets no A or D bits: a page with A
//! clear, or D clear for a store, gives a page fault, as with Svade.

const std = @import("std");

pub const Access = enum { load, store, fetch };

/// The trapped privilege and the mstatus bits that change the checks.
pub const Context = struct {
    user: bool,
    sum: bool,
    mxr: bool,
};

pub const Result = union(enum) {
    pa: u64,
    page_fault,
    access_fault,
};

const pte_v: u64 = 1 << 0;
const pte_r: u64 = 1 << 1;
const pte_w: u64 = 1 << 2;
const pte_x: u64 = 1 << 3;
const pte_u: u64 = 1 << 4;
const pte_a: u64 = 1 << 6;
const pte_d: u64 = 1 << 7;
const pte_reserved: u64 = 0x7f << 54;
const ppn_mask: u64 = (1 << 44) - 1;

/// Translates `vaddr` through `satp`. `memory.readPte(pa)` gives the 8 byte
/// entry at `pa`, or null when the read faults. Bare mode gives `vaddr`.
pub fn walk(satp: u64, vaddr: u64, access: Access, ctx: Context, memory: anytype) Result {
    const levels: u6 = switch (satp >> 60) {
        0 => return .{ .pa = vaddr },
        8 => 3,
        9 => 4,
        10 => 5,
        else => return .page_fault,
    };
    const va_bits: u7 = 12 + @as(u7, 9) * levels;
    const top = @as(i64, @bitCast(vaddr)) >> @intCast(va_bits - 1);
    if (top != 0 and top != -1) return .page_fault;

    var table = (satp & ppn_mask) << 12;
    var level: u6 = levels;
    while (level > 0) {
        level -= 1;
        const index = (vaddr >> (12 + @as(u6, 9) * level)) & 0x1ff;
        const pte = memory.readPte(table + index * 8) orelse return .access_fault;
        if (pte & pte_v == 0 or pte & pte_reserved != 0) return .page_fault;
        if (pte & (pte_r | pte_w) == pte_w) return .page_fault;
        const ppn = (pte >> 10) & ppn_mask;
        if (pte & (pte_r | pte_x) == 0) {
            if (level == 0) return .page_fault;
            table = ppn << 12;
            continue;
        }
        const low_bits: u6 = 12 + 9 * level;
        const low_mask = (@as(u64, 1) << low_bits) - 1;
        if ((ppn << 12) & low_mask != 0) return .page_fault;
        if (!allowed(pte, access, ctx)) return .page_fault;
        return .{ .pa = (ppn << 12) | (vaddr & low_mask) };
    }
    return .page_fault;
}

fn allowed(pte: u64, access: Access, ctx: Context) bool {
    if (pte & pte_a == 0) return false;
    if (ctx.user) {
        if (pte & pte_u == 0) return false;
    } else if (pte & pte_u != 0) {
        if (access == .fetch or !ctx.sum) return false;
    }
    return switch (access) {
        .load => pte & pte_r != 0 or (ctx.mxr and pte & pte_x != 0),
        .store => pte & pte_w != 0 and pte & pte_d != 0,
        .fetch => pte & pte_x != 0,
    };
}

const testing = std.testing;

// A small physical memory of page tables. Entry reads outside it fault.
const Fake = struct {
    base: u64 = 0x8000_0000,
    words: [3 * 512]u64 = @splat(0),

    pub fn readPte(self: *const Fake, pa: u64) ?u64 {
        if (pa < self.base or pa >= self.base + self.words.len * 8) return null;
        return self.words[@intCast((pa - self.base) / 8)];
    }

    fn set(self: *Fake, table: usize, index: usize, pte: u64) void {
        self.words[table * 512 + index] = pte;
    }

    fn pageOf(self: *const Fake, table: usize) u64 {
        return (self.base >> 12) + table;
    }
};

const kernel: Context = .{ .user = false, .sum = false, .mxr = false };
const rwad = pte_v | pte_r | pte_w | pte_a | pte_d;

fn leaf(pa: u64, flags: u64) u64 {
    return ((pa >> 12) << 10) | flags;
}

fn pointer(page: u64) u64 {
    return (page << 10) | pte_v;
}

// Root at table 0, level 1 at table 1, level 0 at table 2. VA 0x4020_1003
// maps the 4 KiB page 0x9000_0000, and VA 0x8000_0000 is a 1 GiB page.
fn tables() Fake {
    var f: Fake = .{};
    f.set(0, 1, pointer(f.pageOf(1)));
    f.set(1, 1, pointer(f.pageOf(2)));
    f.set(2, 1, leaf(0x9000_0000, rwad));
    f.set(0, 2, leaf(0x8000_0000, rwad));
    return f;
}

fn satpOf(f: *const Fake) u64 {
    return (8 << 60) | f.pageOf(0);
}

test "bare mode gives the address" {
    const f: Fake = .{};
    try testing.expectEqual(Result{ .pa = 0x1234 }, walk(0, 0x1234, .load, kernel, &f));
}

test "a 4 KiB page and a gigapage translate" {
    const f = tables();
    try testing.expectEqual(Result{ .pa = 0x9000_0003 }, walk(satpOf(&f), 0x4020_1003, .load, kernel, &f));
    try testing.expectEqual(Result{ .pa = 0x8123_4567 }, walk(satpOf(&f), 0x8123_4567, .store, kernel, &f));
}

test "a non-canonical address is a page fault" {
    const f = tables();
    try testing.expectEqual(Result.page_fault, walk(satpOf(&f), 0x0254_3c23_fd84_3813, .load, kernel, &f));
    try testing.expectEqual(Result.page_fault, walk(satpOf(&f), 0x0000_0040_0000_0000, .load, kernel, &f));
}

test "an address with no valid entry is a page fault" {
    const f = tables();
    try testing.expectEqual(Result.page_fault, walk(satpOf(&f), 0xffff_ffc0_0000_0000, .load, kernel, &f));
    try testing.expectEqual(Result.page_fault, walk(satpOf(&f), 0x4020_2000, .load, kernel, &f));
}

test "an entry outside memory is an access fault" {
    var f = tables();
    f.set(0, 3, pointer(0x1000));
    try testing.expectEqual(Result.access_fault, walk(satpOf(&f), 0xc000_0000, .load, kernel, &f));
}

test "the permission bits give page faults" {
    var f = tables();
    f.set(2, 1, leaf(0x9000_0000, pte_v | pte_r | pte_a));
    try testing.expectEqual(Result.page_fault, walk(satpOf(&f), 0x4020_1000, .store, kernel, &f));
    try testing.expectEqual(Result.page_fault, walk(satpOf(&f), 0x4020_1000, .fetch, kernel, &f));
    try testing.expect(walk(satpOf(&f), 0x4020_1000, .load, kernel, &f) == .pa);

    f.set(2, 1, leaf(0x9000_0000, pte_v | pte_r | pte_w | pte_a));
    try testing.expectEqual(Result.page_fault, walk(satpOf(&f), 0x4020_1000, .store, kernel, &f));

    f.set(2, 1, leaf(0x9000_0000, pte_v | pte_r | pte_w | pte_d));
    try testing.expectEqual(Result.page_fault, walk(satpOf(&f), 0x4020_1000, .load, kernel, &f));

    f.set(2, 1, leaf(0x9000_0000, pte_v | pte_w | pte_a | pte_d));
    try testing.expectEqual(Result.page_fault, walk(satpOf(&f), 0x4020_1000, .load, kernel, &f));
}

test "execute-only pages read only with mxr" {
    var f = tables();
    f.set(2, 1, leaf(0x9000_0000, pte_v | pte_x | pte_a));
    try testing.expectEqual(Result.page_fault, walk(satpOf(&f), 0x4020_1000, .load, kernel, &f));
    const mxr: Context = .{ .user = false, .sum = false, .mxr = true };
    try testing.expect(walk(satpOf(&f), 0x4020_1000, .load, mxr, &f) == .pa);
}

test "user pages follow sum, and user code needs the u bit" {
    var f = tables();
    f.set(2, 1, leaf(0x9000_0000, rwad | pte_x | pte_u));
    try testing.expectEqual(Result.page_fault, walk(satpOf(&f), 0x4020_1000, .load, kernel, &f));
    const sum: Context = .{ .user = false, .sum = true, .mxr = false };
    try testing.expect(walk(satpOf(&f), 0x4020_1000, .load, sum, &f) == .pa);
    try testing.expectEqual(Result.page_fault, walk(satpOf(&f), 0x4020_1000, .fetch, sum, &f));
    const user: Context = .{ .user = true, .sum = false, .mxr = false };
    try testing.expect(walk(satpOf(&f), 0x4020_1000, .fetch, user, &f) == .pa);
    try testing.expectEqual(Result.page_fault, walk(satpOf(&f), 0x8000_0000, .load, user, &f));
}

test "a misaligned superpage and the reserved bits are page faults" {
    var f = tables();
    f.set(0, 2, leaf(0x8020_0000, rwad));
    try testing.expectEqual(Result.page_fault, walk(satpOf(&f), 0x8000_0000, .load, kernel, &f));
    f.set(0, 2, leaf(0x8000_0000, rwad) | (1 << 54));
    try testing.expectEqual(Result.page_fault, walk(satpOf(&f), 0x8000_0000, .load, kernel, &f));
}

test "a pointer at the last level is a page fault" {
    var f = tables();
    f.set(2, 1, pointer(f.pageOf(0)));
    try testing.expectEqual(Result.page_fault, walk(satpOf(&f), 0x4020_1000, .load, kernel, &f));
}
