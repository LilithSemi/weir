//! Privilege transitions. Today this is the M-mode to S-mode handoff.

const csr = @import("csr.zig");
const cpu = @import("cpu.zig");
const clint = @import("clint.zig");
const console = @import("../../console/console.zig");
const mem = @import("../../mem.zig");
const mailbox = @import("../../mailbox/mailbox.zig");
const soc = @import("soc");
const albion = @import("albion");
const std = @import("std");
const image_ctx = @import("../../uefi/image_ctx.zig");

// Per-hart S-mode stacks for the payload. The firmware boot stack is small and
// shared with the M-mode trap path. So the handoff switches to a clean 1 MiB
// region. There is one per hart, so secondaries never share the boot hart's
// stack. The large layout has 8, the small layout one per hart in the tree.
const stack_count = mem.payload_stack_count;
// In .noinit. The stacks hold no initial data, so the M-mode bss clear must not
// zero them. On the slow microcoded creek core, zeroing this 8 MiB cost about
// 55 s of boot.
var payload_stacks: [stack_count][1 << 20]u8 align(16) linksection(".noinit") = undefined;

/// The payload stack for this hart. The large layout indexes by the low bits
/// of `hartid`. The small layout looks up mhartid in the tree, and gives null
/// for a hart that is not there.
fn payloadStack(hartid: usize) ?*[1 << 20]u8 {
    if (!mem.small_layout) return &payload_stacks[hartid & (stack_count - 1)];
    const id = csr.read("mhartid");
    for (soc.harts, 0..) |h, i| {
        if (h == id) return &payload_stacks[i];
    }
    return null;
}

const MSTATUS_MPP_MASK: usize = 3 << 11;
const MSTATUS_MPP_S: usize = 1 << 11; // MPP = 0b01 (Supervisor)
const MSTATUS_SIE: usize = 1 << 1;
const MSTATUS_MPIE: usize = 1 << 7;
const MSTATUS_FS_INITIAL: usize = 1 << 13;
const MISA_F: usize = 1 << 5;
const MISA_D: usize = 1 << 3;

const MIE_MSIE: usize = 1 << 3; // machine software (CLINT IPI relay)
const MIE_BUS_ERROR: usize = 1 << 16; // store bus error, M-mode only

// Exceptions delegated to S-mode: instruction-misaligned/access/page faults,
// breakpoints, illegal instruction, and ecall-from-U. ecall-from-S (9) and
// ecall-from-M (11) are deliberately left in M-mode so they reach the SBI
// handler. Load-misaligned (4) and store-misaligned (6) are also left in M-mode:
// the core has no hardware misaligned access, so trap.zig emulates them, the
// same way OpenSBI does. Delegating them would drop the fault on a supervisor
// that expects hardware misalignment support.
const MEDELEG: usize = 0xb1af;

/// Set before runSupervisor when Weir drivers use guarded MMIO in S-mode. The
/// next enterSupervisor keeps load and store access faults in M-mode and clears it.
pub var keep_access_faults = false;

pub const access_faults: usize = 1 << 5 | 1 << 7;

/// Gives load and store access faults back to S-mode.
pub fn delegateAccessFaults() void {
    keep_access_faults = false;
    csr.set("medeleg", access_faults);
}

/// Tells if the hart delegates load and store access faults to S-mode.
pub fn accessFaultsDelegated() bool {
    return csr.read("medeleg") & access_faults == access_faults;
}

// Interrupts delegated to S-mode: SSIP (1), STIP (5), SEIP (9).
const MIDELEG: usize = 0x222;

/// Diagnostic S-mode trap sink. Weir installs it before handoff. An early fault
/// in the supervisor payload, before the payload sets its own stvec, gets
/// reported instead of vanishing into a silent loop. A real payload overwrites
/// stvec on entry.
export fn weirStrapReport() callconv(.c) noreturn {
    const ra = asm volatile ("mv %[r], ra"
        : [r] "=r" (-> usize),
    );
    const sp = asm volatile ("mv %[r], sp"
        : [r] "=r" (-> usize),
    );
    const scause = csr.read("scause");
    const sepc = csr.read("sepc");
    const stval = csr.read("stval");
    if (mailbox.enabled) {
        var buf: [128]u8 = undefined;
        const line = std.fmt.bufPrint(
            &buf,
            "\n[weir] unhandled S-mode trap: scause={x} sepc={x} stval={x}\n",
            .{ scause, sepc, stval },
        ) catch unreachable;
        mailbox.writeIfRoom(line);
        mailbox.faulted(scause, sepc, stval);
    }
    console.out.print(
        "\n[weir] unhandled S-mode trap: scause={x} sepc={x} stval={x}\n",
        .{ scause, sepc, stval },
    ) catch {};
    console.out.print("[weir]   ra={x} sp={x}\n", .{ ra, sp }) catch {};
    cpu.halt();
}

