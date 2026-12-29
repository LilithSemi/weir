//! Boot through the Albion enclave. The FSBL loads the firmware of the
//! enclave, waits for the DRAM, puts main Weir and its manifest in the DRAM
//! and starts the check. The enclave then resets the harts.

const std = @import("std");
const conduit = @import("conduit");
const albion = @import("albion");
const handoff = @import("boot_handoff");
const cfg = @import("config.zig");
const flash = @import("flash.zig");

const asp = conduit.driver.asp_mailbox;
const enclave = cfg.albion.?;

var host: asp.Host = undefined; // zippy:ignore unsafe_undefined
var buf: [asp.buffer_len]u8 = undefined; // zippy:ignore unsafe_undefined

// The guards can block the CLINT on the bus before the check. The time CSR is
// not a bus access, so the limits use it.
fn nowUs() u64 {
    const ticks = asm volatile ("rdtime %[t]"
        : [t] "=r" (-> u64),
    );
    return ticks / @max(1, cfg.timebase_hz / 1_000_000);
}

fn limit(us: u64) asp.Limit {
    return .{ .time = .{ .now_us = nowUs, .us = us } };
}

fn readPort(offset: usize) u32 {
    return @as(*const volatile u32, @ptrFromInt(enclave.boot + offset)).*;
}

fn halt(con: *std.Io.Writer, comptime format: []const u8, args: anytype) noreturn {
    con.print("[fsbl] albion: " ++ format ++ ". Halting\n", args) catch {};
    while (true) asm volatile ("wfi");
}

fn failureText(failure: asp.Failure) []const u8 {
    return switch (failure) {
        .status => |status| std.enums.tagName(asp.protocol.Status, status) orelse "unknown status",
        .send => |err| @errorName(err),
        else => @tagName(failure),
    };
}

/// On the first start, sends the enclave firmware. On a second start the
/// enclave already runs, so a check failed, and the FSBL halts.
pub fn loadEnclave(con: *std.Io.Writer) void {
    host = asp.Host.bind(conduit.Mmio.direct(enclave.mailbox), 0) orelse
        halt(con, "no mailbox on channel 0", .{});
    switch (host.peer(&buf, limit(1_000_000))) {
        .rom => {},
        .firmware => {
            const result: albion.Result = @fromBackingInt(@intCast(readPort(albion.port.result)));
            halt(con, "the check of main firmware gave {s} (0x{X:0>2})", .{ albion.resultText(result), @backingInt(result) });
        },
        .failed => |failure| halt(con, "no answer to hello ({s})", .{failureText(failure)}),
    }
    const part = enclave.firmware;
    const base = cfg.flash_base + part.offset;
    const data_size = @as(*const volatile u32, @ptrFromInt(base + 8)).*;
    const len = @as(u64, albion.manifest_len) + data_size;
    if (len > part.size) halt(con, "the enclave image is larger than river-albion", .{});
    const image = @as([*]const u8, @ptrFromInt(base))[0..@intCast(len)];
    if (host.loadImage(&buf, image, limit(1_000_000))) |failure|
        halt(con, "the enclave refused its firmware ({s})", .{failureText(failure)});
    con.writeAll("[fsbl] albion: enclave firmware started\n") catch {};
}

/// Waits until the enclave turns on the DRAM. The training comes after this.
pub fn waitDram(con: *std.Io.Writer) void {
    const end = nowUs() + 2_000_000;
    while (nowUs() < end) {
        const status: albion.Status = @bitCast(readPort(albion.port.status));
        if (status.dram_on) {
            con.writeAll("[fsbl] albion: dram on\n") catch {};
            return;
        }
    }
    if (host.poll() == .closed) halt(con, "enclave firmware stopped", .{});
    halt(con, "the DRAM did not turn on", .{});
}

/// Copies the data of main Weir to its load address, writes the zeros to the
/// memory size, and puts the manifest in the first page after that range.
pub fn placeMain(con: *std.Io.Writer, ram_size: u64) u64 {
    const src = cfg.flash_base + cfg.mainOffset();
    const manifest = @as([*]const u8, @ptrFromInt(src))[0..albion.manifest_len];
    const ram_end = cfg.dram_base + handoff.dmaOffset(ram_size, cfg.hart_count);
    const header = albion.parseHost(manifest, cfg.dram_base, ram_end) catch |err|
        halt(con, "main firmware has a bad header ({s})", .{@errorName(err)});
    const manifest_at = albion.rangeEnd(header);
    if (manifest_at + albion.manifest_len > ram_end) halt(con, "no room for the manifest", .{});
    if (albion.manifest_len + header.data_size > cfg.mainMax()) halt(con, "main firmware is larger than river-firmware", .{});

    const bad = flash.copyVerified(u32, header.load_address, src + albion.manifest_len, header.data_size);
    var at: usize = header.load_address + header.data_size;
    while (at < header.load_address + header.memory_size) : (at += 1) @as(*volatile u8, @ptrFromInt(at)).* = 0;
    _ = flash.copyVerified(u32, @intCast(manifest_at), src, albion.manifest_len);
    con.print("[fsbl] albion: main firmware placed, 0x{X} bytes, bad chunks {d}\n", .{ header.data_size, bad }) catch {};
    return manifest_at;
}

/// Starts the check. The enclave answers, then resets all harts.
pub fn startCheck(con: *std.Io.Writer, manifest: u64) noreturn {
    // The D-cache writes through, so a fence puts the last stores in the DRAM.
    asm volatile ("fence rw, rw" ::: .{ .memory = true });
    if (host.startCheck(&buf, @intCast(manifest), limit(1_000_000))) |failure|
        halt(con, "the enclave did not start the check ({s})", .{failureText(failure)});
    con.writeAll("[fsbl] albion: check started, waiting for the hart reset\n") catch {};
    const end = nowUs() + 10_000_000;
    while (nowUs() < end) {}
    halt(con, "no hart reset after 10 s", .{});
}
