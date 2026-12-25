//! PCI address windows, bus 0 functions and BAR assignment.

const std = @import("std");

pub const max_functions = 32;
const max_bars = 6;
const max_placed = max_functions * max_bars;

const reg_id = 0x00;
const reg_command = 0x04;
const reg_class = 0x08;
const reg_header = 0x0c;
const reg_bar0 = 0x10;

const command_io: u32 = 1 << 0;
const command_memory: u32 = 1 << 1;
const command_bus_master: u32 = 1 << 2;
const host_ready: u32 = 1 << 0;
const four_gib: u64 = 1 << 32;

pub const Window = struct { cpu: u64, bus: u64, size: u64 };
pub const Windows = struct { mem: ?Window = null, pref: ?Window = null };

pub const Address = struct { dev: u5, func: u3 };

/// `(bus << 8) | (dev << 3) | func`. Weir scans bus 0 only.
pub fn bdf(at: Address) u16 {
    return @as(u16, at.dev) << 3 | at.func;
}

pub const Config = struct {
    ctx: *anyopaque,
    readFn: *const fn (*anyopaque, Address, u12) u32,
    writeFn: *const fn (*anyopaque, Address, u12, u32) void,

    pub fn read(self: Config, at: Address, offset: u12) u32 {
        return self.readFn(self.ctx, at, offset);
    }

    pub fn write(self: Config, at: Address, offset: u12, value: u32) void {
        self.writeFn(self.ctx, at, offset, value);
    }
};

pub const Bar = struct {
    wide: bool,
    prefetch: bool,
    size: u64,
    bus: u64 = 0,
    cpu: u64 = 0,
    placed: bool = false,
};

pub const State = enum { assigned, no_space, bridge, dead };

pub const Function = struct {
    at: Address,
    vendor: u16,
    device: u16,
    class: u24,
    revision: u8,
    header: u8,
    bars: [6]?Bar,
    state: State,
};

pub const Table = struct {
    items: [max_functions]Function = undefined,
    len: usize = 0,
    overflow: bool = false,

    pub fn slice(self: *const Table) []const Function {
        return self.items[0..self.len];
    }
};

pub const Outcome = enum { not_ready, scanned };

/// Scans bus 0, sizes and assigns the memory BARs, and turns on memory decode.
/// A Harbor host with host ready clear gives an empty bus with no config access.
pub fn run(cfg: Config, windows: Windows, host_status: ?u32, table: *Table) Outcome {
    if (host_status) |status| if (status & host_ready == 0) return .not_ready;
    enumerate(cfg, table);
    for (table.items[0..table.len]) |*f| {
        if (f.header & 0x7f != 0) {
            f.state = .bridge;
            continue;
        }
        sizeBars(cfg, f);
    }
    assign(windows, table);
    for (table.items[0..table.len]) |*f| program(cfg, f);
    return .scanned;
}

fn enumerate(cfg: Config, table: *Table) void {
    for (0..32) |dev| {
        const first = Address{ .dev = @intCast(dev), .func = 0 };
        if (!add(cfg, table, first)) continue;
        if ((cfg.read(first, reg_header) >> 16) & 0x80 == 0) continue;
        for (1..8) |func| _ = add(cfg, table, .{ .dev = @intCast(dev), .func = @intCast(func) });
    }
}

fn add(cfg: Config, table: *Table, at: Address) bool {
    const id = cfg.read(at, reg_id);
    if (id & 0xffff == 0xffff) return false;
    if (table.len == max_functions) {
        table.overflow = true;
        return true;
    }
    const class = cfg.read(at, reg_class);
    table.items[table.len] = .{
        .at = at,
        .vendor = @truncate(id),
        .device = @truncate(id >> 16),
        .class = @truncate(class >> 8),
        .revision = @truncate(class),
        .header = @truncate(cfg.read(at, reg_header) >> 16),
        .bars = @splat(null),
        .state = .assigned,
    };
    table.len += 1;
    return true;
}

