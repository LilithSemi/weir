//! M-mode trap entry and handler.
//!
//! `trapVector` saves the integer register file, calls `trapHandler`, then
//! restores and `mret`s. Today it services ecalls, routed to SBI, and reports
//! anything unexpected. A load or store access fault at a guarded MMIO access
//! goes to the fail path of that access. Other access faults from S-mode or
//! U-mode go to the supervisor.

const std = @import("std");
const csr = @import("csr.zig");
const cpu = @import("cpu.zig");
const clint = @import("clint.zig");
const sbi = @import("../../sbi/sbi.zig");
const ipi = @import("../../sbi/ipi.zig");
const console = @import("../../console/console.zig");
const guard = @import("../../pci/guard.zig");
const page_walk = @import("page_walk.zig");
const soc = @import("soc");
const mailbox = @import("../../mailbox/mailbox.zig");

/// Saved integer registers, indexed by register number (x0 slot unused).
pub const TrapFrame = extern struct {
    x: [32]usize,
};

// mcause exception codes.
const CAUSE_FETCH_ACCESS = 1;
const CAUSE_ILLEGAL_INSTRUCTION = 2;
const CAUSE_MISALIGNED_LOAD = 4;
const CAUSE_LOAD_ACCESS = 5;
const CAUSE_MISALIGNED_STORE = 6;
const CAUSE_STORE_ACCESS = 7;
const CAUSE_ECALL_U = 8;
const CAUSE_ECALL_S = 9;
const CAUSE_ECALL_M = 11;
const CAUSE_FETCH_PAGE = 12;
const CAUSE_LOAD_PAGE = 13;
const CAUSE_STORE_PAGE = 15;

// The `time` counter CSR (0xC01). On a core that omits it, an S-mode `rdtime`
// traps here as illegal, and Weir serves it from the CLINT machine timer.
const CSR_TIME = 0xc01;

// mcause interrupt codes (top bit set).
const IRQ_M_SOFT = 3;
const IRQ_M_TIMER = 7;
const IRQ_BUS_ERROR = 16;

// Store bus error status (bit 0 valid, bit 1 overflow) and the physical address
// of the first failing store. A write of 0 to a status bit clears it.
const CSR_BUS_ERROR = "0x7c7";
const CSR_BUS_ERROR_ADDR = "0xfc1";
const BUS_ERROR_VALID: usize = 1 << 0;
const BUS_ERROR_OVERFLOW: usize = 1 << 1;

// mie / mip bits.
const MIE_MTIE: usize = 1 << 7;
const MIP_SSIP: usize = 1 << 1;
const MIP_STIP: usize = 1 << 5;

const MSTATUS_SUM: usize = 1 << 18;
const MSTATUS_MXR: usize = 1 << 19;

