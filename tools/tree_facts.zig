//! Facts that build.zig reads from the device tree before it makes any step:
//! whether the tree has a FSBL partition, and how many resources conduit needs
//! per node. It reads the blob bytes directly, because the build runner has no
//! dtree module.

const std = @import("std");

pub const Facts = struct {
    has_fsbl: bool,
    resource_cap: usize,
};

/// The default of conduit's `resource-cap` option. A tree never gets less.
const resource_cap_min = 8;

const Fdt = struct {
    blob: []const u8,
    pos: usize,
    strings: usize,

    const Event = union(enum) {
        begin: []const u8,
        end,
        prop: struct { name: []const u8, value: []const u8 },
    };

    fn word(self: Fdt, off: usize) !u32 {
        if (off > self.blob.len or self.blob.len - off < 4) return error.BadFdt;
        return std.mem.readInt(u32, self.blob[off..][0..4], .big);
    }

    fn init(blob: []const u8) !Fdt {
        var fdt: Fdt = .{ .blob = blob, .pos = 0, .strings = 0 };
        if (try fdt.word(0) != 0xd00dfeed) return error.BadFdt;
        fdt.pos = try fdt.word(8);
        fdt.strings = try fdt.word(12);
        return fdt;
    }

    /// The next structure token, or null at the end of the tree.
    fn next(self: *Fdt) !?Event {
        while (true) {
            const token = try self.word(self.pos);
            self.pos += 4;
            switch (token) {
                1 => {
                    if (self.pos > self.blob.len) return error.BadFdt;
                    const len = std.mem.indexOfScalar(u8, self.blob[self.pos..], 0) orelse return error.BadFdt;
                    const name = self.blob[self.pos..][0..len];
                    self.pos = std.mem.alignForward(usize, self.pos + len + 1, 4);
                    return .{ .begin = name };
                },
                2 => return .end,
                3 => {
                    const len: usize = try self.word(self.pos);
                    const name_off: usize = try self.word(self.pos + 4);
                    self.pos += 8;
                    if (self.pos + len > self.blob.len or self.strings + name_off >= self.blob.len) return error.BadFdt;
                    const value = self.blob[self.pos..][0..len];
                    self.pos = std.mem.alignForward(usize, self.pos + len, 4);
                    const name = std.mem.sliceTo(self.blob[self.strings + name_off ..], 0);
                    return .{ .prop = .{ .name = name, .value = value } };
                },
                4 => {},
                9 => return null,
                else => return error.BadFdt,
            }
        }
    }
};

fn cellOf(value: []const u8) ?u32 {
    if (value.len < 4) return null;
    return std.mem.readInt(u32, value[0..4], .big);
}

fn hasString(list: []const u8, wanted: []const u8) bool {
    var it = std.mem.splitScalar(u8, list, 0);
    while (it.next()) |s| if (std.mem.eql(u8, s, wanted)) return true;
    return false;
}

const Kind = enum {
    compatible,
    device_type,
    clock_frequency,
    address_cells,
    size_cells,
    reg,
    ranges,
    interrupt_parent,
    interrupts,
    interrupts_extended,
    other,
};

const kinds = std.StaticStringMap(Kind).initComptime(.{
    .{ "compatible", .compatible },
    .{ "device_type", .device_type },
    .{ "clock-frequency", .clock_frequency },
    .{ "#address-cells", .address_cells },
    .{ "#size-cells", .size_cells },
    .{ "reg", .reg },
    .{ "ranges", .ranges },
    .{ "interrupt-parent", .interrupt_parent },
    .{ "interrupts", .interrupts },
    .{ "interrupts-extended", .interrupts_extended },
});

const Controller = struct { phandle: u32, cells: u32 };
const controllers_max = 64;
const depth_max = 32;

/// What a node passes to its children, and what a partition check needs.
const Node = struct {
    addr: u32 = 2,
    size: u32 = 1,
    interrupt_parent: ?u32 = null,
    is_flash: bool = false,
    is_partitions: bool = false,
};