fn sizeBars(cfg: Config, f: *Function) void {
    const command = cfg.read(f.at, reg_command) & 0xffff;
    cfg.write(f.at, reg_command, command & ~(command_io | command_memory | command_bus_master));
    var i: usize = 0;
    while (i < max_bars) {
        const offset: u12 = @intCast(reg_bar0 + 4 * i);
        const low = probe(cfg, f.at, offset);
        if (low == 0 or low & 1 != 0) {
            i += 1;
            continue;
        }
        const wide = (low >> 1) & 0x3 == 0x2;
        if (wide and i + 1 == max_bars) break;
        const high: u64 = if (wide) probe(cfg, f.at, offset + 4) else 0xffff_ffff;
        const mask = high << 32 | (low & 0xffff_fff0);
        const size = mask & (~mask +% 1);
        if (size != 0) f.bars[i] = .{ .wide = wide, .prefetch = low & 0x8 != 0, .size = size };
        i += if (wide) 2 else 1;
    }
}

// Writes all ones, reads the mask and writes the old value back.
fn probe(cfg: Config, at: Address, offset: u12) u32 {
    const old = cfg.read(at, offset);
    cfg.write(at, offset, 0xffff_ffff);
    const mask = cfg.read(at, offset);
    cfg.write(at, offset, old);
    return mask;
}

const Slot = struct { function: u8, bar: u8, size: u64 };

fn assign(windows: Windows, table: *Table) void {
    var slots: [2][max_placed]Slot = undefined;
    var counts = [2]usize{ 0, 0 };
    for (table.items[0..table.len], 0..) |*f, fi| {
        if (f.state != .assigned) continue;
        for (f.bars, 0..) |bar, bi| {
            const b = bar orelse continue;
            const w: usize = if (b.wide and b.prefetch and windows.pref != null) 1 else 0;
            slots[w][counts[w]] = .{ .function = @intCast(fi), .bar = @intCast(bi), .size = b.size };
            counts[w] += 1;
        }
    }
    const list = [2]?Window{ windows.mem, windows.pref };
    for (0..2) |w| place(table, list[w], slots[w][0..counts[w]]);
    for (table.items[0..table.len]) |*f| {
        if (f.state != .assigned) continue;
        for (f.bars) |bar| if (bar) |b| if (!b.placed) {
            f.state = .no_space;
        };
    }
}

fn place(table: *Table, window: ?Window, slots: []Slot) void {
    std.sort.insertion(Slot, slots, {}, struct {
        fn bigger(_: void, a: Slot, b: Slot) bool {
            return a.size > b.size;
        }
    }.bigger);
    const w = window orelse return;
    var next = w.bus;
    const end = w.bus +| w.size;
    for (slots) |s| {
        const f = &table.items[s.function];
        var bar = &f.bars[s.bar].?;
        const rounded = std.math.add(u64, next, s.size - 1) catch continue;
        const at = rounded & ~(s.size - 1);
        if (at > end or s.size > end - at) continue;
        if (!bar.wide and (at >= four_gib or s.size > four_gib - at)) continue;
        bar.bus = at;
        bar.cpu = at - w.bus + w.cpu;
        bar.placed = true;
        next = at + s.size;
    }
}

fn program(cfg: Config, f: *Function) void {
    if (f.state != .assigned) {
        for (&f.bars) |*bar| bar.* = null;
        return;
    }
    var memory = false;
    for (f.bars, 0..) |bar, i| {
        const b = bar orelse continue;
        const offset: u12 = @intCast(reg_bar0 + 4 * i);
        cfg.write(f.at, offset, @truncate(b.bus));
        if (b.wide) cfg.write(f.at, offset + 4, @truncate(b.bus >> 32));
        memory = true;
    }
    const command = cfg.read(f.at, reg_command) & 0xffff & ~(command_io | command_bus_master);
    cfg.write(f.at, reg_command, if (memory) command | command_memory else command & ~command_memory);
}

/// Clears bus master on every function that is not dead, so no device can DMA
/// after the boot.
pub fn exit(cfg: Config, table: *const Table) void {
    for (table.slice()) |f| {
        if (f.state == .dead) continue;
        const command = cfg.read(f.at, reg_command) & 0xffff;
        cfg.write(f.at, reg_command, command & ~command_bus_master);
    }
}

/// Marks function `index` dead. Gives false when it was dead already.
pub fn markDead(table: *Table, index: usize) bool {
    std.debug.assert(index < table.len);
    const f = &table.items[index];
    if (f.state == .dead) return false;
    f.state = .dead;
    return true;
}

pub fn formatFunction(buf: []u8, f: *const Function) []const u8 {
    return std.fmt.bufPrint(buf, "[pci] {x:0>2}:{x:0>2}.{d} {x:0>4}:{x:0>4} class {x:0>6}\n", .{
        0, f.at.dev, f.at.func, f.vendor, f.device, f.class,
    }) catch unreachable;
}