pub export fn trapVector() align(4) linksection(".text") callconv(.naked) void {
    asm volatile (
    // A trap from S-mode or U-mode goes to the private M-mode trap stack: sp
    // takes mscratch (the stack top), and mscratch takes the interrupted sp,
    // which can be a virtual address. A trap from M-mode, such as a fault at a
    // guarded access in a handler, stays on the interrupted M-mode stack, so it
    // does not write over the frame of the outer trap. The top 16 bytes of the
    // stack hold t0 while the entry reads mstatus.MPP.
        \\ csrrw sp, mscratch, sp
        \\ sd t0, -8(sp)
        \\ csrr t0, mstatus
        \\ srli t0, t0, 11
        \\ andi t0, t0, 3
        \\ xori t0, t0, 3
        \\ beqz t0, 1f
        \\ ld t0, -8(sp)
        \\ addi sp, sp, -272
        \\ sd t0, 40(sp)
        \\ csrr t0, mscratch
        \\ sd t0, 16(sp)
        \\ addi t0, sp, 272
        \\ csrw mscratch, t0
        \\ j 2f
        \\1:
        \\ ld t0, -8(sp)
        \\ csrrw sp, mscratch, sp
        \\ addi sp, sp, -256
        \\ sd t0, 40(sp)
        \\ addi t0, sp, 256
        \\ sd t0, 16(sp)
        \\2:
        \\ sd x1,  8(sp)
        \\ sd x3,  24(sp)
        \\ sd x4,  32(sp)
        \\ sd x6,  48(sp)
        \\ sd x7,  56(sp)
        \\ sd x8,  64(sp)
        \\ sd x9,  72(sp)
        \\ sd x10, 80(sp)
        \\ sd x11, 88(sp)
        \\ sd x12, 96(sp)
        \\ sd x13, 104(sp)
        \\ sd x14, 112(sp)
        \\ sd x15, 120(sp)
        \\ sd x16, 128(sp)
        \\ sd x17, 136(sp)
        \\ sd x18, 144(sp)
        \\ sd x19, 152(sp)
        \\ sd x20, 160(sp)
        \\ sd x21, 168(sp)
        \\ sd x22, 176(sp)
        \\ sd x23, 184(sp)
        \\ sd x24, 192(sp)
        \\ sd x25, 200(sp)
        \\ sd x26, 208(sp)
        \\ sd x27, 216(sp)
        \\ sd x28, 224(sp)
        \\ sd x29, 232(sp)
        \\ sd x30, 240(sp)
        \\ sd x31, 248(sp)
        \\ mv a0, sp
        \\ call trapHandler
        \\ ld x1,  8(sp)
        \\ ld x3,  24(sp)
        \\ ld x4,  32(sp)
        \\ ld x5,  40(sp)
        \\ ld x6,  48(sp)
        \\ ld x7,  56(sp)
        \\ ld x8,  64(sp)
        \\ ld x9,  72(sp)
        \\ ld x10, 80(sp)
        \\ ld x11, 88(sp)
        \\ ld x12, 96(sp)
        \\ ld x13, 104(sp)
        \\ ld x14, 112(sp)
        \\ ld x15, 120(sp)
        \\ ld x16, 128(sp)
        \\ ld x17, 136(sp)
        \\ ld x18, 144(sp)
        \\ ld x19, 152(sp)
        \\ ld x20, 160(sp)
        \\ ld x21, 168(sp)
        \\ ld x22, 176(sp)
        \\ ld x23, 184(sp)
        \\ ld x24, 192(sp)
        \\ ld x25, 200(sp)
        \\ ld x26, 208(sp)
        \\ ld x27, 216(sp)
        \\ ld x28, 224(sp)
        \\ ld x29, 232(sp)
        \\ ld x30, 240(sp)
        \\ ld x31, 248(sp)
        \\ ld sp, 16(sp)
        \\ mret
    );
}

export fn trapHandler(frame: *TrapFrame) callconv(.c) void {
    const mcause = csr.read("mcause");
    const is_interrupt = (mcause >> (@bitSizeOf(usize) - 1)) != 0;
    const code = mcause & 0xfff;

    if (is_interrupt) {
        switch (code) {
            // Machine timer. A timer device interrupt is M-mode only. So relay
            // it to S-mode as STIP and stop the machine timer. set_timer re-arms
            // it later. mepc stays untouched, so the interrupted code resumes.
            IRQ_M_TIMER => {
                csr.clear("mie", MIE_MTIE);
                csr.set("mip", MIP_STIP);
            },
            // Machine software IPI. Service the mailbox, where remote fences
            // run. Relay to S-mode as SSIP only when a supervisor IPI was asked
            // for.
            IRQ_M_SOFT => {
                if (ipi.service(csr.read("mhartid"))) csr.set("mip", MIP_SSIP);
            },
            IRQ_BUS_ERROR => if (soc.store_bus_error_irq) reportBusError() else reportFatal(mcause),
            else => reportFatal(mcause),
        }
        return;
    }

    if (code == CAUSE_ECALL_M or code == CAUSE_ECALL_S or code == CAUSE_ECALL_U) {
        const eid = frame.x[17]; // a7
        const fid = frame.x[16]; // a6
        const args = frame.x[10..16].*; // a0..a5
        const ret = sbi.dispatch(eid, fid, args);
        frame.x[10] = ret.err; // a0
        frame.x[11] = ret.val; // a1
        csr.write("mepc", csr.read("mepc") + 4);
        return;
    }

    // Illegal instruction from a lower privilege. mode.zig delegates this to
    // S-mode on a core that has the counter CSRs. So Weir only reaches here when
    // the core omits them. Emulate a `time` read (rdtime) from the CLINT. Hand
    // anything else back to the supervisor, as if it had been delegated.
    if (code == CAUSE_ILLEGAL_INSTRUCTION) {
        if (emulateTimeRead(frame)) return;
        redirectToSupervisor();
        return;
    }

    // Misaligned load or store from a lower privilege. The core does not do
    // misaligned access in hardware, so mode.zig keeps these in M-mode
    // (medeleg clears bits 4 and 6) and Weir emulates them, like OpenSBI. Hand
    // an instruction it does not decode (for example a float access) back to
    // the supervisor.
    if (code == CAUSE_MISALIGNED_LOAD or code == CAUSE_MISALIGNED_STORE) {
        if (emulateMisaligned(frame, code == CAUSE_MISALIGNED_STORE)) return;
        redirectToSupervisor();
        return;
    }

    // An access fault at a guarded access goes to its fail path. A fault in
    // S-mode or U-mode code outside the stubs goes to the supervisor.
    if (code == CAUSE_LOAD_ACCESS or code == CAUSE_STORE_ACCESS) {
        const mpp = csr.read("mstatus") & (0x3 << 11);
        if (mpp != 0) {
            if (guard.fixup(csr.read("mepc"))) |fail| {
                csr.write("mepc", fail);
                return;
            }
        }
        if (mpp != 0x3 << 11) {
            redirectToSupervisor();
            return;
        }
    }

    reportFatal(mcause);
}

