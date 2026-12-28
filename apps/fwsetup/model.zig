//! The state of the Weir Setup app and what a key does to it. It reads and
//! writes the variables through a `Store`, so it uses no UEFI call.

const std = @import("std");
pub const smbios = @import("smbios.zig");
pub const fdt = @import("fdt.zig");
pub const disks = @import("disks.zig");

pub const max_entries = 16;
const max_order = 64;
const label_max = 64;
const attr_active: u32 = 0x1;
const attr_hidden: u32 = 0x8;

pub const Key = union(enum) { up, down, left, right, enter, escape, tab, backspace, char: u8 };

/// Maps a typed character to a key. Serial terminals send DEL for Backspace.
pub fn keyFromChar(char: u16) ?Key {
    return switch (char) {
        '\r', '\n' => .enter,
        '\t' => .tab,
        0x08, 0x7f => .backspace,
        0x20...0x7e => .{ .char = @intCast(char) },
        else => null,
    };
}

pub const Action = enum { none, redraw, save, discard, leave };
pub const Page = enum { info, boot, exit };
pub const exit_rows = [_][]const u8{ "Save and reset", "Discard changes", "Exit" };

pub const Entry = struct {
    num: u16,
    active: bool,
    saved_active: bool,
    label: [label_max]u8 = undefined,
    label_len: usize = 0,

    pub fn text(e: *const Entry) []const u8 {
        return e.label[0..e.label_len];
    }
};

pub const OptionInfo = struct { attributes: u32, label: []const u8 };

pub const Order = struct { items: []const u16, total: usize };

pub const Store = struct {
    ctx: *anyopaque,
    readOrder: *const fn (ctx: *anyopaque, out: []u16) ?Order,
    readTimeout: *const fn (ctx: *anyopaque) ?u16,
    readOption: *const fn (ctx: *anyopaque, num: u16, label: []u8) ?OptionInfo,
    writeOrder: *const fn (ctx: *anyopaque, order: []const u16) bool,
    writeTimeout: *const fn (ctx: *anyopaque, seconds: u16) bool,
    writeBootNext: *const fn (ctx: *anyopaque, num: u16) bool,
    writeActive: *const fn (ctx: *anyopaque, num: u16, on: bool) bool,
};

pub const SaveError = error{ BootOrder, Timeout, BootNext, BootOption };

