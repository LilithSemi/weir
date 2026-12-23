//! The RCP request handlers, over any byte transport. A transport gives
//! `rxByte() ?u8`, `txFree() u32`, `txByte(u8)` and `info() proto.Info`.

const std = @import("std");
const proto = @import("rcp_proto");
const conduit = @import("conduit");

const Block = conduit.device.Block;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const block_size = 512;

/// The most blocks that one BLK_READ reply holds.
pub const max_read_blocks = 64 * 1024 / block_size;

pub const ErrCode = enum(u16) {
    bad_request = 1,
    bad_length = 2,
    no_device = 3,
    io = 4,
    too_large = 5,
    out_of_range = 6,
    not_a_request = 7,
};

pub const Action = union(enum) {
    none,
    reboot: proto.Reboot,
};

const Failure = struct {
    code: ErrCode,
    lba: u64 = 0,
    msg: []const u8,
};

const Outcome = union(enum) {
    ok: []const u8,
    err: Failure,
};

pub fn Server(comptime Transport: type) type {
    return struct {
        transport: Transport,
        devices: []const Block,
        decoder: proto.Decoder,
        payload: [proto.max_payload]u8,
        frame: [proto.header_len + proto.max_payload + proto.trailer_len]u8,

        const Self = @This();

        /// The buffers are too large for the stack, so the caller keeps the
        /// server in static memory and sets it up in place.
        pub fn init(self: *Self, transport: Transport, devices: []const Block) void {
            self.transport = transport;
            self.devices = devices;
            self.decoder.reset();
        }

        /// Answers every frame in the bytes that wait in the transport. It
        /// stops after a REBOOT reply, so the caller can do the reset.
        pub fn poll(self: *Self) Action {
            while (self.transport.rxByte()) |byte| {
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

        fn answer(self: *Self, frame: proto.Frame) Action {
            var action: Action = .none;
            const len = switch (self.handle(frame, &action)) {
                .ok => |payload| proto.encode(&self.frame, .ok, frame.seq, payload),
                .err => |f| blk: {
                    const n = (proto.Err{ .code = @backingInt(f.code), .lba = f.lba, .msg = f.msg }).write(&self.payload);
                    break :blk proto.encode(&self.frame, .err, frame.seq, self.payload[0..n]);
                },
            } catch unreachable;
            self.send(self.frame[0..len]);
            return action;
        }

        fn send(self: *Self, bytes: []const u8) void {
            var done: usize = 0;
            while (done < bytes.len) {
                const free = @min(self.transport.txFree(), bytes.len - done);
                for (bytes[done..][0..free]) |byte| self.transport.txByte(byte);
                done += free;
            }
        }

        fn handle(self: *Self, frame: proto.Frame, action: *Action) Outcome {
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
                .ok, .err => .{ .err = .{ .code = .not_a_request, .msg = "not a req" } },
            };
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
            // One block for each call, so a failure gives the exact block.
            for (0..count) |i| {
                const data = req.data[i * block_size ..][0..block_size];
                if (!block.writeBlocks(req.lba + i, 1, data))
                    return .{ .err = .{ .code = .io, .lba = req.lba + i, .msg = "write failed" } };
            }
            return .{ .ok = "" };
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

const Ram = struct {
    mem: [64 * block_size]u8 = @splat(0),

    fn read(ctx: ?*anyopaque, lba: u64, count: u32, buf: [*]u8) bool {
        const self: *Ram = @ptrCast(@alignCast(ctx));
        @memcpy(buf[0 .. count * block_size], self.mem[lba * block_size ..][0 .. count * block_size]);
        return true;
    }

    fn write(ctx: ?*anyopaque, lba: u64, count: u32, buf: [*]const u8) bool {
        const self: *Ram = @ptrCast(@alignCast(ctx));
        @memcpy(self.mem[lba * block_size ..][0 .. count * block_size], buf[0 .. count * block_size]);
        return true;
    }

    fn block(self: *Ram) Block {
        return .{
            .ctx = self,
            .block_size = block_size,
            .num_blocks = self.mem.len / block_size,
            .read_blocks = read,
            .write_blocks = write,
        };
    }
};

// Too large for the stack of a test.
var test_server: Server(*Fake) = undefined;
var test_fake: Fake = .{};
var test_ram: Ram = .{};
var test_reply: proto.Decoder = .{};
var test_request: [proto.header_len + proto.max_payload + proto.trailer_len]u8 = undefined;
var test_devices: [1]Block = undefined;

fn setUp() void {
    test_fake = .{};
    test_ram = .{};
    test_devices = .{test_ram.block()};
    test_server.init(&test_fake, &test_devices);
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
    _ = test_server.poll();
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
    try testing.expect(action.reboot.stay_rcp);
    test_reply.reset();
    var reply: ?proto.Frame = null;
    for (test_fake.tx[0..test_fake.tx_len]) |byte| {
        if (test_reply.feed(byte)) |frame| reply = frame;
    }
    try testing.expectEqual(proto.Type.ok, reply.?.kind);
    try testing.expectEqual(@as(u16, 9), reply.?.seq);
}
