//! Copies a flattened device tree into a caller buffer and adds the boot data
//! of a kernel: properties in /chosen and child nodes in /reserved-memory. It
//! uses no allocator. The nodes and properties of the source keep their values
//! and their order. A /chosen property that the caller sets keeps its position.

const std = @import("std");

pub const magic: u32 = 0xd00dfeed;
const header_len = 40;
const reserve_entry_len = 16;
const version = 17;
const last_comp_version = 16;

const token_begin: u32 = 1;
const token_end: u32 = 2;
const token_prop: u32 = 3;
const token_nop: u32 = 4;
const token_tree_end: u32 = 9;

/// The most bytes that `edit` adds to a tree, with the bootargs text not
/// counted. It holds for at most 8 reserve nodes with names of at most 16 bytes,
/// and at most `disable_max` disabled nodes.
pub const growth_max = 1024 + disable_max * 24 + 8;

/// The most paths in `Edits.disable`.
pub const disable_max = 8;

pub const Error = error{
    /// The source is not a version 17 flattened device tree.
    BadTree,
    /// The new tree does not fit in the caller buffer.
    NoRoom,
    /// A value does not fit in the cells of /reserved-memory.
    BadCells,
};

pub const Region = struct { base: u64, size: u64 };

/// A child of /reserved-memory, named `name@base`, with `reg`. A range with
/// `no_map` is also out of the linear map of the kernel.
pub const Reserve = struct { name: []const u8, region: Region, no_map: bool = false };

pub const Edits = struct {
    /// Sets linux,initrd-start and linux,initrd-end in /chosen. The end is exclusive.
    initrd: ?Region = null,
    /// Sets bootargs in /chosen. The text has no NUL, `edit` adds it.
    bootargs: ?[]const u8 = null,
    reserve: []const Reserve = &.{},
    /// Full paths of nodes that get `status = "disabled"`. The root is "".
    disable: []const []const u8 = &.{},
};

// The property names that `edit` writes. The first three are the /chosen
// properties in the order of `Walk.chosen_left`.
const names = [_][]const u8{
    "linux,initrd-start",
    "linux,initrd-end",
    "bootargs",
    "#address-cells",
    "#size-cells",
    "ranges",
    "reg",
    "no-map",
    "status",
};
const name_initrd_start = 0;
const name_bootargs = 2;
const name_address_cells = 3;
const name_size_cells = 4;
const name_ranges = 5;
const name_reg = 6;
const name_no_map = 7;
const name_status = 8;

/// Writes `src` with `edits` into `dst` and gives the new tree, a part of `dst`.
pub fn edit(src: []const u8, edits: Edits, dst: []u8) Error![]u8 {
    if (edits.disable.len > disable_max) return error.NoRoom;
    if (try be32(src, 0) != magic) return error.BadTree;
    const total = try be32(src, 4);
    const off_struct = try be32(src, 8);
    const off_strings = try be32(src, 12);
    const off_rsvmap = try be32(src, 16);
    if (try be32(src, 20) < version) return error.BadTree;
    const boot_cpuid = try be32(src, 28);
    const size_strings = try be32(src, 32);
    const size_struct = try be32(src, 36);
    if (total < header_len or total > src.len) return error.BadTree;
    if (@as(u64, off_struct) + size_struct > total) return error.BadTree;
    if (@as(u64, off_strings) + size_strings > total) return error.BadTree;
    if (off_rsvmap < header_len or off_rsvmap % 8 != 0) return error.BadTree;
    const tree = src[0..total];
    const structure = tree[off_struct..][0..size_struct];
    const strings = tree[off_strings..][0..size_strings];
    if (strings.len != 0 and strings[strings.len - 1] != 0) return error.BadTree;

    // Offsets and sizes in the header are 32-bit.
    var out: Out = .{ .buf = dst[0..@min(dst.len, std.math.maxInt(u32))] };
    const empty_header: [header_len]u8 = @splat(0);
    try out.bytes(&empty_header);

    // The memory reservation block, up to and with its zero entry.
    const out_rsvmap = out.len;
    var at: usize = off_rsvmap;
    while (true) : (at += reserve_entry_len) {
        if (at > total or total - at < reserve_entry_len) return error.BadTree;
        const entry = tree[at..][0..reserve_entry_len];
        try out.bytes(entry);
        if (std.mem.allEqual(u8, entry, 0)) break;
    }

    // A name that the source strings do not have goes after them.
    var offsets: [names.len]u32 = undefined;
    var added: usize = 0;
    for (names, 0..) |name, i| {
        offsets[i] = findString(strings, name) orelse blk: {
            const off: u32 = @intCast(strings.len + added);
            added += name.len + 1;
            break :blk off;
        };
    }

    const out_struct = out.len;
    var walk: Walk = .{
        .out = &out,
        .edits = edits,
        .offsets = &offsets,
        .chosen_left = .{ edits.initrd != null, edits.initrd != null, edits.bootargs != null },
    };
    try walk.run(structure, strings);

    const out_strings = out.len;
    try out.bytes(strings);
    for (names) |name| {
        if (findString(strings, name) != null) continue;
        try out.bytes(name);
        try out.bytes(&.{0});
    }

    const fields = [_]u32{
        magic,
        @intCast(out.len),
        @intCast(out_struct),
        @intCast(out_strings),
        @intCast(out_rsvmap),
        version,
        last_comp_version,
        boot_cpuid,
        @intCast(out.len - out_strings),
        @intCast(out_strings - out_struct),
    };
    for (fields, 0..) |value, i| std.mem.writeInt(u32, dst[i * 4 ..][0..4], value, .big);
    return dst[0..out.len];
}