pub const Model = struct {
    info: smbios.Info = .{},
    facts: fdt.Facts = .{},
    disks: [8]disks.Disk = undefined,
    disk_count: u8 = 0,
    entries: [max_entries]Entry = undefined,
    count: usize = 0,
    order: [max_order]u16 = undefined,
    order_len: usize = 0,
    order_changed: bool = false,
    order_cut: bool = false,
    timeout: u16 = 0,
    saved_timeout: u16 = 0,
    boot_next: ?u16 = null,
    page: Page = .info,
    row: usize = 0,
    confirm: bool = false,

    /// Reads the variables. The info and the page stay.
    pub fn load(m: *Model, store: Store) void {
        m.count = 0;
        m.order_len = 0;
        m.order_changed = false;
        m.order_cut = false;
        m.boot_next = null;
        m.confirm = false;
        m.timeout = store.readTimeout(store.ctx) orelse 0;
        m.saved_timeout = m.timeout;
        const read = store.readOrder(store.ctx, &m.order) orelse Order{ .items = &.{}, .total = 0 };
        const order = read.items[0..@min(read.items.len, max_order)];
        if (order.ptr != &m.order) @memcpy(m.order[0..order.len], order);
        m.order_len = order.len;
        m.order_cut = read.total > order.len;
        for (order) |num| {
            if (m.count == max_entries) break;
            var e: Entry = .{ .num = num, .active = false, .saved_active = false };
            const opt = store.readOption(store.ctx, num, &e.label) orelse continue;
            if (opt.attributes & attr_hidden != 0) continue;
            e.active = opt.attributes & attr_active != 0;
            e.saved_active = e.active;
            const n = @min(opt.label.len, label_max);
            if (opt.label.ptr != &e.label) @memcpy(e.label[0..n], opt.label[0..n]);
            e.label_len = n;
            m.entries[m.count] = e;
            m.count += 1;
        }
        m.row = @min(m.row, m.rowCount() - 1);
    }

    pub fn dirty(m: *const Model) bool {
        if (m.order_changed or m.timeout != m.saved_timeout or m.boot_next != null) return true;
        for (m.entries[0..m.count]) |e| if (e.active != e.saved_active) return true;
        return false;
    }

    pub fn rowCount(m: *const Model) usize {
        return switch (m.page) {
            .info => 1,
            .boot => m.count + 1,
            .exit => exit_rows.len,
        };
    }

    pub fn press(m: *Model, key: Key) Action {
        if (m.confirm) switch (key) {
            .enter => return .leave,
            .escape => {
                m.confirm = false;
                return .redraw;
            },
            else => return .none,
        };
        switch (key) {
            .escape => return m.leave(),
            .tab => {
                m.page = switch (m.page) {
                    .info => .boot,
                    .boot => .exit,
                    .exit => .info,
                };
                m.row = 0;
                return .redraw;
            },
            .up => {
                m.row = if (m.row == 0) m.rowCount() - 1 else m.row - 1;
                return .redraw;
            },
            .down => {
                m.row = (m.row + 1) % m.rowCount();
                return .redraw;
            },
            else => {},
        }
        return switch (m.page) {
            .info => .none,
            .boot => m.pressBoot(key),
            .exit => if (key != .enter) .none else switch (m.row) {
                0 => .save,
                1 => .discard,
                else => m.leave(),
            },
        };
    }

    fn leave(m: *Model) Action {
        if (!m.dirty()) return .leave;
        m.confirm = true;
        return .redraw;
    }

    fn pressBoot(m: *Model, key: Key) Action {
        if (m.row == m.count) return m.pressTimeout(key);
        const e = &m.entries[m.row];
        switch (key) {
            .enter => e.active = !e.active,
            .char => |c| switch (c) {
                '+', '-' => {
                    if (m.order_cut) return .none;
                    m.move(c == '+');
                },
                'n', 'N' => m.boot_next = if (m.boot_next == e.num) null else e.num,
                else => return .none,
            },
            else => return .none,
        }
        return .redraw;
    }

    fn pressTimeout(m: *Model, key: Key) Action {
        switch (key) {
            .backspace => m.timeout /= 10,
            .char => |c| {
                if (c < '0' or c > '9') return .none;
                const next = @as(u32, m.timeout) * 10 + (c - '0');
                m.timeout = @intCast(@min(next, std.math.maxInt(u16)));
            },
            else => return .none,
        }
        return .redraw;
    }

    /// Swaps the selected entry with its visible neighbour, in the list and
    /// in the full order.
    fn move(m: *Model, up: bool) void {
        const i = m.row;
        if ((up and i == 0) or (!up and i + 1 >= m.count)) return;
        const j = if (up) i - 1 else i + 1;
        const a = std.mem.indexOfScalar(u16, m.order[0..m.order_len], m.entries[i].num) orelse return;
        const b = std.mem.indexOfScalar(u16, m.order[0..m.order_len], m.entries[j].num) orelse return;
        std.mem.swap(u16, &m.order[a], &m.order[b]);
        std.mem.swap(Entry, &m.entries[i], &m.entries[j]);
        m.row = j;
        m.order_changed = true;
    }

    /// Writes only what changed. On an error the rest is not written.
    pub fn save(m: *Model, store: Store) SaveError!void {
        if (m.order_changed) {
            if (!store.writeOrder(store.ctx, m.order[0..m.order_len])) return error.BootOrder;
            m.order_changed = false;
        }
        for (m.entries[0..m.count]) |*e| {
            if (e.active == e.saved_active) continue;
            if (!store.writeActive(store.ctx, e.num, e.active)) return error.BootOption;
            e.saved_active = e.active;
        }
        if (m.timeout != m.saved_timeout) {
            if (!store.writeTimeout(store.ctx, m.timeout)) return error.Timeout;
            m.saved_timeout = m.timeout;
        }
        if (m.boot_next) |num| {
            if (!store.writeBootNext(store.ctx, num)) return error.BootNext;
            m.boot_next = null;
        }
    }
};

const testing = std.testing;

fn padded(comptime T: type, comptime n: usize, head: []const T) [n]T {
    var out: [n]T = @splat(0);
    @memcpy(out[0..head.len], head);
    return out;
}