/// The trap state that an emulation needs. It is read before the first guarded
/// access, because a fault at a guarded access traps again and changes the trap
/// CSRs.
const Trap = struct {
    epc: usize,
    tval: usize,
    status: usize,

    fn read() Trap {
        return .{ .epc = csr.read("mepc"), .tval = csr.read("mtval"), .status = csr.read("mstatus") };
    }

    fn context(t: Trap) page_walk.Context {
        return .{
            .user = (t.status >> 11) & 0x3 == 0,
            .sum = t.status & MSTATUS_SUM != 0,
            .mxr = t.status & MSTATUS_MXR != 0,
        };
    }

    /// Continue the trapped code at `epc`.
    fn continueAt(t: Trap, epc: usize) void {
        csr.write("mstatus", t.status);
        csr.write("mepc", epc);
    }
};

/// A fault to give to the supervisor in place of the emulated access.
const Fault = struct { cause: usize, tval: usize };

fn faultOf(access: page_walk.Access, page: bool, vaddr: usize) Fault {
    const cause: usize = switch (access) {
        .load => if (page) CAUSE_LOAD_PAGE else CAUSE_LOAD_ACCESS,
        .store => if (page) CAUSE_STORE_PAGE else CAUSE_STORE_ACCESS,
        .fetch => if (page) CAUSE_FETCH_PAGE else CAUSE_FETCH_ACCESS,
    };
    return .{ .cause = cause, .tval = vaddr };
}

// Page table reads through the guard, so a bad table address is an access fault.
const GuardMemory = struct {
    pub fn readPte(_: GuardMemory, pa: u64) ?u64 {
        return guard.read(u64, pa);
    }
};

const Physical = union(enum) { pa: usize, fault: Fault };

/// The physical address of the supervisor virtual address `vaddr`, with the
/// checks of the hardware page walk. An address of M-mode code is physical.
fn translate(t: Trap, vaddr: usize, access: page_walk.Access) Physical {
    const satp: usize = if ((t.status >> 11) & 0x3 == 0x3) 0 else csr.read("satp");
    return switch (page_walk.walk(satp, vaddr, access, t.context(), GuardMemory{})) {
        .pa => |pa| .{ .pa = pa },
        .page_fault => .{ .fault = faultOf(access, true, vaddr) },
        .access_fault => .{ .fault = faultOf(access, false, vaddr) },
    };
}

const Fetched = union(enum) { instr: u32, fault: Fault };

/// The instruction at the trapped pc. mepc is only 2-byte aligned, so it reads
/// two halfwords, and the two can be on different pages.
fn fetch(t: Trap) Fetched {
    const lo = switch (readHalf(t, t.epc)) {
        .instr => |v| v,
        .fault => |f| return .{ .fault = f },
    };
    if (lo & 0x3 != 0x3) return .{ .instr = lo };
    const hi = switch (readHalf(t, t.epc + 2)) {
        .instr => |v| v,
        .fault => |f| return .{ .fault = f },
    };
    return .{ .instr = lo | (hi << 16) };
}

