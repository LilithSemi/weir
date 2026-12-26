//! The AIA interrupt controllers of a device tree: the IMSIC and APLIC nodes,
//! and the `msi-parent` of the PCI host. It takes the blob bytes, so the
//! firmware calls it at comptime and host tests call it at run time.

const std = @import("std");
const conduit = @import("conduit");

pub const max_nodes = 4;
pub const hidden_max = 2 * max_nodes;
pub const path_max = 96;
const max_depth = 32;
const max_delegations = 4;
const cause_s_external = 9;
const cause_m_external = 11;

pub const Error = error{
    BadTree,
    /// More AIA nodes, children or delegations than this parser holds.
    TooMany,
    /// An IMSIC whose `interrupts-extended` has both machine and supervisor causes.
    MixedLevels,
    /// More than one APLIC has `riscv,children`.
    TwoRoots,
    /// The `msi-parent` of the root APLIC is not a machine-level IMSIC.
    RootNotMachine,
    /// An IMSIC with `riscv,group-index-bits` other than 0. Weir supports one group.
    Groups,
};

pub const Level = enum { machine, supervisor };

pub const Path = struct {
    bytes: [path_max]u8 = undefined,
    len: usize = 0,

    pub fn slice(p: *const Path) []const u8 {
        return p.bytes[0..p.len];
    }
};

pub const Imsic = struct {
    path: Path,
    phandle: ?u32,
    base: u64,
    level: Level,
    hart_count: u32,
    hart_index_bits: ?u32,
    guest_index_bits: u32,

    /// `riscv,hart-index-bits`, or the bits that the hart count needs.
    pub fn hartIndexBits(m: *const Imsic) u32 {
        if (m.hart_index_bits) |bits| return bits;
        if (m.hart_count <= 1) return 0;
        return std.math.log2_int_ceil(u32, m.hart_count);
    }
};

pub const Delegation = struct { child: u32, first: u32, last: u32 };

pub const Aplic = struct {
    path: Path,
    phandle: ?u32,
    base: u64,
    msi_parent: ?u32,
    /// `interrupts-extended` has the machine external cause.
    machine_irq: bool,
    children: [max_nodes]u32,
    child_count: usize,
    delegations: [max_delegations]Delegation,
    delegation_count: usize,
    num_sources: u32,

    /// The position of `phandle` in `riscv,children`.
    pub fn childIndex(a: *const Aplic, phandle: u32) ?u32 {
        for (a.children[0..a.child_count], 0..) |c, i| {
            if (c == phandle) return @intCast(i);
        }
        return null;
    }
};

pub const Info = struct {
    imsics: [max_nodes]Imsic = undefined,
    imsic_count: usize = 0,
    aplics: [max_nodes]Aplic = undefined,
    aplic_count: usize = 0,
    pci_msi_parent: ?u32 = null,

    pub fn imsicByPhandle(info: *const Info, phandle: u32) ?*const Imsic {
        for (info.imsics[0..info.imsic_count]) |*m| {
            if (m.phandle == phandle) return m;
        }
        return null;
    }

    /// The APLIC with `riscv,children`, the root domain.
    pub fn root(info: *const Info) ?*const Aplic {
        for (info.aplics[0..info.aplic_count]) |*a| {
            if (a.child_count != 0) return a;
        }
        return null;
    }

    /// The first supervisor-level IMSIC.
    pub fn supervisorImsic(info: *const Info) ?*const Imsic {
        for (info.imsics[0..info.imsic_count]) |*m| {
            if (m.level == .supervisor) return m;
        }
        return null;
    }

    /// The nodes that the OS must not see: each machine-level IMSIC, and each
    /// APLIC that sends to one or that has a machine external interrupt.
    pub fn hidden(info: *const Info, out: *[hidden_max]Path) usize {
        var n: usize = 0;
        for (info.imsics[0..info.imsic_count]) |*m| {
            if (m.level != .machine) continue;
            out[n] = m.path;
            n += 1;
        }
        for (info.aplics[0..info.aplic_count]) |*a| {
            if (!info.sendsToMachine(a) and !a.machine_irq) continue;
            out[n] = a.path;
            n += 1;
        }
        return n;
    }

    fn sendsToMachine(info: *const Info, a: *const Aplic) bool {
        const parent = a.msi_parent orelse return false;
        const m = info.imsicByPhandle(parent) orelse return false;
        return m.level == .machine;
    }

    /// Null when the PCI host has no `msi-parent` or the tree has no IMSIC.
    /// Else true when the parent is a supervisor-level IMSIC.
    pub fn pciMsiOk(info: *const Info) ?bool {
        const parent = info.pci_msi_parent orelse return null;
        if (info.imsic_count == 0) return null;
        const m = info.imsicByPhandle(parent) orelse return false;
        return m.level == .supervisor;
    }
};

