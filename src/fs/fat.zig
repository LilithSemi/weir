//! FAT12/16/32 driver: open and read a file by path off an ESP, with LFN
//! matching so paths like \EFI\BOOT\BOOTRISCV64.EFI resolve, and delete a
//! file. Exposes fs.Fs.

const std = @import("std");
const block = @import("../block/block.zig");
const fs = @import("fs.zig");

const Type = enum { fat12, fat16, fat32 };

// Sector counts are in 512-byte device blocks. mount() converts them from the
// logical sectors of the volume, so the reads need only one unit.
const State = struct {
    // mount() sets part before any read. block.Partition.dev is a non-null
    // pointer, so zero-init would store an invalid device pointer.
    part: block.Partition = undefined, // zippy:ignore unsafe_undefined
    bytes_per_sector: u32 = 0,
    sectors_per_cluster: u32 = 0,
    reserved: u32 = 0,
    num_fats: u32 = 0,
    fat_sectors: u32 = 0,
    first_data_sector: u32 = 0,
    first_fat_sector: u32 = 0,
    root_cluster: u32 = 0, // FAT32
    root_dir_sectors: u32 = 0, // FAT12/16
    root_dir_start: u32 = 0, // FAT12/16 first sector
    max_cluster: u32 = 0,
    kind: Type = .fat32,
};

var state: State = .{};
var sector_buf: [512]u8 = undefined;

// One-sector FAT cache: chain-walk touches consecutive entries sharing a sector,
// so caching the last one turns a per-cluster read into a hit. `fat_cache_rel`
// is the FAT-relative sector, 0xffffffff means invalid.
var fat_cache_buf: [512]u8 = undefined;
var fat_cache_rel: u32 = 0xffffffff;
// A delete changes the cached sector, then writes it to each FAT copy when the
// cache moves to a different sector.
var fat_dirty = false;
var fat_io_error = false;

fn readFatSector(s: *const State, rel: u32) ?*[512]u8 {
    if (fat_cache_rel != rel) {
        if (!flushFat(s)) return null;
        if (!s.part.readBlocks(s.first_fat_sector + rel, 1, &fat_cache_buf)) {
            fat_cache_rel = 0xffffffff;
            fat_io_error = true;
            return null;
        }
        fat_cache_rel = rel;
    }
    return &fat_cache_buf;
}

fn flushFat(s: *const State) bool {
    if (!fat_dirty) return true;
    fat_dirty = false;
    var copy: u32 = 0;
    while (copy < s.num_fats) : (copy += 1) {
        const lba = s.first_fat_sector + copy * s.fat_sectors + fat_cache_rel;
        if (!s.part.writeBlocks(lba, 1, &fat_cache_buf)) {
            fat_io_error = true;
            return false;
        }
    }
    return true;
}

fn dropCache() void {
    fat_cache_rel = 0xffffffff;
    fat_dirty = false;
    rr_valid = false;
}

fn clusterToSector(s: *const State, cluster: u32) u32 {
    return s.first_data_sector + (cluster - 2) * s.sectors_per_cluster;
}

fn eoc(s: *const State, cluster: u32) bool {
    return switch (s.kind) {
        .fat12 => cluster >= 0xff8,
        .fat16 => cluster >= 0xfff8,
        .fat32 => cluster >= 0x0ffffff8,
    };
}

/// Next cluster in a chain from the FAT.
fn nextCluster(s: *const State, cluster: u32) u32 {
    switch (s.kind) {
        .fat32 => {
            const off = cluster * 4;
            const buf = readFatSector(s, off / 512) orelse return 0x0fffffff;
            return std.mem.readInt(u32, buf[off % 512 ..][0..4], .little) & 0x0fffffff;
        },
        .fat16 => {
            const off = cluster * 2;
            const buf = readFatSector(s, off / 512) orelse return 0xffff;
            return std.mem.readInt(u16, buf[off % 512 ..][0..2], .little);
        },
        .fat12 => {
            const off = cluster + cluster / 2;
            const buf = readFatSector(s, off / 512) orelse return 0xfff;
            // A 12-bit entry can straddle a sector boundary. Read two bytes safely.
            const lo = buf[off % 512];
            const hi = if (off % 512 == 511) blk: {
                var nb: [512]u8 = undefined;
                if (!s.part.readBlocks(s.first_fat_sector + off / 512 + 1, 1, &nb)) {
                    fat_io_error = true;
                    return 0xfff;
                }
                break :blk nb[0];
            } else buf[off % 512 + 1];
            const v = @as(u16, lo) | (@as(u16, hi) << 8);
            return if (cluster & 1 == 0) v & 0xfff else v >> 4;
        },
    }
}

