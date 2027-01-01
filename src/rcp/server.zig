//! The RCP request handlers, over any byte transport. A transport gives
//! `rxByte() ?u8`, `txFree() u32`, `txByte(u8)` and `info() proto.Info`. It
//! can also give `rxRead([]u8) usize` and `txWrite([]const u8) usize`, to
//! move the data of a large frame in one call, and `txBegin()`, which the
//! server calls before each reply.

const std = @import("std");
const proto = @import("proto.zig");
const conduit = @import("conduit");

const Block = conduit.device.Block;
const Sha256 = std.crypto.hash.sha2.Sha256;
const assert = std.debug.assert;

pub const block_size = 512;

/// The most blocks that one BLK_READ reply holds.
pub const max_read_blocks = 64 * 1024 / block_size;

/// The most stream data that the server holds before it writes it.
const stream_chunk = 64 * 1024;

pub const ErrCode = proto.ErrCode;

pub const Options = struct {
    /// Set for a network transport. Then each request waits for a HELLO with this token.
    token: ?[proto.token_len]u8 = null,
    /// Gives the bytes of the hwtest record for HWTEST_RESULT, or null when there is none.
    result: ?*const fn () ?[]const u8 = null,
};

pub const Action = union(enum) {
    none,
    reboot: proto.Reboot,
    /// The caller brings up the network and then calls `replyNetUp` with `seq`.
    net_up: struct { req: proto.NetUp, seq: u16 },
    /// The caller closes the connection after a bad_token reply.
    drop_client,
};

/// What a NET_UP does to the network session that is up. JTAG is trusted, so
/// each NET_UP replaces the token. The address step runs again only when the
/// mode or the static address changes.
pub const NetUpStep = enum { keep_address, new_address };

pub fn netUpStep(current: proto.NetUp, req: proto.NetUp) NetUpStep {
    if (req.mode != current.mode) return .new_address;
    return switch (req.mode) {
        .dhcp => .keep_address,
        .static => if (req.ip == current.ip and req.prefix == current.prefix and req.gw == current.gw) .keep_address else .new_address,
    };
}

pub const NetUpResult = union(enum) {
    ok: proto.NetUpReply,
    err: ErrCode,
};

const Failure = struct {
    code: ErrCode,
    lba: u64 = 0,
    msg: []const u8,
};

const Outcome = union(enum) {
    ok: []const u8,
    err: Failure,
    /// The reply comes later, from the caller or after the data of a stream.
    later,
};

/// A BLK_STREAM whose data is still coming in.
const Stream = struct {
    seq: u16,
    /// Null after a range or device error. The data is still read and dropped.
    block: ?Block,
    /// The first block of the data in the payload buffer.
    lba: u64,
    /// The blocks that did not come in yet.
    left: u32,
    pad: u2,
    filled: usize = 0,
    sum: proto.BlkStream.Sum = .{},
    failure: ?Failure = null,
};

