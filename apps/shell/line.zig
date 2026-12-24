//! The line editor of the shell. It takes keys and tells an echo what to draw.

const std = @import("std");

pub const max_line = 256;
pub const max_history = 16;

pub const Key = union(enum) {
    char: u16,
    left,
    right,
    up,
    down,
    backspace,
    enter,
    ctrl_c,
};

pub const Line = struct {
    buf: [max_line]u16 = undefined,
    len: usize = 0,
    cursor: usize = 0,
    /// Entry 0 is the newest line.
    history: [max_history][max_line]u16 = undefined,
    history_len: [max_history]usize = @splat(0),
    count: usize = 0,
    /// The history entry on screen, or null when no entry is on screen.
    view: ?usize = null,
    saved: [max_line]u16 = undefined,
    saved_len: usize = 0,

    /// Applies one key. On enter it returns the line. The slice stays valid
    /// until the next key. The echo needs `writeAll([]const u16)`,
    /// `back(usize)` and `redraw([]const u16, usize)`. The redraw call writes
    /// the tail, clears the given number of columns after it, and moves the
    /// cursor back to where the tail started.
    pub fn feed(self: *Line, key: Key, echo: anytype) ?[]const u16 {
        switch (key) {
            .char => |c| {
                if (self.len == max_line) return null;
                const tail = self.len - self.cursor;
                std.mem.copyBackwards(u16, self.buf[self.cursor + 1 ..][0..tail], self.buf[self.cursor..][0..tail]);
                self.buf[self.cursor] = c;
                self.len += 1;
                self.cursor += 1;
                echo.writeAll(self.buf[self.cursor - 1 .. self.cursor]);
                if (tail != 0) echo.redraw(self.buf[self.cursor..self.len], 0);
            },
            .left => if (self.cursor > 0) {
                self.cursor -= 1;
                echo.back(1);
            },
            .right => if (self.cursor < self.len) {
                echo.writeAll(self.buf[self.cursor .. self.cursor + 1]);
                self.cursor += 1;
            },
            .backspace => if (self.cursor > 0) {
                const tail = self.len - self.cursor;
                std.mem.copyForwards(u16, self.buf[self.cursor - 1 ..][0..tail], self.buf[self.cursor..][0..tail]);
                self.len -= 1;
                self.cursor -= 1;
                echo.back(1);
                echo.redraw(self.buf[self.cursor..self.len], 1);
            },
            .up => {
                const next = if (self.view) |v| v + 1 else 0;
                if (next >= self.count) return null;
                if (self.view == null) {
                    self.saved_len = self.len;
                    @memcpy(self.saved[0..self.len], self.buf[0..self.len]);
                }
                self.view = next;
                self.show(self.history[next][0..self.history_len[next]], echo);
            },
            .down => {
                const v = self.view orelse return null;
                if (v == 0) {
                    self.view = null;
                    var text: [max_line]u16 = undefined;
                    @memcpy(text[0..self.saved_len], self.saved[0..self.saved_len]);
                    self.show(text[0..self.saved_len], echo);
                } else {
                    self.view = v - 1;
                    self.show(self.history[v - 1][0..self.history_len[v - 1]], echo);
                }
            },
            .enter => {
                const text = self.buf[0..self.len];
                self.remember(text);
                self.len = 0;
                self.cursor = 0;
                self.view = null;
                return text;
            },
            .ctrl_c => {
                self.len = 0;
                self.cursor = 0;
                self.view = null;
                echo.writeAll(std.unicode.utf8ToUtf16LeStringLiteral("^C"));
                return self.buf[0..0];
            },
        }
        return null;
    }

    fn remember(self: *Line, text: []const u16) void {
        if (text.len == 0) return;
        if (self.count != 0 and std.mem.eql(u16, text, self.history[0][0..self.history_len[0]])) return;
        const keep: usize = @min(self.count, max_history - 1);
        var i = keep;
        while (i > 0) : (i -= 1) {
            self.history[i] = self.history[i - 1];
            self.history_len[i] = self.history_len[i - 1];
        }
        @memcpy(self.history[0][0..text.len], text);
        self.history_len[0] = text.len;
        self.count = keep + 1;
    }

    fn show(self: *Line, text: []const u16, echo: anytype) void {
        const old = self.len;
        echo.back(self.cursor);
        echo.writeAll(text);
        if (old > text.len) echo.redraw(&.{}, old - text.len);
        @memcpy(self.buf[0..text.len], text);
        self.len = text.len;
        self.cursor = text.len;
    }
};