/// The number of 512-byte blocks in one logical sector, or null for a size that FAT does not permit.
fn blocksPerSector(bytes_per_sector: u32) ?u32 {
    return switch (bytes_per_sector) {
        512, 1024, 2048, 4096 => bytes_per_sector / 512,
        else => null,
    };
}

/// Mount the partition. Returns an Fs handle or null.
pub fn mount(part: block.Partition) ?fs.Fs {
    var bpb: [512]u8 = undefined;
    if (!part.readBlocks(0, 1, &bpb)) return null;

    var s = State{ .part = part };
    s.bytes_per_sector = std.mem.readInt(u16, bpb[11..13], .little);
    const scale = blocksPerSector(s.bytes_per_sector) orelse return null;
    s.sectors_per_cluster = @as(u32, bpb[13]) * scale;
    s.reserved = @as(u32, std.mem.readInt(u16, bpb[14..16], .little)) * scale;
    s.num_fats = bpb[16];
    const root_entries = std.mem.readInt(u16, bpb[17..19], .little);
    const total16 = std.mem.readInt(u16, bpb[19..21], .little);
    const fat16_size = std.mem.readInt(u16, bpb[22..24], .little);
    const total32 = std.mem.readInt(u32, bpb[32..36], .little);
    if (s.sectors_per_cluster == 0) return null;

    const fat_size = if (fat16_size != 0) fat16_size else std.mem.readInt(u32, bpb[36..40], .little);
    s.fat_sectors = std.math.mul(u32, fat_size, scale) catch return null;
    const total = std.math.mul(u32, if (total16 != 0) total16 else total32, scale) catch return null;
    s.root_dir_sectors = std.mem.alignForward(u32, @as(u32, root_entries) * 32, s.bytes_per_sector) / 512;
    s.first_fat_sector = s.reserved;
    s.root_dir_start = std.math.add(u32, s.reserved, std.math.mul(u32, s.num_fats, s.fat_sectors) catch return null) catch return null;
    s.first_data_sector = std.math.add(u32, s.root_dir_start, s.root_dir_sectors) catch return null;
    s.root_cluster = std.mem.readInt(u32, bpb[44..48], .little);

    const data_sectors = std.math.sub(u32, total, s.first_data_sector) catch return null;
    const clusters = data_sectors / s.sectors_per_cluster;
    // A zero 16-bit FAT size means FAT32 (it uses the 32-bit field). This is
    // reliable even for small volumes that the cluster-count rule would misjudge.
    s.kind = if (fat16_size == 0) .fat32 else if (clusters < 4085) .fat12 else .fat16;
    s.max_cluster = clusters + 1;

    state = s;
    fat_cache_rel = 0xffffffff; // invalidate for the new volume
    fat_dirty = false;
    rr_valid = false;
    return .{ .ctx = &state, .read_file = &readFileImpl };
}

fn upper(c: u8) u8 {
    return if (c >= 'a' and c <= 'z') c - 32 else c;
}

fn ieq(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (upper(x) != upper(y)) return false;
    return true;
}

/// Build "NAME.EXT" (uppercased, trimmed) from an 8.3 entry.
fn shortName(raw: []const u8, out: []u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < 8 and raw[i] != ' ') : (i += 1) {
        out[n] = upper(raw[i]);
        n += 1;
    }
    if (raw[8] != ' ') {
        out[n] = '.';
        n += 1;
        i = 8;
        while (i < 11 and raw[i] != ' ') : (i += 1) {
            out[n] = upper(raw[i]);
            n += 1;
        }
    }
    return n;
}