const Node = enum { other, chosen, reserved };

const Walk = struct {
    out: *Out,
    edits: Edits,
    offsets: *const [names.len]u32,
    /// The /chosen properties not written yet: initrd start, initrd end, bootargs.
    chosen_left: [3]bool,
    depth: usize = 0,
    /// The child of the root that the walk is in.
    node: Node = .other,
    seen_chosen: bool = false,
    seen_reserved: bool = false,
    seen_root: bool = false,
    root_cells: [2]u32 = .{ 2, 1 },
    reserved_cells: [2]u32 = .{ 2, 1 },
    path: [256]u8 = undefined,
    /// Past `path.len` when the path of the node does not fit.
    path_len: usize = 0,
    /// The path length before each open node, by depth.
    path_lens: [32]usize = undefined,
    /// Bit n set: the node at depth n gets status = "disabled" and has not got it yet.
    pending: u32 = 0,
    /// Bit n set: the node at depth n is disabled, so its status property is dropped.
    disabling: u32 = 0,

    fn run(w: *Walk, structure: []const u8, strings: []const u8) Error!void {
        var pos: usize = 0;
        while (true) {
            const token = try be32(structure, pos);
            pos += 4;
            switch (token) {
                token_begin => {
                    const name = try cString(structure, pos);
                    pos = std.mem.alignForward(usize, pos + name.len + 1, 4);
                    try w.enter(name);
                },
                token_end => try w.leave(),
                token_prop => {
                    const len = try be32(structure, pos);
                    const name_at = try be32(structure, pos + 4);
                    pos += 8;
                    if (pos > structure.len or structure.len - pos < len) return error.BadTree;
                    const value = structure[pos..][0..len];
                    pos = std.mem.alignForward(usize, pos + len, 4);
                    try w.property(try cString(strings, name_at), name_at, value);
                },
                token_nop => try w.out.int(token_nop),
                token_tree_end => {
                    if (w.depth != 0 or !w.seen_root) return error.BadTree;
                    return w.out.int(token_tree_end);
                },
                else => return error.BadTree,
            }
        }
    }

    fn enter(w: *Walk, name: []const u8) Error!void {
        if (w.depth == 0) {
            if (w.seen_root) return error.BadTree;
            w.seen_root = true;
        }
        // The properties of a node come before its children.
        if (w.depth == 2 and w.node == .chosen) try w.chosenRest();
        try w.flushStatus();
        if (w.depth + 1 >= w.path_lens.len) return error.BadTree;
        w.depth += 1;
        w.pushPath(name);
        if (w.depth == 2) w.node = w.classify(name);
        try w.out.begin(name);
    }

    fn pushPath(w: *Walk, name: []const u8) void {
        w.path_lens[w.depth] = w.path_len;
        if (name.len != 0) {
            if (w.path_len + 1 + name.len > w.path.len) {
                w.path_len = w.path.len + 1;
            } else {
                w.path[w.path_len] = '/';
                @memcpy(w.path[w.path_len + 1 ..][0..name.len], name);
                w.path_len += 1 + name.len;
            }
        }
        if (w.path_len > w.path.len) return;
        for (w.edits.disable) |full| {
            if (!std.mem.eql(u8, w.path[0..w.path_len], full)) continue;
            const bit = @as(u32, 1) << @intCast(w.depth);
            w.pending |= bit;
            w.disabling |= bit;
        }
    }

    fn flushStatus(w: *Walk) Error!void {
        const bit = @as(u32, 1) << @intCast(w.depth);
        if (w.pending & bit == 0) return;
        w.pending &= ~bit;
        try w.out.propString(w.offsets[name_status], "disabled");
    }

    fn classify(w: *Walk, name: []const u8) Node {
        if (!w.seen_chosen and std.mem.eql(u8, name, "chosen")) {
            w.seen_chosen = true;
            return .chosen;
        }
        if (!w.seen_reserved and std.mem.eql(u8, name, "reserved-memory")) {
            w.seen_reserved = true;
            w.reserved_cells = w.root_cells;
            return .reserved;
        }
        return .other;
    }

    fn leave(w: *Walk) Error!void {
        if (w.depth == 0) return error.BadTree;
        try w.flushStatus();
        if (w.depth == 2 and w.node == .chosen) try w.chosenRest();
        if (w.depth == 2 and w.node == .reserved) try w.reserveNodes(w.reserved_cells);
        if (w.depth == 1) try w.addMissing();
        try w.out.int(token_end);
        w.disabling &= ~(@as(u32, 1) << @intCast(w.depth));
        w.path_len = w.path_lens[w.depth];
        w.depth -= 1;
        if (w.depth == 1) w.node = .other;
    }

    // At the end of the root, the nodes that the source does not have.
    fn addMissing(w: *Walk) Error!void {
        if (!w.seen_chosen and std.mem.indexOfScalar(bool, &w.chosen_left, true) != null) {
            try w.out.begin("chosen");
            try w.chosenRest();
            try w.out.int(token_end);
        }
        if (!w.seen_reserved and w.edits.reserve.len != 0) {
            const address_cells = cell(w.root_cells[0]);
            const size_cells = cell(w.root_cells[1]);
            try w.out.begin("reserved-memory");
            try w.out.prop(w.offsets[name_address_cells], &address_cells);
            try w.out.prop(w.offsets[name_size_cells], &size_cells);
            try w.out.prop(w.offsets[name_ranges], &.{});
            try w.reserveNodes(w.root_cells);
            try w.out.int(token_end);
        }
    }

    fn property(w: *Walk, name: []const u8, name_at: u32, value: []const u8) Error!void {
        if (w.depth == 0) return error.BadTree;
        const bit = @as(u32, 1) << @intCast(w.depth);
        if (w.disabling & bit != 0 and std.mem.eql(u8, name, "status")) return;
        if (w.depth == 1) try readCells(&w.root_cells, name, value);
        if (w.depth == 2 and w.node == .reserved) try readCells(&w.reserved_cells, name, value);
        if (w.depth == 2 and w.node == .chosen) {
            if (chosenIndex(name)) |i| {
                if (w.sets(i)) {
                    if (w.chosen_left[i]) try w.chosenProp(i);
                    return;
                }
                // A kernel must not see an initrd range that has no reservation.
                if (i != name_bootargs) return;
            }
        }
        try w.out.prop(name_at, value);
    }

    fn sets(w: *const Walk, i: usize) bool {
        return if (i == name_bootargs) w.edits.bootargs != null else w.edits.initrd != null;
    }

    fn chosenRest(w: *Walk) Error!void {
        for (0..w.chosen_left.len) |i| {
            if (w.chosen_left[i]) try w.chosenProp(i);
        }
    }

    fn chosenProp(w: *Walk, i: usize) Error!void {
        w.chosen_left[i] = false;
        if (i == name_bootargs) return w.out.propString(w.offsets[name_bootargs], w.edits.bootargs.?);
        const initrd = w.edits.initrd.?;
        const value = if (i == name_initrd_start)
            initrd.base
        else
            std.math.add(u64, initrd.base, initrd.size) catch return error.BadCells;
        const bytes = be64(value);
        try w.out.prop(w.offsets[i], &bytes);
    }

    fn reserveNodes(w: *Walk, cells: [2]u32) Error!void {
        for (w.edits.reserve) |r| {
            var name_buf: [64]u8 = undefined;
            const name = std.fmt.bufPrint(&name_buf, "{s}@{x}", .{ r.name, r.region.base }) catch return error.NoRoom;
            var reg: [16]u8 = undefined;
            const address_len = try putCells(&reg, r.region.base, cells[0]);
            const len = address_len + try putCells(reg[address_len..], r.region.size, cells[1]);
            try w.out.begin(name);
            try w.out.prop(w.offsets[name_reg], reg[0..len]);
            if (r.no_map) try w.out.prop(w.offsets[name_no_map], &.{});
            try w.out.int(token_end);
        }
    }
};