const Frame = struct {
    addr_cells: u32 = 2,
    size_cells: u32 = 1,
    path_len: usize = 0,
    path_long: bool = false,
    imsic: bool = false,
    aplic: bool = false,
    pci: bool = false,
    disabled: bool = false,
    phandle: []const u8 = &.{},
    reg: []const u8 = &.{},
    irqs: []const u8 = &.{},
    msi_parent: []const u8 = &.{},
    children: []const u8 = &.{},
    delegation: []const u8 = &.{},
    num_sources: []const u8 = &.{},
    hart_index_bits: []const u8 = &.{},
    group_index_bits: []const u8 = &.{},
    guest_index_bits: []const u8 = &.{},
};

pub fn parse(dtb: []const u8) Error!Info {
    var rd = conduit.dtree.Reader.initBuffer(dtb) catch return error.BadTree;
    var it = rd.nodeIterator();
    var info: Info = .{};
    var stack: [max_depth]Frame = @splat(.{});
    var path: Path = .{};
    var sp: usize = 0;
    while (it.next() catch return error.BadTree) |event| switch (event) {
        .begin => |b| {
            if (sp + 1 >= max_depth) return error.BadTree;
            const long = stack[sp].path_long;
            sp += 1;
            stack[sp] = .{ .path_len = path.len, .path_long = long };
            if (b.name.len != 0 and !long) {
                if (path.len + 1 + b.name.len > path_max) {
                    stack[sp].path_long = true;
                } else {
                    path.bytes[path.len] = '/';
                    @memcpy(path.bytes[path.len + 1 ..][0..b.name.len], b.name);
                    path.len += 1 + b.name.len;
                }
            }
        },
        .prop => |p| property(&stack[sp], p.name, p.value),
        .end => {
            const node = stack[sp];
            const parent = stack[sp - 1];
            if (!node.disabled) try collect(&info, node, parent, path);
            path.len = node.path_len;
            sp -= 1;
        },
    };
    try check(&info);
    return info;
}

fn property(f: *Frame, name: []const u8, value: []const u8) void {
    if (std.mem.eql(u8, name, "#address-cells")) f.addr_cells = cell(value) orelse f.addr_cells;
    if (std.mem.eql(u8, name, "#size-cells")) f.size_cells = cell(value) orelse f.size_cells;
    if (std.mem.eql(u8, name, "compatible")) {
        f.imsic = hasString(value, "riscv,imsics");
        f.aplic = hasString(value, "riscv,aplic");
        f.pci = hasString(value, "pci-host-ecam-generic");
    }
    if (std.mem.eql(u8, name, "status")) {
        const text = std.mem.sliceTo(value, 0);
        f.disabled = !(std.mem.eql(u8, text, "okay") or std.mem.eql(u8, text, "ok"));
    }
    if (std.mem.eql(u8, name, "phandle")) f.phandle = value;
    if (std.mem.eql(u8, name, "reg")) f.reg = value;
    if (std.mem.eql(u8, name, "interrupts-extended")) f.irqs = value;
    if (std.mem.eql(u8, name, "msi-parent")) f.msi_parent = value;
    if (std.mem.eql(u8, name, "riscv,children")) f.children = value;
    if (std.mem.eql(u8, name, "riscv,delegation")) f.delegation = value;
    if (std.mem.eql(u8, name, "riscv,num-sources")) f.num_sources = value;
    if (std.mem.eql(u8, name, "riscv,hart-index-bits")) f.hart_index_bits = value;
    if (std.mem.eql(u8, name, "riscv,group-index-bits")) f.group_index_bits = value;
    if (std.mem.eql(u8, name, "riscv,guest-index-bits")) f.guest_index_bits = value;
}