fn readHalf(t: Trap, vaddr: usize) Fetched {
    const pa = switch (translate(t, vaddr, .fetch)) {
        .pa => |pa| pa,
        .fault => |f| return .{ .fault = f },
    };
    const half = guard.read(u16, pa) orelse return .{ .fault = faultOf(.fetch, false, vaddr) };
    return .{ .instr = half };
}

/// Serve an S/U-mode read of the `time` counter that trapped because the core
/// omits the CSR. Returns false for any instruction that is not a `time` CSR
/// read, so the caller redirects it to the supervisor unchanged.
fn emulateTimeRead(frame: *TrapFrame) bool {
    const t = Trap.read();
    const instr = switch (fetch(t)) {
        .instr => |v| v,
        .fault => |f| {
            deliver(t, f);
            return true;
        },
    };
    if (instr & 0x7f != 0x73) return false; // not the SYSTEM opcode
    const funct3 = (instr >> 12) & 0x7;
    if (funct3 == 0 or funct3 == 4) return false; // ecall/ebreak, not a CSR op
    if ((instr >> 20) & 0xfff != CSR_TIME) return false;
    const rd = (instr >> 7) & 0x1f;
    if (rd != 0) frame.x[rd] = clint.time();
    t.continueAt(t.epc + 4);
    return true;
}

const Bytes = union(enum) { value: u64, fault: Fault };

/// Read `width` bytes at a (possibly misaligned) supervisor virtual address, one
/// aligned byte at a time. Every byte is translated before the first read, and
/// the access can cross a page.
fn readMisalignedBytes(t: Trap, addr: usize, width: usize, access: page_walk.Access) Bytes {
    var pas: [8]usize = undefined;
    for (pas[0..width], 0..) |*pa, i| pa.* = switch (translate(t, addr + i, access)) {
        .pa => |p| p,
        .fault => |f| return .{ .fault = f },
    };
    var value: u64 = 0;
    for (pas[0..width], 0..) |pa, i| {
        const b = guard.read(u8, pa) orelse return .{ .fault = faultOf(access, false, addr + i) };
        value |= @as(u64, b) << @intCast(i * 8);
    }
    return .{ .value = value };
}

/// Write the low `width` bytes of `value` to a (possibly misaligned) supervisor
/// virtual address, one aligned byte at a time. Every byte is translated before
/// the first write.
fn writeMisalignedBytes(t: Trap, addr: usize, width: usize, value: u64) ?Fault {
    var pas: [8]usize = undefined;
    for (pas[0..width], 0..) |*pa, i| pa.* = switch (translate(t, addr + i, .store)) {
        .pa => |p| p,
        .fault => |f| return f,
    };
    for (pas[0..width], 0..) |pa, i| {
        if (!guard.write(u8, pa, @truncate(value >> @intCast(i * 8)))) return faultOf(.store, false, addr + i);
    }
    return null;
}

/// Sign-extend the low `width * 8` bits of `value` to 64 bits. Width 8 is a
/// no-op.
fn signExtendWidth(value: u64, width: usize) u64 {
    if (width >= 8) return value;
    const shift: u6 = @intCast((8 - width) * 8);
    return @bitCast(@as(i64, @bitCast(value << shift)) >> shift);
}

/// Compute the AMO result from the old memory value and the source operand for
/// the RISC-V AMO funct5 codes. It operates on the low `width * 8` bits. min/max
/// use the signed forms and minu/maxu the unsigned forms. An unknown code leaves
/// memory unchanged.
fn amoApply(funct5: u32, old: u64, src: u64, width: usize) u64 {
    const mask: u64 = if (width >= 8) ~@as(u64, 0) else (@as(u64, 1) << @intCast(width * 8)) - 1;
    const o = old & mask;
    const s = src & mask;
    const signed_less = @as(i64, @bitCast(signExtendWidth(o, width))) <
        @as(i64, @bitCast(signExtendWidth(s, width)));
    const result = switch (funct5) {
        0x00 => o +% s, // amoadd
        0x01 => s, // amoswap
        0x04 => o ^ s, // amoxor
        0x08 => o | s, // amoor
        0x0c => o & s, // amoand
        0x10 => if (signed_less) o else s, // amomin
        0x14 => if (signed_less) s else o, // amomax
        0x18 => if (o < s) o else s, // amominu
        0x1c => if (o < s) s else o, // amomaxu
        else => o,
    };
    return result & mask;
}

