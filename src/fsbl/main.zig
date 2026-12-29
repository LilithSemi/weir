//! FSBL flow: console up, memory up, copy main Weir into DRAM, jump to it.

const std = @import("std");
const conduit = @import("conduit");
const ddr = @import("ddr.zig");
const flash = @import("flash.zig");
const measure = @import("measure.zig");
const cfg = @import("config.zig");
const handoff = @import("boot_handoff");
const rcp = @import("rcp_device");
const albion = @import("albion.zig");

pub const panic = std.debug.FullPanic(panicHandler);

// The FSBL console: conduit's ns16550a with a std.Io.Writer over it. River gates
// TX on a nonzero divisor. The FSBL only sends, so minimal_init is sufficient.
// run() calls uart_dev.init() to program the baud before real output.
var uart_dev = conduit.driver.ns16550a.Ns16550a{
    .mmio = cfg.uart_mmio,
    .divisor = cfg.uart_divisor,
    .minimal_init = true,
};
var con_buf: [0]u8 = .{};
var ws = uart_dev.serial().writer(&con_buf);
const con: *std.Io.Writer = &ws.interface;

fn panicHandler(msg: []const u8, ret_addr: ?usize) noreturn {
    con.writeAll("\n[fsbl] PANIC: ") catch {};
    con.writeAll(msg) catch {};
    con.writeAll("\n") catch {};
    _ = ret_addr;
    while (true) asm volatile ("wfi");
}

pub fn run(hartid: usize, dtb: usize) noreturn {
    uart_dev.init();
    con.writeAll("\n[fsbl] Weir FSBL: memory bring-up + main load\n") catch {};
    const rcp_dev = rcpDevice();
    if (rcp_dev) |d| d.setStage(.fsbl);

    if (cfg.albion != null) {
        albion.loadEnclave(con);
        albion.waitDram(con);
    }

    const ram_size = ddr.init(con) orelse {
        con.writeAll("[fsbl] FATAL: memory bring-up failed. Halting\n") catch {};
        while (true) asm volatile ("wfi");
    };
    if (rcp_dev) |d| d.setMemSize(ram_size);
    if (ram_size < handoff.minRamSize(cfg.dram_size)) {
        con.print(
            "[fsbl] FATAL: {d} MiB of RAM, main Weir needs {d} MiB for this tree. Halting\n",
            .{ ram_size >> 20, handoff.minRamSize(cfg.dram_size) >> 20 },
        ) catch {};
        while (true) asm volatile ("wfi");
    }

    // The display shows its memory from reset. Make it black. The base and
    // the size are multiples of a page, so word stores cover it.
    if (cfg.framebuffer) |fb| {
        @memset(@as([*]volatile u64, @ptrFromInt(fb.base))[0 .. fb.size / @sizeOf(u64)], 0);
        con.writeAll("[fsbl] framebuffer: cleared\n") catch {};
    }

    if (cfg.albion != null) {
        const manifest = albion.placeMain(con, ram_size);
        handoff.publish(cfg.dram_base, cfg.dram_size, cfg.hart_count, ram_size, null);
        albion.startCheck(con, manifest);
    }

    const len = flash.loadMain(con) orelse {
        con.writeAll("[fsbl] FATAL: could not load main firmware\n") catch {};
        while (true) asm volatile ("wfi");
    };

    // Root of trust: measure the loaded firmware before running it.
    const pcr0 = measure.measureMain(con, len);
    handoff.publish(cfg.dram_base, cfg.dram_size, cfg.hart_count, ram_size, pcr0);

    con.writeAll("[fsbl] jumping to main firmware in DRAM\n") catch {};
    releaseHarts(hartid);
    jumpToMain(hartid, dtb);
}

/// Send a software interrupt to each other hart. The interrupt lets the hart
/// out of the wait in start.zig, and it then jumps to main Weir.
fn releaseHarts(self: usize) void {
    // The other harts must see the main image before they run it.
    asm volatile ("fence rw, rw" ::: .{ .memory = true });
    for (cfg.harts) |id| {
        if (id == self) continue;
        @as(*volatile u32, @ptrFromInt(cfg.clint_base + 4 * id)).* = 1;
    }
}

/// Enter the main firmware at dram_base with a0=hartid, a1=dtb, exactly as the
/// platform would have entered Weir directly.
fn jumpToMain(hartid: usize, dtb: usize) noreturn {
    const entry: *const fn (usize, usize) callconv(.c) noreturn = @ptrFromInt(cfg.dram_base);
    entry(hartid, dtb);
}

/// The `river,ctrl-proto` device, when the tree has one and it answers.
fn rcpDevice() ?rcp.Device {
    const dev: rcp.Device = .{ .base = cfg.rcp_base orelse return null };
    return if (dev.present()) dev else null;
}
