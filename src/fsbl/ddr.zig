//! Memory bring-up for the first-stage boot loader. The log prefix names the
//! memory type from the controller's compatible ids. A Harbor SDR controller
//! has no calibration, so the boot loader only checks the array.
//!
//! The Harbor DDR3 controller runs the JEDEC power-up and initialisation
//! sequence in hardware. How it calibrates depends on the build:
//!
//!   - Hardware calibration (train=hw). The controller calibrates itself and
//!     holds the first bus access until it is done. With a `harbor,ddr3-status`
//!     node, the boot loader waits for cal_done before that access and halts
//!     when calibration fails.
//!
//!   - Training window. The tree gives `harbor,training-base`. The controller
//!     can wait for firmware before it trains, so `ddr3_window.zig` starts the
//!     hardware sequence and reads the result before the first DRAM access.
//!
//! In every mode the array is verified with `memtest`, which writes and reads
//! back known patterns. `init` returns true only when the array is good,
//! because the boot loader must not run code from an unverified DRAM.

const std = @import("std");
const cfg = @import("config.zig");
const ddr3_window = @import("ddr3_window.zig");
const spd_info = @import("spd_info.zig");
const ddr3_status = @import("ddr3_status.zig");

// A controller that waits for firmware holds every DRAM access until it
// trains, so the state of the boot loader must be in SRAM.
comptime {
    if (cfg.ddr3_training != null and !cfg.sram_present)
        @compileError("a DDR3 training window needs an mmio-sram node for the boot loader state");
}

pub const MemoryType = enum { ddr3, sdr, unknown };

/// The memory type that the controller's compatible ids name. A tree that
/// does not name the type gives `unknown`.
pub fn memoryType(ids: []const []const u8) MemoryType {
    for (ids) |id| if (std.mem.eql(u8, id, "harbor,ddr3-sdram")) return .ddr3;
    for (ids) |id| if (std.mem.eql(u8, id, "harbor,sdr-sdram")) return .sdr;
    return .unknown;
}

/// The start of each log line of this module.
pub fn logPrefix(comptime kind: MemoryType) []const u8 {
    return comptime "[fsbl] " ++ switch (kind) {
        .ddr3 => "ddr3",
        .sdr => "sdr",
        .unknown => "ram",
    } ++ ": ";
}

/// The line for a controller that the boot loader does not train.
pub fn readyLine(comptime kind: MemoryType) []const u8 {
    return comptime logPrefix(kind) ++ switch (kind) {
        // The controller calibrates itself and holds the first access until
        // calibration is complete.
        .ddr3 => "hardware-calibrated",
        .sdr => "no calibration needed",
        .unknown => "ready",
    } ++ "\n";
}

const memory_type = memoryType(cfg.sdram_ids);
const prefix = logPrefix(memory_type);

test "the ulx3s controller is sdr sdram" {
    const ids = [_][]const u8{ "harbor,sdram-controller", "harbor,sdr-sdram" };
    try std.testing.expectEqual(MemoryType.sdr, memoryType(&ids));
    try std.testing.expectEqualStrings("[fsbl] sdr: no calibration needed\n", readyLine(.sdr));
    try std.testing.expectEqualStrings("[fsbl] sdr: ", logPrefix(.sdr));
}

test "the arty controller is ddr3 sdram" {
    const ids = [_][]const u8{ "harbor,sdram-controller", "harbor,ddr3-sdram" };
    try std.testing.expectEqual(MemoryType.ddr3, memoryType(&ids));
    try std.testing.expectEqualStrings("[fsbl] ddr3: hardware-calibrated\n", readyLine(.ddr3));
    try std.testing.expectEqualStrings("[fsbl] ddr3: ", logPrefix(.ddr3));
}

test "a controller that does not name its type gives a neutral prefix" {
    const generic = [_][]const u8{"harbor,sdram-controller"};
    try std.testing.expectEqual(MemoryType.unknown, memoryType(&generic));
    try std.testing.expectEqual(MemoryType.unknown, memoryType(&.{}));
    try std.testing.expectEqualStrings("[fsbl] ram: ready\n", readyLine(.unknown));
    try std.testing.expectEqualStrings("[fsbl] ram: ", logPrefix(.unknown));
}