export fn weirStrapVector() align(4) callconv(.naked) noreturn {
    asm volatile ("tail weirStrapReport");
}

/// The return address of the payload. A payload that returns from its entry
/// arrives here in S-mode, and the firmware asks for a shutdown.
export fn weirPayloadReturn() callconv(.c) noreturn {
    console.out.writeAll("\n[weir] the payload returned, shutdown\n") catch {};
    asm volatile ("ecall"
        :
        : [type] "{a0}" (@as(usize, 0)),
          [reason] "{a1}" (@as(usize, 0)),
          [fid] "{a6}" (@as(usize, 0)),
          [eid] "{a7}" (@as(usize, 0x53525354)),
        : .{ .memory = true });
    cpu.halt();
}

// The M-mode call into runSupervisor. The SBI image returned call comes back
// from it, until ExitBootServices.
var return_ctx: image_ctx.Context = undefined; // zippy:ignore unsafe_undefined
var returnable = false;
var return_hart: usize = 0;
// The ecall of the image returned call, in uefi.zig.
extern const weir_image_returned_ecall: u8;

const Entry = struct { entry: usize, a0: usize, a1: usize };
var next_entry: Entry = .{ .entry = 0, .a0 = 0, .a1 = 0 };

// The hart state before the first entry. A later entry starts from it again.
const HartState = struct { mstatus: usize, mie: usize, sie: usize, sscratch: usize, satp: ?usize };
var first_state: ?HartState = null;

const MIP_SSIP: usize = 1 << 1;
const MIP_STIP: usize = 1 << 5;

/// Drop to S-mode at `entry` as enterSupervisor does. The SBI image returned
/// call from that S-mode code returns here with its status. The hart then
/// has the state it had before the first entry.
pub fn runSupervisor(entry: usize, a0: usize, a1: usize) usize {
    if (first_state == null) first_state = .{
        .mstatus = csr.read("mstatus"),
        .mie = csr.read("mie"),
        .sie = csr.read("sie"),
        .sscratch = csr.read("sscratch"),
        .satp = if (csrImplemented("satp")) csr.read("satp") else null,
    };
    next_entry = .{ .entry = entry, .a0 = a0, .a1 = a1 };
    return_hart = csr.read("mhartid");
    returnable = true;
    const status = image_ctx.call(&return_ctx, @intFromPtr(&enterNext), null, @ptrCast(&next_entry));
    returnable = false;
    // The image returned before ExitBootServices.
    delegateAccessFaults();

    // The trap vector set mscratch to the top of the trap stack before the
    // SBI call, so the trap path needs no repair.
    const s = first_state.?;
    csr.write("mstatus", s.mstatus);
    csr.write("mie", s.mie);
    csr.write("sie", s.sie);
    csr.write("sscratch", s.sscratch);
    if (s.satp) |satp| csr.write("satp", satp);
    csr.clear("mip", MIP_SSIP | MIP_STIP);
    if (clint.sstc) csr.write("stimecmp", std.math.maxInt(usize));
    asm volatile ("sfence.vma" ::: .{ .memory = true });
    return status;
}

fn enterNext(_: ?*anyopaque, e: *const Entry) callconv(.c) noreturn {
    enterSupervisor(e.entry, e.a0, e.a1);
}

/// The SBI image returned call. From the ecall of runFirst in S-mode on the
/// hart of runSupervisor, before ExitBootServices, it returns `status` from
/// runSupervisor. Else it returns, and the SBI denies the call.
pub fn imageReturned(status: usize) void {
    if (!returnable) return;
    if (csr.read("mstatus") & MSTATUS_MPP_MASK != MSTATUS_MPP_S) return;
    if (csr.read("mhartid") != return_hart) return;
    // In the trap handler mepc still points at the ecall.
    if (csr.read("mepc") != @intFromPtr(&weir_image_returned_ecall)) return;
    returnable = false;
    image_ctx.restore(&return_ctx, status);
}

/// Closes the image returned call. ExitBootServices calls it from S-mode.
pub fn endImageReturn() void {
    returnable = false;
}

