//! The PCI bus of the boot. It scans bus 0 once and keeps the function table.

const soc = @import("soc");
const console = @import("../console/console.zig");
const ecam = @import("ecam.zig");
const scan = soc.pci_scan;
const mode = @import("../arch/riscv/mode.zig");
const guard = @import("guard.zig");
const pci_options = @import("pci_options");

// A hole in the QEMU virt map, between the flash and the ECAM.
const selftest_address: usize = 0x2fff_0000;

var table: scan.Table = .{};
var scanned = false;

pub fn init() void {
    const host = soc.pci_host orelse return;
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

/// Checks that a guarded read and write of an address with no device return failure.
pub fn guardSelftest(comptime mode_name: []const u8) void {
    if (!pci_options.guard_selftest) return;
    const ok = guard.read(u32, selftest_address) == null and !guard.write(u32, selftest_address, 0);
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

/// Stops DMA from every function before the OS takes the machine.
pub fn exitBootServices() void {
    const host = soc.pci_host orelse return;
    if (scanned) scan.exit(ecam.config(@intCast(host.ecam_base)), &table);
}

/// Checks that the hart delegates access faults again after the image returns.
pub fn returnSelftest() void {
    if (!pci_options.guard_selftest) return;
    const ok = mode.accessFaultsDelegated();
    console.out.writeAll(if (ok) "[pci] guard selftest return ok\n" else "[pci] guard selftest return failed\n") catch {};
}