const Fake = struct {
    order: [80]u16 = padded(u16, 80, &.{ 1, 7, 2, 3 }),
    order_len: usize = 4,
    timeout: ?u16 = 3,
    attrs: [32]u32 = padded(u32, 32, &.{ 0, 1, 1, 0, 0, 0, 0, 0x9 }),
    next: ?u16 = null,
    writes: usize = 0,
    fail_timeout: bool = false,
    fail_active: bool = false,

    fn store(f: *Fake) Store {
        return .{
            .ctx = f,
            .readOrder = readOrder,
            .readTimeout = readTimeout,
            .readOption = readOption,
            .writeOrder = writeOrder,
            .writeTimeout = writeTimeout,
            .writeBootNext = writeBootNext,
            .writeActive = writeActive,
        };
    }
    fn self(ctx: *anyopaque) *Fake {
        return @ptrCast(@alignCast(ctx));
    }
    fn readOrder(ctx: *anyopaque, out: []u16) ?Order {
        const f = self(ctx);
        const n = @min(f.order_len, out.len);
        @memcpy(out[0..n], f.order[0..n]);
        return .{ .items = out[0..n], .total = f.order_len };
    }
    fn readTimeout(ctx: *anyopaque) ?u16 {
        return self(ctx).timeout;
    }
    fn readOption(ctx: *anyopaque, num: u16, label: []u8) ?OptionInfo {
        if (num >= 32) return null;
        const text = std.fmt.bufPrint(label, "Option {d}", .{num}) catch unreachable;
        return .{ .attributes = self(ctx).attrs[num], .label = text };
    }
    fn writeOrder(ctx: *anyopaque, order: []const u16) bool {
        const f = self(ctx);
        @memcpy(f.order[0..order.len], order);
        f.writes += 1;
        return true;
    }
    fn writeTimeout(ctx: *anyopaque, seconds: u16) bool {
        const f = self(ctx);
        if (f.fail_timeout) return false;
        f.timeout = seconds;
        f.writes += 1;
        return true;
    }
    fn writeBootNext(ctx: *anyopaque, num: u16) bool {
        const f = self(ctx);
        f.next = num;
        f.writes += 1;
        return true;
    }
    fn writeActive(ctx: *anyopaque, num: u16, on: bool) bool {
        const f = self(ctx);
        if (f.fail_active) return false;
        f.attrs[num] = if (on) f.attrs[num] | 1 else f.attrs[num] & ~@as(u32, 1);
        f.writes += 1;
        return true;
    }
};

fn loaded(f: *Fake) Model {
    var m: Model = .{};
    m.load(f.store());
    return m;
}

test "load skips hidden options and keeps the order" {
    var f: Fake = .{};
    const m = loaded(&f);
    try testing.expectEqual(@as(usize, 3), m.count);
    try testing.expectEqual(@as(u16, 1), m.entries[0].num);
    try testing.expectEqual(@as(u16, 2), m.entries[1].num);
    try testing.expectEqual(@as(u16, 3), m.entries[2].num);
    try testing.expect(m.entries[0].active and !m.entries[2].active);
    try testing.expectEqualStrings("Option 2", m.entries[1].text());
    try testing.expectEqual(@as(u16, 3), m.timeout);
    try testing.expect(!m.dirty());
}

test "tab walks the pages and the arrows wrap" {
    var f: Fake = .{};
    var m = loaded(&f);
    try testing.expectEqual(Action.redraw, m.press(.tab));
    try testing.expectEqual(Page.boot, m.page);
    _ = m.press(.up);
    try testing.expectEqual(@as(usize, 3), m.row);
    _ = m.press(.down);
    try testing.expectEqual(@as(usize, 0), m.row);
    _ = m.press(.tab);
    _ = m.press(.tab);
    try testing.expectEqual(Page.info, m.page);
}

test "a move skips the hidden option and save writes the order" {
    var f: Fake = .{};
    var m = loaded(&f);
    m.page = .boot;
    m.row = 1;
    try testing.expectEqual(Action.redraw, m.press(.{ .char = '+' }));
    try testing.expectEqual(@as(usize, 0), m.row);
    try testing.expectEqual(@as(u16, 2), m.entries[0].num);
    try m.save(f.store());
    try testing.expectEqualSlices(u16, &.{ 2, 7, 1, 3 }, f.order[0..4]);
    try testing.expectEqual(@as(usize, 1), f.writes);
    try testing.expect(!m.dirty());
}

test "enter switches active and n sets boot next" {
    var f: Fake = .{};
    var m = loaded(&f);
    m.page = .boot;
    m.row = 2;
    _ = m.press(.enter);
    _ = m.press(.{ .char = 'n' });
    try testing.expectEqual(@as(?u16, 3), m.boot_next);
    try m.save(f.store());
    try testing.expectEqual(@as(u32, 1), f.attrs[3]);
    try testing.expectEqual(@as(?u16, 3), f.next);
    _ = m.press(.{ .char = 'n' });
    _ = m.press(.{ .char = 'n' });
    try testing.expectEqual(@as(?u16, null), m.boot_next);
}

test "typed characters map to keys" {
    try testing.expectEqual(@as(?Key, .backspace), keyFromChar(0x7f));
    try testing.expectEqual(@as(?Key, .backspace), keyFromChar(0x08));
    try testing.expectEqual(@as(?Key, .enter), keyFromChar('\r'));
    try testing.expectEqual(@as(?Key, .enter), keyFromChar('\n'));
    try testing.expectEqual(@as(?Key, .{ .char = 'n' }), keyFromChar('n'));
    try testing.expectEqual(@as(?Key, null), keyFromChar(0x80));
}

