//! The keys at boot. ESC starts the Weir Shell, F12 the boot manager entry and
//! F2 the setup entry. A Key#### variable can start its own Boot#### option.
//! Timeout gives the seconds that Weir waits for a key.

const std = @import("std");
const console = @import("../console/console.zig");
const clint = @import("../arch/riscv/clint.zig");
const config = @import("../config.zig");
const soc = @import("soc");
const keys = @import("../uefi/keys.zig");
const key_option = @import("key_option.zig");
const load_option = @import("load_option.zig");
const boot_vars = @import("vars.zig");
const manager = @import("manager.zig");

pub const Choice = union(enum) {
    none,
    shell,
    bootmgr,
    fwsetup,
    option: u16,
};

/// The longest drop of the bytes after a key, for a line that never stops.
const drain_limit_us = 1_000_000;
const wait_forever: u16 = 0xffff;

var bytes: [32]u8 = undefined;

/// Reads the key that waits on the console, or waits for one as long as
/// Timeout says. Weir drops the other bytes.
pub fn read() Choice {
    const wait_s = boot_vars.timeout();
    if (wait_s != 0) prompt();
    const key = waitKey(wait_s) orelse return .none;
    const choice = choose(key);
    console.out.writeAll(switch (choice) {
        .none => return .none,
        .shell => if (config.apps_image != null)
            "[boot] ESC is waiting, the Weir Shell goes first\n"
        else {
            console.out.writeAll("[boot] ESC was pressed, but there is no Weir Shell\n") catch {};
            return .none;
        },
        .bootmgr => "[boot] F12 is waiting, the boot manager goes first\n",
        .fwsetup => "[boot] F2 is waiting, setup goes first\n",
        .option => "[boot] a key option is waiting, its boot option goes first\n",
    }) catch {};
    // A terminal that repeats the key then gives the next image no part of it.
    drain();
    return choice;
}

/// Names the keys that start an entry on this build. With no such key, it
/// writes nothing.
fn prompt() void {
    const Part = struct { on: bool, text: []const u8 };
    const parts = [_]Part{
        .{ .on = config.apps_image != null, .text = "ESC for the Weir Shell" },
        .{ .on = manager.hasApp(.bootmgr), .text = "F12 for the boot manager" },
        .{ .on = manager.hasApp(.fwsetup), .text = "F2 for setup" },
    };
    var first = true;
    for (parts) |part| {
        if (!part.on) continue;
        console.out.writeAll(if (first) "[boot] press " else ", ") catch {};
        console.out.writeAll(part.text) catch {};
        first = false;
    }
    if (!first) console.out.writeAll("\n") catch {};
}

fn ticks(us: u64) u64 {
    return soc.timebase_hz * us / 1_000_000;
}

fn waitKey(wait_s: u16) ?keys.Key {
    const end = clint.time() + @as(u64, wait_s) * soc.timebase_hz;
    // Timeout 0xFFFF waits for a person, so the loop has no end on purpose.
    while (true) {
        const len = console.readInto(&bytes);
        switch (keys.findEscape(bytes[0..len])) {
            .key => |k| return k,
            .partial => return finishSequence(len),
            .none => if (len != 0) return null,
        }
        if (wait_s == 0) return null;
        if (wait_s != wait_forever and clint.time() >= end) return null;
    }
}

/// Waits for the rest of an escape sequence. A sequence that does not end in
/// the window is a lone ESC.
fn finishSequence(start_len: usize) keys.Key {
    var len = start_len;
    var last = clint.time();
    while (clint.time() - last < ticks(keys.sequence_window_us) and len < bytes.len) {
        const n = console.readInto(bytes[len..]);
        if (n == 0) continue;
        len += n;
        last = clint.time();
        switch (keys.findEscape(bytes[0..len])) {
            .key => |k| return k,
            .partial => {},
            .none => unreachable,
        }
    }
    return .{ .scan = keys.scan_esc, .char = 0 };
}

fn drain() void {
    const start = clint.time();
    var last = start;
    var tail: keys.Tail = .{};
    // At the limit, a key that is half read is read to its end, so its
    // last bytes do not go to the next image as text.
    while (clint.time() - start < ticks(2 * drain_limit_us)) {
        const now = clint.time();
        if (now - last >= ticks(keys.sequence_window_us)) return;
        if (!tail.open() and now - start >= ticks(drain_limit_us)) return;
        const len = console.readInto(&bytes);
        if (len == 0) continue;
        last = clint.time();
        tail.add(bytes[0..len]);
    }
}

/// ESC always starts the Weir Shell, so the shell stays a way back in.
fn choose(key: keys.Key) Choice {
    if (key.scan == keys.scan_esc) return .shell;
    if (keyOption(key)) |num| return .{ .option = num };
    return switch (key.scan) {
        keys.scan_f12 => .bootmgr,
        keys.scan_f2 => .fwsetup,
        else => .none,
    };
}

/// The Boot#### number of the first Key#### option for `key`. A key option
/// whose CRC does not match its Boot#### is ignored, as UEFI says.
fn keyOption(key: keys.Key) ?u16 {
    var names: boot_vars.Names = .{};
    while (names.next()) |name| {
        _ = load_option.varNumber("Key", name) orelse continue;
        var buf: [64]u8 = undefined;
        const value = boot_vars.read(name.ptr, &buf) orelse continue;
        const opt = key_option.parse(value.data) catch continue;
        if (!opt.matches(key.scan, key.char)) continue;
        const boot = boot_vars.readOption(opt.boot_option) orelse continue;
        if (!opt.crcMatches(boot)) {
            console.out.print("[boot] a key option for Boot{X:0>4} has an old CRC, it is ignored\n", .{opt.boot_option}) catch {};
            continue;
        }
        return opt.boot_option;
    }
    return null;
}