const Entry = struct { cluster: u32, size: u32, is_dir: bool };

// Directory location: fixed FAT12/16 root region, or a cluster chain.
const Dir = union(enum) { root16, chain: u32 };

/// The place of one 32-byte directory entry.
const Slot = struct { lba: u32, offset: u16 };

/// The LFN entries of a file, then its short entry. 20 LFN entries hold the
/// longest name.
const Slots = struct {
    items: [21]Slot = undefined,
    len: usize = 0,

    /// The last item stays free for the short entry.
    fn add(slots: *Slots, slot: Slot) void {
        if (slots.len + 1 >= slots.items.len) return;
        slots.items[slots.len] = slot;
        slots.len += 1;
    }
};

/// Scan a directory for `name` (case-insensitive, matches LFN or short name).
/// With `slots`, also give the places of the entries of the file.
fn findInDir(s: *State, dir: Dir, name: []const u8, slots: ?*Slots) ?Entry {
    var lfn: [260]u8 = undefined; // reconstructed long name (ASCII subset)
    var lfn_len: usize = 0;
    var have_lfn = false;
    var run: Slots = .{};

    var cluster: u32 = switch (dir) {
        .root16 => 0,
        .chain => |c| c,
    };
    var sector_in_root: u32 = 0;

    while (true) {
        var sector: u32 = 0;
        var sectors_this: u32 = 0;
        switch (dir) {
            .root16 => {
                if (sector_in_root >= s.root_dir_sectors) return null;
                sector = s.root_dir_start + sector_in_root;
                sectors_this = 1;
            },
            .chain => {
                if (eoc(s, cluster) or cluster < 2) return null;
                sector = clusterToSector(s, cluster);
                sectors_this = s.sectors_per_cluster;
            },
        }

        var ss: u32 = 0;
        while (ss < sectors_this) : (ss += 1) {
            if (!s.part.readBlocks(sector + ss, 1, &sector_buf)) return null;
            var e: usize = 0;
            while (e < 512) : (e += 32) {
                const ent = sector_buf[e .. e + 32];
                const slot: Slot = .{ .lba = sector + ss, .offset = @intCast(e) };
                if (ent[0] == 0x00) return null; // end of directory
                if (ent[0] == 0xe5) {
                    have_lfn = false;
                    continue;
                }
                const attr = ent[11];
                if (attr == 0x0f) {
                    // LFN fragment: 13 UTF-16 chars at fixed offsets, reversed order.
                    const seq = ent[0] & 0x1f;
                    // Sequence 0 is not valid. The entry is an orphan.
                    if (seq == 0) {
                        have_lfn = false;
                        continue;
                    }
                    if (ent[0] & 0x40 != 0 or !have_lfn) {
                        run.len = 0;
                        lfn_len = 0;
                    }
                    run.add(slot);
                    const pos = [13]usize{ 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30 };
                    var tmp: [13]u8 = undefined;
                    var tn: usize = 0;
                    for (pos) |p| {
                        const ch = @as(u16, ent[p]) | (@as(u16, ent[p + 1]) << 8);
                        if (ch == 0 or ch == 0xffff) break;
                        tmp[tn] = if (ch < 0x80) @intCast(ch) else '?';
                        tn += 1;
                    }
                    const base = (seq - 1) * 13;
                    if (base + tn <= lfn.len) {
                        @memcpy(lfn[base .. base + tn], tmp[0..tn]);
                        // The last fragment (first on disk) carries the length.
                        if (ent[0] & 0x40 != 0) lfn_len = base + tn;
                    }
                    have_lfn = true;
                    continue;
                }
                if (attr & 0x08 != 0) { // volume label
                    have_lfn = false;
                    continue;
                }

                const cl = (@as(u32, std.mem.readInt(u16, ent[20..22], .little)) << 16) |
                    std.mem.readInt(u16, ent[26..28], .little);
                const entry = Entry{
                    .cluster = cl,
                    .size = std.mem.readInt(u32, ent[28..32], .little),
                    .is_dir = attr & 0x10 != 0,
                };

                var sn: [13]u8 = undefined;
                const snl = shortName(ent[0..11], &sn);
                if ((have_lfn and ieq(lfn[0..lfn_len], name)) or ieq(sn[0..snl], name)) {
                    if (slots) |out| {
                        if (!have_lfn) run.len = 0;
                        run.items[run.len] = slot;
                        run.len += 1;
                        out.* = run;
                    }
                    return entry;
                }
                have_lfn = false;
            }
        }

        switch (dir) {
            .root16 => sector_in_root += 1,
            .chain => cluster = nextCluster(s, cluster),
        }
    }
}