pub fn Server(comptime Transport: type) type {
    return struct {
        transport: Transport,
        devices: []const Block,
        token: ?[proto.token_len]u8,
        result: ?*const fn () ?[]const u8,
        /// False until a HELLO with the token, on a transport with a token.
        open: bool,
        decoder: proto.Decoder,
        stream: ?Stream,
        /// The bytes read since the last reset, for the pad of a BLK_STREAM.
        rx_total: u64,
        payload: [proto.max_payload]u8 align(8),
        frame: [proto.header_len + proto.max_payload + proto.trailer_len]u8,

        const Self = @This();
        const Deref = switch (@typeInfo(Transport)) {
            .pointer => |p| p.child,
            else => Transport,
        };
        const bulk_rx = @hasDecl(Deref, "rxRead");
        const bulk_tx = @hasDecl(Deref, "txWrite");
        const tx_begin = @hasDecl(Deref, "txBegin");

        /// The buffers are too large for the stack, so the caller keeps the
        /// server in static memory and sets it up in place.
        pub fn init(self: *Self, transport: Transport, devices: []const Block, opts: Options) void {
            self.transport = transport;
            self.devices = devices;
            self.token = opts.token;
            self.result = opts.result;
            self.reset();
        }

        /// A new token for a server that has one. The client must send HELLO again.
        pub fn setToken(self: *Self, token: [proto.token_len]u8) void {
            assert(self.token != null);
            self.token = token;
            self.reset();
        }

        /// For a new client: drops the partial frame and stream, and asks for a HELLO again.
        pub fn reset(self: *Self) void {
            self.decoder.reset();
            self.stream = null;
            self.rx_total = 0;
            self.open = self.token == null;
        }

        /// Answers every frame in the bytes that wait in the transport. It
        /// stops after a REBOOT reply or a NET_UP request, so the caller can act.
        pub fn poll(self: *Self) Action {
            while (true) {
                if (self.stream != null) {
                    if (!self.pumpStream()) break;
                    continue;
                }
                if (bulk_rx) {
                    const space = self.decoder.payloadSpace();
                    if (space.len > 0) self.decoder.advance(self.rxSome(space));
                }
                const byte = self.rxByte() orelse break;
                const frame = self.decoder.feed(byte) orelse continue;
                const action = self.answer(frame);
                if (action != .none) return action;
            }
            return .none;
        }

        /// The bytes of a frame that is not complete yet.
        pub fn partial(self: *const Self) usize {
            return if (self.decoder.delivered) 0 else self.decoder.len;
        }

        /// Drops a frame that stopped part of the way, after a timeout.
        pub fn dropPartial(self: *Self) void {
            self.decoder.reset();
        }

        pub fn replyNetUp(self: *Self, seq: u16, result: NetUpResult) void {
            switch (result) {
                .ok => |up| {
                    const n = up.write(&self.payload);
                    self.reply(seq, .{ .ok = self.payload[0..n] });
                },
                .err => |code| self.reply(seq, .{ .err = .{ .code = code, .msg = switch (code) {
                    .no_link => "no ethernet link",
                    .no_lease => "no dhcp lease",
                    else => "net up failed",
                } } }),
            }
        }

        fn answer(self: *Self, frame: proto.Frame) Action {
            var action: Action = .none;
            const outcome = self.handle(frame, &action);
            if (outcome != .later) self.reply(frame.seq, outcome);
            return action;
        }

        fn reply(self: *Self, seq: u16, outcome: Outcome) void {
            const len = switch (outcome) {
                .ok => |payload| proto.encode(&self.frame, .ok, seq, payload),
                .err => |f| blk: {
                    const n = (proto.Err{ .code = @backingInt(f.code), .lba = f.lba, .msg = f.msg }).write(&self.payload);
                    break :blk proto.encode(&self.frame, .err, seq, self.payload[0..n]);
                },
                .later => unreachable,
            } catch unreachable;
            self.send(self.frame[0..len]);
        }

        fn send(self: *Self, bytes: []const u8) void {
            if (tx_begin) self.transport.txBegin();
            var done: usize = 0;
            while (done < bytes.len) {
                if (bulk_tx) {
                    done += self.transport.txWrite(bytes[done..]);
                    continue;
                }
                const free = @min(self.transport.txFree(), bytes.len - done);
                for (bytes[done..][0..free]) |byte| self.transport.txByte(byte);
                done += free;
            }
        }

        fn handle(self: *Self, frame: proto.Frame, action: *Action) Outcome {
            const gated = frame.kind != .hello and frame.kind != .ok and frame.kind != .err;
            if (gated and !self.open) return .{ .err = .{ .code = .not_open, .msg = "send hello first" } };
            return switch (frame.kind) {
                .info => blk: {
                    const n = self.transport.info().write(&self.payload);
                    break :blk .{ .ok = self.payload[0..n] };
                },
                .blk_write => self.blkWrite(frame.payload),
                .blk_read => self.blkRead(frame.payload),
                .blk_hash => self.blkHash(frame.payload),
                .reboot => blk: {
                    const req = proto.Reboot.read(frame.payload) catch break :blk badRequest();
                    action.* = .{ .reboot = req };
                    break :blk .{ .ok = "" };
                },
                .net_up => blk: {
                    if (self.token != null) break :blk .{ .err = .{ .code = .bad_request, .msg = "net up is for jtag" } };
                    const req = proto.NetUp.read(frame.payload) catch break :blk badRequest();
                    action.* = .{ .net_up = .{ .req = req, .seq = frame.seq } };
                    break :blk .later;
                },
                .hello => self.hello(frame.payload, action),
                .blk_stream => self.blkStream(frame.payload, frame.seq),
                .blk_zero => self.blkZero(frame.payload),
                .hwtest_result => .{ .ok = if (self.result) |get| get() orelse "" else "" },
                .ok, .err => .{ .err = .{ .code = .not_a_request, .msg = "not a req" } },
            };
        }

        fn hello(self: *Self, bytes: []const u8, action: *Action) Outcome {
            const token = self.token orelse return .{ .err = .{ .code = .bad_request, .msg = "hello is for tcp" } };
            const req = proto.Hello.read(bytes) catch return badRequest();
            self.open = false;
            if (!std.crypto.timing_safe.eql([proto.token_len]u8, req.token, token)) {
                action.* = .drop_client;
                return .{ .err = .{ .code = .bad_token, .msg = "bad token" } };
            }
            self.open = true;
            return .{ .ok = "" };
        }

        fn device(self: *const Self, dev: u8, lba: u64, count: u64) union(enum) { ok: Block, err: Failure } {
            if (dev >= self.devices.len) return .{ .err = .{ .code = .no_device, .msg = "no such device" } };
            const block = self.devices[dev];
            if (block.block_size != block_size)
                return .{ .err = .{ .code = .no_device, .msg = "block size is not 512" } };
            if (lba > block.num_blocks or count > block.num_blocks - lba)
                return .{ .err = .{ .code = .out_of_range, .lba = lba, .msg = "past the end of the device" } };
            return .{ .ok = block };
        }

        fn blkWrite(self: *Self, bytes: []const u8) Outcome {
            const req = proto.BlkWrite.read(bytes) catch return badRequest();
            if (req.data.len == 0 or req.data.len % block_size != 0)
                return .{ .err = .{ .code = .bad_length, .lba = req.lba, .msg = "data is not a multiple of 512" } };
            const count = req.data.len / block_size;
            const block = switch (self.device(req.dev, req.lba, count)) {
                .ok => |b| b,
                .err => |f| return .{ .err = f },
            };
            // The decoder puts the data on an 8-byte boundary, so the SD
            // driver can use its multi-block path with no copy.
            if (writeAll(block, req.lba, req.data)) |f| return .{ .err = f };
            return .{ .ok = "" };
        }

        fn blkZero(self: *Self, bytes: []const u8) Outcome {
            const req = proto.BlkZero.read(bytes) catch return badRequest();
            const block = switch (self.device(req.dev, req.lba, req.count)) {
                .ok => |b| b,
                .err => |f| return .{ .err = f },
            };
            const zeros = self.payload[0..stream_chunk];
            @memset(zeros, 0);
            var done: u32 = 0;
            while (done < req.count) {
                const n: u32 = @min(req.count - done, stream_chunk / block_size);
                if (writeAll(block, req.lba + done, zeros[0 .. @as(usize, n) * block_size])) |f| return .{ .err = f };
                done += n;
            }
            return .{ .ok = "" };
        }

        /// The data of the stream comes after the reply to this frame is due,
        /// so `pumpStream` sends the reply after the last block.
        fn blkStream(self: *Self, bytes: []const u8, seq: u16) Outcome {
            if (self.token == null) return .{ .err = .{ .code = .bad_request, .msg = "stream is for tcp" } };
            const req = proto.BlkStream.read(bytes) catch return badRequest();
            if (req.count == 0) return .{ .err = .{ .code = .bad_length, .lba = req.lba, .msg = "no blocks" } };
            var s: Stream = .{
                .seq = seq,
                .block = null,
                .lba = req.lba,
                .left = req.count,
                .pad = proto.BlkStream.pad(self.rx_total),
            };
            switch (self.device(req.dev, req.lba, req.count)) {
                .ok => |b| s.block = b,
                .err => |f| s.failure = f,
            }
            self.stream = s;
            return .later;
        }

        /// Reads the stream data that waits in the transport. Gives false when
        /// no byte came in.
        fn pumpStream(self: *Self) bool {
            const s = &self.stream.?;
            while (s.pad > 0) {
                _ = self.rxByte() orelse return false;
                s.pad -= 1;
            }
            const target = @min(stream_chunk, @as(usize, s.left) * block_size);
            const n = self.rxSome(self.payload[s.filled..target]);
            s.filled += n;
            if (s.filled < target) return n > 0;

            const data = self.payload[0..target];
            s.sum.update(data);
            if (s.failure == null) s.failure = writeAll(s.block.?, s.lba, data);
            const blocks: u32 = @intCast(target / block_size);
            s.lba += blocks;
            s.left -= blocks;
            s.filled = 0;
            if (s.left > 0) return true;

            const done = s.*;
            self.stream = null;
            if (done.failure) |f| {
                self.reply(done.seq, .{ .err = f });
            } else {
                const len = done.sum.write(&self.payload);
                self.reply(done.seq, .{ .ok = self.payload[0..len] });
            }
            return true;
        }

        fn rxByte(self: *Self) ?u8 {
            const byte = self.transport.rxByte() orelse return null;
            self.rx_total += 1;
            return byte;
        }

        fn rxSome(self: *Self, buf: []u8) usize {
            var n: usize = 0;
            if (bulk_rx) {
                n = self.transport.rxRead(buf);
            } else {
                while (n < buf.len) : (n += 1) buf[n] = self.transport.rxByte() orelse break;
            }
            self.rx_total += n;
            return n;
        }

        fn blkRead(self: *Self, bytes: []const u8) Outcome {
            const req = proto.BlkRead.read(bytes) catch return badRequest();
            if (req.count > max_read_blocks)
                return .{ .err = .{ .code = .too_large, .lba = req.lba, .msg = "more than 64 KiB" } };
            const block = switch (self.device(req.dev, req.lba, req.count)) {
                .ok => |b| b,
                .err => |f| return .{ .err = f },
            };
            const data = self.payload[0 .. @as(usize, req.count) * block_size];
            if (req.count > 0 and !block.readBlocks(req.lba, req.count, data))
                return .{ .err = .{ .code = .io, .lba = req.lba, .msg = "read failed" } };
            return .{ .ok = data };
        }

        fn blkHash(self: *Self, bytes: []const u8) Outcome {
            const req = proto.BlkHash.read(bytes) catch return badRequest();
            const block = switch (self.device(req.dev, req.lba, req.count)) {
                .ok => |b| b,
                .err => |f| return .{ .err = f },
            };
            var hash = Sha256.init(.{});
            var done: u32 = 0;
            while (done < req.count) {
                const n: u32 = @min(req.count - done, max_read_blocks);
                const data = self.payload[0 .. @as(usize, n) * block_size];
                if (!block.readBlocks(req.lba + done, n, data))
                    return .{ .err = .{ .code = .io, .lba = req.lba + done, .msg = "read failed" } };
                hash.update(data);
                done += n;
            }
            self.payload[0..Sha256.digest_length].* = hash.finalResult();
            return .{ .ok = self.payload[0..Sha256.digest_length] };
        }
    };
}

