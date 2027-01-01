//! Runs RCP on the `river,ctrl-proto` device in place of the boot manager,
//! when the host set the mode request. After a NET_UP request on the JTAG
//! chain, it also serves RCP over TCP.

const std = @import("std");
const conduit = @import("conduit");
const soc = @import("soc");
const proto = @import("proto.zig");
const console = @import("../console/console.zig");
const clint = @import("../arch/riscv/clint.zig");
const reset = @import("../sbi/reset.zig");
const storage = @import("../block/storage.zig");
const ctrl_proto = @import("ctrl_proto.zig");
const server = @import("server.zig");
const tcp_port = @import("tcp_port.zig");
const hwtest = @import("../hwtest/hwtest.zig");
const config = @import("../config.zig");

/// The image has the net code only when the tree has an Ethernet MAC.
const net_on = soc.eth != null;

/// The bit of INFO `transports` for RCP over TCP.
const tcp_transport: u32 = 1 << 1;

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
        return statusInfo(self.dev);
    }
};

fn statusInfo(dev: ctrl_proto.Device) proto.Info {
    const s = dev.status();
    return .{
        .stage = s.stage,
        .mem_size = s.mem_size,
        .mode = s.mode,
        .soc_name = s.soc_name,
        .core_type = @truncate(s.core),
        .hart_count = @truncate(s.core >> 8),
        .transports = s.transports | if (net_on) tcp_transport else 0,
    };
}

var jtag: ctrl_proto.Device = undefined;
var srv: server.Server(Port) = undefined;
var blocks: [storage.max_devices]conduit.device.Block = undefined;
var served: []const conduit.device.Block = &.{};

/// A frame that stops for this long is dropped.
const frame_timeout_ticks: u64 = soc.timebase_hz;

/// What the board does after RCP when the host asks for no reset.
pub const Exit = enum { shell };