// --- Primitives for the Simple File System / File protocols -----------------

/// Directory location: FAT12/16 fixed root, or a cluster chain.
pub const Loc = struct { root16: bool, cluster: u32 };

pub const DirEnt = struct {
    name: [256]u16 = @splat(0), // UTF-16, null-terminated
    name_units: usize = 0, // including the null
    cluster: u32 = 0,
    size: u32 = 0,
    is_dir: bool = false,
};

pub fn rootLoc() Loc {
    return if (state.kind == .fat32)
        .{ .root16 = false, .cluster = state.root_cluster }
    else
        .{ .root16 = true, .cluster = 0 };
}

/// Scan a directory. With `want_name`, find that entry. Otherwise return the
/// `want_index`-th real entry. Fills `out` with a UTF-16 name from LFN entries
/// (or the 8.3 short name). Returns false at end.
fn scan(s: *State, loc: Loc, want_index: ?usize, want_name: ?[]const u8, out: *DirEnt) bool {
    var lfn: [256]u16 = undefined;
    var lfn_units: usize = 0;
    var have_lfn = false;
    var seen: usize = 0;

    var cluster = loc.cluster;
    var root_sector: u32 = 0;
    while (true) {
        var sector: u32 = 0;
        var sectors_this: u32 = 0;
        if (loc.root16) {
            if (root_sector >= s.root_dir_sectors) return false;
            sector = s.root_dir_start + root_sector;
            sectors_this = 1;
        } else {
            if (eoc(s, cluster) or cluster < 2) return false;
            sector = clusterToSector(s, cluster);
            sectors_this = s.sectors_per_cluster;
        }

        var ss: u32 = 0;
        while (ss < sectors_this) : (ss += 1) {
            if (!s.part.readBlocks(sector + ss, 1, &sector_buf)) return false;
            var e: usize = 0;
            while (e < 512) : (e += 32) {
                const ent = sector_buf[e .. e + 32];
                if (ent[0] == 0x00) return false;
                if (ent[0] == 0xe5) {
                    have_lfn = false;
                    continue;
                }
                const attr = ent[11];
                if (attr == 0x0f) {
                    const seq = ent[0] & 0x1f;
                    if (seq == 0) {
                        have_lfn = false;
                        continue;
                    }
                    const pos = [13]usize{ 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30 };
                    const base = (seq - 1) * 13;
                    if (ent[0] & 0x40 != 0 or !have_lfn) lfn_units = 0;
                    var k: usize = 0;
                    for (pos) |p| {
                        const ch = @as(u16, ent[p]) | (@as(u16, ent[p + 1]) << 8);
                        if (base + k < lfn.len) lfn[base + k] = ch;
                        if (ch == 0) {
                            if (base + k < lfn.len) lfn_units = base + k + 1;
                        }
                        k += 1;
                    }
                    // A name that fills the last entry has no null on the disk.
                    if (ent[0] & 0x40 != 0 and lfn_units == 0 and base + 13 < lfn.len) {
                        lfn[base + 13] = 0;
                        lfn_units = base + 14;
                    }
                    have_lfn = true;
                    continue;
                }
                if (attr & 0x08 != 0) {
                    have_lfn = false;
                    continue;
                }
                if (ent[0] == '.') { // skip "." and ".."
                    have_lfn = false;
                    continue;
                }

                // A real entry. Build its UTF-16 name.
                out.cluster = (@as(u32, std.mem.readInt(u16, ent[20..22], .little)) << 16) |
                    std.mem.readInt(u16, ent[26..28], .little);
                out.size = std.mem.readInt(u32, ent[28..32], .little);
                out.is_dir = attr & 0x10 != 0;
                if (have_lfn and lfn_units > 0) {
                    @memcpy(out.name[0..lfn_units], lfn[0..lfn_units]);
                    out.name_units = lfn_units;
                } else {
                    var sn: [13]u8 = undefined;
                    const snl = shortName(ent[0..11], &sn);
                    var i: usize = 0;
                    while (i < snl) : (i += 1) out.name[i] = sn[i];
                    out.name[snl] = 0;
                    out.name_units = snl + 1;
                }
                have_lfn = false;

                if (want_name) |wn| {
                    if (nameMatches(out.name[0..out.name_units], wn)) return true;
                } else if (want_index) |wi| {
                    if (seen == wi) return true;
                    seen += 1;
                }
            }
        }
        if (loc.root16) root_sector += 1 else cluster = nextCluster(s, cluster);
    }
}

