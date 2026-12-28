//! Decodes the bytes of a serial terminal into EFI keys. The console input of
//! the boot services and the keys at boot both use it.

const std = @import("std");

pub const esc: u8 = 0x1b;

/// The time in microseconds that tells a lone ESC from a sequence. A network
/// or JTAG console can send the bytes of one key with gaps.
pub const sequence_window_us = 50_000;

// EFI scan codes of the keys that a terminal sends.
pub const scan_up: u16 = 0x01;
pub const scan_down: u16 = 0x02;
pub const scan_right: u16 = 0x03;
pub const scan_left: u16 = 0x04;
pub const scan_home: u16 = 0x05;
pub const scan_end: u16 = 0x06;
pub const scan_insert: u16 = 0x07;
pub const scan_delete: u16 = 0x08;
pub const scan_page_up: u16 = 0x09;
pub const scan_page_down: u16 = 0x0a;
pub const scan_f1: u16 = 0x0b;
pub const scan_f2: u16 = 0x0c;
pub const scan_f12: u16 = 0x16;
pub const scan_esc: u16 = 0x17;

/// A decoded key and the number of bytes it used. A `used` of 0 means that
/// the bytes start an escape sequence whose end has not come yet.
pub const Decode = struct { scan: u16, char: u16, used: usize };

/// Decode the key at the front of `buf`. `buf` is never empty.
pub fn decode(buf: []const u8) Decode {
    if (buf.len == 0) return .{ .scan = 0, .char = 0, .used = 0 };
    if (buf[0] != esc) {
        // A plain byte. Deliver a line feed as the UEFI carriage return (Enter).
        const c: u16 = if (buf[0] == '\n') '\r' else buf[0];
        return .{ .scan = 0, .char = c, .used = 1 };
    }
    // A lone ESC, or ESC before a byte that does not start a control
    // sequence, is the Escape key. CSI (ESC [) and SS3 (ESC O) start the
    // arrow and function keys.
    if (buf.len < 2) return .{ .scan = 0, .char = 0, .used = 0 };
    if (buf[1] != '[' and buf[1] != 'O') return .{ .scan = scan_esc, .char = 0, .used = 1 };
    if (buf.len < 3) return .{ .scan = 0, .char = 0, .used = 0 };

    // Letter-final forms: the arrows (A-D), Home (H), End (F), and F1-F4 (P-S).
    const scan = letterScan(buf[2]);
    if (scan != 0) return .{ .scan = scan, .char = 0, .used = 3 };

    // Numeric forms: ESC [ <digits> ~, or ESC [ <digits> ; <modifier> <final>
    // for a key with Shift or Ctrl. The number saturates, because the bytes come
    // from outside. The modifier is dropped.
    if (buf[1] == '[' and std.ascii.isDigit(buf[2])) {
        var k: usize = 2;
        var num: u16 = 0;
        var first = true;
        while (k < buf.len and (std.ascii.isDigit(buf[k]) or buf[k] == ';')) : (k += 1) {
            if (buf[k] == ';') first = false else if (first) num = num *| 10 +| (buf[k] - '0');
        }
        if (k >= buf.len) return .{ .scan = 0, .char = 0, .used = 0 };
        if (buf[k] != '~') return .{ .scan = letterScan(buf[k]), .char = 0, .used = k + 1 };
        const s: u16 = switch (num) {
            1, 7 => scan_home,
            2 => scan_insert,
            3 => scan_delete,
            4, 8 => scan_end,
            5 => scan_page_up,
            6 => scan_page_down,
            11...15 => scan_f1 + (num - 11),
            17...21 => scan_f1 + 5 + (num - 17),
            23, 24 => scan_f1 + 10 + (num - 23),
            else => 0,
        };
        return .{ .scan = s, .char = 0, .used = k + 1 };
    }

    // An unknown 3-byte sequence: consume it so it does not block the FIFO.
    return .{ .scan = 0, .char = 0, .used = 3 };
}

fn letterScan(final: u8) u16 {
    return switch (final) {
        'A' => scan_up,
        'B' => scan_down,
        'C' => scan_right,
        'D' => scan_left,
        'H' => scan_home,
        'F' => scan_end,
        'P', 'Q', 'R', 'S' => scan_f1 + (final - 'P'),
        else => 0,
    };
}