fn badRequest() Outcome {
    return .{ .err = .{ .code = .bad_request, .msg = "bad payload" } };
}

/// Writes `data` from `lba`. On a failure it writes again block by block and
/// gives the first block that failed.
fn writeAll(block: Block, lba: u64, data: []const u8) ?Failure {
    const count = data.len / block_size;
    if (block.writeBlocks(lba, @intCast(count), data)) return null;
    for (0..count) |i| {
        if (!block.writeBlocks(lba + i, 1, data[i * block_size ..][0..block_size]))
            return .{ .code = .io, .lba = lba + i, .msg = "write failed" };
    }
    return null;
}

const testing = std.testing;

const Fake = struct {
    rx: []const u8 = "",
    rx_at: usize = 0,
    tx: [proto.header_len + proto.max_payload + proto.trailer_len]u8 = undefined,
    tx_len: usize = 0,
    /// The free space that each txFree call gives, to test a full FIFO.
    free: u32 = 7,

    const info_value: proto.Info = .{
        .stage = 3,
        .mem_size = 1 << 30,
        .mode = 1,
        .soc_name = blk: {
            var name: [32]u8 = @splat(0);
            @memcpy(name[0..10], "Estuary V1");
            break :blk name;
        },
        .core_type = 1,
        .hart_count = 1,
        .transports = 1,
    };

    pub fn rxByte(self: *Fake) ?u8 {
        if (self.rx_at == self.rx.len) return null;
        self.rx_at += 1;
        return self.rx[self.rx_at - 1];
    }

    pub fn txFree(self: *Fake) u32 {
        return self.free;
    }

    pub fn txByte(self: *Fake, byte: u8) void {
        self.tx[self.tx_len] = byte;
        self.tx_len += 1;
    }

    pub fn info(_: *Fake) proto.Info {
        return info_value;
    }
};