fn nameMatches(name_u16: []const u16, want: []const u8) bool {
    var i: usize = 0;
    while (i < want.len) : (i += 1) {
        if (i + 1 >= name_u16.len) return false;
        const c: u16 = if (name_u16[i] < 0x80) name_u16[i] else '?';
        if (upper(@intCast(c & 0x7f)) != upper(want[i])) return false;
    }
    return i + 1 <= name_u16.len and name_u16[i] == 0;
}

/// Resolve a single path component within `loc`.
pub fn lookupComponent(loc: Loc, name: []const u8, out: *DirEnt) bool {
    return scan(&state, loc, null, name, out);
}

/// Return the `index`-th entry of a directory (for enumeration).
pub fn enumerate(loc: Loc, index: usize, out: *DirEnt) bool {
    return scan(&state, loc, index, null, out);
}

/// Read up to `buf.len` bytes of a file starting at `offset`. Returns bytes read.
// Sequential-read resume cache. Large files (kernel, large initrd) are read via
// readRegion with advancing offsets. Without this cache each call re-walks the
// chain from the start, O(n^2) over the file. Remember where the last read ended
// so a continuing read resumes from its cluster.
var rr_valid = false;
var rr_start: u32 = 0;
var rr_offset: u64 = 0;
var rr_cluster: u32 = 0;

const SectorRun = struct {
    lba: u32,
    blocks: u32,
    last_cluster: u32,
    end_in_cluster: u64,
};

/// Extend an aligned sector read across physically adjacent FAT clusters. A
/// FAT chain often describes a long contiguous file extent; reading each FAT
/// cluster separately would turn a multi-block DMA read into one command per
/// cluster when the filesystem uses one-sector clusters.
fn contiguousSectorRun(
    s: *const State,
    cluster: u32,
    in_cluster: u64,
    max_blocks: u32,
) SectorRun {
    const first_index: u32 = @intCast(in_cluster / 512);
    const lba = clusterToSector(s, cluster) + first_index;
    var current = cluster;
    var index = first_index;
    var blocks: u32 = 0;
    var remaining = max_blocks;
    var end_in_cluster = in_cluster;

    while (remaining > 0) {
        const available = s.sectors_per_cluster - index;
        const take = @min(available, remaining);
        blocks += take;
        remaining -= take;
        end_in_cluster = @as(u64, index + take) * 512;
        if (remaining == 0 or take < available) break;

        const next = nextCluster(s, current);
        if (next < 2 or eoc(s, next)) break;
        if (clusterToSector(s, next) != lba + blocks) break;

        current = next;
        index = 0;
        end_in_cluster = 0;
    }

    return .{
        .lba = lba,
        .blocks = blocks,
        .last_cluster = current,
        .end_in_cluster = end_in_cluster,
    };
}

const RegionRead = struct {
    bytes: usize,
    io_error: bool = false,
};