test "ddr3 wins when a controller lists both types" {
    const ids = [_][]const u8{ "harbor,sdr-sdram", "harbor,ddr3-sdram" };
    try std.testing.expectEqual(MemoryType.ddr3, memoryType(&ids));
}

/// The middle and top-of-array probe addresses, as a pure function of the
/// usable DRAM range. `size` must already exclude the training window at the
/// top of the array. The device tree size does.
fn memtestBounds(base: usize, size: usize) struct { mid: usize, top: usize, near_top: usize } {
    const top = base + size;
    return .{ .mid = base + ((size / 2) & ~@as(usize, 7)), .top = top, .near_top = top - 0x100 };
}

test "memtest probes stay inside a 32 MiB array" {
    const base: usize = 0x80000000;
    const size: usize = 32 * 1024 * 1024;
    const bounds = memtestBounds(base, size);
    for ([_]usize{ bounds.mid, bounds.near_top, bounds.top - 8 }) |a| {
        try std.testing.expect(a >= base and a + 8 <= base + size);
        try std.testing.expect(a % 8 == 0);
    }
}

test "memtest bounds stay clear of a training window" {
    const base: usize = 0x80000000;
    const full_size: usize = 256 * 1024 * 1024;
    const window_size: usize = 0x1000;
    const window_base = base + full_size - window_size;
    const bounds = memtestBounds(base, full_size - window_size);
    try std.testing.expect(bounds.top <= window_base);
    try std.testing.expect(bounds.near_top < window_base);
}

/// Write and read back known patterns across the DRAM array. Returns true when
/// every check matches. Three passes cover the ways the boot loader uses DRAM:
/// sequential words at the base, 64-bit read-after-write at the low and high
/// ends of the window, and a nested push/pop near the top (the stack region).
pub fn memtest(con: *std.Io.Writer, size: usize) bool {
    const b = cfg.dram_base;
    const bounds = memtestBounds(b, size);
    const top = bounds.top;
    const near_top = bounds.near_top;
    // (1) sequential 32-bit words at the base
    var e1: u32 = 0;
    var i: u32 = 0;
    while (i < 256) : (i += 1) @as(*volatile u32, @ptrFromInt(b + i * 4)).* = 0xC0DE0000 | i;
    i = 0;
    while (i < 256) : (i += 1) {
        const got = @as(*volatile u32, @ptrFromInt(b + i * 4)).*;
        if (got != (0xC0DE0000 | i)) e1 += 1;
    }
    // (2) 64-bit read-after-write at LOW + HIGH addresses (near the top of
    // the usable array, the stack region)
    var e2: u32 = 0;
    const addrs = [_]usize{ b, b + 0x1000, bounds.mid, near_top, top - 8 };
    for (addrs) |a| {
        const v: u64 = 0xDEADBEEF_00000000 | @as(u64, @intCast(a & 0xFFFFFFFF));
        @as(*volatile u64, @ptrFromInt(a)).* = v;
        if (@as(*volatile u64, @ptrFromInt(a)).* != v) e2 += 1; // read immediately after write
    }
    // (3) nested push/pop (stack pattern) near the top of the window
    var e3: u32 = 0;
    var sp: usize = near_top;
    var vals: [16]u64 = undefined;
    var k: usize = 0;
    while (k < 16) : (k += 1) {
        sp -= 8;
        vals[k] = 0xABCD_0000 + k;
        @as(*volatile u64, @ptrFromInt(sp)).* = vals[k];
    }
    k = 16;
    while (k > 0) {
        k -= 1;
        if (@as(*volatile u64, @ptrFromInt(sp)).* != vals[k]) e3 += 1;
        sp += 8;
    }
    con.writeAll(prefix ++ "memtest seq32=") catch {};
    con.print("{X:0>8}", .{e1}) catch {};
    con.writeAll(" rw64=") catch {};
    con.print("{X:0>8}", .{e2}) catch {};
    con.writeAll(" stack=") catch {};
    con.print("{X:0>8}", .{e3}) catch {};
    con.writeByte('\n') catch {};
    return (e1 + e2 + e3) == 0;
}