pub const Key = struct { scan: u16, char: u16 };

pub const Found = union(enum) {
    /// No ESC in the bytes.
    none,
    /// An ESC starts a sequence that has not ended yet.
    partial,
    key: Key,
};

/// The first key that starts with ESC in `buf`. The bytes before the ESC are dropped.
pub fn findEscape(buf: []const u8) Found {
    const at = std.mem.indexOfScalar(u8, buf, esc) orelse return .none;
    const d = decode(buf[at..]);
    if (d.used == 0) return .partial;
    return .{ .key = .{ .scan = d.scan, .char = d.char } };
}

const testing = std.testing;

fn expectKey(bytes: []const u8, scan: u16, char: u16, used: usize) !void {
    try testing.expectEqual(Decode{ .scan = scan, .char = char, .used = used }, decode(bytes));
}

test "the arrows come in both the CSI and the SS3 form" {
    try expectKey("\x1b[A", scan_up, 0, 3);
    try expectKey("\x1bOB", scan_down, 0, 3);
}

test "F12 and F2 decode from their terminal sequences" {
    try expectKey("\x1b[24~", scan_f12, 0, 5);
    try expectKey("\x1bOQ", scan_f2, 0, 3);
    try expectKey("\x1b[12~", scan_f2, 0, 5);
    try expectKey("\x1b[17~", scan_f1 + 5, 0, 5);
}

test "a lone ESC waits and ESC before a plain byte is the escape key" {
    try expectKey("\x1b", 0, 0, 0);
    try expectKey("\x1b\x1b", scan_esc, 0, 1);
    try expectKey("\x1bx", scan_esc, 0, 1);
    try expectKey("\x1b[2", 0, 0, 0);
}

test "a plain byte is a character and a line feed is enter" {
    try expectKey("a", 0, 'a', 1);
    try expectKey("\n", 0, '\r', 1);
}

test "a long number does not overflow" {
    try expectKey("\x1b[999999~", 0, 0, 9);
}

test "findEscape drops the bytes before the ESC" {
    try testing.expectEqual(Found{ .key = .{ .scan = scan_f12, .char = 0 } }, findEscape("xy\x1b[24~"));
    try testing.expectEqual(Found.none, findEscape("ab"));
    try testing.expectEqual(Found.partial, findEscape("a\x1b[2"));
}

test "a key with a modifier decodes as the key and leaves no bytes" {
    try expectKey("\x1b[1;5A", scan_up, 0, 6);
    try expectKey("\x1b[24;2~", scan_f12, 0, 7);
    try expectKey("\x1b[1;5", 0, 0, 0);
    try expectKey("\x1b[2;5x", 0, 0, 6);
}

/// The bytes from the last ESC of a stream. It tells if the stream ends inside
/// an escape sequence.
pub const Tail = struct {
    buf: [8]u8 = undefined,
    len: usize = 0,

    pub fn add(t: *Tail, chunk: []const u8) void {
        var rest = chunk;
        if (std.mem.lastIndexOfScalar(u8, chunk, esc)) |at| {
            t.len = 0;
            rest = chunk[at..];
        } else if (t.len == 0) return;
        const n = @min(rest.len, t.buf.len - t.len);
        @memcpy(t.buf[t.len..][0..n], rest[0..n]);
        t.len += n;
    }

    /// True when the bytes end inside an escape sequence.
    pub fn open(t: *const Tail) bool {
        if (t.len == 0 or t.len == t.buf.len) return false;
        return decode(t.buf[0..t.len]).used == 0;
    }
};

test "the drain tail is open only inside an escape sequence" {
    var t: Tail = .{};
    t.add("ab");
    try testing.expect(!t.open());
    t.add("x\x1bO");
    try testing.expect(t.open());
    t.add("Q");
    try testing.expect(!t.open());
    t.add("\x1b[2");
    try testing.expect(t.open());
    t.add("4~zz");
    try testing.expect(!t.open());
}

