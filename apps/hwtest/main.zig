//! The River board test. It takes the settings from the profile, \hwtest.zon
//! and the load options, runs the tests, prints one line for each and gives
//! the result record to Weir.

const std = @import("std");
const uefi = @import("uefi");
const abi = @import("hwtest_abi");
const fdt = @import("fdt");
const config = @import("config.zig");
const memory = @import("memory.zig");
const memtest = @import("memtest.zig");
const report = @import("report.zig");
const sd = @import("sd.zig");

pub const std_options = uefi.std_options;
pub const panic = uefi.panic;

const efi = std.os.uefi;
const BootServices = efi.tables.BootServices;
const record = abi.record;

/// The layout of `efi.protocol.ShellParameters`, with file handles that can be null.
const ShellParameters = extern struct {
    argv: [*]const [*:0]const u16,
    argc: usize,
    stdin: ?efi.FileHandle,
    stdout: ?efi.FileHandle,
    stderr: ?efi.FileHandle,

    pub const guid align(8) = efi.protocol.ShellParameters.guid;
};

const device_tree_guid = efi.Guid{
    .time_low = 0xb1b621d5,
    .time_mid = 0xf19c,
    .time_high_and_version = 0x41a5,
    .clock_seq_high_and_reserved = 0x83,
    .clock_seq_low = 0x0b,
    .node = .{ 0xd9, 0x15, 0x2c, 0x69, 0xaa, 0xe0 },
};
const fdt_max = 1 << 20;
const file_max = 16 * 1024;
const max_words = 32;

