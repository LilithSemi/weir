//! The Harbor Ethernet MAC of the board, brought up with conduit's driver.

const std = @import("std");
const conduit = @import("conduit");
const soc = @import("soc");
const clint = @import("../arch/riscv/clint.zig");
const unit_id = @import("../drivers/unit_id.zig");
const eth = @import("eth.zig");

const harbor_eth = conduit.driver.harbor_eth;

// The descriptors and frame buffers hold no initial data, so they stay out of
// the image.
var buffers: harbor_eth.Buffers linksection(".noinit") = undefined;
var device: harbor_eth.HarborEth = undefined;

/// The address from the tree, or a locally administered one.
pub fn macAddress() eth.Mac {
    if (soc.eth) |e| if (e.mac) |mac| return mac;
    return eth.localMac(soc.model, unit_id.read(), clint.time());
}

fn nowUs() u64 {
    const us = @as(u128, clint.time()) * std.time.us_per_s / soc.timebase_hz;
    return @truncate(us);
}

/// Resets the MAC and the PHY and sets the address `mac`. Call it once.
pub fn bind(mac: eth.Mac) error{ NoDevice, BadId, NoPhy, UnsupportedPhy }!*harbor_eth.HarborEth {
    const e = soc.eth orelse return error.NoDevice;
    const end = @as(u64, @intFromPtr(&buffers)) + @sizeOf(harbor_eth.Buffers);
    if (end > @as(u64, 1) << 32) return error.BadId;
    device = harbor_eth.bind(conduit.Mmio.direct(e.base), &buffers, .{
        .clock_hz = e.clock_hz,
        .phy_addr = e.phy_addr,
        .rgmii_delays = e.rgmii_delays,
        .max_speed = if (e.max_speed_mbps >= 1000) .s1000 else if (e.max_speed_mbps >= 100) .s100 else .s10,
        .mac = mac,
        .now_us = nowUs,
    });
    try device.init();
    return &device;
}

/// Waits for the link for `timeout_ms` after `bind`. After a timeout, call it
/// again to wait more. After it gives true, do not call it again.
pub fn waitLink(timeout_ms: u64) bool {
    return device.link(timeout_ms * std.time.us_per_ms) != null;
}

/// Stops the DMA and resets the MAC after `bind`. Gives false when the MAC
/// does not stop in time.
pub fn stop() bool {
    return device.stop();
}