/// The console bytes that wait to become keys. An arrow key comes as some
/// bytes (ESC [ A), so the queue keeps them until they make a full key.
/// After a loss, the queue also drops the bytes that come before the line is
/// quiet for the window, and a new key in them is lost.
pub const Queue = struct {
    buf: [capacity]u8 = undefined,
    len: usize = 0,
    /// Set after the UART lost bytes, until the line is quiet.
    dropping: bool = false,
    last: u64 = 0,

    pub const capacity = 8;

    pub fn free(q: *const Queue) usize {
        return q.buf.len - q.len;
    }

    /// Adds the bytes of one UART read at time `now`. `lost` tells that the
    /// UART dropped bytes since the last read. The bytes around the gap make
    /// no true key, so the queue drops all bytes until `quiet` ticks without one.
    pub fn add(q: *Queue, bytes: []const u8, lost: bool, now: u64, quiet: u64) void {
        std.debug.assert(bytes.len <= q.free());
        if (lost) {
            q.len = 0;
            q.dropping = true;
            q.last = now;
            return;
        }
        if (q.dropping) {
            if (bytes.len != 0) {
                q.last = now;
            } else if (now -% q.last >= quiet) {
                q.dropping = false;
            }
            return;
        }
        @memcpy(q.buf[q.len..][0..bytes.len], bytes);
        q.len += bytes.len;
    }

    /// Removes the key at the front. A `used` of 0 means that the key has not
    /// ended. When `timed_out`, a sequence that has not ended is a lone ESC.
    pub fn take(q: *Queue, timed_out: bool) Decode {
        var d = decode(q.buf[0..q.len]);
        if (d.used == 0 and q.len != 0 and timed_out) d = .{ .scan = scan_esc, .char = 0, .used = 1 };
        std.mem.copyForwards(u8, q.buf[0 .. q.len - d.used], q.buf[d.used..q.len]);
        q.len -= d.used;
        return d;
    }
};

fn takeAll(q: *Queue, scans: []u16) []u16 {
    var n: usize = 0;
    while (q.len != 0) {
        const d = q.take(true);
        scans[n] = d.scan;
        n += 1;
    }
    return scans[0..n];
}

test "a lone ESC is the escape key after the window" {
    var q: Queue = .{};
    q.add("\x1b", false, 0, 10);
    try testing.expectEqual(@as(usize, 0), q.take(false).used);
    var scans: [4]u16 = undefined;
    try testing.expectEqualSlices(u16, &.{scan_esc}, takeAll(&q, &scans));
}

test "repeated F2 keys that come in parts are F2 keys" {
    var q: Queue = .{};
    var scans: [8]u16 = undefined;
    var n: usize = 0;
    for ([_][]const u8{ "\x1bO", "Q\x1b", "OQ\x1bOQ", "\x1b", "OQ" }) |chunk| {
        q.add(chunk, false, 0, 10);
        while (true) {
            const d = q.take(false);
            if (d.used == 0) break;
            scans[n] = d.scan;
            n += 1;
        }
    }
    try testing.expectEqualSlices(u16, &.{ scan_f2, scan_f2, scan_f2, scan_f2 }, scans[0..n]);
    try testing.expectEqual(@as(usize, 0), q.len);
}

test "a held F2 that overran the UART gives no escape key" {
    // The UART FIFO holds 16 bytes and drops the bytes after them. A held F2
    // fills it with five F2 keys and the ESC of a sixth. That ESC came out as
    // the escape key and closed the setup app.
    var q: Queue = .{};
    var scans: [8]u16 = undefined;
    q.add("\x1bOQ\x1bOQ\x1bO", true, 100, 10);
    try testing.expectEqual(@as(usize, 0), takeAll(&q, &scans).len);
    q.add("Q\x1bOQ\x1bOQ\x1b", false, 105, 10);
    try testing.expectEqual(@as(usize, 0), takeAll(&q, &scans).len);
    q.add("", false, 120, 10);
    try testing.expectEqual(@as(usize, 0), q.len);
    q.add("\x1b", false, 130, 10);
    try testing.expectEqualSlices(u16, &.{scan_esc}, takeAll(&q, &scans));
}