fn readRegionImpl(start_cluster: u32, size: u32, offset: u64, buf: []u8) RegionRead {
    const s = &state;
    if (offset >= size) return .{ .bytes = 0 };
    const cluster_bytes: u64 = @as(u64, s.sectors_per_cluster) * 512;

    // Resume if this read continues the last one. Otherwise walk to the offset.
    var cluster: u32 = 0;
    if (rr_valid and rr_start == start_cluster and rr_offset == offset and offset != 0) {
        cluster = rr_cluster;
    } else {
        cluster = start_cluster;
        var skip = offset;
        while (skip >= cluster_bytes) : (skip -= cluster_bytes) {
            if (eoc(s, cluster) or cluster < 2) return .{ .bytes = 0 };
            cluster = nextCluster(s, cluster);
        }
    }

    var produced: usize = 0;
    var pos = offset;
    while (produced < buf.len and pos < size) {
        if (eoc(s, cluster) or cluster < 2) break;
        var in_cluster = pos % cluster_bytes;
        while (in_cluster < cluster_bytes and produced < buf.len and pos < size) {
            const remaining = @min(@as(u64, buf.len - produced), size - pos);
            const want = @min(cluster_bytes - in_cluster, remaining);
            if (in_cluster % 512 == 0 and want >= 512) {
                // Continue through adjacent clusters too. The block driver
                // chunks this request at its verified ADMA limit.
                const max_blocks: u32 = @intCast(remaining / 512);
                const run = contiguousSectorRun(s, cluster, in_cluster, max_blocks);
                const nbytes = run.blocks * 512;
                if (!s.part.readBlocks(run.lba, run.blocks, buf[produced..][0..nbytes])) {
                    rr_valid = false;
                    return .{ .bytes = produced, .io_error = true };
                }
                produced += nbytes;
                pos += nbytes;
                cluster = run.last_cluster;
                in_cluster = run.end_in_cluster;
            } else {
                // Unaligned head/tail: bounce one sector.
                const sec_idx: u32 = @intCast(in_cluster / 512);
                if (!s.part.readBlocks(clusterToSector(s, cluster) + sec_idx, 1, &sector_buf)) {
                    rr_valid = false;
                    return .{ .bytes = produced, .io_error = true };
                }
                const sec_off: usize = @intCast(in_cluster % 512);
                const avail = @min(@as(u64, 512 - sec_off), want);
                const n: usize = @intCast(avail);
                @memcpy(buf[produced..][0..n], sector_buf[sec_off..][0..n]);
                produced += @intCast(avail);
                pos += avail;
                in_cluster += avail;
            }
        }
        // Advance only when the cluster is fully consumed, so a mid-cluster stop
        // leaves `cluster` pointing at the next byte to read.
        if (in_cluster >= cluster_bytes) cluster = nextCluster(s, cluster);
    }

    rr_valid = true;
    rr_start = start_cluster;
    rr_offset = pos;
    rr_cluster = cluster;
    return .{ .bytes = produced };
}

pub fn readRegion(start_cluster: u32, size: u32, offset: u64, buf: []u8) usize {
    return readRegionImpl(start_cluster, size, offset, buf).bytes;
}

/// Resolve `path` to a regular file's directory entry on the mounted volume, or
/// null if a component is missing or the final component is a directory.
fn resolve(s: *State, path: []const u8, slots: ?*Slots) ?Entry {
    var dir: Dir = if (s.kind == .fat32) .{ .chain = s.root_cluster } else .root16;
    var it = std.mem.tokenizeAny(u8, path, "/\\");
    var entry: ?Entry = null;
    while (it.next()) |comp| {
        const found = findInDir(s, dir, comp, slots) orelse return null;
        if (it.peek() != null) {
            if (!found.is_dir) return null;
            dir = .{ .chain = found.cluster };
        } else {
            if (found.is_dir) return null;
            entry = found;
        }
    }
    return entry;
}