/// Read the tree once. The resource count follows the rules of conduit's
/// device tree backend at the pinned commit, and must change with the pin. A
/// count that is too low fails the conduit scan at compile time.
pub fn scan(blob: []const u8) error{BadFdt}!Facts {
    var controllers: [controllers_max]Controller = undefined;
    var controller_count: usize = 0;
    var fdt = try Fdt.init(blob);
    var phandle: ?u32 = null;
    var cells: ?u32 = null;
    while (try fdt.next()) |event| {
        if (event == .prop) {
            const p = event.prop;
            if (std.mem.eql(u8, p.name, "phandle") or std.mem.eql(u8, p.name, "linux,phandle")) phandle = cellOf(p.value);
            if (std.mem.eql(u8, p.name, "#interrupt-cells")) cells = cellOf(p.value);
            continue;
        }
        if (phandle != null and cells != null and controller_count < controllers.len) {
            controllers[controller_count] = .{ .phandle = phandle.?, .cells = cells.? };
            controller_count += 1;
        }
        phandle = null;
        cells = null;
    }

    var stack: [depth_max]Node = undefined;
    var depth: usize = 0;
    var facts: Facts = .{ .has_fsbl = false, .resource_cap = resource_cap_min };
    fdt = try Fdt.init(blob);
    while (try fdt.next()) |event| switch (event) {
        .end => depth -|= 1,
        .prop => {},
        .begin => |name| {
            const outer: Node = if (depth > 0) stack[depth - 1] else .{};
            var node: Node = .{ .interrupt_parent = outer.interrupt_parent };
            var own_parent: ?u32 = null;
            var interrupts: ?[]const u8 = null;
            var extended: ?[]const u8 = null;
            var label: []const u8 = "";
            var count: usize = 0;
            var scan_props = fdt;
            while (try scan_props.next()) |inner| {
                if (inner != .prop) break;
                const p = inner.prop;
                if (std.mem.eql(u8, p.name, "label")) label = p.value;
                switch (kinds.get(p.name) orelse .other) {
                    .compatible => {
                        node.is_flash = hasString(p.value, "jedec,spi-nor");
                        node.is_partitions = hasString(p.value, "fixed-partitions");
                    },
                    .device_type, .ranges => {},
                    .clock_frequency => count += @intFromBool(p.value.len >= 4),
                    .address_cells => node.addr = cellOf(p.value) orelse node.addr,
                    .size_cells => node.size = cellOf(p.value) orelse node.size,
                    .reg => {
                        const stride = (outer.addr + outer.size) * 4;
                        if (stride != 0) count += p.value.len / stride;
                    },
                    .interrupt_parent => own_parent = cellOf(p.value),
                    .interrupts => interrupts = p.value,
                    .interrupts_extended => extended = p.value,
                    .other => count += @intFromBool(p.value.len == 0),
                }
            }
            node.interrupt_parent = own_parent orelse outer.interrupt_parent;

            if (extended) |v| {
                var off: usize = 0;
                while (off + 4 <= v.len) {
                    const ph = std.mem.readInt(u32, v[off..][0..4], .big);
                    const stride = for (controllers[0..controller_count]) |c| {
                        if (c.phandle == ph) break c.cells * 4;
                    } else break;
                    off += 4;
                    if (off + stride > v.len) break;
                    count += 1;
                    off += stride;
                }
            } else if (interrupts) |v| if (node.interrupt_parent) |ph| {
                for (controllers[0..controller_count]) |c| {
                    if (c.phandle == ph and c.cells != 0) count += v.len / (c.cells * 4);
                }
            };
            facts.resource_cap = @max(facts.resource_cap, count);

            const grandparent: Node = if (depth > 1) stack[depth - 2] else .{};
            const under_flash = outer.is_flash or (outer.is_partitions and grandparent.is_flash);
            if (under_flash and std.mem.startsWith(u8, name, "partition@") and
                std.mem.eql(u8, label, "river-fsbl\x00")) facts.has_fsbl = true;

            if (depth < stack.len) {
                stack[depth] = node;
                depth += 1;
            }
        },
    };
    return facts;
}

