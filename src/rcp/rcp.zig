//! Runs RCP on the `river,ctrl-proto` device in place of the boot manager,
//! when the host set the mode request. After a NET_UP request on the JTAG
//! chain, it also serves RCP over TCP.

const std = @import("std");
const conduit = @import("conduit");
const soc = @import("soc");
const proto = @import("proto.zig");
const console = @import("../console/console.zig");
const clint = @import("../arch/riscv/clint.zig");
const csr = @import("../arch/riscv/csr.zig");
const reset = @import("../sbi/reset.zig");
const storage = @import("../block/storage.zig");
const ctrl_proto = @import("ctrl_proto.zig");
const server = @import("server.zig");
const tcp_port = @import("tcp_port.zig");
const entropy = @import("entropy.zig");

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

pub fn run(dev: ctrl_proto.Device) noreturn {
    jtag = dev;
    const devices = storage.devices();
    for (devices, 0..) |d, i| blocks[i] = d.dev;
    served = blocks[0..devices.len];
    srv.init(.{ .dev = dev }, served, .{});
    console.out.print("[rcp] the host asked for rcp, serving {d} block devices on the jtag chain\n", .{devices.len}) catch {};

    var last_len: usize = 0;
    var last_change = clint.time();
    while (true) {
        switch (srv.poll()) {
            .none => {},
            .reboot => |r| reboot(r.mode, .jtag),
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
        if (net_on) if (Net.serve()) |mode| reboot(mode, .tcp);
    }
}

const Net = struct {
    const core = @import("../net/core.zig");
    const link = @import("../net/link.zig");
    const unit_id = @import("../drivers/unit_id.zig");
    const Stack = core.Stack(*conduit.driver.harbor_eth.HarborEth);

    const tcp_port_number = 7700;
    const link_timeout_ms = 5000;
    /// The link wait goes in steps of this length, with one pool sample for each step.
    const link_step_ms = 10;
    const dhcp_timeout_ms = 10_000;
    /// A client that sends no right HELLO in this time after the handshake gets an RST.
    const hello_timeout_ms = 2000;

    var stack: Stack = undefined;
    var tcp_srv: server.Server(tcp_port.Port) = undefined;
    var mac: core.Mac = undefined;
    /// The count of NET_UP requests that got to the address step. It makes each xid new.
    var attempts: u32 = 0;
    var pool: entropy.Pool = .{};
    /// True while the waits for the network add samples to the pool.
    var collecting = false;
    var token: [proto.token_len]u8 = undefined;
    var session: proto.NetUp = undefined;
    var reply: proto.NetUpReply = undefined;
    /// Only a bind that fails is final. A link that does not come up or a
    /// DHCP server that does not answer is tried again on the next NET_UP.
    var state: enum { down, failed, bound, linked, up } = .down;

    fn up(req: proto.NetUp) server.NetUpResult {
        if (state == .up) return if (sameSession(req)) .{ .ok = reply } else .{ .err = .bad_request };
        if (req.mode == .static and req.ip == 0) return .{ .err = .bad_request };
        collecting = true;
        defer collecting = false;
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
                stack.init(dev, mac, nowMs);
                pool.add(&mac);
                var id: [8]u8 = undefined;
                std.mem.writeInt(u64, &id, unit_id.read() orelse 0, .little);
                pool.add(&id);
                state = .bound;
                if (!waitLink()) return .{ .err = .no_link };
            },
            .bound => if (!waitLink()) return .{ .err = .no_link },
            .linked => {},
        }
        attempts +%= 1;
        switch (req.mode) {
            .static => stack.cfg = .{ .ip = ip4(req.ip), .prefix = @intCast(req.prefix), .gw = ip4(req.gw) },
            .dhcp => switch (core.dhcp.acquire(&stack, entropy.wireId("xid", mac, attempts), dhcp_timeout_ms)) {
                .lease => {},
                .no_lease => {
                    console.out.writeAll("[rcp] no dhcp lease\n") catch {};
                    return .{ .err = .no_lease };
                },
            },
        }
        const cfg = stack.cfg.?;
        sample();
        token = pool.token();
        // The ISS goes out in each SYN-ACK, so it must not come from the pool.
        stack.tcp.listen(tcp_port_number, entropy.wireId("iss", mac, attempts));
        stack.tcp.auth_ms = hello_timeout_ms;
        tcp_srv.init(.{
            .conn = &stack.tcp,
            .stack = &stack,
            .poll_fn = pollStack,
            .abort_fn = abortConn,
            .info_fn = tcpInfo,
            .generation = stack.tcp.generation,
        }, served, .{ .token = &token, .now_ms = nowMs });
        session = req;
        reply = .{
            .ip = core.ipv4.toInt(cfg.ip),
            .prefix = cfg.prefix,
            .gw = core.ipv4.toInt(cfg.gw),
            .port = tcp_port_number,
            .token = token,
        };
        state = .up;
        const ip = cfg.ip;
        console.out.print("[rcp] net up at {d}.{d}.{d}.{d}/{d}, rcp on tcp port {d}\n", .{ ip[0], ip[1], ip[2], ip[3], cfg.prefix, tcp_port_number }) catch {};
        return .{ .ok = reply };
    }

    /// A second NET_UP must ask for the same addressing as the first.
    fn sameSession(req: proto.NetUp) bool {
        return switch (req.mode) {
            .dhcp => session.mode == .dhcp,
            .static => std.meta.eql(req, session),
        };
    }

    fn waitLink() bool {
        var waited: u64 = 0;
        while (waited < link_timeout_ms) : (waited += link_step_ms) {
            sample();
            if (link.waitLink(link_step_ms)) {
                sample();
                state = .linked;
                return true;
            }
        }
        console.out.writeAll("[rcp] no ethernet link\n") catch {};
        return false;
    }

    fn sample() void {
        pool.sample(clint.time(), csr.read("mcycle"));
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
        if (tcp_srv.transport.generation == stack.tcp.generation) stack.tcp.authed = tcp_srv.open;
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

    /// The DHCP wait reads the clock at each poll, so the pool samples here.
    fn nowMs() u64 {
        if (collecting) sample();
        return @truncate(@as(u128, clint.time()) * std.time.ms_per_s / soc.timebase_hz);
    }

    /// An RCP address has the first byte of the dotted form in its high bits.
    fn ip4(value: u32) core.Ip4 {
        var ip: core.Ip4 = undefined;
        std.mem.writeInt(u32, &ip, value, .big);
        return ip;
    }
};

fn reboot(mode: proto.Reboot.Mode, from: enum { jtag, tcp }) noreturn {
    // Give the host time to read the reply before the reset.
    switch (from) {
        .jtag => {
            const start = clint.time();
            while (jtag.txFree() < ctrl_proto.fifo_depth and clint.time() -% start < soc.timebase_hz) {}
        },
        .tcp => if (net_on) Net.flush(soc.timebase_hz),
    }
    // Weir has no shell yet, so the shell mode reboots as normal.
    if (mode != .stay_rcp) jtag.clearMode();
    console.out.print("[rcp] reboot, mode {s}\n", .{@tagName(mode)}) catch {};
    reset.reboot(.warm);
}