pub fn formatBar(buf: []u8, index: usize, bar: Bar) []const u8 {
    return std.fmt.bufPrint(buf, "[pci]   bar{d} {s}{s} 0x{x} size 0x{x}\n", .{
        index,
        if (bar.wide) "mem64" else "mem32",
        if (bar.prefetch) " pref" else "",
        bar.cpu,
        bar.size,
    }) catch unreachable;
}

pub fn formatNoSpace(buf: []u8, f: *const Function) []const u8 {
    return std.fmt.bufPrint(buf, "[pci] 00:{x:0>2}.{d} no space\n", .{ f.at.dev, f.at.func }) catch unreachable;
}

pub fn formatDead(buf: []u8, f: *const Function) []const u8 {
    return std.fmt.bufPrint(buf, "[pci] 00:{x:0>2}.{d} dead\n", .{ f.at.dev, f.at.func }) catch unreachable;
}

const testing = std.testing;

const FakeFunction = struct {
    at: Address,
    regs: [16]u32 = @splat(0),
    mask: [16]u32 = @splat(0),
};

const Fake = struct {
    functions: []FakeFunction,
    reads: usize = 0,

    fn find(self: *Fake, at: Address) ?*FakeFunction {
        for (self.functions) |*f| if (f.at.dev == at.dev and f.at.func == at.func) return f;
        return null;
    }
    fn read(ctx: *anyopaque, at: Address, offset: u12) u32 {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        self.reads += 1;
        const f = self.find(at) orelse return 0xffff_ffff;
        return if (offset / 4 < 16) f.regs[offset / 4] else 0;
    }
    fn write(ctx: *anyopaque, at: Address, offset: u12, value: u32) void {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        const f = self.find(at) orelse return;
        if (offset / 4 >= 16) return;
        const i = offset / 4;
        f.regs[i] = (f.regs[i] & ~f.mask[i]) | (value & f.mask[i]);
    }
    fn config(self: *Fake) Config {
        return .{ .ctx = self, .readFn = read, .writeFn = write };
    }
};

fn endpoint(dev: u5, func: u3, multi: bool) FakeFunction {
    var f = FakeFunction{ .at = .{ .dev = dev, .func = func } };
    f.regs[0] = 0x1042_1af4;
    f.regs[2] = 0x0100_0001; // class 010000, revision 1
    f.regs[3] = if (multi) 0x0080_0000 else 0;
    f.mask[1] = 0x7; // io, memory and bus master enable
    return f;
}

fn bar32(f: *FakeFunction, index: usize, size: u32) void {
    f.mask[4 + index] = ~(size - 1);
}

fn bar64(f: *FakeFunction, index: usize, size: u64, prefetch: bool) void {
    f.regs[4 + index] = 0x4 | @as(u32, if (prefetch) 0x8 else 0);
    f.mask[4 + index] = @truncate(~(size - 1) & 0xffff_fff0);
    f.mask[5 + index] = @truncate(~(size - 1) >> 32);
}

fn barIo(f: *FakeFunction, index: usize) void {
    f.regs[4 + index] = 0x1;
    f.mask[4 + index] = 0xffff_ffe0;
}

const qemu_windows = Windows{
    .mem = .{ .cpu = 0x4000_0000, .bus = 0x4000_0000, .size = 0x4000_0000 },
    .pref = .{ .cpu = 0x4_0000_0000, .bus = 0x4_0000_0000, .size = 0x4_0000_0000 },
};

test "an empty bus gives an empty table" {
    var fake = Fake{ .functions = &.{} };
    var table = Table{};
    try testing.expectEqual(Outcome.scanned, run(fake.config(), qemu_windows, null, &table));
    try testing.expectEqual(@as(usize, 0), table.len);
}

test "a host that is not ready gives no config reads" {
    var fake = Fake{ .functions = &.{} };
    var table = Table{};
    try testing.expectEqual(Outcome.not_ready, run(fake.config(), qemu_windows, 0, &table));
    try testing.expectEqual(@as(usize, 0), fake.reads);
}

test "functions 1 to 7 are read only for a multi-function device" {
    var functions = [_]FakeFunction{ endpoint(1, 0, false), endpoint(1, 1, false), endpoint(2, 0, true), endpoint(2, 3, false) };
    var fake = Fake{ .functions = &functions };
    var table = Table{};
    _ = run(fake.config(), qemu_windows, 1, &table);
    try testing.expectEqual(@as(usize, 3), table.len);
    try testing.expectEqual(@as(u3, 3), table.items[2].at.func);
}