const Out = struct {
    buf: []u8,
    len: usize = 0,

    fn bytes(out: *Out, data: []const u8) Error!void {
        if (out.buf.len - out.len < data.len) return error.NoRoom;
        @memcpy(out.buf[out.len..][0..data.len], data);
        out.len += data.len;
    }

    fn int(out: *Out, value: u32) Error!void {
        const b = cell(value);
        try out.bytes(&b);
    }

    fn pad(out: *Out) Error!void {
        while (out.len % 4 != 0) try out.bytes(&.{0});
    }

    fn begin(out: *Out, name: []const u8) Error!void {
        try out.int(token_begin);
        try out.bytes(name);
        try out.bytes(&.{0});
        try out.pad();
    }

    fn prop(out: *Out, name_at: u32, value: []const u8) Error!void {
        try out.int(token_prop);
        try out.int(@intCast(value.len));
        try out.int(name_at);
        try out.bytes(value);
        try out.pad();
    }

    fn propString(out: *Out, name_at: u32, text: []const u8) Error!void {
        try out.int(token_prop);
        try out.int(std.math.cast(u32, text.len + 1) orelse return error.NoRoom);
        try out.int(name_at);
        try out.bytes(text);
        try out.bytes(&.{0});
        try out.pad();
    }
};

fn chosenIndex(name: []const u8) ?usize {
    for (0..3) |i| {
        if (std.mem.eql(u8, name, names[i])) return i;
    }
    return null;
}