/// Emulate a misaligned load or store the core cannot do in hardware. The core
/// raises cause 4 (load) or 6 (store) with mtval set to the faulting address.
/// This handler reads or writes the data one byte at a time (a byte access is
/// always aligned), writes the result back into the trap frame for a load, and
/// steps mepc past the instruction. It matches how OpenSBI keeps misaligned
/// access in M-mode and fixes it up. A page fault or an access fault of the
/// emulated access goes to the supervisor as the hardware would give it. It
/// returns false for an instruction it does not decode (a float access or an
/// unknown encoding), so the caller redirects the fault to S-mode.
fn emulateMisaligned(frame: *TrapFrame, is_store: bool) bool {
    const t = Trap.read();
    const instr = switch (fetch(t)) {
        .instr => |v| v,
        .fault => |f| {
            deliver(t, f);
            return true;
        },
    };
    const compressed = (instr & 0x3) != 0x3;

    // An AMO (opcode 0x2f) raises the same store-misaligned cause (6) as a plain
    // store when its address is not naturally aligned, but it is a
    // read-modify-write, not a store. Emulate the full RMW, like OpenSBI: read
    // the old value, apply the operation with rs2, write the new value back, and
    // put the pre-modification value in rd (sign-extended for the .w form). LR/SC
    // cannot be emulated here (the reservation lives in the core), so hand them
    // back to the supervisor.
    if (!compressed and (instr & 0x7f) == 0x2f) {
        const funct3 = (instr >> 12) & 0x7;
        const amo_width: usize = switch (funct3) {
            2 => 4, // .w
            3 => 8, // .d
            else => return false,
        };
        const funct5 = (instr >> 27) & 0x1f;
        if (funct5 == 0x02 or funct5 == 0x03) return false; // lr / sc
        const rd = (instr >> 7) & 0x1f;
        const rs2 = (instr >> 20) & 0x1f;
        const old = switch (readMisalignedBytes(t, t.tval, amo_width, .store)) {
            .value => |v| v,
            .fault => |f| {
                deliver(t, f);
                return true;
            },
        };
        // rs2 == x0 supplies zero. x0 has no frame slot, so do not read it.
        const src: u64 = if (rs2 == 0) 0 else frame.x[rs2];
        if (writeMisalignedBytes(t, t.tval, amo_width, amoApply(funct5, old, src, amo_width))) |f| {
            deliver(t, f);
            return true;
        }
        if (rd != 0) frame.x[rd] = signExtendWidth(old, amo_width);
        t.continueAt(t.epc + 4);
        return true;
    }

    // Decode the access width in bytes, whether a load sign-extends, and the
    // data register (rd for a load, rs2 for a store). The faulting address
    // comes from mtval, so the immediate does not need decoding.
    var width: usize = 0;
    var signed = false;
    var reg: usize = 0;

    if (!compressed) {
        const funct3 = (instr >> 12) & 0x7;
        if (!is_store) {
            reg = (instr >> 7) & 0x1f; // rd
            switch (funct3) {
                0 => { // lb
                    width = 1;
                    signed = true;
                },
                1 => { // lh
                    width = 2;
                    signed = true;
                },
                2 => { // lw
                    width = 4;
                    signed = true;
                },
                3 => width = 8, // ld
                4 => width = 1, // lbu
                5 => width = 2, // lhu
                6 => width = 4, // lwu
                else => return false,
            }
        } else {
            reg = (instr >> 20) & 0x1f; // rs2
            switch (funct3) {
                0 => width = 1, // sb
                1 => width = 2, // sh
                2 => width = 4, // sw
                3 => width = 8, // sd
                else => return false,
            }
        }
    } else {
        // Compressed. Quadrant 0 uses a 3-bit register (x8 + field) for both the
        // load rd and the store rs2. Quadrant 2 is the stack-pointer form with a
        // full 5-bit register. funct3 2/6 are 4-byte, 3/7 are 8-byte. funct3 1/5
        // are the float forms this handler does not emulate.
        const quadrant = instr & 0x3;
        const funct3 = (instr >> 13) & 0x7;
        switch (funct3) {
            2, 6 => { // c.lw / c.sw / c.lwsp / c.swsp
                width = 4;
                signed = true; // a compressed word load sign-extends, like lw
            },
            3, 7 => width = 8, // c.ld / c.sd / c.ldsp / c.sdsp
            else => return false,
        }
        switch (quadrant) {
            0 => reg = 8 + ((instr >> 2) & 0x7), // rd' or rs2'
            2 => reg = if (is_store) (instr >> 2) & 0x1f else (instr >> 7) & 0x1f,
            else => return false,
        }
    }

    if (!is_store) {
        const raw = switch (readMisalignedBytes(t, t.tval, width, .load)) {
            .value => |v| v,
            .fault => |f| {
                deliver(t, f);
                return true;
            },
        };
        // A load into x0 is discarded. x0 has no frame slot.
        if (reg != 0) frame.x[reg] = if (signed) signExtendWidth(raw, width) else raw;
    } else {
        // rs2 == x0 stores zero. x0 has no frame slot, so do not read it.
        const value: u64 = if (reg == 0) 0 else frame.x[reg];
        if (writeMisalignedBytes(t, t.tval, width, value)) |f| {
            deliver(t, f);
            return true;
        }
    }

    t.continueAt(t.epc + if (compressed) @as(usize, 2) else 4);
    return true;
}

