//! Calls the entry of an EFI image and keeps the callee-saved registers of
//! that call, so an image that calls Exit returns from the same call.
//! riscv64 only.

const builtin = @import("builtin");

pub const Context = extern struct { ra: usize, sp: usize, s: [12]usize };

comptime {
    if (@offsetOf(Context, "s") != 16 or @sizeOf(Context) != 112) @compileError("the asm offsets do not match Context");
}

// Global asm, not naked functions: Zig cannot call a naked function. The entry
// call is in the asm, so the call has one return for the compiler. An Exit
// comes back as the return of weir_image_ctx_call.
comptime {
    if (builtin.cpu.arch == .riscv64) asm (
        \\.pushsection .text.weir_image_ctx, "ax", @progbits
        \\.balign 4
        \\.globl weir_image_ctx_call
        \\.type weir_image_ctx_call, @function
        \\weir_image_ctx_call:
        \\  sd ra, 0(a0)
        \\  sd sp, 8(a0)
        \\  sd s0, 16(a0)
        \\  sd s1, 24(a0)
        \\  sd s2, 32(a0)
        \\  sd s3, 40(a0)
        \\  sd s4, 48(a0)
        \\  sd s5, 56(a0)
        \\  sd s6, 64(a0)
        \\  sd s7, 72(a0)
        \\  sd s8, 80(a0)
        \\  sd s9, 88(a0)
        \\  sd s10, 96(a0)
        \\  sd s11, 104(a0)
        \\  mv s0, a0
        \\  mv t0, a1
        \\  mv a0, a2
        \\  mv a1, a3
        \\  jalr t0
        \\  ld ra, 0(s0)
        \\  ld s0, 16(s0)
        \\  ret
        \\.size weir_image_ctx_call, . - weir_image_ctx_call
        \\.globl weir_image_ctx_restore
        \\.type weir_image_ctx_restore, @function
        \\weir_image_ctx_restore:
        \\  ld ra, 0(a0)
        \\  ld sp, 8(a0)
        \\  ld s0, 16(a0)
        \\  ld s1, 24(a0)
        \\  ld s2, 32(a0)
        \\  ld s3, 40(a0)
        \\  ld s4, 48(a0)
        \\  ld s5, 56(a0)
        \\  ld s6, 64(a0)
        \\  ld s7, 72(a0)
        \\  ld s8, 80(a0)
        \\  ld s9, 88(a0)
        \\  ld s10, 96(a0)
        \\  ld s11, 104(a0)
        \\  mv a0, a1
        \\  ret
        \\.size weir_image_ctx_restore, . - weir_image_ctx_restore
        \\.popsection
    );
}

extern fn weir_image_ctx_call(ctx: *Context, entry: usize, image: ?*anyopaque, system_table: *anyopaque) callconv(.c) usize;
extern fn weir_image_ctx_restore(ctx: *const Context, value: usize) callconv(.c) noreturn;

/// Stores ra, sp and s0 to s11 in `ctx`, then calls `entry` with `image` and
/// `system_table` and returns its status. A `restore` of `ctx` while the entry
/// runs returns from this call with its `value`.
pub fn call(ctx: *Context, entry: usize, image: ?*anyopaque, system_table: *anyopaque) usize {
    return weir_image_ctx_call(ctx, entry, image, system_table);
}

/// Returns `value` from the `call` that stored `ctx`. That call must still run.
pub fn restore(ctx: *const Context, value: usize) noreturn {
    weir_image_ctx_restore(ctx, value);
}