test "bars are sized, packed biggest first and placed in their window" {
    var functions = [_]FakeFunction{ endpoint(1, 0, false), endpoint(2, 0, false) };
    bar32(&functions[0], 1, 0x1000);
    bar64(&functions[0], 4, 0x4000, true);
    barIo(&functions[1], 0);
    bar32(&functions[1], 1, 0x10000);
    bar64(&functions[1], 2, 0x10_0000, false);
    var fake = Fake{ .functions = &functions };
    var table = Table{};
    _ = run(fake.config(), qemu_windows, null, &table);
    const a = table.items[0];
    const b = table.items[1];
    try testing.expect(b.bars[0] == null);
    try testing.expectEqual(@as(u64, 0x4000_0000), b.bars[2].?.bus); // 1 MiB first
    try testing.expectEqual(@as(u64, 0x4010_0000), b.bars[1].?.bus);
    try testing.expectEqual(@as(u64, 0x4011_0000), a.bars[1].?.bus);
    try testing.expectEqual(@as(u64, 0x4_0000_0000), a.bars[4].?.bus);
    try testing.expectEqual(@as(u32, 0x4011_0000), functions[0].regs[5]);
    try testing.expectEqual(@as(u32, 0x4), functions[0].regs[9]);
    try testing.expectEqual(@as(u32, 0xc), functions[0].regs[8]);
    try testing.expectEqual(@as(u32, 0x2), functions[0].regs[1] & 0x7); // memory on, io and bus master off
}

test "a pref bar goes to mem when there is no pref window" {
    var functions = [_]FakeFunction{endpoint(1, 0, false)};
    bar64(&functions[0], 0, 0x4000, true);
    var fake = Fake{ .functions = &functions };
    var table = Table{};
    _ = run(fake.config(), .{ .mem = qemu_windows.mem }, null, &table);
    try testing.expectEqual(@as(u64, 0x4000_0000), table.items[0].bars[0].?.bus);
}

test "a function that does not fit gets no space and the others keep theirs" {
    var functions = [_]FakeFunction{ endpoint(1, 0, false), endpoint(2, 0, false) };
    bar32(&functions[0], 0, 0x1000);
    bar32(&functions[1], 0, 0x2000);
    bar32(&functions[1], 1, 0x2000);
    functions[1].regs[1] = 0x6;
    var fake = Fake{ .functions = &functions };
    var table = Table{};
    _ = run(fake.config(), .{ .mem = .{ .cpu = 0x1000_0000, .bus = 0x1000_0000, .size = 0x3000 } }, null, &table);
    try testing.expectEqual(State.no_space, table.items[1].state);
    try testing.expectEqual(State.assigned, table.items[0].state);
    try testing.expectEqual(@as(u32, 0), functions[1].regs[1] & 0x7);
    try testing.expect(table.items[0].bars[0].?.placed);
}

test "a 32-bit bar never goes in a window above 4 GiB" {
    var functions = [_]FakeFunction{endpoint(1, 0, false)};
    bar32(&functions[0], 0, 0x1000);
    var fake = Fake{ .functions = &functions };
    var table = Table{};
    _ = run(fake.config(), .{ .mem = qemu_windows.pref }, null, &table);
    try testing.expectEqual(State.no_space, table.items[0].state);
}

test "a bridge is listed and not assigned" {
    var functions = [_]FakeFunction{endpoint(1, 0, false)};
    functions[0].regs[3] = 0x0001_0000;
    bar32(&functions[0], 0, 0x1000);
    var fake = Fake{ .functions = &functions };
    var table = Table{};
    _ = run(fake.config(), qemu_windows, null, &table);
    try testing.expectEqual(State.bridge, table.items[0].state);
    try testing.expect(table.items[0].bars[0] == null);
}

test "exit clears bus master and keeps memory decode" {
    var functions = [_]FakeFunction{endpoint(1, 0, false)};
    bar32(&functions[0], 0, 0x1000);
    var fake = Fake{ .functions = &functions };
    var table = Table{};
    _ = run(fake.config(), qemu_windows, null, &table);
    functions[0].regs[1] |= 0x4;
    exit(fake.config(), &table);
    try testing.expectEqual(@as(u32, 0x2), functions[0].regs[1] & 0x7);
}

