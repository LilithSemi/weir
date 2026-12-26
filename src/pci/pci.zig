//! The PCI bus of the boot. It scans bus 0 once and keeps the function table.

const soc = @import("soc");
const conduit = @import("conduit");
const console = @import("../console/console.zig");
const ecam = @import("ecam.zig");
const scan = soc.pci_scan;
const mode = @import("../arch/riscv/mode.zig");
const guard = @import("guard.zig");
const pci_mmio = @import("mmio.zig");
const pci_options = @import("pci_options");

const virtio_transport = conduit.driver.virtio_transport;

// A hole in the QEMU virt map, between the flash and the ECAM.
const selftest_address: usize = 0x2fff_0000;
const reg_command = 0x04;
const command_bus_master: u32 = 1 << 2;
const ecam_base: usize = if (soc.pci_host) |host| @intCast(host.ecam_base) else 0;

// guardSelftest clears it on each run.
var selftest_function: pci_mmio.Function = .{};

var table: scan.Table = .{};
var scanned = false;

/// A function that a driver binds. Its regions point into `regs`, so the
/// binding stays at a stable address.
const Binding = struct {
    at: scan.Address = .{ .dev = 0, .func = 0 },
    regs: pci_mmio.Function = .{},
    transport: ?virtio_transport.Pci = null,
};

var bindings: [scan.max_functions]Binding = @splat(.{});

pub fn init() void {
    const host = soc.pci_host orelse return;
    if (soc.aia) |info| {
        if (info.pciMsiOk() == false)
            console.out.writeAll("[pci] msi-parent of the host is not an S-level IMSIC, MSIs will not reach the OS\n") catch {};
    }
    if (host.bus_end > 0) console.out.writeAll("[pci] scanning bus 0 only\n") catch {};
    const status: ?u32 = if (host.host_status) |at| @as(*const volatile u32, @ptrFromInt(@as(usize, @intCast(at)))).* else null;
    if (scan.run(ecam.config(@intCast(host.ecam_base)), host.windows, status, &table) == .not_ready) {
        console.out.writeAll("[pci] host not ready, bus empty\n") catch {};
        return;
    }
    scanned = true;
    report();
    guardSelftest("m-mode");
}

/// Checks that a guarded read and write of an address with no device return
/// failure, and that a guarded Mmio region gives all ones and marks its function dead.
pub fn guardSelftest(comptime mode_name: []const u8) void {
    if (!pci_options.guard_selftest) return;
    selftest_function = .{};
    const regs = selftest_function.region(selftest_address);
    const raw_ok = guard.read(u32, selftest_address) == null and !guard.write(u32, selftest_address, 0);
    const mmio_ok = regs.read(u32, 0) == 0xffff_ffff and selftest_function.dead;
    const ok = raw_ok and mmio_ok;
    console.out.writeAll(if (ok) "[pci] guard selftest " ++ mode_name ++ " ok\n" else "[pci] guard selftest " ++ mode_name ++ " failed\n") catch {};
}

fn report() void {
    var buf: [80]u8 = undefined;
    for (table.slice()) |*f| {
        if (f.state == .no_space) {
            console.out.writeAll(scan.formatNoSpace(&buf, f)) catch {};
            continue;
        }
        console.out.writeAll(scan.formatFunction(&buf, f)) catch {};
        for (f.bars, 0..) |bar, i| if (bar) |b| console.out.writeAll(scan.formatBar(&buf, i, b)) catch {};
    }
    if (table.overflow) console.out.writeAll("[pci] too many functions\n") catch {};
}

pub fn active() bool {
    return scanned;
}

pub fn functions() []const scan.Function {
    return table.slice();
}

/// Marks function `index` dead. Weir does not touch it again, and exit skips it.
pub fn markDead(index: usize) void {
    if (!scan.markDead(&table, index)) return;
    var buf: [80]u8 = undefined;
    console.out.writeAll(scan.formatDead(&buf, &table.items[index])) catch {};
}

pub fn isDead(index: usize) bool {
    return table.items[index].state == .dead;
}

/// Turns on bus master for function `index` through guarded config access,
/// with a read-back. A function that does not answer is marked dead.
pub fn enableBusMaster(index: usize) bool {
    if (isDead(index)) return false;
    const at = table.items[index].at;
    const command = ecam.guardedRead(ecam_base, at, reg_command);
    if (command != 0xffff_ffff and ecam.guardedWrite(ecam_base, at, reg_command, (command & 0xffff) | command_bus_master)) {
        const after = ecam.guardedRead(ecam_base, at, reg_command);
        if (after != 0xffff_ffff and after & command_bus_master != 0) return true;
    }
    markDead(index);
    return false;
}

/// The virtio device type of function `index`, or null when it is not a
/// virtio function with its BARs assigned.
pub fn virtioType(index: usize) ?u16 {
    const f = &table.items[index];
    if (f.state != .assigned) return null;
    return virtio_transport.virtioType(f.vendor, f.device);
}

/// Reads the virtio capabilities of function `index` and gives its transport,
/// with guarded access to its regions. Exit resets it, except a GPU.
pub fn openVirtio(index: usize) ?virtio_transport.Pci {
    const f = &table.items[index];
    const binding = &bindings[index];
    binding.* = .{ .at = f.at };
    var bars: [6]u64 = @splat(0);
    for (f.bars, &bars) |bar, *cpu| {
        if (bar) |b| {
            if (b.placed) cpu.* = b.cpu;
        }
    }
    const transport = virtio_transport.Pci.init(.{ .ctx = binding, .read = configRead }, bars, binding.regs.factory()) orelse return null;
    binding.transport = transport;
    return transport;
}

fn configRead(ctx: ?*anyopaque, offset: u12) u32 {
    const binding: *Binding = @ptrCast(@alignCast(ctx.?));
    return ecam.guardedRead(ecam_base, binding.at, offset);
}

/// True when function `index` is dead. A fault in its guarded regions marks it dead here.
pub fn checkDead(index: usize) bool {
    if (bindings[index].regs.dead) markDead(index);
    return isDead(index);
}

/// The device path base of function `index`.
pub fn bdf(index: usize) u16 {
    return scan.bdf(table.items[index].at);
}

/// Stops DMA before the OS takes the machine. Each bound virtio-pci device
/// gets a reset (status 0), then every function gets bus master off. A GPU
/// keeps its last frame on the screen. Dead functions get no access.
pub fn exitBootServices() void {
    const host = soc.pci_host orelse return;
    if (!scanned) return;
    for (&bindings, 0..) |*binding, index| {
        if (index >= table.len) break;
        _ = checkDead(index);
        if (isDead(index)) continue;
        if (virtioType(index) == 16) continue;
        if (binding.transport) |*transport| {
            _ = transport.reset();
            _ = checkDead(index);
        }
    }
    scan.exit(ecam.config(@intCast(host.ecam_base)), &table);
}

/// Checks that the hart delegates access faults again after the image returns.
pub fn returnSelftest() void {
    if (!pci_options.guard_selftest) return;
    const ok = mode.accessFaultsDelegated();
    console.out.writeAll(if (ok) "[pci] guard selftest return ok\n" else "[pci] guard selftest return failed\n") catch {};
}