/// The first cell of `msi-parent`, which can have `#msi-cells` arguments after it.
fn msiParent(value: []const u8) ?u32 {
    if (value.len == 0 or value.len % 4 != 0) return null;
    return std.mem.readInt(u32, value[0..4], .big);
}

fn optional(value: []const u8) Error!?u32 {
    if (value.len == 0) return null;
    return try one(value);
}

fn collect(info: *Info, node: Frame, parent: Frame, path: Path) Error!void {
    if (node.pci and info.pci_msi_parent == null) info.pci_msi_parent = msiParent(node.msi_parent);
    if ((node.imsic or node.aplic) and node.path_long) return error.TooMany;
    if (node.imsic) {
        if (info.imsic_count == max_nodes) return error.TooMany;
        var machine = false;
        var supervisor = false;
        var pairs: u32 = 0;
        var i: usize = 0;
        while (i + 8 <= node.irqs.len) : (i += 8) {
            const cause = std.mem.readInt(u32, node.irqs[i + 4 ..][0..4], .big);
            if (cause == cause_m_external) machine = true;
            if (cause == cause_s_external) supervisor = true;
            pairs += 1;
        }
        if (machine == supervisor) return error.MixedLevels;
        if ((try optional(node.group_index_bits) orelse 0) != 0) return error.Groups;
        info.imsics[info.imsic_count] = .{
            .path = path,
            .phandle = try optional(node.phandle),
            .base = try base(node.reg, parent.addr_cells),
            .level = if (machine) .machine else .supervisor,
            .hart_count = pairs,
            .hart_index_bits = try optional(node.hart_index_bits),
            .guest_index_bits = try optional(node.guest_index_bits) orelse 0,
        };
        info.imsic_count += 1;
    }
    if (node.aplic) {
        if (info.aplic_count == max_nodes) return error.TooMany;
        var a: Aplic = .{
            .path = path,
            .phandle = try optional(node.phandle),
            .base = try base(node.reg, parent.addr_cells),
            .msi_parent = msiParent(node.msi_parent),
            .machine_irq = false,
            .children = undefined,
            .child_count = node.children.len / 4,
            .delegations = undefined,
            .delegation_count = node.delegation.len / 12,
            .num_sources = try optional(node.num_sources) orelse 0,
        };
        if (a.child_count > max_nodes or a.delegation_count > max_delegations) return error.TooMany;
        for (0..a.child_count) |c| a.children[c] = std.mem.readInt(u32, node.children[c * 4 ..][0..4], .big);
        for (0..a.delegation_count) |d| {
            const cells = node.delegation[d * 12 ..][0..12];
            a.delegations[d] = .{
                .child = std.mem.readInt(u32, cells[0..4], .big),
                .first = std.mem.readInt(u32, cells[4..8], .big),
                .last = std.mem.readInt(u32, cells[8..12], .big),
            };
        }
        var i: usize = 0;
        while (i + 8 <= node.irqs.len) : (i += 8) {
            if (std.mem.readInt(u32, node.irqs[i + 4 ..][0..4], .big) == cause_m_external) a.machine_irq = true;
        }
        info.aplics[info.aplic_count] = a;
        info.aplic_count += 1;
    }
}

fn check(info: *const Info) Error!void {
    var roots: usize = 0;
    for (info.aplics[0..info.aplic_count]) |*a| {
        if (a.child_count != 0) roots += 1;
    }
    if (roots > 1) return error.TwoRoots;
    const r = info.root() orelse return;
    const parent = r.msi_parent orelse return;
    const m = info.imsicByPhandle(parent) orelse return error.RootNotMachine;
    if (m.level != .machine) return error.RootNotMachine;
}

fn base(reg: []const u8, addr_cells: u32) Error!u64 {
    return switch (addr_cells) {
        1 => if (reg.len >= 4) std.mem.readInt(u32, reg[0..4], .big) else error.BadTree,
        2 => if (reg.len >= 8) std.mem.readInt(u64, reg[0..8], .big) else error.BadTree,
        else => error.BadTree,
    };
}

fn cell(value: []const u8) ?u32 {
    if (value.len != 4) return null;
    return std.mem.readInt(u32, value[0..4], .big);
}

fn one(value: []const u8) Error!u32 {
    if (value.len != 4) return error.BadTree;
    return std.mem.readInt(u32, value[0..4], .big);
}

