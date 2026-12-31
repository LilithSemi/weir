//! Minimal RISC-V SBI (Supervisor Binary Interface) provider.
//!
//! Weir runs in M-mode and answers `ecall`s. Today it wires only the few
//! functions needed for early bring-up. The trap handler routes ecalls here.
//! Weir grows toward a full OpenSBI equivalent as S-mode payloads land.

const std = @import("std");
const console = @import("../console/console.zig");
const capsule = @import("../capsule/apply.zig");
const mem = @import("../mem.zig");
const csr = @import("../arch/riscv/csr.zig");
const cpu = @import("../arch/riscv/cpu.zig");
const clint = @import("../arch/riscv/clint.zig");
const hsm = @import("hsm.zig");
const ipi_mailbox = @import("ipi.zig");
const vars = @import("vars.zig");
const rt_abi = @import("../var/rt_abi.zig");
const reset = @import("reset.zig");
const mailbox = @import("../mailbox/mailbox.zig");
const mode = @import("../arch/riscv/mode.zig");
const soc = @import("soc");
const board = @import("../board.zig");
const cppc = @import("cppc.zig");
const reports = @import("reports.zig");

// Extension IDs.
const EID_LEGACY_PUTCHAR = 0x01;
const EID_LEGACY_GETCHAR = 0x02;
const EID_LEGACY_SHUTDOWN = 0x08;
const EID_BASE = 0x10;
const EID_TIME = 0x54494D45; // "TIME" timer
const EID_IPI = 0x735049; // "sPI" inter-processor interrupt
const EID_RFENCE = 0x52464E43; // "RFNC" remote fence
const EID_HSM = 0x48534D; // "HSM" hart state management
const EID_DBCN = 0x4442434E; // "DBCN" debug console
const EID_SRST = 0x53525354; // "SRST" system reset

// SRST reset types.
const srst_shutdown = 0;
const srst_cold_reboot = 1;
const srst_warm_reboot = 2;

// mie / mip bits used to relay machine interrupts down to supervisor level.
const MIE_MTIE: usize = 1 << 7; // machine timer
const MIP_STIP: usize = 1 << 5; // supervisor timer pending

// SBI return codes (sbiret.error).
const SBI_SUCCESS: usize = 0;
pub const SBI_ERR_NOT_SUPPORTED: usize = errCode(-2);
const SBI_ERR_INVALID_PARAM: usize = errCode(-3);
// The variable call is in use on another hart, or the image returned call
// does not come from the first image.
pub const SBI_ERR_DENIED: usize = errCode(-4);
pub const SBI_ERR_INVALID_ADDRESS: usize = errCode(-5);

fn errCode(comptime v: isize) usize {
    return @bitCast(@as(isize, v));
}

pub const Ret = struct {
    err: usize = SBI_SUCCESS,
    val: usize = 0,
};

const cppc_values = cppc.fromClock(if (board.info.cpu) |c| c.clock_hz else 0, soc.timebase_hz);

const HartCounters = struct {
    pub fn time() u64 {
        return clint.time();
    }
    pub fn cycle() u64 {
        return csr.read("mcycle");
    }
};

/// Dispatch a single SBI call. `args` holds a0..a5. eid is a7 and fid is a6.
pub fn dispatch(eid: usize, fid: usize, args: [6]usize) Ret {
    return switch (eid) {
        EID_LEGACY_PUTCHAR => {
            console.out.writeByte(@truncate(args[0])) catch {};
            return .{};
        },
        EID_LEGACY_GETCHAR => legacyGetchar(),
        EID_LEGACY_SHUTDOWN => reset.shutdown(),
        EID_SRST => srst(fid, args),
        EID_BASE => base(fid, args),
        EID_TIME => time(fid, args),
        EID_IPI => ipi(fid, args),
        EID_RFENCE => rfence(fid, args),
        EID_HSM => hartStateMgmt(fid, args),
        EID_DBCN => dbcn(fid, args),
        cppc.eid => cppcCall(fid, args),
        rt_abi.eid => vendor(fid, args),
        else => .{ .err = SBI_ERR_NOT_SUPPORTED },
    };
}

/// TIME extension. set_timer(stime_value) programs the next supervisor timer
/// event. Weir enables Sstc (menvcfg.STCE), so a write to stimecmp arms STIP
/// directly. A future value also clears a pending STIP. No machine timer relay.
fn time(fid: usize, args: [6]usize) Ret {
    return switch (fid) {
        0 => {
            if (clint.sstc) {
                // Sstc: arm the S-mode timer directly. A future stimecmp also
                // clears a pending STIP.
                csr.write("stimecmp", args[0]);
            } else {
                // No Sstc (minimal core, e.g. creek): program the machine timer
                // through the CLINT and re-arm MTIE. The M-mode timer IRQ handler
                // (trap.zig) relays the machine timer to S-mode as STIP. Clear a
                // stale STIP first because this is a fresh event.
                clint.setTimecmp(csr.read("mhartid"), args[0]);
                csr.clear("mip", MIP_STIP);
                csr.set("mie", MIE_MTIE);
            }
            return .{};
        },
        else => .{ .err = SBI_ERR_NOT_SUPPORTED },
    };
}