fn RamOf(comptime blocks: usize) type {
    return struct {
        const RamDev = @This();

        mem: [blocks * block_size]u8 = @splat(0),
        writes: u32 = 0,
        last_count: u32 = 0,
        last_addr: usize = 0,
        /// A write that holds this block fails.
        bad_lba: ?u64 = null,

        fn read(ctx: ?*anyopaque, lba: u64, count: u32, buf: [*]u8) bool {
            const self: *RamDev = @ptrCast(@alignCast(ctx));
            @memcpy(buf[0 .. count * block_size], self.mem[lba * block_size ..][0 .. count * block_size]);
            return true;
        }

        fn write(ctx: ?*anyopaque, lba: u64, count: u32, buf: [*]const u8) bool {
            const self: *RamDev = @ptrCast(@alignCast(ctx));
            self.writes += 1;
            self.last_count = count;
            self.last_addr = @intFromPtr(buf);
            if (self.bad_lba) |bad| if (bad >= lba and bad < lba + count) return false;
            @memcpy(self.mem[lba * block_size ..][0 .. count * block_size], buf[0 .. count * block_size]);
            return true;
        }

        fn block(self: *RamDev) Block {
            return .{
                .ctx = self,
                .block_size = block_size,
                .num_blocks = self.mem.len / block_size,
                .read_blocks = read,
                .write_blocks = write,
            };
        }
    };
}

const Ram = RamOf(64);

// Too large for the stack of a test.
var test_server: Server(*Fake) = undefined;
var test_fake: Fake = .{};
var test_ram: Ram = .{};
var test_reply: proto.Decoder = .{};
var test_request: [proto.header_len + proto.max_payload + proto.trailer_len]u8 = undefined;
var test_devices: [1]Block = undefined;
var test_action: Action = .none;

fn setUp() void {
    test_fake = .{};
    test_ram = .{};
    test_devices = .{test_ram.block()};
    test_server.init(&test_fake, &test_devices, .{});
}

fn request(kind: proto.Type, seq: u16, payload: []const u8) []const u8 {
    const n = proto.encode(&test_request, kind, seq, payload) catch unreachable;
    return test_request[0..n];
}

/// Sends one request and gives the reply that the server sent back.
fn exchange(bytes: []const u8) ?proto.Frame {
    test_fake.rx = bytes;
    test_fake.rx_at = 0;
    test_fake.tx_len = 0;
    test_action = test_server.poll();
    test_reply.reset();
    var reply: ?proto.Frame = null;
    for (test_fake.tx[0..test_fake.tx_len]) |byte| {
        if (test_reply.feed(byte)) |frame| reply = frame;
    }
    return reply;
}

fn expectErr(reply: ?proto.Frame, code: ErrCode) !void {
    const frame = reply orelse return error.TestExpectedReply;
    try testing.expectEqual(proto.Type.err, frame.kind);
    try testing.expectEqual(@backingInt(code), (try proto.Err.read(frame.payload)).code);
}

test "INFO gives the status page" {
    setUp();
    const reply = exchange(request(.info, 0x1234, "")) orelse return error.TestExpectedReply;
    try testing.expectEqual(proto.Type.ok, reply.kind);
    try testing.expectEqual(@as(u16, 0x1234), reply.seq);
    const info = try proto.Info.read(reply.payload);
    try testing.expectEqual(Fake.info_value, info);
}

test "the hash of 8 written blocks is the SHA-256 of the data" {
    setUp();
    var data: [8 * block_size]u8 = undefined;
    for (&data, 0..) |*b, i| b.* = @truncate(i * 7 + 3);
    var payload: [9 + data.len]u8 = undefined;
    const n = (proto.BlkWrite{ .dev = 0, .lba = 5, .data = &data }).write(&payload);
    const written = exchange(request(.blk_write, 1, payload[0..n])) orelse return error.TestExpectedReply;
    try testing.expectEqual(proto.Type.ok, written.kind);

    var range: [13]u8 = undefined;
    _ = (proto.BlkHash{ .dev = 0, .lba = 5, .count = 8 }).write(&range);
    const hashed = exchange(request(.blk_hash, 2, &range)) orelse return error.TestExpectedReply;
    try testing.expectEqual(proto.Type.ok, hashed.kind);
    var want: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(&data, &want, .{});
    try testing.expectEqualSlices(u8, &want, hashed.payload);

    _ = (proto.BlkRead{ .dev = 0, .lba = 5, .count = 8 }).write(&range);
    const read = exchange(request(.blk_read, 3, &range)) orelse return error.TestExpectedReply;
    try testing.expectEqualSlices(u8, &data, read.payload);
}

test "a frame with a bad CRC gets no reply and the next frame works" {
    setUp();
    var bad: [64]u8 = undefined;
    const bytes = request(.info, 1, "");
    @memcpy(bad[0..bytes.len], bytes);
    bad[bytes.len - 1] ^= 0x01;
    try testing.expect(exchange(bad[0..bytes.len]) == null);
    const reply = exchange(request(.info, 2, "")) orelse return error.TestExpectedReply;
    try testing.expectEqual(@as(u16, 2), reply.seq);
}

test "a write that is not a multiple of 512 gives ERR 2" {
    setUp();
    var data: [700]u8 = @splat(0xaa);
    var payload: [9 + data.len]u8 = undefined;
    const n = (proto.BlkWrite{ .dev = 0, .lba = 0, .data = &data }).write(&payload);
    try expectErr(exchange(request(.blk_write, 1, payload[0..n])), .bad_length);
    try testing.expectEqual(@as(u8, 0), test_ram.mem[0]);
}