pub fn main() efi.Status {
    const out = uefi.init();
    const bs = efi.system_table.boot_services orelse return .aborted;
    const proto = (bs.locateProtocol(abi.Protocol, null) catch null) orelse {
        out.writeAll("[hwtest] this firmware has no hwtest protocol\n") catch {};
        return .unsupported;
    };
    var arena_state: std.heap.ArenaAllocator = .init(efi.pool_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const board = readBoard();
    var rec: record.Record = .{ .part_id = board.part_id, .serial = board.serial };
    var words: [max_words][]const u8 = undefined;
    var flag_tests: [config.max_tests]config.Test = undefined;
    const flags = config.parseFlags(loadArgs(bs, arena, &words), &flag_tests) catch {
        out.writeAll("[hwtest] config fail (bad flag)\n") catch {};
        return setupFail(out, proto, &rec, null);
    };
    var problem: config.Problem = .{};
    const cfg = config.load(arena, readConfigFile(bs, arena), flags, &problem) catch {
        out.print("[hwtest] config fail (\\hwtest.zon line {d}: {s})\n", .{ problem.line, problem.msg }) catch {};
        return setupFail(out, proto, &rec, problem.profile);
    };
    rec.profile = @backingInt(cfg.profile);
    rec.seed = cfg.seed;
    report.header(out, cfg.profile, cfg.seed, rec.part_id) catch {};

    var map: memory.Map = memory.conventional(bs) catch .{};
    const evict_pages = memory.evictBuffer(bs) catch {
        out.writeAll("[hwtest] config fail (no memory for the evict buffer)\n") catch {};
        return setupFail(out, proto, &rec, cfg.profile);
    };
    defer bs.freePages(evict_pages) catch {};
    const evict = memory.evictWords(evict_pages);
    var ctx: sd.Ctx = .{ .out = out, .bs = bs, .proto = proto, .cfg = &cfg, .map = &map, .timebase = board.timebase };
    const uses_sd = for (cfg.tests) |t| {
        if (t != .memtest) break true;
    } else false;
    if (uses_sd) sd.identify(&ctx);

    const slots = rec.slots[0..cfg.tests.len];
    for (cfg.tests, slots) |t, *slot| slot.* = .{ .id = @backingInt(t), .result = @backingInt(record.Result.skip) };
    var loop: u32 = 1;
    run: while (true) : (loop += 1) {
        const at: report.Loop = .{ .n = loop, .total = cfg.loops };
        for (cfg.tests, slots) |t, *slot| {
            const result = switch (t) {
                .memtest => runMemtest(out, bs, &map, evict, &cfg, slot, at),
                .sd_dma => sd.dmaRace(&ctx, slot, at),
                .sd_scratch => sd.scratch(&ctx, slot, at),
                .sd_hash => sd.hash(&ctx, slot, at),
            };
            if (slot.loops == 0 or result == .fail) slot.result = @backingInt(result);
            slot.loops +|= 1;
            if (result == .fail and cfg.fail_fast) break :run;
        }
        if (cfg.loops != 0 and loop >= cfg.loops) break;
        if (cfg.loops == 0 and keyPressed()) break;
    }
    if (cfg.net_target.len > 0) out.writeAll("[hwtest] net: skipped (part 2)\n") catch {};

    rec.test_count = @intCast(cfg.tests.len);
    for (slots) |s| {
        if (s.result == @backingInt(record.Result.fail)) rec.failed += 1;
    }
    return finish(out, proto, &rec, cfg.profile == .production);
}

/// `profile` is null when no setting gave one.
fn setupFail(out: *std.Io.Writer, proto: *const abi.Protocol, rec: *record.Record, profile: ?config.Profile) efi.Status {
    rec.test_count = 1;
    rec.failed = 1;
    rec.slots[0].result = @backingInt(record.Result.fail);
    return finish(out, proto, rec, config.setupWait(profile));
}

fn finish(out: *std.Io.Writer, proto: *const abi.Protocol, rec: *record.Record, wait: bool) efi.Status {
    rec.result = @backingInt(if (rec.failed == 0) record.Result.pass else record.Result.fail);
    rec.seal();
    if (proto.publish(rec, @intFromBool(wait)) != .success) out.writeAll("[hwtest] weir did not take the record\n") catch {};
    rec.resultLine(out) catch {};
    return if (rec.failed == 0) .success else .aborted;
}

fn runMemtest(
    out: *std.Io.Writer,
    bs: *BootServices,
    map: *const memory.Map,
    evict: []const volatile u64,
    cfg: *const config.Config,
    slot: *record.Slot,
    at: report.Loop,
) record.Result {
    const pages_per_mib = 256;
    const depth: memtest.Depth = if (cfg.short) .short else .full;
    const o = memory.memtestAll(bs, map, evict, depth, cfg.seed, @as(u64, cfg.memtest_mib) * pages_per_mib);
    const mib = o.covered_pages / pages_per_mib;
    if (at.n == 1) report.memtestCover(out, mib, (map.total_pages -| o.covered_pages) / pages_per_mib) catch {};
    const s = &o.stats;
    if (slot.errors == 0 and s.first_len > 0) slot.first = s.first[0];
    slot.errors +|= std.math.lossyCast(u32, s.errors);
    slot.lane0 +|= std.math.lossyCast(u32, s.lanes[0]);
    slot.lane1 +|= std.math.lossyCast(u32, s.lanes[1]);
    slot.mask |= s.mask;
    slot.data = std.math.lossyCast(u32, mib);
    const result: record.Result = if (o.covered_pages == 0 or s.errors > cfg.memtest_max_errors) .fail else .pass;
    report.memtestLine(out, at, result, mib, s) catch {};
    return result;
}

fn keyPressed() bool {
    const con_in = efi.system_table.con_in orelse return false;
    _ = con_in.readKeyStroke() catch return false;
    return true;
}

const Board = struct { timebase: u64 = 0, part_id: u64 = 0, serial: [16]u8 = @splat(0) };

/// The timebase and the serial number from the device tree.
fn readBoard() Board {
    const st = efi.system_table;
    for (st.configuration_table[0..st.number_of_table_entries]) |entry| {
        if (!entry.vendor_guid.eql(device_tree_guid)) continue;
        const ptr: [*]const u8 = @ptrCast(entry.vendor_table);
        const total = std.mem.readInt(u32, ptr[4..8], .big);
        var isa: [256]u8 = undefined;
        const f = fdt.read(ptr[0..@min(total, fdt_max)], &isa);
        var b: Board = .{ .timebase = f.timebase_hz, .part_id = std.fmt.parseInt(u64, f.serial, 0) catch 0 };
        const n = @min(f.serial.len, b.serial.len);
        @memcpy(b.serial[0..n], f.serial[0..n]);
        return b;
    }
    return .{};
}

fn ascii(arena: std.mem.Allocator, text: []const u16) []const u8 {
    const buf = arena.alloc(u8, text.len) catch return "";
    for (text, buf) |c, *o| o.* = if (c < 0x80) @intCast(c) else '?';
    return buf;
}

/// The flags from the shell argv, or else from the load options.
fn loadArgs(bs: *BootServices, arena: std.mem.Allocator, words: *[max_words][]const u8) []const []const u8 {
    if (bs.handleProtocol(ShellParameters, efi.handle) catch null) |p| {
        var n: usize = 0;
        if (p.argc > 1) {
            for (p.argv[1..p.argc]) |arg| {
                if (n == words.len) break;
                words[n] = ascii(arena, std.mem.span(arg));
                n += 1;
            }
        }
        return words[0..n];
    }
    const li = (bs.handleProtocol(efi.protocol.LoadedImage, efi.handle) catch null) orelse return &.{};
    const raw = li.load_options orelse return &.{};
    const units: [*]const u16 = @ptrCast(@alignCast(raw));
    const text = std.mem.sliceTo(units[0 .. li.load_options_size / 2], 0);
    return config.optionWords(ascii(arena, text), words);
}

/// \hwtest.zon on the volume that hwtest started from, or null when it is not there.
fn readConfigFile(bs: *BootServices, arena: std.mem.Allocator) ?[:0]const u8 {
    const li = (bs.handleProtocol(efi.protocol.LoadedImage, efi.handle) catch null) orelse return null;
    const dev = li.device_handle orelse return null;
    const fs = (bs.handleProtocol(efi.protocol.SimpleFileSystem, dev) catch null) orelse return null;
    const root = fs.openVolume() catch return null;
    defer root.close() catch {};
    const f = root.open(std.unicode.utf8ToUtf16LeStringLiteral("\\hwtest.zon"), .read, .{}) catch return null;
    defer f.close() catch {};
    const buf = arena.alloc(u8, file_max + 1) catch return null;
    var n: usize = 0;
    while (n < file_max) {
        const got = f.read(buf[n..file_max]) catch return null;
        if (got == 0) break;
        n += got;
    }
    buf[n] = 0;
    return buf[0..n :0];
}