/// HSM extension: hart_start (0), hart_stop (1), hart_get_status (2),
/// hart_suspend (3).
fn hartStateMgmt(fid: usize, args: [6]usize) Ret {
    return switch (fid) {
        0 => .{ .err = hsm.hartStart(args[0], args[1], args[2]) },
        1 => hsm.hartStop(), // never returns
        2 => blk: {
            const state = hsm.hartStatus(args[0]) orelse
                break :blk .{ .err = SBI_ERR_INVALID_PARAM };
            break :blk .{ .val = state };
        },
        3 => .{ .err = hsm.hartSuspend(args[0], args[1], args[2]) },
        else => .{ .err = SBI_ERR_NOT_SUPPORTED },
    };
}

/// IPI extension. send_ipi(hart_mask, hart_mask_base) queues a supervisor IPI
/// on each targeted hart. The receiver relays it to S-mode as SSIP.
fn ipi(fid: usize, args: [6]usize) Ret {
    return switch (fid) {
        0 => {
            forEachHart(args[0], args[1], struct {
                fn run(target: usize) void {
                    ipi_mailbox.send(target, ipi_mailbox.SOFT);
                }
            }.run);
            return .{};
        },
        else => .{ .err = SBI_ERR_NOT_SUPPORTED },
    };
}

/// RFENCE extension. Each function fans out to the targeted harts. Every hart
/// runs the fence in its machine software handler. The call returns after every
/// remote hart completes (synchronous). Weir handles the SFENCE.VMA range and
/// ASID arguments conservatively and flushes the whole TLB.
fn rfence(fid: usize, args: [6]usize) Ret {
    const ops: u32 = switch (fid) {
        0 => ipi_mailbox.FENCE_I, // remote_fence_i
        1, 2 => ipi_mailbox.SFENCE_VMA, // remote_sfence_vma / remote_sfence_vma_asid
        else => return .{ .err = SBI_ERR_NOT_SUPPORTED },
    };

    const self = csr.read("mhartid");
    var mask = args[0];
    const base_hart = args[1];
    var i: usize = 0;
    while (mask != 0) : (i += 1) {
        if (mask & 1 != 0) {
            const target = base_hart + i;
            if (target == self) {
                // Fence this hart directly. Never IPI self. That would deadlock.
                if (ops & ipi_mailbox.FENCE_I != 0)
                    asm volatile ("fence.i" ::: .{ .memory = true });
                if (ops & ipi_mailbox.SFENCE_VMA != 0)
                    asm volatile ("sfence.vma" ::: .{ .memory = true });
            } else {
                ipi_mailbox.sendSync(self, target, ops);
            }
        }
        mask >>= 1;
    }
    return .{};
}

/// CPPC extension. Only a board file with a CPU clock turns it on.
fn cppcCall(fid: usize, args: [6]usize) Ret {
    const v = cppc_values orelse return .{ .err = SBI_ERR_NOT_SUPPORTED };
    const r = cppc.call(HartCounters, v, fid, args[0]);
    const e = r.err orelse return .{ .val = @intCast(r.val) };
    return .{ .err = switch (e) {
        .invalid_param => SBI_ERR_INVALID_PARAM,
        .not_supported => SBI_ERR_NOT_SUPPORTED,
        .denied => SBI_ERR_DENIED,
    } };
}

fn forEachHart(mask_in: usize, base_hart: usize, comptime run: fn (usize) void) void {
    var mask = mask_in;
    var i: usize = 0;
    while (mask != 0) : (i += 1) {
        if (mask & 1 != 0) run(base_hart + i);
        mask >>= 1;
    }
}

fn base(fid: usize, args: [6]usize) Ret {
    return switch (fid) {
        0 => .{ .val = 0x02000000 }, // spec version 2.0
        1 => .{ .val = 0x4D575249 }, // impl id ("MWRI", Lilith Semiconductor Weir)
        2 => .{ .val = 1 }, // impl version
        3 => .{ .val = probe(args[0]) }, // probe_extension
        4 => .{ .val = csr.read("mvendorid") }, // JEDEC vendor ID
        5 => .{ .val = csr.read("marchid") }, // architecture ID
        6 => .{ .val = csr.read("mimpid") }, // implementation ID
        else => .{ .err = SBI_ERR_NOT_SUPPORTED },
    };
}

fn probe(eid: usize) usize {
    return switch (eid) {
        EID_LEGACY_PUTCHAR,
        EID_LEGACY_GETCHAR,
        EID_LEGACY_SHUTDOWN,
        EID_BASE,
        EID_TIME,
        EID_IPI,
        EID_RFENCE,
        EID_HSM,
        EID_DBCN,
        EID_SRST,
        => 1,
        cppc.eid => @intFromBool(cppc_values != null),
        rt_abi.eid => @intFromBool(vars.supported() or reports.enabled),
        else => 0,
    };
}

