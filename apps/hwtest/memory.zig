//! The conventional memory of the UEFI map, taken in pieces with AllocatePages.

const std = @import("std");
const efi = std.os.uefi;
const memtest = @import("memtest.zig");

const BootServices = efi.tables.BootServices;
const page = 4096;
/// 2 MiB, the largest piece that memtest takes at a time.
pub const piece_pages = 512;
pub const max_ranges = 64;
/// 64 KiB, twice the 32 KiB direct-mapped D-cache of River.
pub const evict_pages = 16;
/// The SD DMA reaches only memory below 4 GiB. AllocateMaxAddress needs a page
/// aligned address, so the last page below 4 GiB is not used.
const low_end = 0xffff_f000;

pub const Range = struct { start: u64, pages: u64 };

pub const Map = struct {
    ranges: [max_ranges]Range = undefined,
    len: usize = 0,
    /// The pages of every RAM type in the map.
    total_pages: u64 = 0,
};

/// A copy of the conventional ranges. The map changes on each allocation.
pub fn conventional(bs: *BootServices) !Map {
    const info = try bs.getMemoryMapInfo();
    const buf = try bs.allocatePool(.loader_data, (info.len + 8) * info.descriptor_size);
    defer bs.freePool(buf.ptr) catch {};
    const slice = try bs.getMemoryMap(buf);
    var map: Map = .{};
    var it = slice.iterator();
    while (it.next()) |d| {
        switch (d.type) {
            .memory_mapped_io, .memory_mapped_io_port_space => continue,
            else => {},
        }
        map.total_pages += d.number_of_pages;
        if (d.type != .conventional_memory or map.len == max_ranges) continue;
        map.ranges[map.len] = .{ .start = d.physical_start, .pages = d.number_of_pages };
        map.len += 1;
    }
    return map;
}

pub fn evictBuffer(bs: *BootServices) ![]align(4096) efi.Page {
    return bs.allocatePages(.any, .loader_data, evict_pages);
}

pub fn evictWords(pages: []align(4096) efi.Page) []const volatile u64 {
    const words: [*]const volatile u64 = @ptrCast(pages.ptr);
    return words[0 .. pages.len * page / 8];
}

/// `pages` pages that end below 4 GiB.
pub fn lowPages(bs: *BootServices, pages: usize) ![]align(4096) efi.Page {
    return bs.allocatePages(.{ .max_address = @ptrFromInt(low_end) }, .loader_data, pages);
}

/// The pages of `r` that are below `low_end`.
fn lowPart(r: Range) u64 {
    if (r.start >= low_end) return 0;
    return @min(r.pages, (low_end - r.start) / page);
}

pub const Outcome = struct { stats: memtest.Stats = .{}, covered_pages: u64 = 0 };

/// Runs memtest on each piece of the ranges that AllocatePages gives at its
/// own address. A piece that is taken is left out. `cap_pages` 0 has no cap.
pub fn memtestAll(bs: *BootServices, map: *const Map, evict: []const volatile u64, depth: memtest.Depth, seed: u64, cap_pages: u64) Outcome {
    var o: Outcome = .{};
    for (map.ranges[0..map.len]) |r| {
        var at: u64 = 0;
        while (at < r.pages) {
            if (cap_pages != 0 and o.covered_pages >= cap_pages) return o;
            const n: u64 = @min(piece_pages, r.pages - at);
            const addr = r.start + at * page;
            at += n;
            const pages = bs.allocatePages(.{ .address = @ptrFromInt(addr) }, .loader_data, n) catch continue;
            defer bs.freePages(pages) catch {};
            const region: memtest.Region = .{ .words = @ptrCast(pages.ptr), .count = n * page / 8, .evict = evict };
            memtest.run(region, depth, seed ^ addr, &o.stats);
            o.covered_pages += n;
        }
    }
    return o;
}

/// `pages` pages at the place k/n of the conventional memory below 4 GiB, or
/// any pages below 4 GiB when that place is taken.
pub fn spreadPages(bs: *BootServices, map: *const Map, k: usize, n: usize, pages: usize) ![]align(4096) efi.Page {
    var conv: u64 = 0;
    for (map.ranges[0..map.len]) |r| conv += lowPart(r);
    var skip = conv * k / n;
    for (map.ranges[0..map.len]) |r| {
        const low = lowPart(r);
        if (skip >= low) {
            skip -= low;
            continue;
        }
        if (low >= pages) {
            const at = @min(skip, low - pages);
            if (bs.allocatePages(.{ .address = @ptrFromInt(r.start + at * page) }, .loader_data, pages)) |p| return p else |_| {}
        }
        break;
    }
    return lowPages(bs, pages);
}