const TestTree = struct {
    structure: [1024]u8 = undefined,
    strings: [256]u8 = undefined,
    structure_len: usize = 0,
    strings_len: usize = 0,

    fn cell(self: *TestTree, v: u32) void {
        std.mem.writeInt(u32, self.structure[self.structure_len..][0..4], v, .big);
        self.structure_len += 4;
    }

    fn padded(self: *TestTree, bytes: []const u8) void {
        @memcpy(self.structure[self.structure_len..][0..bytes.len], bytes);
        const stop = std.mem.alignForward(usize, self.structure_len + bytes.len, 4);
        @memset(self.structure[self.structure_len + bytes.len .. stop], 0);
        self.structure_len = stop;
    }

    fn begin(self: *TestTree, name: []const u8) void {
        self.cell(1);
        var z: [64]u8 = undefined;
        @memcpy(z[0..name.len], name);
        z[name.len] = 0;
        self.padded(z[0 .. name.len + 1]);
    }

    fn end(self: *TestTree) void {
        self.cell(2);
    }

    fn prop(self: *TestTree, name: []const u8, value: []const u8) void {
        const name_off = self.strings_len;
        @memcpy(self.strings[name_off..][0..name.len], name);
        self.strings[name_off + name.len] = 0;
        self.strings_len += name.len + 1;
        self.cell(3);
        self.cell(@intCast(value.len));
        self.cell(@intCast(name_off));
        self.padded(value);
    }

    fn propCells(self: *TestTree, name: []const u8, cells: []const u32) void {
        var bytes: [128]u8 = undefined;
        for (cells, 0..) |c, i| std.mem.writeInt(u32, bytes[i * 4 ..][0..4], c, .big);
        self.prop(name, bytes[0 .. cells.len * 4]);
    }

    /// The finished blob, in `out`.
    fn finish(self: *TestTree, out: []u8) []const u8 {
        self.cell(9);
        const header = 40;
        std.mem.writeInt(u32, out[0..4], 0xd00dfeed, .big);
        std.mem.writeInt(u32, out[8..12], header, .big);
        std.mem.writeInt(u32, out[12..16], @intCast(header + self.structure_len), .big);
        @memcpy(out[header..][0..self.structure_len], self.structure[0..self.structure_len]);
        @memcpy(out[header + self.structure_len ..][0..self.strings_len], self.strings[0..self.strings_len]);
        return out[0 .. header + self.structure_len + self.strings_len];
    }
};

fn partitionTree(out: []u8, label: []const u8, compatible: []const u8) []const u8 {
    var t: TestTree = .{};
    t.begin("");
    t.begin("flash@0");
    t.prop("compatible", compatible);
    t.begin("partition@0");
    t.prop("label", label);
    t.end();
    t.end();
    t.end();
    return t.finish(out);
}

test "the fsbl partition matches its whole label" {
    var buf: [2048]u8 = undefined;
    try std.testing.expect((try scan(partitionTree(&buf, "river-fsbl\x00", "jedec,spi-nor\x00"))).has_fsbl);
    try std.testing.expect(!(try scan(partitionTree(&buf, "river-fsbl-backup\x00", "jedec,spi-nor\x00"))).has_fsbl);
    try std.testing.expect(!(try scan(partitionTree(&buf, "river-fsbl\x00", "simple-bus\x00"))).has_fsbl);
}

test "a node with reg and interrupts-extended sets the resource cap" {
    var buf: [2048]u8 = undefined;
    var t: TestTree = .{};
    t.begin("");
    t.begin("intc");
    t.propCells("phandle", &.{1});
    t.propCells("#interrupt-cells", &.{1});
    t.end();
    t.begin("timer@0");
    t.propCells("reg", &.{ 0, 0x100, 0x1000 });
    var ext: [18]u32 = undefined;
    for (&ext, 0..) |*e, i| e.* = if (i % 2 == 0) 1 else @intCast(i);
    t.propCells("interrupts-extended", &ext);
    t.end();
    t.end();
    // One reg entry and nine interrupt entries.
    try std.testing.expectEqual(@as(usize, 10), (try scan(t.finish(&buf))).resource_cap);
}
