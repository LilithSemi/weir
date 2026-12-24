//! Runs RCP on the `river,ctrl-proto` device in place of the boot manager,
//! when the host set the mode request.

const conduit = @import("conduit");
const soc = @import("soc");
const proto = @import("proto.zig");
const console = @import("../console/console.zig");
const clint = @import("../arch/riscv/clint.zig");
const reset = @import("../sbi/reset.zig");
const storage = @import("../block/storage.zig");
const ctrl_proto = @import("ctrl_proto.zig");
const server = @import("server.zig");

const Port = struct {
    dev: ctrl_proto.Device,

    pub fn rxByte(self: Port) ?u8 {
        return self.dev.rxByte();
    }

    pub fn txFree(self: Port) u32 {
        return self.dev.txFree();
    }

    pub fn txByte(self: Port, byte: u8) void {
        self.dev.txByte(byte);
    }

    pub fn info(self: Port) proto.Info {
        const s = self.dev.status();
        return .{
            .stage = s.stage,
            .mem_size = s.mem_size,
            .mode = s.mode,
            .soc_name = s.soc_name,
            .core_type = @truncate(s.core),
            .hart_count = @truncate(s.core >> 8),
            .transports = s.transports,
        };
    }
};

var srv: server.Server(Port) = undefined;
var blocks: [storage.max_devices]conduit.device.Block = undefined;

/// A frame that stops for this long is dropped.
const frame_timeout_ticks: u64 = soc.timebase_hz;

pub fn run(dev: ctrl_proto.Device) noreturn {
    const devices = storage.devices();
    for (devices, 0..) |d, i| blocks[i] = d.dev;
    srv.init(.{ .dev = dev }, blocks[0..devices.len]);
    console.out.print("[rcp] the host asked for rcp, serving {d} block devices on the jtag chain\n", .{devices.len}) catch {};

    var last_len: usize = 0;
    var last_change = clint.time();
    while (true) {
        switch (srv.poll()) {
            .none => {},
            .reboot => |r| reboot(dev, r.mode),
        }
        const len = srv.partial();
        if (len != last_len) {
            last_len = len;
            last_change = clint.time();
        } else if (len > 0 and clint.time() -% last_change > frame_timeout_ticks) {
            console.out.print("[rcp] dropped a frame that stopped after {d} bytes\n", .{len}) catch {};
            srv.dropPartial();
            last_len = 0;
        }
    }
}

fn reboot(dev: ctrl_proto.Device, mode: proto.Reboot.Mode) noreturn {
    // Give the host time to read the reply before the reset.
    const start = clint.time();
    while (dev.txFree() < ctrl_proto.fifo_depth and clint.time() -% start < soc.timebase_hz) {}
    // Weir has no shell yet, so the shell mode reboots as normal.
    if (mode != .stay_rcp) dev.clearMode();
    console.out.print("[rcp] reboot, mode {s}\n", .{@tagName(mode)}) catch {};
    reset.reboot(.warm);
}