/// Bring up DRAM and verify it. Gives the size of the RAM to use, or null when
/// the array is bad, so the caller does not run from unusable memory.
pub fn init(con: *std.Io.Writer) ?usize {
    if (cfg.ddr3_training) |t| {
        if (!trainWindow(con, t)) return null;
    } else {
        if (cfg.ddr3_status) |r| if (!waitCalibration(con, r)) return null;
        con.writeAll(readyLine(memory_type)) catch {};
    }
    const size = ramSize(con) orelse return null;
    return if (memtest(con, size)) size else null;
}

const Mtime = struct {
    pub fn now(_: Mtime) u64 {
        return @as(*volatile u64, @ptrFromInt(cfg.clint_base + 0xbff8)).*;
    }
};

/// Waits for a controller that calibrates in hardware, before the first DRAM
/// access. On a failure or no result, prints the status words and gives false.
fn waitCalibration(con: *std.Io.Writer, r: anytype) bool {
    const status: ddr3_status.Status(ddr3_status.Mmio) = .{ .bus = .{}, .base = @intCast(r.base), .size = @intCast(r.size) };
    const outcome = status.wait(Mtime{}, cfg.timebase_hz);
    if (outcome == .done) return true;
    con.writeAll(switch (outcome) {
        .failed => prefix ++ "calibration failed\n",
        else => prefix ++ "no calibration result after 1 s\n",
    }) catch {};
    for (0..status.count()) |i| con.print(prefix ++ "status word {d}: {x:0>16}\n", .{ i, status.word(i) }) catch {};
    return false;
}

/// The tree size, cut to the size that the controller runs with when it reads
/// the SPD of its module.
fn ramSize(con: *std.Io.Writer) ?usize {
    const base = cfg.spd_info_base orelse return cfg.dram_size;
    const info: spd_info.Info(ddr3_window.Mmio) = .{ .bus = .{}, .base = base };
    const s = info.waitDone() orelse {
        con.writeAll(prefix ++ "the spd read did not end\n") catch {};
        return null;
    };
    const mb = info.sizeMb();
    const size: usize = @intCast(spd_info.usableSize(cfg.dram_size, mb));
    con.print(prefix ++ "spd {s}, module {d} MiB, using {d} MiB\n", .{ s.spd.name(), mb, size >> 20 }) catch {};
    return size;
}

/// Trains through the window of a Harbor DDR3 controller and prints the
/// result of each lane. Returns false when the controller did not train.
fn trainWindow(con: *std.Io.Writer, t: std.meta.Child(@TypeOf(cfg.ddr3_training))) bool {
    const window: ddr3_window.Window(ddr3_window.Mmio) = .{ .bus = .{}, .base = t.base, .report = con };
    con.print(prefix ++ "training window at {x}\n", .{t.base}) catch {};
    const result = window.train();
    const s = window.status();
    if (result) |_| {
        con.print(prefix ++ "trained, {d} attempt(s)\n", .{s.attempts}) catch {};
    } else |err| switch (err) {
        error.Failed => con.print(
            prefix ++ "training failed: {s}, rank {d} lane {d}\n",
            .{ s.fail_code.name(), s.fail_rank, s.fail_lane },
        ) catch {},
        error.Rejected => con.writeAll(prefix ++ "the controller refused the training command\n") catch {},
        error.InitFailed => {
            con.print(prefix ++ "dram init failed, status {x:0>8}\n", .{@as(u32, @bitCast(s))}) catch {};
            if (s.phy_init_timeout) con.writeAll(prefix ++ "the phy did not get idelay ready in time\n") catch {};
            return false;
        },
        error.Timeout => con.print(prefix ++ "no training result, state {d}\n", .{@backingInt(s.state)}) catch {},
    }
    for (0..@min(t.ranks, 2)) |rank| for (0..@min(t.lanes, 8)) |i| {
        const l = window.lane(@intCast(rank), @intCast(i));
        con.print(prefix ++ "rank {d} lane {d}: {s} wdqs {d} gate {d} rdqs {d} wdq {d} wlat {d}\n", .{
            rank,                                                     i,
            if (l.result.pass) "pass" else l.result.fail_code.name(), l.taps.write_dqs,
            l.taps.gate,                                              l.taps.read_dqs,
            l.taps.write_dq,                                          l.result.write_latency,
        }) catch {};
    };
    return if (result) |_| true else |_| false;
}