/// The Weir firmware calls. The variable call takes the address of the request
/// block in a0. The image returned call takes the status of the first EFI image
/// in a0, and comes back only when it is denied. The exit boot services call
/// gives load and store access faults back to S-mode. The extend call adds a
/// hash to Albion report 0 or 1.
fn vendor(fid: usize, args: [6]usize) Ret {
    if (mailbox.enabled and fid == rt_abi.fid_panic) mailbox.fail(csr.read("mhartid"), 0, args[0], 0);
    if (mailbox.enabled and fid == rt_abi.fid_fault) mailbox.fail(csr.read("mhartid"), args[0], args[1], args[2]);
    return switch (fid) {
        rt_abi.fid_call => vars.call(args[0]),
        rt_abi.fid_image_returned => {
            mode.imageReturned(args[0]);
            return .{ .err = SBI_ERR_DENIED };
        },
        rt_abi.fid_exit_boot_services => {
            boot_services_exited = true;
            mode.delegateAccessFaults();
            reports.lock();
            return .{};
        },
        rt_abi.fid_capsule => capsuleCall(args[0], args[1]),
        rt_abi.fid_extend => if (reports.enabled) extendRet(args) else .{ .err = SBI_ERR_NOT_SUPPORTED },
        else => .{ .err = SBI_ERR_NOT_SUPPORTED },
    };
}

fn extendRet(args: [6]usize) Ret {
    var hash: [32]u8 = undefined;
    for (0..4) |i| std.mem.writeInt(u64, hash[i * 8 ..][0..8], args[1 + i], .little);
    return switch (reports.extend(args[0], &hash)) {
        .ok => .{},
        .bad_report => .{ .err = SBI_ERR_INVALID_PARAM },
        .refused, .failed => .{ .err = SBI_ERR_DENIED },
    };
}

var boot_services_exited = false;

/// The capsule must be in the RAM above the firmware, and the call fails after
/// ExitBootServices. The result also writes a variable, so the call takes the
/// variable store lock.
fn capsuleCall(addr: usize, len: usize) Ret {
    if (boot_services_exited) return .{ .err = SBI_ERR_DENIED };
    const r = capsule.region orelse return capsuleRet(capsule.apply(&.{}, .update_capsule));
    const end = std.math.add(usize, addr, len) catch return .{ .err = SBI_ERR_INVALID_ADDRESS };
    if (addr < mem.fw_reserved_end or end > mem.ram_end or len > r.size + 4096)
        return .{ .err = SBI_ERR_INVALID_ADDRESS };
    // The capsule stays in S-mode memory during the apply, so another hart can
    // change it. This is fine while capsules are unsigned.
    if (!vars.take()) return .{ .err = SBI_ERR_DENIED };
    defer vars.release();
    return capsuleRet(capsule.apply(@as([*]const u8, @ptrFromInt(addr))[0..len], .update_capsule));
}

fn capsuleRet(outcome: capsule.Outcome) Ret {
    return .{ .val = rt_abi.packCapsule(.{ .efi = @backingInt(outcome.efi), .status = @backingInt(outcome.status) }) };
}

/// Legacy console_getchar. The legacy ABI returns the byte in a0, which is
/// `Ret.err` here, or -1 when the UART has no waiting input.
fn legacyGetchar() Ret {
    var b: [1]u8 = undefined;
    var d = [_][]u8{&b};
    if ((console.input.readVec(&d) catch 0) == 1) return .{ .err = b[0] };
    return .{ .err = errCode(-1) };
}

fn dbcn(fid: usize, args: [6]usize) Ret {
    return switch (fid) {
        // console_write(num_bytes, base_addr_lo, base_addr_hi): the modern
        // earlycon=sbi path. The buffer is identity-mapped, so read it directly.
        0 => {
            const n = args[0];
            const buf: [*]const u8 = @ptrFromInt(args[1]);
            var i: usize = 0;
            while (i < n) : (i += 1) console.out.writeByte(buf[i]) catch {};
            return .{ .val = n };
        },
        // console_read(num_bytes, base_addr_lo, base_addr_hi): read waiting UART
        // input into the identity-mapped buffer. Returns the byte count, which is
        // 0 when nothing waits (a non-blocking poll, per the DBCN contract).
        1 => {
            const buf: [*]u8 = @ptrFromInt(args[1]);
            var d = [_][]u8{buf[0..args[0]]};
            return .{ .val = console.input.readVec(&d) catch 0 };
        },
        // console_write_byte
        2 => {
            console.out.writeByte(@truncate(args[0])) catch {};
            return .{};
        },
        else => .{ .err = SBI_ERR_NOT_SUPPORTED },
    };
}

fn srst(fid: usize, args: [6]usize) Ret {
    if (fid != 0) return .{ .err = SBI_ERR_NOT_SUPPORTED };
    const name = switch (args[0]) {
        srst_shutdown => "shutdown",
        srst_cold_reboot => "cold",
        srst_warm_reboot => "warm",
        else => return .{ .err = SBI_ERR_INVALID_PARAM },
    };
    console.out.print("[weir] srst: type={s} reason={d}\n", .{ name, args[1] }) catch {};
    if (args[0] == srst_shutdown) reset.shutdown();
    reset.reboot(if (args[0] == srst_cold_reboot) .cold else .warm);
}