test "the timeout row takes digits and backspace" {
    var f: Fake = .{};
    var m = loaded(&f);
    m.page = .boot;
    m.row = m.count;
    _ = m.press(.{ .char = '0' });
    try testing.expectEqual(@as(u16, 30), m.timeout);
    _ = m.press(.backspace);
    _ = m.press(.backspace);
    try testing.expectEqual(@as(u16, 0), m.timeout);
    for ("999999") |c| _ = m.press(.{ .char = c });
    try testing.expectEqual(@as(u16, 65535), m.timeout);
    try testing.expectEqual(Action.none, m.press(.{ .char = 'x' }));
}

test "leaving with changes asks first" {
    var f: Fake = .{};
    var m = loaded(&f);
    try testing.expectEqual(Action.leave, m.press(.escape));
    m.timeout = 9;
    try testing.expectEqual(Action.redraw, m.press(.escape));
    try testing.expect(m.confirm);
    try testing.expectEqual(Action.none, m.press(.tab));
    try testing.expectEqual(Action.redraw, m.press(.escape));
    try testing.expect(!m.confirm);
    _ = m.press(.escape);
    try testing.expectEqual(Action.leave, m.press(.enter));
}

test "the exit page gives save, discard and leave" {
    var f: Fake = .{};
    var m = loaded(&f);
    m.page = .exit;
    try testing.expectEqual(Action.save, m.press(.enter));
    m.row = 1;
    try testing.expectEqual(Action.discard, m.press(.enter));
    m.row = 2;
    try testing.expectEqual(Action.leave, m.press(.enter));
}

test "a failed write stops the save and keeps the change" {
    var f: Fake = .{ .fail_timeout = true };
    var m = loaded(&f);
    m.timeout = 5;
    try testing.expectError(error.Timeout, m.save(f.store()));
    try testing.expect(m.dirty());
}

test "no boot order gives only the timeout row" {
    var f: Fake = .{ .order_len = 0, .timeout = null };
    var m = loaded(&f);
    m.page = .boot;
    try testing.expectEqual(@as(usize, 1), m.rowCount());
    try testing.expectEqual(Action.none, m.press(.enter));
}

test "a cut order refuses moves and is never written" {
    var f: Fake = .{ .order_len = 70 };
    for (f.order[0..70], 0..) |*o, i| o.* = @intCast(i % 8);
    var m = loaded(&f);
    try testing.expect(m.order_cut);
    m.page = .boot;
    m.row = 1;
    try testing.expectEqual(Action.none, m.press(.{ .char = '+' }));
    try testing.expectEqual(Action.none, m.press(.{ .char = '-' }));
    _ = m.press(.enter);
    try m.save(f.store());
    try testing.expectEqual(@as(usize, 1), f.writes);
    try testing.expectEqual(@as(usize, 70), f.order_len);
}

test "only sixteen entries load and the order stays whole" {
    var f: Fake = .{ .order_len = 20 };
    for (f.order[0..20], 0..) |*o, i| o.* = @intCast(i + 8);
    var m = loaded(&f);
    try testing.expectEqual(@as(usize, 16), m.count);
    try testing.expect(!m.order_cut);
    m.page = .boot;
    m.row = 15;
    _ = m.press(.enter);
    try m.save(f.store());
    try testing.expectEqual(@as(u32, 1), f.attrs[23]);
    try testing.expectEqual(@as(usize, 1), f.writes);
    try testing.expectEqual(@as(u16, 27), f.order[19]);
    try testing.expectEqual(@as(usize, 20), m.order_len);
}

test "load after a discard clears the changes and keeps the row valid" {
    var f: Fake = .{};
    var m = loaded(&f);
    m.page = .boot;
    m.row = m.count;
    m.timeout = 9;
    _ = m.press(.escape);
    try testing.expect(m.confirm);
    f.order_len = 1;
    m.load(f.store());
    try testing.expect(!m.confirm and !m.dirty());
    try testing.expect(m.row < m.rowCount());
}

test "a failed active write stops the save and later changes stay dirty" {
    var f: Fake = .{ .fail_active = true };
    var m = loaded(&f);
    m.page = .boot;
    m.row = 0;
    _ = m.press(.enter);
    m.timeout = 9;
    try testing.expectError(error.BootOption, m.save(f.store()));
    try testing.expect(m.dirty());
    try testing.expectEqual(@as(?u16, 3), f.timeout);
    try testing.expectEqual(@as(u16, 9), m.timeout);
}