/// Maps a console key to a line key. Returns null for a key the editor does
/// not use. The scan codes are the ones of the UEFI Simple Text Input protocol.
pub fn keyFromInput(scan: u16, unicode: u16) ?Key {
    if (unicode == 0) {
        return switch (scan) {
            0x01 => .up,
            0x02 => .down,
            0x03 => .right,
            0x04 => .left,
            else => null,
        };
    }
    return switch (unicode) {
        0x03 => .ctrl_c,
        0x08, 0x7f => .backspace,
        '\r' => .enter,
        0x20...0x7e, 0xa0...0xffff => .{ .char = unicode },
        else => null,
    };
}

const testing = std.testing;

/// A screen of one row. It follows the calls like a terminal does.
const TestEcho = struct {
    cells: [80]u16 = @splat(' '),
    col: usize = 0,

    fn put(self: *TestEcho, text: []const u16) void {
        for (text) |c| {
            self.cells[self.col] = c;
            self.col += 1;
        }
    }

    pub fn writeAll(self: *TestEcho, text: []const u16) void {
        self.put(text);
    }

    pub fn back(self: *TestEcho, n: usize) void {
        self.col -= n;
    }

    pub fn redraw(self: *TestEcho, tail: []const u16, clear: usize) void {
        self.put(tail);
        for (0..clear) |_| self.put(&.{' '});
        self.col -= tail.len + clear;
    }

    fn expect(self: *const TestEcho, text: []const u8, col: usize) !void {
        var wide: [80]u16 = @splat(' ');
        for (text, 0..) |c, i| wide[i] = c;
        try testing.expectEqualSlices(u16, &wide, &self.cells);
        try testing.expectEqual(col, self.col);
    }
};

fn typeText(line: *Line, text: []const u8, echo: *TestEcho) void {
    for (text) |c| _ = line.feed(.{ .char = c }, echo);
}

fn expectLine(line: *const Line, text: []const u8) !void {
    var wide: [max_line]u16 = undefined;
    for (text, 0..) |c, i| wide[i] = c;
    try testing.expectEqualSlices(u16, wide[0..text.len], line.buf[0..line.len]);
}

fn enterText(line: *Line, text: []const u8, echo: *TestEcho) void {
    typeText(line, text, echo);
    _ = line.feed(.enter, echo);
}

test "typing and enter" {
    var line: Line = .{};
    var echo: TestEcho = .{};
    typeText(&line, "ls", &echo);
    try echo.expect("ls", 2);
    const got = line.feed(.enter, &echo).?;
    try testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("ls"), got);
    try testing.expectEqual(@as(usize, 0), line.len);
}

test "insert in the middle" {
    var line: Line = .{};
    var echo: TestEcho = .{};
    typeText(&line, "acd", &echo);
    _ = line.feed(.left, &echo);
    _ = line.feed(.left, &echo);
    _ = line.feed(.{ .char = 'b' }, &echo);
    try expectLine(&line, "abcd");
    try testing.expectEqual(@as(usize, 2), line.cursor);
    try echo.expect("abcd", 2);
    _ = line.feed(.right, &echo);
    try echo.expect("abcd", 3);
}

test "backspace in the middle and at the start" {
    var line: Line = .{};
    var echo: TestEcho = .{};
    _ = line.feed(.backspace, &echo);
    try testing.expectEqual(@as(usize, 0), line.len);
    try echo.expect("", 0);
    typeText(&line, "abcd", &echo);
    _ = line.feed(.left, &echo);
    _ = line.feed(.backspace, &echo);
    try expectLine(&line, "abd");
    try echo.expect("abd", 2);
    _ = line.feed(.right, &echo);
    _ = line.feed(.right, &echo);
    _ = line.feed(.backspace, &echo);
    try expectLine(&line, "ab");
    try echo.expect("ab", 2);
}

test "the cursor stops at both ends" {
    var line: Line = .{};
    var echo: TestEcho = .{};
    typeText(&line, "ab", &echo);
    _ = line.feed(.right, &echo);
    try testing.expectEqual(@as(usize, 2), line.cursor);
    for (0..3) |_| _ = line.feed(.left, &echo);
    try testing.expectEqual(@as(usize, 0), line.cursor);
    try echo.expect("ab", 0);
}

