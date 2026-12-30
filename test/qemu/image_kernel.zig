//! A test kernel in the Linux riscv Image format. It checks the S-mode state
//! and the device tree that Weir gives it, writes the results through the SBI
//! debug console and shuts down through SBI SRST.

const std = @import("std");
const dtree = @import("dtree");

pub const panic = std.debug.FullPanic(panicStop);

extern const __image_start: u8;
extern const __image_end: u8;

// The 64 byte Image header. code0 jumps over it to the entry.
comptime {
    asm (
        \\.section .head, "ax"
        \\.option push
        \\.option norvc
        \\.globl _start
        \\_start:
        \\  j kernel_entry
        \\  .word 0
        \\  .dword 0
        \\  .dword __image_size
        \\  .dword 0
        \\  .word 2
        \\  .word 0
        \\  .dword 0
        \\  .byte 0x52, 0x49, 0x53, 0x43, 0x56, 0, 0, 0
        \\  .byte 0x52, 0x53, 0x43, 0x05
        \\  .word 0
        \\kernel_entry:
        \\  la sp, __image_stack_top
        \\  tail kmain
        \\.option pop
    );
}

const sbi_dbcn: usize = 0x4442434e;
const sbi_srst: usize = 0x53525354;
// The firmware window of the large layout on QEMU virt.
const firmware_base: u64 = 0x8000_0000;
const firmware_size: u64 = 0x200_0000;

export fn kmain(hartid: usize, fdt: usize) callconv(.c) noreturn {
    check(hartid, fdt);
    write("image: done\n");
    shutdown();
}

fn check(hartid: usize, fdt: usize) void {
    const satp = asm volatile ("csrr %[v], satp"
        : [v] "=r" (-> usize),
    );
    const sstatus = asm volatile ("csrr %[v], sstatus"
        : [v] "=r" (-> usize),
    );
    print("image: a0 {d} satp {x} sie {d}\n", .{ hartid, satp, (sstatus >> 1) & 1 });

    const head: *const [8]u8 = @ptrFromInt(fdt);
    if (std.mem.readInt(u32, head[0..4], .big) != 0xd00dfeed) return write("image: a1 is not a device tree\n");
    const size = std.mem.readInt(u32, head[4..8], .big);
    const tree = dtree.Reader.initBuffer(@as([*]const u8, @ptrFromInt(fdt))[0..size]) catch
        return write("image: the device tree does not parse\n");

    const bootargs = tree.find(&.{ "", "chosen", "bootargs" }) catch return write("image: no bootargs\n");
    print("image: bootargs {s}\n", .{std.mem.sliceTo(bootargs, 0)});
    checkInitrd(&tree);

    const own = @intFromPtr(&__image_start);
    report(&tree, "image", own, @intFromPtr(&__image_end) - own, false);
    report(&tree, "fdt", fdt, size, false);
    report(&tree, "firmware", firmware_base, firmware_size, true);
    print("image: reserved framebuffer {s}\n", .{if (framebufferReserved(&tree)) "ok" else "missing"});
}

fn checkInitrd(tree: *const dtree.Reader) void {
    const s = tree.findAs(u64, &.{ "", "chosen", "linux,initrd-start" }) catch return write("image: initrd bad, no start\n");
    const e = tree.findAs(u64, &.{ "", "chosen", "linux,initrd-end" }) catch return write("image: initrd bad, no end\n");
    if (e < s) return write("image: initrd bad, the end is before the start\n");
    const bytes = @as([*]const u8, @ptrFromInt(s))[0..@intCast(e - s)];
    if (!std.mem.eql(u8, bytes, "weir-initrd\n")) return write("image: initrd bad, the bytes are wrong\n");
    if (!reserved(tree, s, e - s, false)) return write("image: initrd bad, not in /reserved-memory\n");
    write("image: initrd ok\n");
}

fn report(tree: *const dtree.Reader, what: []const u8, base: u64, size: u64, no_map: bool) void {
    print("image: reserved {s} {s}\n", .{ what, if (reserved(tree, base, size, no_map)) "ok" else "missing" });
}