fn readCells(cells: *[2]u32, name: []const u8, value: []const u8) Error!void {
    const index: usize = if (std.mem.eql(u8, name, "#address-cells"))
        0
    else if (std.mem.eql(u8, name, "#size-cells"))
        1
    else
        return;
    if (value.len != 4) return error.BadTree;
    cells[index] = std.mem.readInt(u32, value[0..4], .big);
}

fn putCells(buf: []u8, value: u64, count: u32) Error!usize {
    switch (count) {
        1 => {
            const small = std.math.cast(u32, value) orelse return error.BadCells;
            std.mem.writeInt(u32, buf[0..4], small, .big);
            return 4;
        },
        2 => {
            std.mem.writeInt(u64, buf[0..8], value, .big);
            return 8;
        },
        else => return error.BadCells,
    }
}

fn be32(bytes: []const u8, at: usize) Error!u32 {
    if (at > bytes.len or bytes.len - at < 4) return error.BadTree;
    return std.mem.readInt(u32, bytes[at..][0..4], .big);
}

fn cString(bytes: []const u8, at: usize) Error![]const u8 {
    if (at >= bytes.len) return error.BadTree;
    const stop = std.mem.indexOfScalarPos(u8, bytes, at, 0) orelse return error.BadTree;
    return bytes[at..stop];
}

fn findString(strings: []const u8, name: []const u8) ?u32 {
    var start: usize = 0;
    while (start < strings.len) {
        const stop = std.mem.indexOfScalarPos(u8, strings, start, 0) orelse return null;
        if (std.mem.eql(u8, strings[start..stop], name)) return @intCast(start);
        start = stop + 1;
    }
    return null;
}

fn cell(value: u32) [4]u8 {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, value, .big);
    return b;
}

fn be64(value: u64) [8]u8 {
    var b: [8]u8 = undefined;
    std.mem.writeInt(u64, &b, value, .big);
    return b;
}