fn hasString(list: []const u8, want: []const u8) bool {
    var it = std.mem.splitScalar(u8, list, 0);
    while (it.next()) |s| if (std.mem.eql(u8, s, want)) return true;
    return false;
}

const testing = std.testing;

const Shape = struct {
    root_parent: u32 = 5,
    pci_parent: u32 = 6,
    m_disabled: bool = false,
    s_disabled: bool = false,
    m_hart_bits: ?u32 = null,
    m_group_bits: ?u32 = null,
};

// The layout of QEMU virt with aia=aplic-imsic and two harts. The cpu
// interrupt controllers are phandles 2 and 4. The M IMSIC is 5, the S IMSIC
// is 6, the root APLIC is 7 and the S APLIC is 8.
fn aiaTree(shape: Shape) ![]u8 {
    var b = conduit.dtree.Builder.init(testing.allocator);
    defer b.deinit();
    try b.beginNode("");
    try b.propU32("#address-cells", 2);
    try b.propU32("#size-cells", 2);
    try b.beginNode("soc");
    try b.propU32("#address-cells", 2);
    try b.propU32("#size-cells", 2);
    try b.beginNode("interrupt-controller@d000000");
    try b.propU32("phandle", 8);
    try b.propU32("riscv,num-sources", 0x60);
    try b.propCells("reg", &.{ 0, 0xd000000, 0, 0x8000 });
    try b.propU32("msi-parent", 6);
    try b.propString("compatible", "riscv,aplic");
    try b.endNode();
    try b.beginNode("interrupt-controller@c000000");
    try b.propU32("phandle", 7);
    try b.propCells("riscv,delegation", &.{ 8, 1, 0x60 });
    try b.propCells("riscv,children", &.{8});
    try b.propU32("riscv,num-sources", 0x60);
    try b.propCells("reg", &.{ 0, 0xc000000, 0, 0x8000 });
    try b.propU32("msi-parent", shape.root_parent);
    try b.propString("compatible", "riscv,aplic");
    try b.endNode();
    try b.beginNode("interrupt-controller@28000000");
    try b.propU32("phandle", 6);
    try b.propCells("reg", &.{ 0, 0x28000000, 0, 0x2000 });
    if (shape.s_disabled) try b.propString("status", "disabled");
    try b.propCells("interrupts-extended", &.{ 4, 9, 2, 9 });
    try b.propString("compatible", "riscv,imsics");
    try b.endNode();
    try b.beginNode("interrupt-controller@24000000");
    try b.propU32("phandle", 5);
    try b.propCells("reg", &.{ 0, 0x24000000, 0, 0x2000 });
    try b.propCells("interrupts-extended", &.{ 4, 11, 2, 11 });
    if (shape.m_disabled) try b.propString("status", "disabled");
    if (shape.m_hart_bits) |bits| try b.propU32("riscv,hart-index-bits", bits);
    if (shape.m_group_bits) |bits| try b.propU32("riscv,group-index-bits", bits);
    try b.propString("compatible", "riscv,imsics");
    try b.endNode();
    try b.beginNode("pci@30000000");
    try b.propString("compatible", "pci-host-ecam-generic");
    try b.propU32("msi-parent", shape.pci_parent);
    try b.endNode();
    try b.endNode();
    try b.endNode();
    return b.finish();
}

test "the levels, the root and the delegation come from the tree" {
    const dtb = try aiaTree(.{});
    defer testing.allocator.free(dtb);
    const info = try parse(dtb);
    try testing.expectEqual(@as(usize, 2), info.imsic_count);
    try testing.expectEqual(@as(usize, 2), info.aplic_count);
    const m = info.imsicByPhandle(5).?;
    try testing.expectEqual(Level.machine, m.level);
    try testing.expectEqual(@as(u64, 0x24000000), m.base);
    try testing.expectEqual(@as(u32, 1), m.hartIndexBits());
    const s = info.supervisorImsic().?;
    try testing.expectEqual(@as(u64, 0x28000000), s.base);
    const r = info.root().?;
    try testing.expectEqual(@as(u64, 0xc000000), r.base);
    try testing.expectEqual(@as(u32, 0x60), r.num_sources);
    try testing.expectEqual(@as(usize, 1), r.delegation_count);
    try testing.expectEqual(@as(u32, 0), r.childIndex(r.delegations[0].child).?);
    try testing.expectEqual(@as(u32, 0x60), r.delegations[0].last);
    try testing.expectEqual(@as(?bool, true), info.pciMsiOk());
}