/// Sets satp to 0 and clears sstatus.SIE, as the SBI boot rules give a kernel.
/// enterSupervisor does not change them.
pub fn clearSupervisorState() void {
    csr.clear("mstatus", MSTATUS_SIE);
    if (csrImplemented("satp")) {
        csr.write("satp", 0);
        asm volatile ("sfence.vma" ::: .{ .memory = true });
    }
}

/// Runtime-probe whether CSR `name` is implemented on this hart.
///
/// A minimal M-mode core, like the creek River core, implements only the
/// baseline CSRs. Access to an absent one raises an illegal-instruction trap
/// (RISC-V priv spec). This reads the CSR under a temporary M-mode trap handler.
/// On such a trap, the handler steps mepc past the faulting `csrr` and reports
/// the CSR absent. It then restores the prior mtvec. CSR instructions have no
/// compressed form, so a trapped `csrr` is always 4 bytes wide. The read has no
/// side effects, so this is safe to call for any CSR.
///
/// The scratch registers are operand-allocated, not a clobber list. So the
/// inline trap handler and the surrounding code use the same physical registers.
inline fn csrImplemented(comptime name: []const u8) bool {
    var ok: usize = 1;
    // s0/s1/s2 are asm scratch outputs. Init to 0 keeps them defined for the
    // linter. The asm overwrites them before any Zig read.
    var s0: usize = 0;
    var s1: usize = 0;
    var s2: usize = 0;
    asm volatile (
        \\ la    %[s1], 1f
        \\ csrrw %[s0], mtvec, %[s1]   // install probe handler, save old mtvec
        \\ csrr  %[s2],
    ++ name ++
        \\
        \\ j     2f
        \\ .balign 4
        \\1:                            // trap sink: CSR absent
        \\ csrr  %[s1], mepc
        \\ addi  %[s1], %[s1], 4        // skip the 4-byte csrr
        \\ csrw  mepc, %[s1]
        \\ li    %[ok], 0
        \\ mret
        \\2:
        \\ csrw  mtvec, %[s0]           // restore prior handler
        : [ok] "+r" (ok),
          [s0] "=&r" (s0),
          [s1] "=&r" (s1),
          [s2] "=&r" (s2),
        :
        : .{ .memory = true });
    return ok != 0;
}