const testing = std.testing;
const dtree = @import("conduit").dtree;

const Shape = struct { chosen: bool = false, reserved: bool = false, cells: u32 = 2, old_initrd: bool = false };

fn propReg(b: *dtree.Builder, cells: u32, base: u32, size: u32) !void {
    if (cells == 1) return b.propCells("reg", &.{ base, size });
    return b.propCells("reg", &.{ 0, base, 0, size });
}

fn sample(shape: Shape) ![]u8 {
    var b = dtree.Builder.init(testing.allocator);
    defer b.deinit();
    try b.reserve(0x8000_0000, 0x1000);
    try b.beginNode("");
    try b.propU32("#address-cells", shape.cells);
    try b.propU32("#size-cells", shape.cells);
    try b.propString("model", "weir-test");
    try b.beginNode("cpus");
    try b.propU32("#address-cells", 1);
    try b.endNode();
    if (shape.chosen) {
        try b.beginNode("chosen");
        try b.propString("bootargs", "old");
        try b.propString("stdout-path", "/soc/serial");
        if (shape.old_initrd) {
            try b.propCells("linux,initrd-start", &.{ 0, 0x9000_0000 });
            try b.propCells("linux,initrd-end", &.{ 0, 0x9000_1000 });
        }
        try b.endNode();
    }
    if (shape.reserved) {
        try b.beginNode("reserved-memory");
        try b.propU32("#address-cells", shape.cells);
        try b.propU32("#size-cells", shape.cells);
        try b.propEmpty("ranges");
        try b.beginNode("mmode@80000000");
        try propReg(&b, shape.cells, 0x8000_0000, 0x4_0000);
        try b.propEmpty("no-map");
        try b.endNode();
        try b.endNode();
    }
    try b.beginNode("memory@80000000");
    try b.propString("device_type", "memory");
    try propReg(&b, shape.cells, 0x8000_0000, 0x800_0000);
    try b.endNode();
    try b.endNode();
    return b.finish();
}

const test_reserve = [_]Reserve{
    .{ .name = "firmware", .region = .{ .base = 0x8000_0000, .size = 0x200_0000 }, .no_map = true },
    .{ .name = "image", .region = .{ .base = 0x8400_0000, .size = 0x20_0000 } },
};

const test_edits: Edits = .{
    .initrd = .{ .base = 0xa000_0000, .size = 12 },
    .bootargs = "console=hvc0",
    .reserve = &test_reserve,
};

fn edited(shape: Shape, edits: Edits, buf: []u8) !dtree.Reader {
    const src = try sample(shape);
    defer testing.allocator.free(src);
    return dtree.Reader.initBuffer(try edit(src, edits, buf));
}

test "an existing chosen gets the new bootargs in place and the initrd range" {
    var buf: [4096]u8 align(8) = undefined;
    const rd = try edited(.{ .chosen = true }, test_edits, &buf);
    try testing.expectEqualStrings("console=hvc0\x00", try rd.find(&.{ "", "chosen", "bootargs" }));
    try testing.expectEqualStrings("/soc/serial\x00", try rd.find(&.{ "", "chosen", "stdout-path" }));
    try testing.expectEqual(@as(u64, 0xa000_0000), try rd.findAs(u64, &.{ "", "chosen", "linux,initrd-start" }));
    try testing.expectEqual(@as(u64, 0xa000_000c), try rd.findAs(u64, &.{ "", "chosen", "linux,initrd-end" }));

    const want = [_][]const u8{ "bootargs", "stdout-path", "linux,initrd-start", "linux,initrd-end" };
    var count: usize = 0;
    var in_chosen = false;
    var it = rd.nodeIterator();
    while (try it.next()) |node| {
        switch (node) {
            .begin => |b| if (b.depth == 1) {
                in_chosen = std.mem.eql(u8, b.name, "chosen");
            },
            .prop => |p| if (in_chosen and p.depth == 2) {
                try testing.expect(count < want.len);
                try testing.expectEqualStrings(want[count], p.name);
                count += 1;
            },
            .end => {},
        }
    }
    try testing.expectEqual(want.len, count);
}