/// Redirect the current M-mode trap into S-mode, like hardware delegation. The
/// supervisor's own handler then services illegal instructions that Weir does
/// not emulate, exactly as it would with medeleg's illegal-instruction bit set.
fn redirectToSupervisor() void {
    redirect(csr.read("mcause"), csr.read("mepc"), csr.read("mtval"), csr.read("mstatus"));
}

/// Give `f` to the supervisor in place of the trapped access. A fault of M-mode
/// code is a firmware bug, so it stops the hart.
fn deliver(t: Trap, f: Fault) void {
    if ((t.status >> 11) & 0x3 == 0x3) reportFatal(f.cause);
    redirect(f.cause, t.epc, f.tval, t.status);
}

/// Enter the supervisor trap handler with `cause`, `epc` and `tval`. `status` is
/// mstatus of the trap, so the trailing mret drops into S-mode.
fn redirect(cause: usize, epc: usize, tval: usize, status: usize) void {
    const SR_SIE: usize = 1 << 1;
    const SR_SPIE: usize = 1 << 5;
    const SR_SPP: usize = 1 << 8;
    const MPP_MASK: usize = 0x3 << 11;
    const MPP_S: usize = 0x1 << 11;

    csr.write("scause", cause);
    csr.write("sepc", epc);
    csr.write("stval", tval);

    var ms = status;
    const sie_set = (ms & SR_SIE) != 0;
    const from_supervisor = ((ms & MPP_MASK) >> 11) == 1;
    ms &= ~(SR_SPIE | SR_SIE | SR_SPP | MPP_MASK);
    if (sie_set) ms |= SR_SPIE; // SPIE <- SIE
    if (from_supervisor) ms |= SR_SPP; // SPP <- interrupted privilege (S vs U)
    ms |= MPP_S; // MPP <- S so the trailing mret drops into S-mode
    csr.write("mstatus", ms);

    // Enter the supervisor trap vector base. Exceptions ignore vectored mode.
    csr.write("mepc", csr.read("stvec") & ~@as(usize, 0x3));
}

/// Log a store bus error and clear it. The interrupt is imprecise, so mepc is
/// not the store, and the interrupted code resumes.
fn reportBusError() void {
    const status = csr.read(CSR_BUS_ERROR);
    const addr = csr.read(CSR_BUS_ERROR_ADDR);
    csr.write(CSR_BUS_ERROR, 0);
    if (status & BUS_ERROR_VALID == 0) return;
    console.out.print("\n[weir] hart {d}: store bus error at {x}{s}\n", .{
        csr.read("mhartid"),
        addr,
        if (status & BUS_ERROR_OVERFLOW != 0) ", more errors after it" else "",
    }) catch {};
}

const fatal_format = "\n[weir] unhandled trap: mcause={x} mepc={x} mtval={x}\n";

fn reportFatal(mcause: usize) noreturn {
    if (mailbox.enabled) {
        // The line goes out only when it fits, so a full ring cannot hold the hart.
        var buf: [128]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, fatal_format, .{ mcause, csr.read("mepc"), csr.read("mtval") }) catch unreachable;
        mailbox.writeIfRoom(line);
        mailbox.fail(csr.read("mhartid"), mcause, csr.read("mepc"), csr.read("mtval"));
    }
    console.out.print(fatal_format, .{ mcause, csr.read("mepc"), csr.read("mtval") }) catch {};
    cpu.halt();
}