/// The cell counts of /reserved-memory. A missing count comes from the root.
const Cells = struct {
    root_address: u32 = 2,
    root_size: u32 = 1,
    own_address: ?u32 = null,
    own_size: ?u32 = null,

    fn read(c: *Cells, p: dtree.Reader.Node.Prop) void {
        if (p.value.len != 4) return;
        const value = std.mem.readInt(u32, p.value[0..4], .big);
        if (p.depth == 1 and std.mem.eql(u8, p.name, "#address-cells")) c.root_address = value;
        if (p.depth == 1 and std.mem.eql(u8, p.name, "#size-cells")) c.root_size = value;
        if (p.depth == 2 and std.mem.eql(u8, p.name, "#address-cells")) c.own_address = value;
        if (p.depth == 2 and std.mem.eql(u8, p.name, "#size-cells")) c.own_size = value;
    }

    /// The base and the size of a `reg` of one entry, or null when it has another length.
    fn decode(c: Cells, reg: []const u8) ?struct { base: u64, size: u64 } {
        const a = c.own_address orelse c.root_address;
        const s = c.own_size orelse c.root_size;
        if (a < 1 or a > 2 or s < 1 or s > 2 or reg.len != (a + s) * 4) return null;
        return .{ .base = number(reg[0 .. a * 4]), .size = number(reg[a * 4 ..]) };
    }

    fn number(bytes: []const u8) u64 {
        var v: u64 = 0;
        for (bytes) |b| v = (v << 8) | b;
        return v;
    }
};

/// True when a /reserved-memory child covers [base, base + size) and has
/// `no-map` exactly when `want_no_map` is true. The `reg` uses the cell
/// counts of /reserved-memory, or of the root when it has none.
fn reserved(tree: *const dtree.Reader, base: u64, size: u64, want_no_map: bool) bool {
    var it = tree.nodeIterator();
    var cells: Cells = .{};
    var in_reserved = false;
    var reg: ?[]const u8 = null;
    var no_map = false;
    while (it.next() catch return false) |node| {
        switch (node) {
            .begin => |b| {
                if (b.depth == 1) in_reserved = std.mem.eql(u8, b.name, "reserved-memory");
                if (b.depth == 2) {
                    reg = null;
                    no_map = false;
                }
            },
            .prop => |p| {
                if (p.depth == 1 or (in_reserved and p.depth == 2)) cells.read(p);
                if (in_reserved and p.depth == 3) {
                    if (std.mem.eql(u8, p.name, "reg")) reg = p.value;
                    if (std.mem.eql(u8, p.name, "no-map")) no_map = true;
                }
            },
            .end => |e| if (in_reserved and e.depth == 2 and no_map == want_no_map) {
                const r = cells.decode(reg orelse continue) orelse continue;
                if (r.base <= base and base + size <= r.base + r.size) return true;
            },
        }
    }
    return false;
}

/// True when a /reserved-memory child named `framebuffer@...` has `no-map`
/// and holds at least the 1280x800 framebuffer of the QEMU virtio-gpu.
fn framebufferReserved(tree: *const dtree.Reader) bool {
    var it = tree.nodeIterator();
    var cells: Cells = .{};
    var in_reserved = false;
    var is_framebuffer = false;
    var reg: ?[]const u8 = null;
    var no_map = false;
    while (it.next() catch return false) |node| {
        switch (node) {
            .begin => |b| {
                if (b.depth == 1) in_reserved = std.mem.eql(u8, b.name, "reserved-memory");
                if (b.depth == 2) {
                    is_framebuffer = std.mem.startsWith(u8, b.name, "framebuffer@");
                    reg = null;
                    no_map = false;
                }
            },
            .prop => |p| {
                if (p.depth == 1 or (in_reserved and p.depth == 2)) cells.read(p);
                if (in_reserved and p.depth == 3) {
                    if (std.mem.eql(u8, p.name, "reg")) reg = p.value;
                    if (std.mem.eql(u8, p.name, "no-map")) no_map = true;
                }
            },
            .end => |e| if (in_reserved and e.depth == 2 and is_framebuffer and no_map) {
                const r = cells.decode(reg orelse continue) orelse continue;
                if (r.size >= 1280 * 800 * 4) return true;
            },
        }
    }
    return false;
}

fn write(text: []const u8) void {
    var value: usize = undefined;
    _ = asm volatile ("ecall"
        : [err] "={x10}" (-> usize),
          [value] "={x11}" (value),
        : [len] "{x10}" (text.len),
          [lo] "{x11}" (@intFromPtr(text.ptr)),
          [hi] "{x12}" (@as(usize, 0)),
          [fid] "{x16}" (@as(usize, 0)),
          [eid] "{x17}" (sbi_dbcn),
        : .{ .memory = true });
}

fn print(comptime fmt: []const u8, args: anytype) void {
    var buf: [256]u8 = undefined;
    write(std.fmt.bufPrint(&buf, fmt, args) catch "image: a line is too long\n");
}

fn shutdown() noreturn {
    asm volatile ("ecall"
        :
        : [kind] "{x10}" (@as(usize, 0)),
          [reason] "{x11}" (@as(usize, 0)),
          [fid] "{x16}" (@as(usize, 0)),
          [eid] "{x17}" (sbi_srst),
        : .{ .memory = true });
    while (true) asm volatile ("wfi");
}

fn panicStop(msg: []const u8, _: ?usize) noreturn {
    write("image: panic: ");
    write(msg);
    write("\n");
    shutdown();
}
