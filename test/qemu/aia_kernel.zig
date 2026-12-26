//! A test kernel in the Linux riscv Image format for an AIA machine. It reads
//! the status of the interrupt controllers in its tree, sends an MSI from the
//! S-level APLIC and reads it from the S-level IMSIC file.

const std = @import("std");
const dtree = @import("dtree");

pub const panic = std.debug.FullPanic(panicStop);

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

const controllers = [_][]const u8{
    "interrupt-controller@24000000",
    "interrupt-controller@c000000",
    "interrupt-controller@28000000",
    "interrupt-controller@d000000",
};

const s_aplic: usize = 0xd000000;
const eiid = 5;

const Ret = struct { err: usize, val: usize };

fn ecall(eid: usize, fid: usize, a0: usize, a1: usize, a2: usize) Ret {
    var err: usize = undefined;
    var val: usize = undefined;
    asm volatile ("ecall"
        : [err] "={x10}" (err),
          [val] "={x11}" (val),
        : [a0] "{x10}" (a0),
          [a1] "{x11}" (a1),
          [a2] "{x12}" (a2),
          [fid] "{x16}" (fid),
          [eid] "{x17}" (eid),
        : .{ .memory = true });
    return .{ .err = err, .val = val };
}

export fn kmain(hartid: usize, fdt: usize) callconv(.c) noreturn {
    statuses(fdt);
    msi(hartid);
    write("aia: done\n");
    shutdown();
}

fn statuses(fdt: usize) void {
    const head: *const [8]u8 = @ptrFromInt(fdt);
    if (std.mem.readInt(u32, head[0..4], .big) != 0xd00dfeed) return write("aia: a1 is not a device tree\n");
    const size = std.mem.readInt(u32, head[4..8], .big);
    const tree = dtree.Reader.initBuffer(@as([*]const u8, @ptrFromInt(fdt))[0..size]) catch
        return write("aia: the device tree does not parse\n");
    for (controllers) |name| {
        const status = tree.find(&.{ "", "soc", name, "status" }) catch "okay";
        print("aia: {s} status {s}\n", .{ name, std.mem.sliceTo(status, 0) });
    }
}

fn msi(hartid: usize) void {
    csrw("0x150", 0x70);
    csrw("0x151", 1);
    csrw("0x150", 0x72);
    csrw("0x151", 0);
    csrw("0x150", 0xc0);
    csrw("0x151", 1 << eiid);

    mmio(0x0000, 1 << 8 | 1 << 2);
    mmio(0x0004, 4);
    mmio(0x3004, @intCast(hartid << 18 | eiid));
    mmio(0x1edc, 1);
    mmio(0x1cdc, 1);

    var topei: usize = 0;
    var n: usize = 0;
    while (topei == 0 and n < 1_000_000) : (n += 1) topei = csrr("0x15c");
    print("aia: stopei {x}\n", .{topei});
}

inline fn csrw(comptime n: []const u8, v: usize) void {
    asm volatile ("csrw " ++ n ++ ", %[v]"
        :
        : [v] "r" (v),
        : .{ .memory = true });
}

inline fn csrr(comptime n: []const u8) usize {
    return asm volatile ("csrr %[v], " ++ n
        : [v] "=r" (-> usize),
        :
        : .{ .memory = true });
}

fn mmio(off: usize, value: u32) void {
    @as(*volatile u32, @ptrFromInt(s_aplic + off)).* = value;
}

fn write(text: []const u8) void {
    _ = ecall(sbi_dbcn, 0, text.len, @intFromPtr(text.ptr), 0);
}

fn print(comptime fmt: []const u8, args: anytype) void {
    var buf: [128]u8 = undefined;
    write(std.fmt.bufPrint(&buf, fmt, args) catch "aia: a line is too long\n");
}

fn shutdown() noreturn {
    _ = ecall(sbi_srst, 0, 0, 0, 0);
    while (true) asm volatile ("wfi");
}

fn panicStop(msg: []const u8, _: ?usize) noreturn {
    write("aia: panic: ");
    write(msg);
    write("\n");
    shutdown();
}