test "a write of many blocks is one aligned call to the device" {
    setUp();
    var data: [8 * block_size]u8 = undefined;
    for (&data, 0..) |*b, i| b.* = @truncate(i);
    var payload: [9 + data.len]u8 = undefined;
    const n = (proto.BlkWrite{ .dev = 0, .lba = 3, .data = &data }).write(&payload);
    const reply = exchange(request(.blk_write, 1, payload[0..n])) orelse return error.TestExpectedReply;
    try testing.expectEqual(proto.Type.ok, reply.kind);
    try testing.expectEqual(@as(u32, 1), test_ram.writes);
    try testing.expectEqual(@as(u32, 8), test_ram.last_count);
    try testing.expectEqual(@as(usize, 0), test_ram.last_addr % 4);
    try testing.expectEqualSlices(u8, &data, test_ram.mem[3 * block_size ..][0..data.len]);
}

test "a failed write of many blocks gives the first bad block" {
    setUp();
    test_ram.bad_lba = 6;
    var data: [8 * block_size]u8 = @splat(0x5a);
    var payload: [9 + data.len]u8 = undefined;
    const n = (proto.BlkWrite{ .dev = 0, .lba = 3, .data = &data }).write(&payload);
    const reply = exchange(request(.blk_write, 1, payload[0..n])) orelse return error.TestExpectedReply;
    try testing.expectEqual(proto.Type.err, reply.kind);
    const err = try proto.Err.read(reply.payload);
    try testing.expectEqual(@as(u64, 6), err.lba);
}

test "a bad device, a range past the end and a large read give errors" {
    setUp();
    var range: [13]u8 = undefined;
    _ = (proto.BlkRead{ .dev = 1, .lba = 0, .count = 1 }).write(&range);
    try expectErr(exchange(request(.blk_read, 1, &range)), .no_device);
    _ = (proto.BlkRead{ .dev = 0, .lba = 60, .count = 8 }).write(&range);
    try expectErr(exchange(request(.blk_read, 2, &range)), .out_of_range);
    _ = (proto.BlkRead{ .dev = 0, .lba = 0, .count = max_read_blocks + 1 }).write(&range);
    try expectErr(exchange(request(.blk_read, 3, &range)), .too_large);
}

test "REBOOT replies, then asks the caller for the reset" {
    setUp();
    test_fake.rx = request(.reboot, 9, "\x01");
    test_fake.rx_at = 0;
    const action = test_server.poll();
    try testing.expectEqual(proto.Reboot.Mode.stay_rcp, action.reboot.mode);
    test_reply.reset();
    var reply: ?proto.Frame = null;
    for (test_fake.tx[0..test_fake.tx_len]) |byte| {
        if (test_reply.feed(byte)) |frame| reply = frame;
    }
    try testing.expectEqual(proto.Type.ok, reply.?.kind);
    try testing.expectEqual(@as(u16, 9), reply.?.seq);
}

test "REBOOT mode 2 asks the caller for the shell" {
    setUp();
    test_fake.rx = request(.reboot, 4, "\x02");
    test_fake.rx_at = 0;
    try testing.expectEqual(Action{ .reboot = .{ .mode = .shell } }, test_server.poll());
}

fn testRecord() ?[]const u8 {
    return "HWT1 record";
}

test "HWTEST_RESULT gives the record, or an empty reply when there is none" {
    setUp();
    const none = exchange(request(.hwtest_result, 0x000b, "")) orelse return error.TestExpectedReply;
    try testing.expectEqual(proto.Type.ok, none.kind);
    try testing.expectEqual(@as(usize, 0), none.payload.len);
    test_server.init(&test_fake, &test_devices, .{ .result = testRecord });
    const got = exchange(request(.hwtest_result, 0x000c, "")) orelse return error.TestExpectedReply;
    try testing.expectEqual(proto.Type.ok, got.kind);
    try testing.expectEqualStrings("HWT1 record", got.payload);
}

const test_token: [proto.token_len]u8 = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };

fn setUpTcp() void {
    setUp();
    test_server.init(&test_fake, &test_devices, .{ .token = test_token });
}

fn helloRequest(seq: u16, token: [proto.token_len]u8) []const u8 {
    var payload: [proto.token_len]u8 = undefined;
    _ = (proto.Hello{ .token = token }).write(&payload);
    return request(.hello, seq, &payload);
}

test "with a token, each request waits for a HELLO with the right token" {
    setUpTcp();
    try expectErr(exchange(request(.info, 1, "")), .not_open);
    var range: [13]u8 = undefined;
    _ = (proto.BlkRead{ .dev = 0, .lba = 0, .count = 1 }).write(&range);
    try expectErr(exchange(request(.blk_read, 2, &range)), .not_open);

    var wrong = test_token;
    wrong[15] ^= 0x80;
    try expectErr(exchange(helloRequest(3, wrong)), .bad_token);
    try expectErr(exchange(request(.info, 4, "")), .not_open);

    const ok = exchange(helloRequest(5, test_token)) orelse return error.TestExpectedReply;
    try testing.expectEqual(proto.Type.ok, ok.kind);
    try testing.expectEqual(@as(u16, 5), ok.seq);
    const info = exchange(request(.info, 6, "")) orelse return error.TestExpectedReply;
    try testing.expectEqual(proto.Type.ok, info.kind);
    try testing.expectEqual(Fake.info_value, try proto.Info.read(info.payload));

    // A wrong HELLO after a right one closes the session again.
    try expectErr(exchange(helloRequest(7, wrong)), .bad_token);
    try expectErr(exchange(request(.info, 8, "")), .not_open);
}