test "a tree with no chosen gets one" {
    var buf: [4096]u8 align(8) = undefined;
    const rd = try edited(.{}, test_edits, &buf);
    try testing.expectEqualStrings("console=hvc0\x00", try rd.find(&.{ "", "chosen", "bootargs" }));
    try testing.expectEqual(@as(u64, 0xa000_0000), try rd.findAs(u64, &.{ "", "chosen", "linux,initrd-start" }));
}

test "a tree with no reserved-memory gets one with the root cells" {
    var buf: [4096]u8 align(8) = undefined;
    const rd = try edited(.{}, test_edits, &buf);
    try testing.expectEqual(@as(u32, 2), try rd.findAs(u32, &.{ "", "reserved-memory", "#address-cells" }));
    try testing.expectEqual(@as(u32, 2), try rd.findAs(u32, &.{ "", "reserved-memory", "#size-cells" }));
    try testing.expectEqualSlices(u8, "", try rd.find(&.{ "", "reserved-memory", "ranges" }));
    const reg = try rd.find(&.{ "", "reserved-memory", "firmware@80000000", "reg" });
    try testing.expectEqual(@as(usize, 16), reg.len);
    try testing.expectEqual(@as(u64, 0x8000_0000), std.mem.readInt(u64, reg[0..8], .big));
    try testing.expectEqual(@as(u64, 0x200_0000), std.mem.readInt(u64, reg[8..16], .big));
    _ = try rd.find(&.{ "", "reserved-memory", "firmware@80000000", "no-map" });
    _ = try rd.find(&.{ "", "reserved-memory", "image@84000000", "reg" });
    try testing.expectError(error.NotFound, rd.find(&.{ "", "reserved-memory", "image@84000000", "no-map" }));
}

test "an existing reserved-memory keeps its child and gets the new ones" {
    var buf: [4096]u8 align(8) = undefined;
    const rd = try edited(.{ .chosen = true, .reserved = true }, test_edits, &buf);
    const old = try rd.find(&.{ "", "reserved-memory", "mmode@80000000", "reg" });
    try testing.expectEqual(@as(usize, 16), old.len);
    try testing.expectEqual(@as(u64, 0x4_0000), std.mem.readInt(u64, old[8..16], .big));
    _ = try rd.find(&.{ "", "reserved-memory", "mmode@80000000", "no-map" });
    _ = try rd.find(&.{ "", "reserved-memory", "firmware@80000000", "reg" });
    _ = try rd.find(&.{ "", "reserved-memory", "image@84000000", "reg" });
}

test "the other nodes and properties keep their values and order" {
    var buf: [4096]u8 align(8) = undefined;
    const rd = try edited(.{ .chosen = true }, test_edits, &buf);
    const want = [_][]const u8{ "cpus", "chosen", "memory@80000000", "reserved-memory" };
    var count: usize = 0;
    var it = rd.nodeIterator();
    while (try it.next()) |node| {
        switch (node) {
            .begin => |b| if (b.depth == 1) {
                try testing.expect(count < want.len);
                try testing.expectEqualStrings(want[count], b.name);
                count += 1;
            },
            else => {},
        }
    }
    try testing.expectEqual(want.len, count);
    try testing.expectEqualStrings("weir-test\x00", try rd.find(&.{ "", "model" }));
    try testing.expectEqual(@as(u32, 1), try rd.findAs(u32, &.{ "", "cpus", "#address-cells" }));
    try testing.expectEqualStrings("memory\x00", try rd.find(&.{ "", "memory@80000000", "device_type" }));
    const reg = try rd.find(&.{ "", "memory@80000000", "reg" });
    try testing.expectEqual(@as(u64, 0x800_0000), std.mem.readInt(u64, reg[8..16], .big));
    const rsv = rd.hdr.off_mem_rsvmap;
    try testing.expectEqual(@as(u64, 0x8000_0000), std.mem.readInt(u64, buf[rsv..][0..8], .big));
    try testing.expectEqual(@as(u64, 0x1000), std.mem.readInt(u64, buf[rsv + 8 ..][0..8], .big));
}

