//! MMIO access that recovers from an access fault. The M-mode trap handler
//! moves a fault at a stub access to the shared fail path, which returns 0.
//! A fault in an M-mode trap handler stays on the stack of that handler, so a
//! handler can use it too.

const builtin = @import("builtin");

comptime {
    if (builtin.cpu.arch == .riscv64) asm (
        \\.pushsection .text.weir_guard, "ax", @progbits
        \\.balign 4
        \\.globl weir_guard_fail
        \\.type weir_guard_fail, @function
        \\weir_guard_fail:
        \\  li a0, 0
        \\  ret
        \\.size weir_guard_fail, . - weir_guard_fail
        \\
    ++ stub("read8", "lbu t0, 0(a0)\n  sb t0, 0(a1)") ++
        stub("read16", "lhu t0, 0(a0)\n  sh t0, 0(a1)") ++
        stub("read32", "lwu t0, 0(a0)\n  sw t0, 0(a1)") ++
        stub("read64", "ld t0, 0(a0)\n  sd t0, 0(a1)") ++
        stub("write8", "sb a1, 0(a0)") ++
        stub("write16", "sh a1, 0(a0)") ++
        stub("write32", "sw a1, 0(a0)") ++
        stub("write64", "sd a1, 0(a0)") ++
        \\.popsection
    );
}

// The access is the first instruction at `weir_guard_<name>_at`.
fn stub(comptime name: []const u8, comptime body: []const u8) []const u8 {
    const label = "weir_guard_" ++ name;
    return ".globl " ++ label ++ "\n.type " ++ label ++ ", @function\n" ++ label ++ ":\n" ++
        ".globl " ++ label ++ "_at\n" ++ label ++ "_at:\n  " ++ body ++ "\n  li a0, 1\n  ret\n" ++
        ".size " ++ label ++ ", . - " ++ label ++ "\n";
}

extern fn weir_guard_read8(addr: usize, out: *u8) callconv(.c) usize;
extern fn weir_guard_read16(addr: usize, out: *u16) callconv(.c) usize;
extern fn weir_guard_read32(addr: usize, out: *u32) callconv(.c) usize;
extern fn weir_guard_read64(addr: usize, out: *u64) callconv(.c) usize;
extern fn weir_guard_write8(addr: usize, value: u8) callconv(.c) usize;
extern fn weir_guard_write16(addr: usize, value: u16) callconv(.c) usize;
extern fn weir_guard_write32(addr: usize, value: u32) callconv(.c) usize;
extern fn weir_guard_write64(addr: usize, value: u64) callconv(.c) usize;

extern const weir_guard_fail: u8;
extern const weir_guard_read8_at: u8;
extern const weir_guard_read16_at: u8;
extern const weir_guard_read32_at: u8;
extern const weir_guard_read64_at: u8;
extern const weir_guard_write8_at: u8;
extern const weir_guard_write16_at: u8;
extern const weir_guard_write32_at: u8;
extern const weir_guard_write64_at: u8;

/// Reads `addr`. Gives null when the access faults.
pub fn read(comptime T: type, addr: usize) ?T {
    if (builtin.cpu.arch != .riscv64) @compileError("guarded mmio is firmware only");
    var value: T = 0;
    const done = switch (T) {
        u8 => weir_guard_read8(addr, &value),
        u16 => weir_guard_read16(addr, &value),
        u32 => weir_guard_read32(addr, &value),
        u64 => weir_guard_read64(addr, &value),
        else => @compileError("guarded mmio has no " ++ @typeName(T) ++ " access"),
    };
    return if (done == 0) null else value;
}

/// Writes `value` to `addr`. Gives false when the access faults.
pub fn write(comptime T: type, addr: usize, value: T) bool {
    if (builtin.cpu.arch != .riscv64) @compileError("guarded mmio is firmware only");
    const done = switch (T) {
        u8 => weir_guard_write8(addr, value),
        u16 => weir_guard_write16(addr, value),
        u32 => weir_guard_write32(addr, value),
        u64 => weir_guard_write64(addr, value),
        else => @compileError("guarded mmio has no " ++ @typeName(T) ++ " access"),
    };
    return done != 0;
}

/// The fail path for a fault at `pc`, when `pc` is a guarded access.
pub fn fixup(pc: usize) ?usize {
    const accesses = [_]*const u8{
        &weir_guard_read8_at,  &weir_guard_read16_at,  &weir_guard_read32_at,  &weir_guard_read64_at,
        &weir_guard_write8_at, &weir_guard_write16_at, &weir_guard_write32_at, &weir_guard_write64_at,
    };
    for (accesses) |at| {
        if (pc == @intFromPtr(at)) return @intFromPtr(&weir_guard_fail);
    }
    return null;
}