test "a 33rd function sets overflow" {
    var functions: [33]FakeFunction = undefined;
    for (&functions, 0..) |*f, i| f.* = endpoint(@intCast(i / 8), @intCast(i % 8), true);
    var fake = Fake{ .functions = &functions };
    var table = Table{};
    _ = run(fake.config(), qemu_windows, null, &table);
    try testing.expectEqual(@as(usize, max_functions), table.len);
    try testing.expect(table.overflow);
}

test "the log lines" {
    var functions = [_]FakeFunction{endpoint(1, 0, false)};
    bar64(&functions[0], 4, 0x4000, true);
    var fake = Fake{ .functions = &functions };
    var table = Table{};
    _ = run(fake.config(), qemu_windows, null, &table);
    var buf: [80]u8 = undefined;
    try testing.expectEqualStrings("[pci] 00:01.0 1af4:1042 class 010000\n", formatFunction(&buf, &table.items[0]));
    try testing.expectEqualStrings("[pci]   bar4 mem64 pref 0x400000000 size 0x4000\n", formatBar(&buf, 4, table.items[0].bars[4].?));
    try testing.expectEqualStrings("[pci] 00:01.0 no space\n", formatNoSpace(&buf, &table.items[0]));
}

test "a 64-bit bar with hardwired zero upper bits keeps its size" {
    var functions = [_]FakeFunction{endpoint(1, 0, false)};
    bar64(&functions[0], 0, 0x4000, false);
    functions[0].mask[5] = 0xf;
    var fake = Fake{ .functions = &functions };
    var table = Table{};
    _ = run(fake.config(), qemu_windows, null, &table);
    const bar = table.items[0].bars[0].?;
    try testing.expectEqual(@as(u64, 0x4000), bar.size);
    try testing.expectEqual(@as(u64, 0x4000_0000), bar.bus);
    try testing.expect(bar.placed);
}

test "a bar bigger than the window gets no space without overflow" {
    var functions = [_]FakeFunction{endpoint(1, 0, false)};
    bar64(&functions[0], 0, 1 << 63, false);
    var fake = Fake{ .functions = &functions };
    var table = Table{};
    _ = run(fake.config(), qemu_windows, null, &table);
    try testing.expectEqual(State.no_space, table.items[0].state);
}

test "sizing restores the old bar value of a function with no space" {
    var functions = [_]FakeFunction{endpoint(1, 0, false)};
    bar32(&functions[0], 0, 0x2000);
    functions[0].regs[4] = 0x5000_0000;
    var fake = Fake{ .functions = &functions };
    var table = Table{};
    _ = run(fake.config(), .{ .mem = .{ .cpu = 0x1000_0000, .bus = 0x1000_0000, .size = 0x1000 } }, null, &table);
    try testing.expectEqual(State.no_space, table.items[0].state);
    try testing.expectEqual(@as(u32, 0x5000_0000), functions[0].regs[4]);
}

test "a dead function is marked once and exit leaves it alone" {
    var functions = [_]FakeFunction{ endpoint(1, 0, false), endpoint(2, 0, false) };
    bar32(&functions[0], 0, 0x1000);
    bar32(&functions[1], 0, 0x1000);
    var fake = Fake{ .functions = &functions };
    var table = Table{};
    _ = run(fake.config(), qemu_windows, null, &table);
    functions[0].regs[1] |= 0x4;
    functions[1].regs[1] |= 0x4;
    try testing.expect(markDead(&table, 0));
    try testing.expect(!markDead(&table, 0));
    try testing.expectEqual(State.dead, table.items[0].state);
    exit(fake.config(), &table);
    try testing.expectEqual(@as(u32, 0x6), functions[0].regs[1] & 0x7);
    try testing.expectEqual(@as(u32, 0x2), functions[1].regs[1] & 0x7);
}

test "the dead line" {
    var functions = [_]FakeFunction{endpoint(1, 0, false)};
    var fake = Fake{ .functions = &functions };
    var table = Table{};
    _ = run(fake.config(), qemu_windows, null, &table);
    var buf: [80]u8 = undefined;
    try testing.expectEqualStrings("[pci] 00:01.0 dead\n", formatDead(&buf, &table.items[0]));
}

test "the bus, device and function of a function" {
    try testing.expectEqual(@as(u16, 0x11), bdf(.{ .dev = 2, .func = 1 }));
    try testing.expectEqual(@as(u16, 0xff), bdf(.{ .dev = 31, .func = 7 }));
}