fn readFileImpl(ctx: *anyopaque, path: []const u8, buf: []u8) ?usize {
    const s: *State = @ptrCast(@alignCast(ctx));
    const f = resolve(s, path, null) orelse return null;
    if (f.size > buf.len) return null;

    const result = readRegionImpl(f.cluster, f.size, 0, buf);
    if (result.io_error) return null;
    // Match readChain for a malformed short FAT chain: return existing bytes.
    // Callers can detect truncation by comparing this count with fileSize().
    return result.bytes;
}

/// File size in bytes of `path` on the mounted volume, or null if absent. The
/// boot-services LoadImage sizes its read buffer with this.
pub fn fileSize(path: []const u8) ?u32 {
    return (resolve(&state, path, null) orelse return null).size;
}

/// Read the whole file at `path` on the mounted volume into `buf`. Same contract
/// as the Fs read_file hook, for callers that hold no Fs handle.
pub fn readFile(path: []const u8, buf: []u8) ?usize {
    return readFileImpl(&state, path, buf);
}

/// Read the first `buf.len` bytes of the file at `path` on the mounted volume,
/// or the whole file when it is shorter. Returns the bytes read, or null when
/// the file is not there or the read fails.
pub fn readHead(path: []const u8, buf: []u8) ?usize {
    const f = resolve(&state, path, null) orelse return null;
    const result = readRegionImpl(f.cluster, f.size, 0, buf);
    if (result.io_error) return null;
    return result.bytes;
}

/// Delete the file at `path` on the mounted volume. Weir frees its directory
/// entries first, then its clusters in each FAT copy, so a power loss can lose
/// clusters but not link them to two files. False when the device cannot
/// write, the file is not there or a write fails.
pub fn deleteFile(path: []const u8) bool {
    const s = &state;
    if (!s.part.writable()) return false;
    var slots: Slots = .{};
    const f = resolve(s, path, &slots) orelse return false;
    defer dropCache();
    fat_io_error = false;
    for (slots.items[0..slots.len]) |slot| {
        if (!s.part.readBlocks(slot.lba, 1, &sector_buf)) return false;
        sector_buf[slot.offset] = 0xe5;
        if (!s.part.writeBlocks(slot.lba, 1, &sector_buf)) return false;
    }
    return freeChain(s, f.cluster);
}

fn freeChain(s: *State, first: u32) bool {
    var cluster = first;
    var count: u32 = 0;
    while (cluster >= 2 and cluster <= s.max_cluster and count < s.max_cluster) : (count += 1) {
        const next = nextCluster(s, cluster);
        if (!putFat(s, cluster, 0)) return false;
        cluster = next;
    }
    return flushFat(s) and !fat_io_error;
}

/// Set the FAT entry of `cluster` in the cached sector. The high 4 bits of a
/// FAT32 entry stay.
fn putFat(s: *State, cluster: u32, value: u32) bool {
    var bytes: [4]u8 = undefined;
    var keep: [4]u8 = @splat(0);
    var offset: u32 = 0;
    var len: usize = 2;
    switch (s.kind) {
        .fat32 => {
            offset = cluster * 4;
            len = 4;
            std.mem.writeInt(u32, &bytes, value & 0x0fffffff, .little);
            keep[3] = 0xf0;
        },
        .fat16 => {
            offset = cluster * 2;
            std.mem.writeInt(u16, bytes[0..2], @truncate(value), .little);
        },
        .fat12 => {
            offset = cluster + cluster / 2;
            const v: u16 = @truncate(value & 0xfff);
            const odd = cluster & 1 != 0;
            std.mem.writeInt(u16, bytes[0..2], if (odd) v << 4 else v, .little);
            keep[0] = if (odd) 0x0f else 0x00;
            keep[1] = if (odd) 0x00 else 0xf0;
        },
    }
    for (bytes[0..len], keep[0..len], 0..) |bits, mask, i| {
        const at = offset + @as(u32, @intCast(i));
        const buf = readFatSector(s, at / 512) orelse return false;
        buf[at % 512] = (buf[at % 512] & mask) | bits;
        fat_dirty = true;
    }
    return true;
}
