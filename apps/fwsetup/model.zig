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

/// `scroll` moves only the GPU view. The text view shows every line, so it
/// is not drawn again.
pub const Action = enum { none, redraw, scroll, save, discard, leave };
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
            .info => blk: {
                var lines: [info_lines_max]Line = undefined;
                var text: [info_text_max]u8 = undefined;
                break :blk infoLines(m, &lines, &text).len;
            },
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
            // The Info page scrolls, so its row stops at each end.
            .up => {
                if (m.page == .info) {
                    if (m.row == 0) return .none;
                    m.row -= 1;
                    return .scroll;
                }
                m.row = if (m.row == 0) m.rowCount() - 1 else m.row - 1;
                return .redraw;
            },
            .down => {
                const count = m.rowCount();
                if (m.page == .info) {
                    if (m.row + 1 >= count) return .none;
                    m.row += 1;
                    return .scroll;
                }
                m.row = (m.row + 1) % count;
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

/// One line of the Info page. A fact with no value shows only its name, and a
/// fact with no name continues the value of the fact before it.
pub const Line = union(enum) {
    heading: []const u8,
    fact: Fact,

    pub const Fact = struct { name: []const u8, value: []const u8 };
};

pub const info_lines_max = 64;
pub const info_text_max = 4096;
/// The text view writes a fact as "    {name}: {value}" and keeps it inside
/// this many columns. A longer name or value is cut and ends in "...".
pub const text_columns = 80;
const name_max = 20;
/// The longest part of the ISA string on one line. After `isa_pieces_max`
/// lines the ISA is cut and ends in "...".
pub const isa_width = 64;
pub const isa_pieces_max = 8;

comptime {
    const lists = @typeInfo(@FieldType(smbios.Info, "dimms")).array.len +
        @typeInfo(@FieldType(Model, "disks")).array.len +
        @max(@typeInfo(@FieldType(fdt.Facts, "macs")).array.len, @typeInfo(@FieldType(smbios.Info, "onboard")).array.len);
    // Six headings, Version, Date, Vendor, Maker, Product, Name, Harts, MMU,
    // Timebase, L1 cache, Total and WiFi.
    const worst = 6 + 12 + isa_pieces_max + lists;
    if (worst > info_lines_max) @compileError("the Info page can have more lines than info_lines_max");
    if (4 + "ISA".len + 2 + isa_width > text_columns) @compileError("an ISA line is wider than text_columns");
}

/// The lines of the Info page. Formatted values go into `text`. A value that
/// does not fit in `text` is left out.
pub fn infoLines(m: *const Model, buf: *[info_lines_max]Line, text: *[info_text_max]u8) []const Line {
    var l: Lines = .{ .items = buf, .text = .fixed(text) };
    const i = &m.info;
    l.heading("Firmware");
    l.fact("Version", if (i.version.len == 0) "Weir" else l.print("Weir {s}", .{i.version}));
    l.fact("Date", i.date);
    l.fact("Vendor", i.vendor);
    l.heading("System");
    l.fact("Maker", i.manufacturer);
    l.fact("Product", i.product);
    l.heading("CPU");
    l.fact("Name", i.cpu);
    if (i.harts != 0) l.fact("Harts", l.print("{d}", .{i.harts}));
    l.isa(m.facts.isa);
    l.fact("MMU", m.facts.mmu);
    const hz = m.facts.timebase_hz;
    if (hz != 0) l.fact("Timebase", if (hz % 1_000_000 == 0) l.print("{d} MHz", .{hz / 1_000_000}) else l.print("{d} Hz", .{hz}));
    l.fact("L1 cache", l.cacheText(i.l1i_kib, i.l1d_kib));
    l.heading("Memory");
    if (i.dimm_count != 0) l.fact("Total", l.print("{d} MiB", .{i.ram_mib}));
    for (i.dimms[0..i.dimm_count], 0..) |*d, n| {
        l.fact(if (d.locator.len != 0) d.locator else l.print("DIMM {d}", .{n}), l.dimmText(d));
    }
    l.heading("Storage");
    for (m.disks[0..m.disk_count], 0..) |d, n| {
        var size: [24]u8 = undefined;
        l.fact(l.print("Disk {d}", .{n}), l.print("{s}{s}{s}", .{
            disks.sizeText(d, &size),
            if (d.removable) ", removable" else "",
            if (d.esp) " (ESP)" else "",
        }));
    }
    l.heading("Network");
    // The tree gives the MACs. SMBIOS also names a port that has no MAC in the tree.
    var ports: usize = m.facts.mac_count;
    var wifi = m.facts.wifi;
    var listed: usize = 0;
    for (i.onboard[0..i.onboard_count]) |o| {
        if (!o.enabled) continue;
        if (o.kind == smbios.onboard_ethernet) listed += 1;
        if (o.kind == smbios.onboard_wireless_lan) wifi = true;
    }
    ports = @max(ports, listed);
    for (0..ports) |n| {
        const value = if (n < m.facts.mac_count) l.print("{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}", .{
            m.facts.macs[n][0], m.facts.macs[n][1], m.facts.macs[n][2],
            m.facts.macs[n][3], m.facts.macs[n][4], m.facts.macs[n][5],
        }) else "present";
        l.fact(l.print("Ethernet {d}", .{n}), value);
    }
    if (wifi) l.fact("WiFi", "present");
    l.close();
    return buf[0..l.n];
}

const Lines = struct {
    items: []Line,
    n: usize = 0,
    /// The index of the first line after the open heading.
    open: usize = 0,
    text: std.Io.Writer,

    fn push(l: *Lines, line: Line) void {
        if (l.n == l.items.len) return;
        l.items[l.n] = line;
        l.n += 1;
    }

    fn heading(l: *Lines, name: []const u8) void {
        l.close();
        l.push(.{ .heading = name });
        l.open = l.n;
    }

    /// Gives the open section a "None found" line when it has no fact.
    fn close(l: *Lines) void {
        if (l.n != 0 and l.n == l.open) l.push(.{ .fact = .{ .name = "None found", .value = "" } });
    }

    fn fact(l: *Lines, name: []const u8, value: []const u8) void {
        if (value.len == 0) return;
        const short = l.cut(name, name_max);
        l.push(.{ .fact = .{ .name = short, .value = l.cut(value, text_columns - 6 - short.len) } });
    }

    /// `s` when it has at most `max` bytes, else its start and "...".
    fn cut(l: *Lines, s: []const u8, max: usize) []const u8 {
        if (s.len <= max) return s;
        return l.print("{s}...", .{s[0 .. max - 3]});
    }

    fn isa(l: *Lines, value: []const u8) void {
        var rest = value;
        var name: []const u8 = "ISA";
        for (0..isa_pieces_max) |piece| {
            if (rest.len == 0) return;
            if (piece == isa_pieces_max - 1 and rest.len > isa_width) {
                l.push(.{ .fact = .{ .name = name, .value = l.cut(rest, isa_width) } });
                return;
            }
            var n: usize = @min(rest.len, isa_width);
            if (n < rest.len) {
                if (std.mem.lastIndexOfScalar(u8, rest[0..n], '_')) |u| {
                    if (u != 0) n = u + 1;
                }
            }
            l.push(.{ .fact = .{ .name = name, .value = rest[0..n] } });
            name = "";
            rest = rest[n..];
        }
    }

    fn print(l: *Lines, comptime fmt: []const u8, args: anytype) []const u8 {
        const start = l.text.end;
        l.text.print(fmt, args) catch {
            l.text.end = start;
            return "";
        };
        return l.text.buffer[start..l.text.end];
    }

    fn cacheText(l: *Lines, inst_kib: u32, data_kib: u32) []const u8 {
        if (inst_kib != 0 and data_kib != 0) return l.print("{d} KiB instruction, {d} KiB data", .{ inst_kib, data_kib });
        if (inst_kib != 0) return l.print("{d} KiB instruction", .{inst_kib});
        if (data_kib != 0) return l.print("{d} KiB data", .{data_kib});
        return "";
    }

    /// The size, then the maker, part, serial and ranks. A DIMM with no known
    /// maker shows its size only.
    fn dimmText(l: *Lines, d: *const smbios.Dimm) []const u8 {
        if (!known(d.maker)) return l.print("{d} MiB", .{d.size_mib});
        const start = l.text.end;
        writeDimm(&l.text, d) catch {
            l.text.end = start;
            return "";
        };
        return l.text.buffer[start..l.text.end];
    }

    fn writeDimm(w: *std.Io.Writer, d: *const smbios.Dimm) std.Io.Writer.Error!void {
        try w.print("{d} MiB, {s}", .{ d.size_mib, d.maker });
        if (known(d.part)) try w.print(" {s}", .{d.part});
        // The firmware writes zeros when it does not know the serial.
        if (!std.mem.allEqual(u8, d.serial, '0')) try w.print(", serial {s}", .{d.serial});
        if (d.ranks != 0) try w.print(", {d} rank{s}", .{ d.ranks, if (d.ranks == 1) "" else "s" });
    }

    fn known(s: []const u8) bool {
        return s.len != 0 and !std.mem.eql(u8, s, "Unknown");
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

pub fn sampleModel() Model {
    var m: Model = .{};
    m.info = .{
        .vendor = "Lilith Semiconductor",
        .version = "0.1.0",
        .date = "12/28/2026",
        .manufacturer = "Lilith Semiconductor",
        .product = "KC705",
        .cpu = "River rc1",
        .harts = 2,
        .ram_mib = 2048,
        .l1i_kib = 32,
        .l1d_kib = 32,
    };
    m.info.dimms[0] = .{ .locator = "DIMM 0", .size_mib = 1024, .maker = "Micron", .part = "MT8JTF12864AZ", .serial = "12345678", .ranks = 1 };
    m.info.dimms[1] = .{ .locator = "DIMM 1", .size_mib = 1024, .maker = "Unknown", .part = "Unknown", .serial = "", .ranks = 0 };
    m.info.dimm_count = 2;
    m.facts = .{ .isa = "rv64imac_zicsr_zifencei", .mmu = "sv39", .timebase_hz = 100_000_000, .mac_count = 1, .wifi = true };
    m.facts.macs[0] = .{ 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff };
    m.disks[0] = .{ .blocks = 62333952, .block_size = 512, .removable = true, .esp = true };
    m.disk_count = 1;
    return m;
}

const InfoBuf = struct {
    lines: [info_lines_max]Line = undefined,
    text: [info_text_max]u8 = undefined,

    fn of(ib: *InfoBuf, m: *const Model) []const Line {
        return infoLines(m, &ib.lines, &ib.text);
    }
};

fn valueOf(lines: []const Line, name: []const u8) ?[]const u8 {
    for (lines) |line| switch (line) {
        .fact => |f| if (std.mem.eql(u8, f.name, name)) return f.value,
        .heading => {},
    };
    return null;
}

test "the info lines give each section in order with its facts" {
    const m = sampleModel();
    var ib: InfoBuf = .{};
    const lines = ib.of(&m);
    var headings: [8][]const u8 = undefined;
    var n: usize = 0;
    for (lines) |line| switch (line) {
        .heading => |h| {
            headings[n] = h;
            n += 1;
        },
        .fact => {},
    };
    const want = [_][]const u8{ "Firmware", "System", "CPU", "Memory", "Storage", "Network" };
    try testing.expectEqual(want.len, n);
    for (want, headings[0..n]) |w, h| try testing.expectEqualStrings(w, h);
    try testing.expectEqualStrings("Weir 0.1.0", valueOf(lines, "Version").?);
    try testing.expectEqualStrings("12/28/2026", valueOf(lines, "Date").?);
    try testing.expectEqualStrings("Lilith Semiconductor", valueOf(lines, "Vendor").?);
    try testing.expectEqualStrings("2", valueOf(lines, "Harts").?);
    try testing.expectEqualStrings("rv64imac_zicsr_zifencei", valueOf(lines, "ISA").?);
    try testing.expectEqualStrings("100 MHz", valueOf(lines, "Timebase").?);
    try testing.expectEqualStrings("32 KiB instruction, 32 KiB data", valueOf(lines, "L1 cache").?);
    try testing.expectEqualStrings("2048 MiB", valueOf(lines, "Total").?);
    try testing.expectEqualStrings("1024 MiB, Micron MT8JTF12864AZ, serial 12345678, 1 rank", valueOf(lines, "DIMM 0").?);
    try testing.expectEqualStrings("1024 MiB", valueOf(lines, "DIMM 1").?);
    try testing.expectEqualStrings("31.9 GB, removable (ESP)", valueOf(lines, "Disk 0").?);
    try testing.expectEqualStrings("aa:bb:cc:dd:ee:ff", valueOf(lines, "Ethernet 0").?);
    try testing.expectEqualStrings("present", valueOf(lines, "WiFi").?);
    try testing.expect(valueOf(lines, "None found") == null);
}

test "an empty model gives None found under each section but Firmware" {
    const m: Model = .{};
    var ib: InfoBuf = .{};
    const lines = ib.of(&m);
    var nones: usize = 0;
    for (lines, 0..) |line, i| switch (line) {
        .heading => |h| if (!std.mem.eql(u8, h, "Firmware")) {
            try testing.expect(i + 1 < lines.len);
            try testing.expectEqualStrings("None found", lines[i + 1].fact.name);
            nones += 1;
        },
        .fact => {},
    };
    try testing.expectEqual(@as(usize, 5), nones);
    try testing.expectEqualStrings("Weir", valueOf(lines, "Version").?);
}

test "the L1 line shows only the caches the firmware gives" {
    var m = sampleModel();
    var ib: InfoBuf = .{};
    m.info.l1i_kib = 0;
    try testing.expectEqualStrings("32 KiB data", valueOf(ib.of(&m), "L1 cache").?);
    m.info.l1i_kib = 16;
    m.info.l1d_kib = 0;
    try testing.expectEqualStrings("16 KiB instruction", valueOf(ib.of(&m), "L1 cache").?);
    m.info.l1i_kib = 0;
    try testing.expect(valueOf(ib.of(&m), "L1 cache") == null);
}

test "a long ISA string wraps after an underscore and loses no byte" {
    var m = sampleModel();
    var isa: [400]u8 = undefined;
    var w: std.Io.Writer = .fixed(&isa);
    w.writeAll("rv64imafdch") catch unreachable;
    while (w.end + 8 <= isa.len) w.writeAll("_zabcdef") catch unreachable;
    m.facts.isa = w.buffered();
    var ib: InfoBuf = .{};
    const lines = ib.of(&m);
    var joined: [400]u8 = undefined;
    var len: usize = 0;
    var parts: usize = 0;
    var seen = false;
    for (lines) |line| switch (line) {
        .fact => |f| {
            if (std.mem.eql(u8, f.name, "ISA")) seen = true else if (!seen or f.name.len != 0) continue;
            try testing.expect(f.value.len <= isa_width);
            if (parts > 0) try testing.expect(joined[len - 1] == '_');
            @memcpy(joined[len..][0..f.value.len], f.value);
            len += f.value.len;
            parts += 1;
        },
        .heading => if (seen) break,
    };
    try testing.expect(parts > 1);
    try testing.expectEqualStrings(m.facts.isa, joined[0..len]);
}

test "on the info page down stops at the last line and up stops at the first" {
    var m = sampleModel();
    try testing.expectEqual(Page.info, m.page);
    try testing.expectEqual(Action.none, m.press(.up));
    try testing.expectEqual(@as(usize, 0), m.row);
    try testing.expectEqual(Action.scroll, m.press(.down));
    try testing.expectEqual(@as(usize, 1), m.row);
    const last = m.rowCount() - 1;
    try testing.expect(last > 20);
    for (0..last + 5) |_| _ = m.press(.down);
    try testing.expectEqual(last, m.row);
    try testing.expectEqual(Action.none, m.press(.down));
    try testing.expectEqual(Action.redraw, m.press(.tab));
    try testing.expectEqual(Page.boot, m.page);
    try testing.expectEqual(@as(usize, 0), m.row);
    m.page = .info;
    try testing.expectEqual(Action.leave, m.press(.escape));
}

test "up on the info page scrolls and does not ask for a redraw" {
    var m = sampleModel();
    m.row = 3;
    try testing.expectEqual(Action.scroll, m.press(.up));
    try testing.expectEqual(@as(usize, 2), m.row);
}

test "a very long ISA string stops at the piece cap and ends in dots" {
    var m = sampleModel();
    var isa: [2000]u8 = undefined;
    for (&isa, 0..) |*c, i| c.* = if (i % 9 == 8) '_' else 'z';
    m.facts.isa = &isa;
    var ib: InfoBuf = .{};
    var parts: usize = 0;
    var last: []const u8 = "";
    var seen = false;
    for (ib.of(&m)) |line| switch (line) {
        .fact => |f| {
            if (std.mem.eql(u8, f.name, "ISA")) seen = true else if (!seen or f.name.len != 0) continue;
            try testing.expect(f.value.len <= isa_width);
            last = f.value;
            parts += 1;
        },
        .heading => if (seen) break,
    };
    try testing.expectEqual(@as(usize, isa_pieces_max), parts);
    try testing.expect(std.mem.endsWith(u8, last, "..."));
}

test "a serial that is empty or all zeros is left out" {
    var m = sampleModel();
    var ib: InfoBuf = .{};
    m.info.dimms[0].serial = "00000000";
    try testing.expectEqualStrings("1024 MiB, Micron MT8JTF12864AZ, 1 rank", valueOf(ib.of(&m), "DIMM 0").?);
    m.info.dimms[0].serial = "0";
    try testing.expectEqualStrings("1024 MiB, Micron MT8JTF12864AZ, 1 rank", valueOf(ib.of(&m), "DIMM 0").?);
    m.info.dimms[0].serial = "0012";
    try testing.expectEqualStrings("1024 MiB, Micron MT8JTF12864AZ, serial 0012, 1 rank", valueOf(ib.of(&m), "DIMM 0").?);
}

test "onboard devices that are on add ports and WiFi, and off ones are skipped" {
    var m: Model = .{};
    var ib: InfoBuf = .{};
    m.info.onboard[0] = .{ .designation = "eth0", .kind = smbios.onboard_ethernet, .enabled = true };
    m.info.onboard[1] = .{ .designation = "eth1", .kind = smbios.onboard_ethernet, .enabled = false };
    m.info.onboard[2] = .{ .designation = "WiFi", .kind = smbios.onboard_wireless_lan, .enabled = false };
    m.info.onboard_count = 3;
    var lines = ib.of(&m);
    try testing.expectEqualStrings("present", valueOf(lines, "Ethernet 0").?);
    try testing.expect(valueOf(lines, "Ethernet 1") == null);
    try testing.expect(valueOf(lines, "WiFi") == null);
    m.info.onboard[2].enabled = true;
    lines = ib.of(&m);
    try testing.expectEqualStrings("present", valueOf(lines, "WiFi").?);
}

test "a long name or value is cut with dots to fit the text view" {
    var m = sampleModel();
    const long: [200]u8 = @splat('x');
    m.info.product = &long;
    m.info.dimms[0].locator = &long;
    var ib: InfoBuf = .{};
    for (ib.of(&m)) |line| switch (line) {
        .fact => |f| try testing.expect(4 + f.name.len + 2 + f.value.len <= text_columns),
        .heading => {},
    };
    const product = valueOf(ib.of(&m), "Product").?;
    try testing.expectEqual(@as(usize, text_columns - 6 - "Product".len), product.len);
    try testing.expect(std.mem.endsWith(u8, product, "..."));
}
