//! A test kernel in the Linux riscv Image format for the misaligned emulation.
//! It turns on Sv39 and does misaligned AMOs, which QEMU gives to Weir. A good
//! address must work, and a bad one must come back as a fault in S-mode.

const std = @import("std");

pub const panic = std.debug.FullPanic(panicStop);

// The 64 byte Image header. code0 jumps over it to the entry. The S-mode trap
// handler saves scause and stval and steps over the 4 byte AMO.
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
        \\.balign 4
        \\.globl strap
        \\strap:
        \\  addi sp, sp, -16
        \\  sd t0, 0(sp)
        \\  sd t1, 8(sp)
        \\  la t0, trap_cause
        \\  csrr t1, scause
        \\  sd t1, 0(t0)
        \\  csrr t1, stval
        \\  sd t1, 8(t0)
        \\  csrr t0, sepc
        \\  addi t0, t0, 4
        \\  csrw sepc, t0
        \\  ld t0, 0(sp)
        \\  ld t1, 8(sp)
        \\  addi sp, sp, 16
        \\  sret
        \\.option pop
    );
}

extern fn strap() void;

const sbi_dbcn: usize = 0x4442434e;
const sbi_srst: usize = 0x53525354;

// Written by strap: scause, then stval. Cause 0 means no trap.
export var trap_cause: [2]u64 = .{ 0, 0 };

// The root table of Sv39. VA 0x8000_0000 maps RAM at the same address. VA
// 0xc000_0000 maps 0x2_0000_0000, where QEMU virt has nothing.
var root: [512]u64 align(4096) = @splat(0);

var cell: [16]u8 align(8) = @splat(0);

fn gigapage(pa: u64) u64 {
    const v = 1 << 0;
    const r = 1 << 1;
    const w = 1 << 2;
    const x = 1 << 3;
    const a = 1 << 6;
    const d = 1 << 7;
    return ((pa >> 12) << 10) | v | r | w | x | a | d;
}

export fn kmain(hartid: usize, fdt: usize) callconv(.c) noreturn {
    _ = hartid;
    _ = fdt;
    root[2] = gigapage(0x8000_0000);
    root[3] = gigapage(0x2_0000_0000);
    asm volatile ("csrw stvec, %[v]"
        :
        : [v] "r" (@intFromPtr(&strap)),
    );
    const satp: usize = (8 << 60) | (@intFromPtr(&root) >> 12);
    asm volatile ("csrw satp, %[v]\n sfence.vma"
        :
        : [v] "r" (satp),
        : .{ .memory = true });

    @memset(&cell, 0);
    const good = @intFromPtr(&cell) + 2;
    const old = amoadd(good, 0x11223344);
    const again = amoadd(good, 1);
    print("fault: good amo old {x} new {x} cause {d}\n", .{ old, again, trap_cause[0] });

    check("non-canonical", 0x0254_3c23_fd84_3812);
    check("unmapped", 0x4000_0002);
    check("no device", 0xc000_0002);
    write("fault: done\n");
    shutdown();
}

fn check(what: []const u8, addr: usize) void {
    trap_cause = .{ 0, 0 };
    _ = amoadd(addr, 1);
    print("fault: {s} cause {d} stval {x}\n", .{ what, trap_cause[0], trap_cause[1] });
}

fn amoadd(addr: usize, value: u32) u32 {
    return asm volatile (".option push\n .option norvc\n amoadd.w %[old], %[value], (%[addr])\n .option pop"
        : [old] "=&r" (-> u32),
        : [value] "r" (value),
          [addr] "r" (addr),
        : .{ .memory = true });
}

fn write(text: []const u8) void {
    asm volatile ("ecall"
        :
        : [len] "{x10}" (text.len),
          [lo] "{x11}" (@intFromPtr(text.ptr)),
          [hi] "{x12}" (@as(usize, 0)),
          [fid] "{x16}" (@as(usize, 0)),
          [eid] "{x17}" (sbi_dbcn),
        : .{ .x10 = true, .x11 = true, .memory = true });
}

fn print(comptime fmt: []const u8, args: anytype) void {
    var buf: [128]u8 = undefined;
    write(std.fmt.bufPrint(&buf, fmt, args) catch "fault: a line is too long\n");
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
    write("fault: panic: ");
    write(msg);
    write("\n");
    shutdown();
}
