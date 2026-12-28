//! A test kernel in the Linux riscv Image format for the SBI CPPC extension.
//! It probes the extension, reads and writes its registers, and writes the
//! results through the SBI debug console.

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
        \\.option pop
    );
}

const sbi_base: usize = 0x10;
const sbi_dbcn: usize = 0x4442434e;
const sbi_srst: usize = 0x53525354;
const sbi_cppc: usize = 0x43505043;

const probe_fid = 0;
const read_fid = 1;
const write_fid = 3;

const Ret = struct { err: isize, val: usize };

fn ecall(eid: usize, fid: usize, a0: usize, a1: usize) Ret {
    var err: usize = undefined;
    var val: usize = undefined;
    asm volatile ("ecall"
        : [err] "={x10}" (err),
          [val] "={x11}" (val),
        : [a0] "{x10}" (a0),
          [a1] "{x11}" (a1),
          [fid] "{x16}" (fid),
          [eid] "{x17}" (eid),
        : .{ .memory = true });
    return .{ .err = @bitCast(err), .val = val };
}

export fn kmain(hartid: usize, fdt: usize) callconv(.c) noreturn {
    _ = hartid;
    _ = fdt;
    print("cppc: probe {d}\n", .{ecall(sbi_base, 3, sbi_cppc, 0).val});
    for ([_]usize{ 0x00, 0x01, 0x02, 0x03, 0x05, 0x12, 0x13, 0x14 }) |reg| {
        const r = ecall(sbi_cppc, read_fid, reg, 0);
        print("cppc: reg {x} err {d} val {d}\n", .{ reg, r.err, r.val });
    }
    print("cppc: width {d} {d} {d}\n", .{
        ecall(sbi_cppc, probe_fid, 0x0c, 0).val,
        ecall(sbi_cppc, probe_fid, 0x00, 0).val,
        ecall(sbi_cppc, probe_fid, 0x04, 0).val,
    });
    const cycle0 = ecall(sbi_cppc, read_fid, 0x0c, 0).val;
    const time0 = ecall(sbi_cppc, read_fid, 0x0b, 0).val;
    for (0..100_000) |_| asm volatile ("nop");
    const cycle1 = ecall(sbi_cppc, read_fid, 0x0c, 0).val;
    const time1 = ecall(sbi_cppc, read_fid, 0x0b, 0).val;
    print("cppc: counters move {d} {d}\n", .{ @intFromBool(cycle1 > cycle0), @intFromBool(time1 > time0) });
    print("cppc: write desired err {d}\n", .{ecall(sbi_cppc, write_fid, 0x05, 1).err});
    print("cppc: write highest err {d}\n", .{ecall(sbi_cppc, write_fid, 0x00, 1).err});
    print("cppc: read 4 err {d}\n", .{ecall(sbi_cppc, read_fid, 0x04, 0).err});
    print("cppc: read 15 err {d}\n", .{ecall(sbi_cppc, read_fid, 0x15, 0).err});
    writeText("cppc: done\n");
    shutdown();
}

fn writeText(text: []const u8) void {
    _ = ecall(sbi_dbcn, 0, text.len, @intFromPtr(text.ptr));
}

fn print(comptime fmt: []const u8, args: anytype) void {
    var buf: [128]u8 = undefined;
    writeText(std.fmt.bufPrint(&buf, fmt, args) catch "cppc: a line is too long\n");
}

fn shutdown() noreturn {
    _ = ecall(sbi_srst, 0, 0, 0);
    while (true) asm volatile ("wfi");
}

fn panicStop(msg: []const u8, _: ?usize) noreturn {
    writeText("cppc: panic: ");
    writeText(msg);
    writeText("\n");
    shutdown();
}
