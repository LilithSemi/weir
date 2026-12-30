//! The rules of the host mailbox of a Tenstorrent Blackhole X280 tile, for a
//! mailbox at any address. mailbox.zig uses the mailbox at its fixed address,
//! and the tests use one in plain memory.

const std = @import("std");
const builtin = @import("builtin");
const tm = @import("tenstorrent-mailbox");

pub const Mailbox = tm.Mailbox;
pub const State = tm.State;
pub const Stopped = error{Stopped};

/// The value of a device read that the host answers with a fault.
pub const fault_value: u64 = std.math.maxInt(u64);

pub const Access = struct {
    write: bool,
    /// 1, 2, 4 or 8.
    bytes: u32,
    address: u64,
    /// The value of a write.
    data: u64,
};

/// Orders the mailbox accesses before it before the ones after it. The mailbox
/// is past the caches, so the fence also orders device accesses.
pub fn fence() void {
    if (comptime builtin.cpu.arch.isRISCV()) {
        asm volatile ("fence" ::: .{ .memory = true });
    } else {
        asm volatile ("" ::: .{ .memory = true });
    }
}

pub fn valid(box: *volatile Mailbox) bool {
    return box.magic == tm.magic and box.version == tm.version;
}

/// True when the host asks all harts to stop.
pub fn stopping(box: *volatile Mailbox) bool {
    return box.stop != 0;
}

pub fn setState(box: *volatile Mailbox, hart: usize, state: State) void {
    box.requests[hart].state = state;
    fence();
}

/// Writes the `fault_` fields of the request of `hart`.
pub fn setFault(box: *volatile Mailbox, hart: usize, cause: u64, pc: u64, value: u64) void {
    const request = &box.requests[hart];
    request.fault_cause = cause;
    request.fault_pc = pc;
    request.fault_value = value;
    fence();
}

/// The bytes that the output ring can take now.
pub fn room(box: *volatile Mailbox) u32 {
    const used = box.output.head -% box.output.tail;
    return @as(u32, box.output.data.len) -| used;
}

/// Puts `byte` in the output ring. It waits while the ring is full, and gives
/// error.Stopped when the host asks the harts to stop during the wait.
pub fn put(box: *volatile Mailbox, byte: u8) Stopped!void {
    while (room(box) == 0) {
        if (stopping(box)) return error.Stopped;
    }
    const head = box.output.head;
    box.output.data[head % box.output.data.len] = byte;
    fence();
    box.output.head = head +% 1;
}

pub fn outputEmpty(box: *volatile Mailbox) bool {
    return box.output.head == box.output.tail;
}

pub fn inputReady(box: *volatile Mailbox) bool {
    return box.input.head != box.input.tail;
}

/// Takes one byte from the input ring. Null when the ring is empty.
pub fn get(box: *volatile Mailbox) ?u8 {
    const tail = box.input.tail;
    if (box.input.head == tail) return null;
    fence();
    const byte = box.input.data[tail % box.input.data.len];
    fence();
    box.input.tail = tail +% 1;
    return byte;
}

/// Sends `a` in the request of `hart` and waits for the reply with the same
/// sequence. A read gives its value, a write gives 0 and a fault gives
/// `fault_value`. The wait gives error.Stopped when the host asks the harts to stop.
pub fn access(box: *volatile Mailbox, hart: usize, a: Access) Stopped!u64 {
    std.debug.assert(a.bytes == 1 or a.bytes == 2 or a.bytes == 4 or a.bytes == 8);
    const request = &box.requests[hart];
    request.write = @intFromBool(a.write);
    request.bytes = a.bytes;
    request.address = a.address;
    request.data = a.data;
    fence();
    const sequence = request.sequence +% 1;
    request.sequence = sequence;
    const reply = &box.replies[hart];
    while (reply.sequence != sequence) {
        if (stopping(box)) return error.Stopped;
    }
    fence();
    if (reply.fault != 0) return fault_value;
    return if (a.write) 0 else reply.data;
}

const testing = std.testing;

fn ready() Mailbox {
    var box = std.mem.zeroes(Mailbox);
    box.magic = tm.magic;
    box.version = tm.version;
    return box;
}

test "a mailbox with a wrong magic or version is not valid" {
    var box = ready();
    try testing.expect(valid(&box));
    box.version = tm.version + 1;
    try testing.expect(!valid(&box));
    box = ready();
    box.magic = 0;
    try testing.expect(!valid(&box));
}

test "the output ring puts a byte at head modulo its size and the head wraps" {
    var box = ready();
    box.output.head = std.math.maxInt(u32);
    box.output.tail = std.math.maxInt(u32);
    try put(&box, 'a');
    try put(&box, 'b');
    try testing.expectEqual(@as(u8, 'a'), box.output.data[4095]);
    try testing.expectEqual(@as(u8, 'b'), box.output.data[0]);
    try testing.expectEqual(@as(u32, 1), box.output.head);
    try testing.expectEqual(@as(u32, 4094), room(&box));
    try testing.expect(!outputEmpty(&box));
}