test "a tree with one cell takes 32-bit reserve cells" {
    var buf: [4096]u8 align(8) = undefined;
    const rd = try edited(.{ .cells = 1 }, test_edits, &buf);
    const reg = try rd.find(&.{ "", "reserved-memory", "firmware@80000000", "reg" });
    try testing.expectEqual(@as(usize, 8), reg.len);
    try testing.expectEqual(@as(u32, 0x200_0000), std.mem.readInt(u32, reg[4..8], .big));
}

test "a reserve above 4 GiB in one cell fails" {
    const src = try sample(.{ .cells = 1 });
    defer testing.allocator.free(src);
    var buf: [4096]u8 align(8) = undefined;
    const high = [_]Reserve{.{ .name = "image", .region = .{ .base = 0x1_0000_0000, .size = 0x1000 } }};
    try testing.expectError(error.BadCells, edit(src, .{ .reserve = &high }, &buf));
}

test "a small buffer gives NoRoom" {
    const src = try sample(.{ .chosen = true });
    defer testing.allocator.free(src);
    var small: [128]u8 align(8) = undefined;
    try testing.expectError(error.NoRoom, edit(src, test_edits, &small));
}

test "a bad magic gives BadTree" {
    const src = try sample(.{});
    defer testing.allocator.free(src);
    const bad = try testing.allocator.dupe(u8, src);
    defer testing.allocator.free(bad);
    bad[0] = 0;
    var buf: [4096]u8 align(8) = undefined;
    try testing.expectError(error.BadTree, edit(bad, test_edits, &buf));
}

test "no edits keep the tree as it is" {
    var buf: [4096]u8 align(8) = undefined;
    const rd = try edited(.{ .chosen = true }, .{}, &buf);
    try testing.expectEqualStrings("old\x00", try rd.find(&.{ "", "chosen", "bootargs" }));
    try testing.expectError(error.NotFound, rd.find(&.{ "", "chosen", "linux,initrd-start" }));
    try testing.expectError(error.NotFound, rd.find(&.{ "", "reserved-memory", "ranges" }));
}

test "a short struct block gives BadTree" {
    const src = try sample(.{ .chosen = true, .reserved = true });
    defer testing.allocator.free(src);
    const bad = try testing.allocator.dupe(u8, src);
    defer testing.allocator.free(bad);
    const size = std.mem.readInt(u32, src[36..40], .big);
    var buf: [4096]u8 align(8) = undefined;
    var cut: u32 = 0;
    while (cut < size) : (cut += 4) {
        std.mem.writeInt(u32, bad[36..40], cut, .big);
        try testing.expectError(error.BadTree, edit(bad, test_edits, &buf));
    }
}

test "each buffer shorter than the new tree gives NoRoom" {
    const src = try sample(.{ .chosen = true });
    defer testing.allocator.free(src);
    var buf: [4096]u8 align(8) = undefined;
    const len = (try edit(src, test_edits, &buf)).len;
    try testing.expect(len <= src.len + growth_max + test_edits.bootargs.?.len + 1);
    for (0..len) |short| {
        try testing.expectError(error.NoRoom, edit(src, test_edits, buf[0..short]));
    }
}

test "a stale initrd range in chosen is dropped when no initrd is set" {
    var buf: [4096]u8 align(8) = undefined;
    const rd = try edited(.{ .chosen = true, .old_initrd = true }, .{ .bootargs = "console=hvc0" }, &buf);
    try testing.expectError(error.NotFound, rd.find(&.{ "", "chosen", "linux,initrd-start" }));
    try testing.expectError(error.NotFound, rd.find(&.{ "", "chosen", "linux,initrd-end" }));
    try testing.expectEqualStrings("console=hvc0\x00", try rd.find(&.{ "", "chosen", "bootargs" }));
    try testing.expectEqualStrings("/soc/serial\x00", try rd.find(&.{ "", "chosen", "stdout-path" }));
}

test "an existing initrd range in chosen is replaced without a duplicate" {
    var buf: [4096]u8 align(8) = undefined;
    const rd = try edited(.{ .chosen = true, .old_initrd = true }, test_edits, &buf);
    try testing.expectEqual(@as(u64, 0xa000_0000), try rd.findAs(u64, &.{ "", "chosen", "linux,initrd-start" }));
    try testing.expectEqual(@as(u64, 0xa000_000c), try rd.findAs(u64, &.{ "", "chosen", "linux,initrd-end" }));
    var count: usize = 0;
    var in_chosen = false;
    var it = rd.nodeIterator();
    while (try it.next()) |node| {
        switch (node) {
            .begin => |b| if (b.depth == 1) {
                in_chosen = std.mem.eql(u8, b.name, "chosen");
            },
            .prop => |p| if (in_chosen and p.depth == 2 and std.mem.startsWith(u8, p.name, "linux,initrd")) {
                count += 1;
            },
            .end => {},
        }
    }
    try testing.expectEqual(@as(usize, 2), count);
}