test "the hidden nodes are the machine IMSIC and the root APLIC" {
    const dtb = try aiaTree(.{});
    defer testing.allocator.free(dtb);
    const info = try parse(dtb);
    var out: [hidden_max]Path = undefined;
    const n = info.hidden(&out);
    try testing.expectEqual(@as(usize, 2), n);
    try testing.expectEqualStrings("/soc/interrupt-controller@24000000", out[0].slice());
    try testing.expectEqualStrings("/soc/interrupt-controller@c000000", out[1].slice());
}

test "a pci msi-parent at the machine IMSIC is not ok" {
    const dtb = try aiaTree(.{ .pci_parent = 5 });
    defer testing.allocator.free(dtb);
    const info = try parse(dtb);
    try testing.expectEqual(@as(?bool, false), info.pciMsiOk());
}

test "a root that sends to the supervisor IMSIC is an error" {
    const dtb = try aiaTree(.{ .root_parent = 6 });
    defer testing.allocator.free(dtb);
    try testing.expectError(error.RootNotMachine, parse(dtb));
}

test "an IMSIC with group index bits is an error" {
    const dtb = try aiaTree(.{ .m_group_bits = 1 });
    defer testing.allocator.free(dtb);
    try testing.expectError(error.Groups, parse(dtb));
}

test "an explicit hart index bits comes from the tree" {
    const dtb = try aiaTree(.{ .m_hart_bits = 2, .m_group_bits = 0 });
    defer testing.allocator.free(dtb);
    const info = try parse(dtb);
    try testing.expectEqual(@as(u32, 2), info.imsicByPhandle(5).?.hartIndexBits());
}

test "a disabled node is skipped" {
    const dtb = try aiaTree(.{ .m_disabled = true });
    defer testing.allocator.free(dtb);
    try testing.expectError(error.RootNotMachine, parse(dtb));
}

test "a disabled supervisor IMSIC is skipped" {
    const dtb = try aiaTree(.{ .s_disabled = true, .pci_parent = 5 });
    defer testing.allocator.free(dtb);
    const info = try parse(dtb);
    try testing.expectEqual(@as(usize, 1), info.imsic_count);
    try testing.expect(info.imsicByPhandle(6) == null);
}

test "odd properties on a node that is not AIA do not fail the parse" {
    var b = conduit.dtree.Builder.init(testing.allocator);
    defer b.deinit();
    try b.beginNode("");
    try b.beginNode("pci@1000");
    try b.propCells("msi-parent", &.{ 3, 1 });
    try b.propCells("phandle", &.{ 1, 2 });
    try b.propCells("#address-cells", &.{ 1, 2 });
    try b.propCells("riscv,num-sources", &.{ 1, 2 });
    try b.endNode();
    try b.endNode();
    const dtb = try b.finish();
    defer testing.allocator.free(dtb);
    const info = try parse(dtb);
    try testing.expectEqual(@as(usize, 0), info.imsic_count);
    try testing.expectEqual(@as(usize, 0), info.aplic_count);
}

test "a long path on a node that is not AIA does not fail the parse" {
    var b = conduit.dtree.Builder.init(testing.allocator);
    defer b.deinit();
    try b.beginNode("");
    const name: [60]u8 = @splat('n');
    try b.beginNode(&name);
    try b.beginNode(&name);
    try b.beginNode("child");
    try b.endNode();
    try b.endNode();
    try b.endNode();
    try b.endNode();
    const dtb = try b.finish();
    defer testing.allocator.free(dtb);
    const info = try parse(dtb);
    try testing.expectEqual(@as(usize, 0), info.imsic_count);
}

test "a tree with no AIA has no nodes" {
    var b = conduit.dtree.Builder.init(testing.allocator);
    defer b.deinit();
    try b.beginNode("");
    try b.beginNode("cpus");
    try b.endNode();
    try b.endNode();
    const dtb = try b.finish();
    defer testing.allocator.free(dtb);
    const info = try parse(dtb);
    try testing.expectEqual(@as(usize, 0), info.imsic_count);
    try testing.expect(info.root() == null);
    try testing.expect(info.pciMsiOk() == null);
}