test "a full output ring has no room and a put gives Stopped at a stop" {
    var box = ready();
    box.output.tail = 10;
    box.output.head = 10 + 4096;
    try testing.expectEqual(@as(u32, 0), room(&box));
    box.stop = 1;
    try testing.expectError(error.Stopped, put(&box, 'x'));
    try testing.expectEqual(@as(u32, 10 + 4096), box.output.head);
}

test "a full output ring across the wrap of the counters has no room" {
    var box = ready();
    box.output.tail = std.math.maxInt(u32) - 100;
    box.output.head = box.output.tail +% 4096;
    try testing.expectEqual(@as(u32, 0), room(&box));
}

test "the input ring gives its bytes in order and the tail wraps" {
    var box = ready();
    box.input.tail = std.math.maxInt(u32);
    box.input.head = 1;
    box.input.data[255] = 'h';
    box.input.data[0] = 'i';
    try testing.expect(inputReady(&box));
    try testing.expectEqual(@as(?u8, 'h'), get(&box));
    try testing.expectEqual(@as(?u8, 'i'), get(&box));
    try testing.expectEqual(@as(?u8, null), get(&box));
    try testing.expectEqual(@as(u32, 1), box.input.tail);
    try testing.expect(!inputReady(&box));
}

test "an access writes the request, bumps the sequence and gives the read value" {
    var box = ready();
    box.requests[0].sequence = 7;
    box.replies[0].sequence = 8;
    box.replies[0].data = 0x7472_6976;
    try testing.expectEqual(@as(u64, 0x7472_6976), try access(&box, 0, .{ .write = false, .bytes = 4, .address = 0x1000_1000, .data = 0 }));
    const request = box.requests[0];
    try testing.expectEqual(@as(u32, 8), request.sequence);
    try testing.expectEqual(@as(u32, 0), request.write);
    try testing.expectEqual(@as(u32, 4), request.bytes);
    try testing.expectEqual(@as(u64, 0x1000_1000), request.address);
}

test "a write gives 0 and the request sequence wraps" {
    var box = ready();
    box.requests[2].sequence = std.math.maxInt(u32);
    box.replies[2].sequence = 0;
    box.replies[2].data = 0x5555;
    try testing.expectEqual(@as(u64, 0), try access(&box, 2, .{ .write = true, .bytes = 1, .address = 0x1000_1070, .data = 0x0f }));
    try testing.expectEqual(@as(u32, 0), box.requests[2].sequence);
    try testing.expectEqual(@as(u32, 1), box.requests[2].write);
    try testing.expectEqual(@as(u64, 0x0f), box.requests[2].data);
}

test "a fault reply reads as all ones" {
    var box = ready();
    box.replies[0].sequence = 1;
    box.replies[0].fault = 1;
    box.replies[0].data = 0x1234;
    try testing.expectEqual(fault_value, try access(&box, 0, .{ .write = false, .bytes = 4, .address = 0x1000_1000, .data = 0 }));
}

test "a reply with an old sequence at a stop gives Stopped" {
    var box = ready();
    box.requests[0].sequence = 7;
    box.replies[0].sequence = 7;
    box.stop = 1;
    try testing.expectError(error.Stopped, access(&box, 0, .{ .write = false, .bytes = 4, .address = 0x1000_1000, .data = 0 }));
    try testing.expectEqual(@as(u32, 8), box.requests[0].sequence);
}

test "the state and the fault fields go in the request of the hart" {
    var box = ready();
    setFault(&box, 3, 5, 0x4000_3000_1234, 0x1000_2000);
    setState(&box, 3, .failed);
    try testing.expectEqual(State.failed, box.requests[3].state);
    try testing.expectEqual(@as(u64, 5), box.requests[3].fault_cause);
    try testing.expectEqual(@as(u64, 0x4000_3000_1234), box.requests[3].fault_pc);
    try testing.expectEqual(@as(u64, 0x1000_2000), box.requests[3].fault_value);
    try testing.expectEqual(State.off, box.requests[2].state);
}

test "a panic writes cause 0 and value 0 over an old fault" {
    var box = ready();
    setFault(&box, 1, 5, 0x1000, 0x2000);
    setFault(&box, 1, 0, 0x4000_3000_5678, 0);
    setState(&box, 1, .failed);
    try testing.expectEqual(State.failed, box.requests[1].state);
    try testing.expectEqual(@as(u64, 0), box.requests[1].fault_cause);
    try testing.expectEqual(@as(u64, 0x4000_3000_5678), box.requests[1].fault_pc);
    try testing.expectEqual(@as(u64, 0), box.requests[1].fault_value);
}