test "a string table that does not end with a NUL gives BadTree" {
    const src = try sample(.{ .chosen = true });
    defer testing.allocator.free(src);
    const bad = try testing.allocator.dupe(u8, src);
    defer testing.allocator.free(bad);
    const off = std.mem.readInt(u32, src[12..16], .big);
    const size = std.mem.readInt(u32, src[32..36], .big);
    bad[off + size - 1] = 'x';
    var buf: [4096]u8 align(8) = undefined;
    try testing.expectError(error.BadTree, edit(bad, test_edits, &buf));
}

test "a disabled node gets status disabled" {
    const src = try sample(.{});
    defer testing.allocator.free(src);
    var dst: [4096]u8 align(8) = undefined;
    const out = try edit(src, .{ .disable = &.{"/cpus"} }, &dst);
    const rd = try dtree.Reader.initBuffer(out);
    try testing.expectEqualStrings("disabled\x00", try rd.find(&.{ "", "cpus", "status" }));
    try testing.expectEqual(@as(u32, 1), try rd.findAs(u32, &.{ "", "cpus", "#address-cells" }));
}

test "a status that the node has is replaced" {
    var b = dtree.Builder.init(testing.allocator);
    defer b.deinit();
    try b.beginNode("");
    try b.beginNode("soc");
    try b.beginNode("intc@24000000");
    try b.propString("status", "okay");
    try b.propString("compatible", "riscv,imsics");
    try b.beginNode("child");
    try b.endNode();
    try b.endNode();
    try b.endNode();
    try b.endNode();
    const src = try b.finish();
    defer testing.allocator.free(src);
    var dst: [4096]u8 align(8) = undefined;
    const out = try edit(src, .{ .disable = &.{"/soc/intc@24000000"} }, &dst);
    const rd = try dtree.Reader.initBuffer(out);
    try testing.expectEqualStrings("disabled\x00", try rd.find(&.{ "", "soc", "intc@24000000", "status" }));
    var count: usize = 0;
    var it = rd.nodeIterator();
    while (try it.next()) |node| switch (node) {
        .prop => |p| if (std.mem.eql(u8, p.name, "status")) {
            count += 1;
        },
        else => {},
    };
    try testing.expectEqual(@as(usize, 1), count);
}

test "a disable path that the tree does not have changes nothing" {
    const src = try sample(.{});
    defer testing.allocator.free(src);
    var dst: [4096]u8 align(8) = undefined;
    const out = try edit(src, .{ .disable = &.{"/soc/none@0"} }, &dst);
    var plain: [4096]u8 align(8) = undefined;
    const want = try edit(src, .{}, &plain);
    try testing.expectEqualSlices(u8, want, out);
}

test "disable works with the chosen and reserve edits" {
    const src = try sample(.{ .chosen = true });
    defer testing.allocator.free(src);
    var dst: [4096]u8 align(8) = undefined;
    var e = test_edits;
    e.disable = &.{"/cpus"};
    const out = try edit(src, e, &dst);
    const rd = try dtree.Reader.initBuffer(out);
    try testing.expectEqualStrings("disabled\x00", try rd.find(&.{ "", "cpus", "status" }));
    try testing.expectEqualStrings("console=hvc0\x00", try rd.find(&.{ "", "chosen", "bootargs" }));
    try testing.expect(out.len <= src.len + growth_max + test_edits.bootargs.?.len + 1);
}

test "more than disable_max paths gives NoRoom" {
    const src = try sample(.{});
    defer testing.allocator.free(src);
    var dst: [4096]u8 align(8) = undefined;
    var paths: [disable_max + 1][]const u8 = undefined;
    @memset(&paths, "/cpus");
    try testing.expectError(error.NoRoom, edit(src, .{ .disable = &paths }, &dst));
}
