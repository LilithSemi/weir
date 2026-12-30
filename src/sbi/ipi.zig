//! Inter-hart IPI mailbox.
//!
//! A CLINT software interrupt is a single bit, but it can mean several things:
//! relay a supervisor IPI (SSIP), run a remote FENCE.I, or a remote SFENCE.VMA.
//! Each hart has a pending-operation bitmask. A sender ORs in the ops it wants,
//! signals the target's MSIP, and, for fences, waits for the target to clear the
//! bits. This gives synchronous RFENCE semantics.

const clint = @import("../arch/riscv/clint.zig");
const reset = @import("reset.zig");
const mailbox = @import("../mailbox/mailbox.zig");

pub const MAX_HARTS = 8;

// Pending operation bits.
pub const SOFT: u32 = 1 << 0; // relay to S-mode as SSIP
pub const FENCE_I: u32 = 1 << 1; // execute FENCE.I locally
pub const SFENCE_VMA: u32 = 1 << 2; // execute SFENCE.VMA locally (full flush)
pub const STOP: u32 = 1 << 3; // stop the hart for a power off
pub const RESTART: u32 = 1 << 4; // start again at the boot ROM

var pending: [MAX_HARTS]u32 = @splat(0);

/// Queue `ops` on `target` and signal it. Fire-and-forget (used for SOFT relays).
pub fn send(target: usize, ops: u32) void {
    if (target >= MAX_HARTS) return;
    // Only the OR side effect matters here. The previous mask is not needed.
    _ = @atomicRmw(u32, &pending[target], .Or, ops, .release); // zippy:ignore discarded_error
    // The target must see the ops before the interrupt.
    asm volatile ("fence w, o" ::: .{ .memory = true });
    clint.sendIpi(target);
}

/// Queue `ops` on `target`, signal it, and wait until the target runs and clears
/// them. Synchronous, used for remote fences. While it waits, this hart runs
/// the ops that other harts queue on it, because two harts can send to each
/// other at the same time with interrupts off.
pub fn sendSync(self: usize, target: usize, ops: u32) void {
    send(target, ops);
    while (@atomicLoad(u32, &pending[target], .acquire) & ops != 0) {
        if (mailbox.enabled) mailbox.checkStop(self);
        _ = run(self, ~SOFT);
    }
}

/// Service this hart's mailbox: acknowledge the CLINT, run any requested fences,
/// then clear the processed bits. Returns true when an S-mode relay (SSIP) is
/// pending.
pub fn service(hartid: usize) bool {
    // Acknowledge before the read. A sender that adds ops after the
    // acknowledge sets MSIP again, so its ops are not lost.
    clint.clearIpi(hartid);
    asm volatile ("fence o, r" ::: .{ .memory = true });
    // The host sends a software interrupt after it sets `stop`. The trap path
    // and the hsm wait loop both come here.
    if (mailbox.enabled) mailbox.checkStop(hartid);
    return run(hartid, ~@as(u32, 0)) & SOFT != 0;
}

/// Run the ops in `mask` that are pending on this hart, then clear them.
/// Returns all the pending ops.
fn run(hartid: usize, mask: u32) u32 {
    const ops = @atomicLoad(u32, &pending[hartid], .acquire);
    const todo = ops & mask;
    if (todo == 0) return ops;

    if (todo & RESTART != 0) reset.restartHart();
    if (todo & STOP != 0) reset.stopHart();

    if (todo & FENCE_I != 0) asm volatile ("fence.i" ::: .{ .memory = true });
    if (todo & SFENCE_VMA != 0) asm volatile ("sfence.vma" ::: .{ .memory = true });

    // Clear only the processed bits. A concurrent sender may have ORed in more.
    // The release order lets a waiting sender see completion after the fence.
    _ = @atomicRmw(u32, &pending[hartid], .And, ~todo, .release); // zippy:ignore discarded_error
    return ops;
}