test "NET_UP on the network transport is a bad request" {
    setUpTcp();
    _ = exchange(helloRequest(1, test_token));
    var payload: [proto.NetUp.size]u8 = undefined;
    _ = (proto.NetUp{ .mode = .dhcp, .ip = 0, .prefix = 0, .gw = 0, .token = test_token }).write(&payload);
    test_fake.rx = request(.net_up, 2, &payload);
    test_fake.rx_at = 0;
    test_fake.tx_len = 0;
    try testing.expectEqual(Action.none, test_server.poll());
    test_reply.reset();
    var reply: ?proto.Frame = null;
    for (test_fake.tx[0..test_fake.tx_len]) |byte| {
        if (test_reply.feed(byte)) |frame| reply = frame;
    }
    try expectErr(reply, .bad_request);
}

test "HELLO with no token is a bad request" {
    setUp();
    try expectErr(exchange(helloRequest(1, test_token)), .bad_request);
}

test "reset asks for a HELLO again and drops the partial frame" {
    setUpTcp();
    _ = exchange(helloRequest(1, test_token));
    try testing.expectEqual(proto.Type.ok, exchange(request(.info, 2, "")).?.kind);

    const bytes = request(.info, 3, "");
    test_fake.rx = bytes[0..5];
    test_fake.rx_at = 0;
    _ = test_server.poll();
    try testing.expectEqual(@as(usize, 5), test_server.partial());
    test_server.reset();
    try testing.expectEqual(@as(usize, 0), test_server.partial());
    try expectErr(exchange(request(.info, 4, "")), .not_open);
}

test "NET_UP on JTAG gives the parsed request and its seq, with no reply yet" {
    setUp();
    const up: proto.NetUp = .{ .mode = .static, .ip = 0xC0A80132, .prefix = 24, .gw = 0xC0A80101, .token = test_token };
    var payload: [proto.NetUp.size]u8 = undefined;
    _ = up.write(&payload);
    test_fake.rx = request(.net_up, 0x4242, &payload);
    test_fake.rx_at = 0;
    test_fake.tx_len = 0;
    const action = test_server.poll();
    try testing.expectEqual(up, action.net_up.req);
    try testing.expectEqual(@as(u16, 0x4242), action.net_up.seq);
    try testing.expectEqual(@as(usize, 0), test_fake.tx_len);

    // A bad payload gets its reply at once.
    payload[5] = 33;
    try expectErr(exchange(request(.net_up, 2, &payload)), .bad_request);
}

test "replyNetUp writes the 27 byte payload in little endian, or the error" {
    setUp();
    test_fake.tx_len = 0;
    test_server.replyNetUp(0x77, .{ .ok = .{ .ip = 0xC0A80132, .prefix = 24, .gw = 0xC0A80101, .port = 7700, .token = test_token } });
    test_reply.reset();
    var reply: ?proto.Frame = null;
    for (test_fake.tx[0..test_fake.tx_len]) |byte| {
        if (test_reply.feed(byte)) |frame| reply = frame;
    }
    const frame = reply orelse return error.TestExpectedReply;
    try testing.expectEqual(proto.Type.ok, frame.kind);
    try testing.expectEqual(@as(u16, 0x77), frame.seq);
    const want = [_]u8{ 0x32, 0x01, 0xa8, 0xc0, 24, 0x01, 0x01, 0xa8, 0xc0, 0x14, 0x1e } ++ test_token;
    try testing.expectEqual(@as(usize, 27), frame.payload.len);
    try testing.expectEqualSlices(u8, &want, frame.payload);

    test_fake.tx_len = 0;
    test_server.replyNetUp(0x78, .{ .err = .no_lease });
    test_reply.reset();
    reply = null;
    for (test_fake.tx[0..test_fake.tx_len]) |byte| {
        if (test_reply.feed(byte)) |f| reply = f;
    }
    try expectErr(reply, .no_lease);
    try testing.expectEqual(@as(u16, 0x78), reply.?.seq);
}

/// A transport with the bulk calls, which moves at most `chunk` bytes in each call.
const BulkFake = struct {
    fake: Fake = .{},
    chunk: usize = 1000,
    bulk_reads: usize = 0,

    pub fn rxByte(self: *BulkFake) ?u8 {
        return self.fake.rxByte();
    }

    pub fn rxRead(self: *BulkFake, buf: []u8) usize {
        const n = @min(buf.len, self.chunk, self.fake.rx.len - self.fake.rx_at);
        @memcpy(buf[0..n], self.fake.rx[self.fake.rx_at..][0..n]);
        self.fake.rx_at += n;
        if (n > 0) self.bulk_reads += 1;
        return n;
    }

    pub fn txFree(self: *BulkFake) u32 {
        return self.fake.txFree();
    }

    pub fn txByte(self: *BulkFake, byte: u8) void {
        self.fake.txByte(byte);
    }

    pub fn txWrite(self: *BulkFake, bytes: []const u8) usize {
        const n = @min(bytes.len, self.chunk);
        @memcpy(self.fake.tx[self.fake.tx_len..][0..n], bytes[0..n]);
        self.fake.tx_len += n;
        return n;
    }

    pub fn info(self: *BulkFake) proto.Info {
        return self.fake.info();
    }
};

var test_bulk_server: Server(*BulkFake) = undefined;
var test_bulk: BulkFake = .{};

fn bulkExchange(bytes: []const u8) ?proto.Frame {
    test_bulk.fake.rx = bytes;
    test_bulk.fake.rx_at = 0;
    test_bulk.fake.tx_len = 0;
    _ = test_bulk_server.poll();
    test_reply.reset();
    var reply: ?proto.Frame = null;
    for (test_bulk.fake.tx[0..test_bulk.fake.tx_len]) |byte| {
        if (test_reply.feed(byte)) |frame| reply = frame;
    }
    return reply;
}

