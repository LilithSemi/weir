//! A test kernel in the Linux riscv Image format for two harts. Hart 0 starts,
//! suspends and stops hart 1 through SBI HSM, then both harts send remote fences
//! to each other. The results go out through the SBI debug console.

const std = @import("std");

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
        \\.globl second_entry
        \\second_entry:
        \\  la sp, second_stack
        \\  li t0, 0x4000
        \\  add sp, sp, t0
        \\  tail second
        \\.option pop
    );
}

extern fn second_entry() void;
export var second_stack: [0x4000]u8 align(16) = undefined;

const sbi_dbcn: usize = 0x4442434e;
const sbi_srst: usize = 0x53525354;
const sbi_hsm: usize = 0x48534d;
const sbi_ipi: usize = 0x735049;
const sbi_rfence: usize = 0x52464e43;

const stopped: usize = 1;
const suspended: usize = 4;
const non_retentive: usize = 0x8000_0000;
const sie_ssie: usize = 1 << 1;
const sip_ssip: usize = 1 << 1;

const crossing_fences = 20_000;

// Hart 1 writes its progress here. Hart 0 waits on it.
var step: u32 = 0;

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
    _ = fdt;
    print("smp: hart {d} boots, hart 1 status {d}\n", .{ hartid, status(1) });

    var r = ecall(sbi_hsm, 0, 1, @intFromPtr(&second_entry), 0x5157);
    waitStep(1);
    print("smp: hart_start err {d}\n", .{r.err});
    waitStatus(suspended);
    write("smp: hart 1 suspended\n");
    _ = ecall(sbi_ipi, 0, 1 << 1, 0, 0);
    waitStep(2);
    waitStatus(stopped);
    write("smp: hart 1 stopped\n");

    r = ecall(sbi_rfence, 0, 1 << 1, 0, 0);
    print("smp: remote fence.i err {d}\n", .{r.err});

    r = ecall(sbi_hsm, 0, 1, @intFromPtr(&second_entry), 2);
    waitStatus(suspended);
    print("smp: hart_start again err {d}\n", .{r.err});
    _ = ecall(sbi_ipi, 0, 1 << 1, 0, 0);
    waitStep(4);
    waitStatus(stopped);

    // Both harts send remote fences to each other at the same time.
    _ = ecall(sbi_hsm, 0, 1, @intFromPtr(&second_entry), 5);
    waitStep(5);
    for (0..crossing_fences) |_| _ = ecall(sbi_rfence, 0, 1 << 1, 0, 0);
    waitStep(6);
    write("smp: crossing fences done\n");
    waitStatus(stopped);
    write("smp: done\n");
    shutdown();
}

/// Hart 1. The first start does a retentive suspend. The second start does a
/// non-retentive suspend, which comes back here with a1 = 3.
export fn second(hartid: usize, opaque_arg: usize) callconv(.c) noreturn {
    const satp = asm volatile ("csrr %[v], satp"
        : [v] "=r" (-> usize),
    );
    print("smp: hart {d} a1 {x} satp {x}\n", .{ hartid, opaque_arg, satp });
    asm volatile ("csrs sie, %[v]"
        :
        : [v] "r" (sie_ssie),
    );
    switch (opaque_arg) {
        0x5157 => {
            @atomicStore(u32, &step, 1, .release);
            const r = ecall(sbi_hsm, 3, 0, 0, 0);
            clearSsip();
            print("smp: retentive suspend err {d}\n", .{r.err});
            @atomicStore(u32, &step, 2, .release);
        },
        2 => {
            _ = ecall(sbi_hsm, 3, non_retentive, @intFromPtr(&second_entry), 3);
            write("smp: non-retentive suspend returned\n");
        },
        3 => {
            clearSsip();
            write("smp: resumed at the entry\n");
            @atomicStore(u32, &step, 4, .release);
        },
        5 => {
            @atomicStore(u32, &step, 5, .release);
            for (0..crossing_fences) |_| _ = ecall(sbi_rfence, 0, 1 << 0, 0, 0);
            @atomicStore(u32, &step, 6, .release);
        },
        else => write("smp: bad a1\n"),
    }
    _ = ecall(sbi_hsm, 1, 0, 0, 0);
    write("smp: hart_stop returned\n");
    while (true) asm volatile ("wfi");
}

fn clearSsip() void {
    asm volatile ("csrc sip, %[v]"
        :
        : [v] "r" (sip_ssip),
    );
}

fn status(hart: usize) usize {
    return ecall(sbi_hsm, 2, hart, 0, 0).val;
}

const spin_max = 200_000_000;

fn waitStep(want: u32) void {
    var n: usize = 0;
    while (@atomicLoad(u32, &step, .acquire) != want) : (n += 1) {
        if (n == spin_max) {
            print("smp: hart 1 did not reach step {d}\n", .{want});
            shutdown();
        }
    }
}

fn waitStatus(want: usize) void {
    var n: usize = 0;
    while (status(1) != want) : (n += 1) {
        if (n == spin_max) {
            print("smp: hart 1 status is not {d}\n", .{want});
            shutdown();
        }
    }
}

fn write(text: []const u8) void {
    _ = ecall(sbi_dbcn, 0, text.len, @intFromPtr(text.ptr), 0);
}

fn print(comptime fmt: []const u8, args: anytype) void {
    var buf: [128]u8 = undefined;
    write(std.fmt.bufPrint(&buf, fmt, args) catch "smp: a line is too long\n");
}

fn shutdown() noreturn {
    _ = ecall(sbi_srst, 0, 0, 0, 0);
    while (true) asm volatile ("wfi");
}

fn panicStop(msg: []const u8, _: ?usize) noreturn {
    write("smp: panic: ");
    write(msg);
    write("\n");
    shutdown();
}