test "a full line ignores more characters" {
    var line: Line = .{};
    var sink: struct {
        pub fn writeAll(_: @This(), _: []const u16) void {}
        pub fn back(_: @This(), _: usize) void {}
        pub fn redraw(_: @This(), _: []const u16, _: usize) void {}
    } = .{};
    for (0..max_line + 5) |_| _ = line.feed(.{ .char = 'x' }, &sink);
    try testing.expectEqual(@as(usize, max_line), line.len);
}

test "history over 17 lines drops the oldest" {
    var line: Line = .{};
    var echo: TestEcho = .{};
    const names = [_][]const u8{ "l0", "l1", "l2", "l3", "l4", "l5", "l6", "l7", "l8", "l9", "l10", "l11", "l12", "l13", "l14", "l15", "l16" };
    for (names) |n| enterText(&line, n, &echo);
    try testing.expectEqual(@as(usize, max_history), line.count);
    typeText(&line, "new", &echo);
    _ = line.feed(.up, &echo);
    try expectLine(&line, "l16");
    for (0..20) |_| _ = line.feed(.up, &echo);
    try expectLine(&line, "l1");
    try testing.expectEqual(@as(?usize, 15), line.view);
    _ = line.feed(.down, &echo);
    try expectLine(&line, "l2");
    for (0..20) |_| _ = line.feed(.down, &echo);
    try expectLine(&line, "new");
    try testing.expectEqual(@as(?usize, null), line.view);
    try testing.expectEqual(@as(usize, 3), line.cursor);
}

test "history shows shorter and longer lines on the screen" {
    var line: Line = .{};
    var echo: TestEcho = .{};
    enterText(&line, "ab", &echo);
    var echo2: TestEcho = .{};
    typeText(&line, "longer", &echo2);
    _ = line.feed(.up, &echo2);
    try echo2.expect("ab", 2);
    _ = line.feed(.down, &echo2);
    try echo2.expect("longer", 6);
}

test "empty lines and repeats stay out of history" {
    var line: Line = .{};
    var echo: TestEcho = .{};
    _ = line.feed(.enter, &echo);
    enterText(&line, "a", &echo);
    enterText(&line, "a", &echo);
    enterText(&line, "b", &echo);
    enterText(&line, "a", &echo);
    try testing.expectEqual(@as(usize, 3), line.count);
}

test "ctrl c gives an empty line" {
    var line: Line = .{};
    var echo: TestEcho = .{};
    typeText(&line, "abc", &echo);
    const got = line.feed(.ctrl_c, &echo).?;
    try testing.expectEqual(@as(usize, 0), got.len);
    try testing.expectEqual(@as(usize, 0), line.len);
    try testing.expectEqual(@as(usize, 0), line.cursor);
    try testing.expectEqual(@as(usize, 0), line.count);
}

test "keyFromInput maps arrows, edit keys and text" {
    try testing.expectEqual(Key.up, keyFromInput(0x01, 0).?);
    try testing.expectEqual(Key.down, keyFromInput(0x02, 0).?);
    try testing.expectEqual(Key.right, keyFromInput(0x03, 0).?);
    try testing.expectEqual(Key.left, keyFromInput(0x04, 0).?);
    try testing.expectEqual(Key.backspace, keyFromInput(0, 0x08).?);
    try testing.expectEqual(Key.backspace, keyFromInput(0, 0x7f).?);
    try testing.expectEqual(Key.enter, keyFromInput(0, '\r').?);
    try testing.expectEqual(Key.ctrl_c, keyFromInput(0, 0x03).?);
    try testing.expectEqual(@as(u16, 'q'), keyFromInput(0, 'q').?.char);
}

test "keyFromInput drops keys the editor does not use" {
    try testing.expectEqual(@as(?Key, null), keyFromInput(0x17, 0));
    try testing.expectEqual(@as(?Key, null), keyFromInput(0x08, 0));
    try testing.expectEqual(@as(?Key, null), keyFromInput(0, 0x1b));
    try testing.expectEqual(@as(?Key, null), keyFromInput(0, '\t'));
}