test "the bulk calls move a 32 KiB write and read, and a bad CRC still drops the frame" {
    test_ram = .{};
    test_devices = .{test_ram.block()};
    test_bulk = .{};
    test_bulk_server.init(&test_bulk, &test_devices, .{});

    var data: [64 * block_size]u8 = undefined;
    for (&data, 0..) |*b, i| b.* = @truncate(i * 13 + 1);
    const payload = try testing.allocator.alloc(u8, 9 + data.len);
    defer testing.allocator.free(payload);
    const n = (proto.BlkWrite{ .dev = 0, .lba = 0, .data = &data }).write(payload);

    // The same frame with a bad CRC, then the good frame.
    const good = request(.blk_write, 1, payload[0..n]);
    const both = try testing.allocator.alloc(u8, 2 * good.len);
    defer testing.allocator.free(both);
    @memcpy(both[0..good.len], good);
    both[good.len - 1] ^= 0x01;
    @memcpy(both[good.len..], good);
    const written = bulkExchange(both) orelse return error.TestExpectedReply;
    try testing.expectEqual(proto.Type.ok, written.kind);
    try testing.expectEqualSlices(u8, &data, &test_ram.mem);
    try testing.expect(test_bulk.bulk_reads > 2 * data.len / test_bulk.chunk - 2);

    var range: [13]u8 = undefined;
    _ = (proto.BlkRead{ .dev = 0, .lba = 0, .count = 64 }).write(&range);
    const read = bulkExchange(request(.blk_read, 2, &range)) orelse return error.TestExpectedReply;
    try testing.expectEqual(@as(u16, 2), read.seq);
    try testing.expectEqualSlices(u8, &data, read.payload);
}

test "a wrong HELLO asks the caller to drop the client" {
    setUpTcp();
    var wrong = test_token;
    wrong[3] ^= 1;
    try expectErr(exchange(helloRequest(1, wrong)), .bad_token);
    try testing.expectEqual(Action.drop_client, test_action);
    const ok = exchange(helloRequest(2, test_token)) orelse return error.TestExpectedReply;
    try testing.expectEqual(proto.Type.ok, ok.kind);
    try testing.expectEqual(Action.none, test_action);
}

test "NET_UP with a zero token is a bad request" {
    setUp();
    var payload: [proto.NetUp.size]u8 = undefined;
    _ = (proto.NetUp{ .mode = .dhcp, .ip = 0, .prefix = 0, .gw = 0, .token = test_token }).write(&payload);
    @memset(payload[10..], 0);
    try expectErr(exchange(request(.net_up, 1, &payload)), .bad_request);
    try testing.expectEqual(Action.none, test_action);
}

test "setToken replaces the token and asks for a HELLO again" {
    setUpTcp();
    try testing.expectEqual(proto.Type.ok, exchange(helloRequest(1, test_token)).?.kind);
    var next = test_token;
    next[7] ^= 0x55;
    test_server.setToken(next);
    try expectErr(exchange(request(.info, 2, "")), .not_open);
    try expectErr(exchange(helloRequest(3, test_token)), .bad_token);
    const ok = exchange(helloRequest(4, next)) orelse return error.TestExpectedReply;
    try testing.expectEqual(proto.Type.ok, ok.kind);
    try testing.expectEqual(proto.Type.ok, exchange(request(.info, 5, "")).?.kind);
}

test "a NET_UP keeps the address only with the same mode and static address" {
    const dhcp: proto.NetUp = .{ .mode = .dhcp, .ip = 0, .prefix = 0, .gw = 0, .token = test_token };
    var next = dhcp;
    next.token[0] ^= 1;
    try testing.expectEqual(NetUpStep.keep_address, netUpStep(dhcp, next));

    const static: proto.NetUp = .{ .mode = .static, .ip = 0xC0A80132, .prefix = 24, .gw = 0xC0A80101, .token = test_token };
    try testing.expectEqual(NetUpStep.new_address, netUpStep(dhcp, static));
    try testing.expectEqual(NetUpStep.new_address, netUpStep(static, dhcp));
    var same = static;
    same.token[0] ^= 1;
    try testing.expectEqual(NetUpStep.keep_address, netUpStep(static, same));
    for (0..3) |field| {
        var moved = static;
        switch (field) {
            0 => moved.ip += 1,
            1 => moved.prefix = 16,
            else => moved.gw += 1,
        }
        try testing.expectEqual(NetUpStep.new_address, netUpStep(static, moved));
    }
}

const BigRam = RamOf(320);

// The stream tests use a device with room for more than one 64 KiB chunk.
var test_big_ram: BigRam = .{};
var test_stream: [proto.header_len + 13 + proto.trailer_len + 3 + 300 * block_size]u8 = undefined;

fn setUpStream(server: anytype, transport: anytype) !void {
    test_big_ram = .{};
    test_devices = .{test_big_ram.block()};
    server.init(transport, &test_devices, .{ .token = test_token });
}

/// The BLK_STREAM frame, the pad for the stream offset `at`, then `data`.
fn streamRequest(seq: u16, lba: u64, data: []const u8, at: u64) []const u8 {
    var payload: [13]u8 = undefined;
    const count: u32 = @intCast(data.len / block_size);
    _ = (proto.BlkStream{ .dev = 0, .lba = lba, .count = count }).write(&payload);
    const n = proto.encode(&test_stream, .blk_stream, seq, &payload) catch unreachable;
    const pad = proto.BlkStream.pad(at + n);
    @memset(test_stream[n..][0..pad], 0);
    @memcpy(test_stream[n + pad ..][0..data.len], data);
    return test_stream[0 .. n + pad + data.len];
}

