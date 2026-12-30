//! System reset and power off. The Harbor power controller does the work when
//! the tree has one, then a syscon node. Without either, a reboot starts each
//! hart again at the boot ROM, and a power off stops the harts.

const console = @import("../console/console.zig");
const csr = @import("../arch/riscv/csr.zig");
const cpu = @import("../arch/riscv/cpu.zig");
const ipi = @import("ipi.zig");
const soc = @import("soc");
const mailbox = @import("../mailbox/mailbox.zig");

const mstatus_mie: usize = 1 << 3;
const mstatus_mprv: usize = 1 << 17;

// Power controller registers.
const pc_reset = 0x08;
const pc_reboot_mode = 0x10;
const pc_sleep_control = 0x20;
const pc_reset_cause = 0x50;
const slp_en: u32 = 1 << 5;

// Reset controller registers.
const rc_status = 0x08;

pub const Reboot = enum { warm, cold };

// The state that a STOP op gives the host.
var stop_state: mailbox.State = .shutdown;

pub fn shutdown() noreturn {
    if (mailbox.enabled) stopAll(.shutdown);
    if (soc.power_controller) |pc| {
        if (pc.soft_off) |typ| {
            others(ipi.STOP);
            writeReg(pc.base + pc_sleep_control, (typ << 2) | slp_en);
            stopHart();
        }
    }
    if (soc.poweroff) |device| writeReg(device.address, device.value);
    console.out.writeAll("[weir] power off: the board has no power device, the harts stop\n") catch {};
    others(ipi.STOP);
    stopHart();
}

pub fn reboot(kind: Reboot) noreturn {
    if (mailbox.enabled) stopAll(.reboot);
    if (soc.power_controller) |pc| {
        if (pc.warm or pc.cold) {
            const cold = kind == .cold and pc.cold;
            if (kind == .cold and !cold) {
                console.out.writeAll("[weir] reboot: the power controller has no cold reboot, the reboot is warm\n") catch {};
            }
            if (pc.cold) writeReg(pc.base + pc_reboot_mode, @intFromBool(cold));
            writeReg(pc.base + pc_reset, pc.reset_value);
        }
    }
    if (soc.reboot) |device| writeReg(device.address, device.value);
    if (soc.restart_vector == null) {
        console.out.writeAll("[weir] reboot: the board has no reset device, the harts stop\n") catch {};
        others(ipi.STOP);
        stopHart();
    }
    console.out.writeAll("[weir] reboot: start again at the boot ROM\n") catch {};
    while (!console.txEmpty()) {}
    others(ipi.RESTART);
    restartHart();
}

/// Prints the cause of the last reset. The register keeps its value, so the
/// OS can read it too.
pub fn printCause() void {
    if (soc.power_controller) |pc| {
        const names = [_][]const u8{
            "power-on",  "external",  "warm-reboot",   "watchdog",
            "s1-resume", "s3-resume", "soft-off-wake", "forced",
        };
        const cause = readReg(pc.base + pc_reset_cause) & 0xff;
        console.out.print("[weir] reset cause 0x{x:0>2}:", .{cause}) catch {};
        for (names, 0..) |name, bit| {
            if (cause & (@as(u32, 1) << @intCast(bit)) != 0) console.out.print(" {s}", .{name}) catch {};
        }
        console.out.writeAll("\n") catch {};
        return;
    }
    const base = soc.reset_controller_base orelse return;
    const names = [_][]const u8{ "power-on", "external", "watchdog", "debug", "software" };
    const cause = readReg(base + rc_status) & 0x1f;
    const name = if (cause < names.len) names[cause] else "unknown";
    console.out.print("[weir] reset cause {d}: {s}\n", .{ cause, name }) catch {};
}

/// Stops this hart. No interrupt wakes it. With the mailbox, the hart goes
/// back to the loader.
pub fn stopHart() noreturn {
    if (mailbox.enabled) mailbox.exit(csr.read("mhartid"), stop_state);
    csr.write("mie", 0);
    cpu.halt();
}

/// Starts this hart again at the boot ROM, as a reset does. The devices keep
/// their state, so the boot code must not rely on the reset state of a device.
pub fn restartHart() noreturn {
    const vector = soc.restart_vector orelse stopHart();
    csr.write("mie", 0);
    csr.clear("mstatus", mstatus_mie | mstatus_mprv);
    csr.write("satp", 0);
    asm volatile ("jr %[vector]"
        :
        : [vector] "r" (vector),
          [hart] "{a0}" (csr.read("mhartid")),
          [dtb] "{a1}" (@as(usize, 0)),
    );
    unreachable;
}

fn writeReg(address: usize, value: u32) void {
    // A reset drops the bytes that the UART did not send yet.
    while (!console.txEmpty()) {}
    const register: *volatile u32 = @ptrFromInt(address);
    register.* = value;
}

fn readReg(address: usize) u32 {
    const register: *volatile u32 = @ptrFromInt(address);
    return register.*;
}

/// Stops each hart at the loader with `state`. The host monitor ends the run.
fn stopAll(state: mailbox.State) noreturn {
    stop_state = state;
    others(ipi.STOP);
    mailbox.exit(csr.read("mhartid"), state);
}

fn others(op: u32) void {
    const self = csr.read("mhartid");
    for (soc.harts) |hart| {
        if (hart != self) ipi.send(@intCast(hart), op);
    }
}