/// Serves requests until a REBOOT. Only the shell mode returns.
pub fn run(dev: ctrl_proto.Device) Exit {
    jtag = dev;
    const devices = storage.devices();
    for (devices, 0..) |d, i| blocks[i] = d.dev;
    served = blocks[0..devices.len];
    srv.init(.{ .dev = dev }, served, .{ .result = if (config.hwtest) hwtest.published else null });
    console.out.print("[rcp] the host asked for rcp, serving {d} block devices on the jtag chain\n", .{devices.len}) catch {};

    var last_len: usize = 0;
    var last_change = clint.time();
    while (true) {
        switch (srv.poll()) {
            .none => {},
            .reboot => |r| if (leave(r.mode, .jtag)) |exit| return exit,
            .net_up => |n| srv.replyNetUp(n.seq, if (net_on) Net.up(n.req) else .{ .err = .no_link }),
            // Only a server with a token drops a client.
            .drop_client => unreachable,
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
        if (net_on) if (Net.serve()) |mode| if (leave(mode, .tcp)) |exit| return exit;
    }
}

const Net = struct {
    const core = @import("../net/core.zig");
    const link = @import("../net/link.zig");
    const Stack = core.Stack(*conduit.driver.harbor_eth.HarborEth);

    const tcp_port_number = 7700;
    const link_timeout_ms = 5000;
    const dhcp_timeout_ms = 10_000;
    /// A client that sends no right HELLO in this time after the handshake gets an RST.
    const hello_timeout_ms = 5000;
    /// The peer can send no more than the MAC can hold while the poll loop is
    /// busy. Two frames stay free for ARP and other traffic.
    const window_cap = (conduit.driver.harbor_eth.rx_count - 2) * core.tcp.mss;

    var stack: Stack = undefined;
    var tcp_srv: server.Server(tcp_port.Port) = undefined;
    var mac: core.Mac = undefined;
    /// The count of NET_UP requests that got to the address step. It makes each xid new.
    var attempts: u32 = 0;
    var session: proto.NetUp = undefined;
    var reply: proto.NetUpReply = undefined;
    /// Only a bind that fails is final. A link that does not come up or a
    /// DHCP server that does not answer is tried again on the next NET_UP.
    var state: enum { down, failed, bound, linked, up } = .down;

    fn up(req: proto.NetUp) server.NetUpResult {
        if (req.mode == .static and req.ip == 0) return .{ .err = .bad_request };
        if (state == .up) {
            // JTAG is trusted, so a NET_UP replaces the session and drops the TCP client.
            stack.tcp.abort(&stack);
            if (server.netUpStep(session, req) == .keep_address) {
                session = req;
                reply.token = req.token;
                tcp_srv.setToken(req.token);
                stack.tcp.listen(tcp_port_number, core.eth.issId(mac, attempts, &req.token));
                console.out.writeAll("[rcp] new session token, same address\n") catch {};
                return .{ .ok = reply };
            }
            state = .linked;
        }
        switch (state) {
            .up => unreachable,
            .failed => return .{ .err = .no_link },
            .down => {
                mac = link.macAddress();
                const dev = link.bind(mac) catch |e| {
                    state = .failed;
                    console.out.print("[rcp] no ethernet device: {s}\n", .{@errorName(e)}) catch {};
                    return .{ .err = .no_link };
                };
                console.out.print("[rcp] PHY @ {d}, ID {x:0>8}\n", .{ dev.phy_addr, dev.phy_id }) catch {};
                stack.init(dev, mac, nowMs);
                stack.tcp.window_cap = window_cap;
                state = .bound;
                if (!waitLink()) return .{ .err = .no_link };
            },
            .bound => if (!waitLink()) return .{ .err = .no_link },
            .linked => {},
        }
        attempts +%= 1;
        switch (req.mode) {
            .static => stack.cfg = .{ .ip = ip4(req.ip), .prefix = @intCast(req.prefix), .gw = ip4(req.gw) },
            .dhcp => switch (core.dhcp.acquire(&stack, core.eth.wireId("xid", mac, attempts), dhcp_timeout_ms)) {
                .lease => {},
                .no_lease => {
                    console.out.writeAll("[rcp] no dhcp lease\n") catch {};
                    return .{ .err = .no_lease };
                },
            },
        }
        const cfg = stack.cfg.?;
        stack.tcp.listen(tcp_port_number, core.eth.issId(mac, attempts, &req.token));
        stack.tcp.auth_ms = hello_timeout_ms;
        tcp_srv.init(.{
            .conn = &stack.tcp,
            .stack = &stack,
            .poll_fn = pollStack,
            .abort_fn = abortConn,
            .info_fn = tcpInfo,
            .generation = stack.tcp.generation,
        }, served, .{ .token = req.token, .result = if (config.hwtest) hwtest.published else null });
        session = req;
        reply = .{
            .ip = core.ipv4.toInt(cfg.ip),
            .prefix = cfg.prefix,
            .gw = core.ipv4.toInt(cfg.gw),
            .port = tcp_port_number,
            .token = req.token,
        };
        state = .up;
        const ip = cfg.ip;
        console.out.print("[rcp] net up at {d}.{d}.{d}.{d}/{d}, rcp on tcp port {d}\n", .{ ip[0], ip[1], ip[2], ip[3], cfg.prefix, tcp_port_number }) catch {};
        return .{ .ok = reply };
    }

    /// Drops the TCP client and stops the MAC. The DMA then does not write
    /// into its buffers when UEFI gives that memory to an app. Gives false
    /// when the MAC does not stop.
    fn down() bool {
        switch (state) {
            .down, .failed => return true,
            .up => stack.tcp.abort(&stack),
            .bound, .linked => {},
        }
        state = .down;
        if (!link.stop()) {
            console.out.writeAll("[rcp] the ethernet mac did not stop\n") catch {};
            return false;
        }
        console.out.writeAll("[rcp] ethernet mac stopped\n") catch {};
        return true;
    }

    fn waitLink() bool {
        if (link.waitLink(link_timeout_ms)) {
            state = .linked;
            return true;
        }
        console.out.writeAll("[rcp] no ethernet link\n") catch {};
        return false;
    }

    /// Polls the stack, then serves one TCP request. Gives the mode of a REBOOT request.
    fn serve() ?proto.Reboot.Mode {
        if (state != .up) return null;
        stack.poll();
        if (stack.tcp.generation != tcp_srv.transport.generation) {
            tcp_srv.transport.follow(stack.tcp.generation);
            tcp_srv.reset();
            const ip = stack.tcp.peer;
            console.out.print("[rcp] tcp client {d}.{d}.{d}.{d}:{d}\n", .{ ip[0], ip[1], ip[2], ip[3], stack.tcp.peer_port }) catch {};
        }
        const action = tcp_srv.poll();
        // Only a client that sent the token gets the probe that keeps its connection.
        if (tcp_srv.transport.generation == stack.tcp.generation) {
            stack.tcp.authed = tcp_srv.open;
            // After the read, so a HELLO that waits in rx counts.
            stack.tcp.checkAuth(&stack);
        }
        return switch (action) {
            .none => null,
            .reboot => |r| r.mode,
            .drop_client => blk: {
                flush(soc.timebase_hz / 100);
                stack.tcp.abort(&stack);
                break :blk null;
            },
            // The TCP server answers NET_UP with an error.
            .net_up => unreachable,
        };
    }

    /// Sends what waits in the TCP buffer, for `ticks` at most.
    fn flush(ticks: u64) void {
        const start = clint.time();
        while (stack.tcp.tx.len > 0 and stack.tcp.generation == tcp_srv.transport.generation and
            clint.time() -% start < ticks) stack.poll();
    }

    fn pollStack(ctx: *anyopaque) void {
        const s: *Stack = @ptrCast(@alignCast(ctx));
        s.poll();
    }

    fn abortConn(ctx: *anyopaque) void {
        const s: *Stack = @ptrCast(@alignCast(ctx));
        console.out.writeAll("[rcp] the tcp client is too slow, reset it\n") catch {};
        s.tcp.abort(s);
    }

    fn tcpInfo() proto.Info {
        return statusInfo(jtag);
    }

    fn nowMs() u64 {
        return @truncate(@as(u128, clint.time()) * std.time.ms_per_s / soc.timebase_hz);
    }

    /// An RCP address has the first byte of the dotted form in its high bits.
    fn ip4(value: u32) core.Ip4 {
        var ip: core.Ip4 = undefined;
        std.mem.writeInt(u32, &ip, value, .big);
        return ip;
    }
};

/// Ends RCP after a REBOOT reply. Each mode stops the ethernet MAC first. The
/// shell mode gives the exit when the MAC stops. The other modes, and a MAC
/// that does not stop, reset the board.
fn leave(mode: proto.Reboot.Mode, from: enum { jtag, tcp }) ?Exit {
    // Give the host time to read the reply before the reset.
    switch (from) {
        .jtag => {
            const start = clint.time();
            while (jtag.txFree() < ctrl_proto.fifo_depth and clint.time() -% start < soc.timebase_hz) {}
        },
        .tcp => if (net_on) Net.flush(soc.timebase_hz),
    }
    if (mode != .stay_rcp) jtag.clearMode();
    console.out.print("[rcp] reboot, mode {s}\n", .{@tagName(mode)}) catch {};
    switch (mode) {
        .shell => {
            // A MAC that still runs can write into memory that the shell gets.
            if (!net_on or Net.down()) return .shell;
            console.out.writeAll("[rcp] no Weir Shell, reboot\n") catch {};
        },
        // A reboot can fall back to a jump to the maskrom, which does not stop the MAC.
        .normal, .stay_rcp => if (net_on) {
            _ = Net.down();
        },
    }
    reset.reboot(.warm);
}