fn expectSum(reply: ?proto.Frame, data: []align(8) const u8) !void {
    const frame = reply orelse return error.TestExpectedReply;
    try testing.expectEqual(proto.Type.ok, frame.kind);
    var want: proto.BlkStream.Sum = .{};
    want.update(data);
    var bytes: [proto.BlkStream.Sum.size]u8 = undefined;
    _ = want.write(&bytes);
    try testing.expectEqualSlices(u8, &bytes, frame.payload);
}

fn fill(data: []u8, seed: u8) void {
    for (data, 0..) |*b, i| b.* = @truncate(i *% 31 +% seed);
}

test "a stream after each pad writes its blocks and replies with the sum" {
    try setUpStream(&test_server, &test_fake);
    try testing.expectEqual(proto.Type.ok, exchange(helloRequest(1, test_token)).?.kind);
    var data: [3 * block_size]u8 align(8) = undefined;
    for (0..4) |skew| {
        fill(&data, @intCast(skew));
        // Bytes before a frame do not decode, but they move the stream offset.
        var lead: [3]u8 = @splat(0);
        try testing.expect(exchange(lead[0..skew]) == null);
        const lba = 10 + skew * 4;
        try expectSum(exchange(streamRequest(@intCast(2 + skew), lba, &data, test_server.rx_total)), &data);
        try testing.expectEqualSlices(u8, &data, test_big_ram.mem[lba * block_size ..][0..data.len]);
    }
    try testing.expectEqual(proto.Type.ok, exchange(request(.info, 9, "")).?.kind);
}

test "a stream that comes in two parts replies after the last part" {
    try setUpStream(&test_server, &test_fake);
    _ = exchange(helloRequest(1, test_token));
    var data: [4 * block_size]u8 align(8) = undefined;
    fill(&data, 5);
    const bytes = streamRequest(2, 0, &data, test_server.rx_total);
    try testing.expect(exchange(bytes[0 .. bytes.len - 700]) == null);
    try expectSum(exchange(bytes[bytes.len - 700 ..]), &data);
    try testing.expectEqualSlices(u8, &data, test_big_ram.mem[0..data.len]);
}

test "a stream of 300 blocks with the bulk calls writes in 64 KiB parts" {
    test_bulk = .{};
    try setUpStream(&test_bulk_server, &test_bulk);
    _ = bulkExchange(helloRequest(1, test_token));
    const data = try testing.allocator.alignedAlloc(u8, .@"8", 300 * block_size);
    defer testing.allocator.free(data);
    fill(data, 9);
    try expectSum(bulkExchange(streamRequest(2, 4, data, test_bulk_server.rx_total)), data);
    try testing.expectEqualSlices(u8, data, test_big_ram.mem[4 * block_size ..][0..data.len]);
    try testing.expectEqual(@as(u32, 3), test_big_ram.writes);
    try testing.expectEqual(@as(u32, 44), test_big_ram.last_count);
}

test "a write error in a stream reads the rest of the data, then gives the first bad block" {
    test_bulk = .{};
    try setUpStream(&test_bulk_server, &test_bulk);
    _ = bulkExchange(helloRequest(1, test_token));
    test_big_ram.bad_lba = 140;
    const data = try testing.allocator.alignedAlloc(u8, .@"8", 300 * block_size);
    defer testing.allocator.free(data);
    fill(data, 3);
    const reply = bulkExchange(streamRequest(2, 0, data, test_bulk_server.rx_total));
    try expectErr(reply, .io);
    try testing.expectEqual(@as(u64, 140), (try proto.Err.read(reply.?.payload)).lba);
    try testing.expectEqual(proto.Type.ok, bulkExchange(request(.info, 3, "")).?.kind);
}

test "a stream past the end of the device reads its data, then gives ERR 6" {
    try setUpStream(&test_server, &test_fake);
    _ = exchange(helloRequest(1, test_token));
    var data: [4 * block_size]u8 align(8) = undefined;
    fill(&data, 1);
    try expectErr(exchange(streamRequest(2, 318, &data, test_server.rx_total)), .out_of_range);
    try testing.expectEqual(@as(u32, 0), test_big_ram.writes);
    try testing.expectEqual(proto.Type.ok, exchange(request(.info, 3, "")).?.kind);
}

test "a stream on JTAG or with no blocks is refused at once" {
    setUp();
    var payload: [13]u8 = undefined;
    _ = (proto.BlkStream{ .dev = 0, .lba = 0, .count = 1 }).write(&payload);
    try expectErr(exchange(request(.blk_stream, 1, &payload)), .bad_request);

    setUpTcp();
    _ = exchange(helloRequest(1, test_token));
    _ = (proto.BlkStream{ .dev = 0, .lba = 0, .count = 0 }).write(&payload);
    try expectErr(exchange(request(.blk_stream, 2, &payload)), .bad_length);
    try testing.expectEqual(proto.Type.ok, exchange(request(.info, 3, "")).?.kind);
}

test "BLK_ZERO writes zeros over old data and gives the first bad block" {
    setUp();
    @memset(&test_ram.mem, 0xff);
    var payload: [13]u8 = undefined;
    _ = (proto.BlkZero{ .dev = 0, .lba = 2, .count = 5 }).write(&payload);
    try testing.expectEqual(proto.Type.ok, exchange(request(.blk_zero, 1, &payload)).?.kind);
    try testing.expect(std.mem.allEqual(u8, test_ram.mem[0 .. 2 * block_size], 0xff));
    try testing.expect(std.mem.allEqual(u8, test_ram.mem[2 * block_size .. 7 * block_size], 0));
    try testing.expect(std.mem.allEqual(u8, test_ram.mem[7 * block_size ..], 0xff));

    test_ram.bad_lba = 4;
    const reply = exchange(request(.blk_zero, 2, &payload));
    try expectErr(reply, .io);
    try testing.expectEqual(@as(u64, 4), (try proto.Err.read(reply.?.payload)).lba);
}