/// Drop to S-mode at `entry`, passing `hartid`/`dtb` in a0/a1 per the SBI
/// boot convention. Does not return.
pub fn enterSupervisor(entry: usize, hartid: usize, dtb: usize) noreturn {
    // PMP entry 0 grants S/U-mode access to all memory. With an Albion
    // enclave, entry 0 takes channel 0 of its mailbox away first, so only
    // M-mode can use it. A PMP-less core traps the csrw, so probe first.
    if (csrImplemented("pmpaddr0")) {
        if (soc.albion) |a| {
            const pmp = albion.pmpClose(a.mailbox);
            csr.write("pmpaddr0", pmp.addr0);
            csr.write("pmpaddr1", pmp.addr1);
            csr.write("pmpcfg0", pmp.cfg0);
        } else {
            csr.write("pmpaddr0", 0x3fffffffffffffff);
            csr.write("pmpcfg0", 0x0f);
        }
    }

    // Delegate illegal-instruction (bit 2) to S-mode only when the core has the
    // `time` counter CSR. Without it, an S-mode rdtime traps as illegal and must
    // reach M-mode. trapHandler then emulates it from the CLINT. A delegated
    // trap would go to the supervisor, which cannot service it.
    var medeleg = MEDELEG;
    if (!csrImplemented("time")) medeleg &= ~@as(usize, 1 << 2);
    if (keep_access_faults) medeleg &= ~access_faults;
    // Only this entry keeps them. A later hart start delegates them.
    keep_access_faults = false;
    csr.write("medeleg", medeleg);
    csr.write("mideleg", MIDELEG);

    // Let S-mode read the time/cycle/instret counters (rdtime). Absent on a core
    // without the counter facility. There the csrw would trap.
    if (csrImplemented("mcounteren")) csr.write("mcounteren", 0x7);

    // Enable the S-mode env features that QEMU's virt CPU advertises. Without
    // these in menvcfg, S-mode use of the matching instructions traps as
    // illegal, even though the ISA string claims them. Linux probes the ISA and
    // uses them without a guard, so it would Oops.
    //   STCE  (63): Sstc, program the timer through stimecmp directly.
    //   PBMTE (62): Svpbmt, page-based memory type bits in the PTE.
    //   CBZE  (7):  Zicboz, cbo.zero, which clear_page() uses.
    //   CBCFE (6):  Zicbom, cbo.clean and cbo.flush.
    //   CBIE  (5:4): Zicbom, cbo.inval (0b11 runs as flush).
    // menvcfg is a Priv-1.12 CSR that a minimal core need not implement. A write
    // there traps. The gated features (Sstc, Svpbmt, Zicbo*) are absent from
    // such a core's ISA anyway, so a payload must not rely on them.
    if (csrImplemented("menvcfg")) {
        const MENVCFG_STCE: usize = 1 << 63;
        const MENVCFG_PBMTE: usize = 1 << 62;
        const MENVCFG_CBZE: usize = 1 << 7;
        const MENVCFG_CBCFE: usize = 1 << 6;
        const MENVCFG_CBIE: usize = 0b11 << 4;
        const menvcfg = MENVCFG_STCE | MENVCFG_PBMTE | MENVCFG_CBZE | MENVCFG_CBCFE | MENVCFG_CBIE;
        csr.write("menvcfg", menvcfg);
        // STCE is WARL. It only sticks on a hart that implements Sstc. Read it
        // back so set_timer knows whether it may write stimecmp directly, or
        // must fall back to the CLINT machine timer and the STIP relay. A minimal
        // core like creek reads STCE back as 0, or never implements menvcfg.
        clint.sstc = (csr.read("menvcfg") & MENVCFG_STCE) != 0;
    }

    // With Smstateen, S-mode reaches its IMSIC file, the AIA CSRs, siselect
    // with sireg, senvcfg and sstateen0 only when M-mode sets these bits.
    // Without Smstateen the CSR does not exist.
    if (csrImplemented("0x30c")) {
        const MSTATEEN0_IMSIC: usize = 1 << 58;
        const MSTATEEN0_AIA: usize = 1 << 59;
        const MSTATEEN0_CSRIND: usize = 1 << 60;
        const MSTATEEN0_ENVCFG: usize = 1 << 62;
        const MSTATEEN0_SE0: usize = 1 << 63;
        const aia = MSTATEEN0_IMSIC | MSTATEEN0_AIA | MSTATEEN0_CSRIND;
        csr.set("0x30c", aia | MSTATEEN0_ENVCFG | MSTATEEN0_SE0);
    }

    // Enable machine software interrupts so CLINT IPIs trap to M-mode while the
    // hart runs in S-mode. M-mode then relays them to S-mode as SSIP.
    csr.set("mie", MIE_MSIE);
    if (soc.store_bus_error_irq) csr.set("mie", MIE_BUS_ERROR);

    var mstatus = csr.read("mstatus");
    mstatus &= ~MSTATUS_MPP_MASK;
    mstatus |= MSTATUS_MPP_S;
    mstatus |= MSTATUS_MPIE;
    // Turn on the FPU for the payload when the hart has one. Weir itself does
    // not use the float registers, so its traps keep the payload state.
    if (csr.read("misa") & (MISA_F | MISA_D) != 0) mstatus |= MSTATUS_FS_INITIAL;
    csr.write("mstatus", mstatus);

    // Diagnostic S-mode trap sink until the payload installs its own handler.
    csr.write("stvec", @intFromPtr(&weirStrapVector));

    csr.write("mepc", entry);

    // Hand the payload a clean, generous, 16-byte-aligned per-hart stack.
    const stack = payloadStack(hartid) orelse {
        console.err.print("[weir] hart {d} has no payload stack\n", .{csr.read("mhartid")}) catch {};
        cpu.halt();
    };

    // The payload stack is .noinit, so on real DRAM it starts as garbage. A
    // payload (or a Weir boot-service callback that runs on this stack) that reads
    // an uninitialised slot then gets a wild value: harmless as 0, but on hardware
    // it occasionally wrote onto a systemd-boot stack canary and tripped a rare
    // "Stack check failed". QEMU zero-fills RAM, which is exactly why it never
    // reproduced there. Zero the stack here so hardware matches that known-good
    // behaviour and the boot is deterministic. Costs one memset per boot hart.
    @memset(stack[0..], 0);
    const stack_top = (@intFromPtr(stack) + stack.len) & ~@as(usize, 15);

    // mret returns to mepc at privilege MPP, with a0/a1 carried into S-mode and
    // sp pointing at the dedicated payload stack.
    asm volatile (
        \\ mv sp, %[sp]
        \\ mret
        :
        : [sp] "r" (stack_top),
          [a0] "{a0}" (hartid),
          [a1] "{a1}" (dtb),
          [ra] "{ra}" (@intFromPtr(&weirPayloadReturn)),
        : .{ .memory = true });
    unreachable;
}
