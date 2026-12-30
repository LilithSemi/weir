//! Weir's side of the host mailbox of a Tenstorrent Blackhole X280 tile. The
//! host monitor runs the devices and the console, and each hart gives the host
//! its state here. Only the files in this folder touch the mailbox.

const conduit = @import("conduit");
const tm = @import("tenstorrent-mailbox");
const soc = @import("soc");
const csr = @import("../arch/riscv/csr.zig");
const box = @import("box.zig");
const rt_abi = @import("../var/rt_abi.zig");

pub const State = box.State;

/// The tree has a mailbox node. Callers use the other functions only when it is true.
pub const enabled = soc.mailbox != null;

const place: soc.Mailbox = soc.mailbox orelse .{ .base = 0, .loader = 0 };

comptime {
    if (enabled) {
        if (place.base != tm.address)
            @compileError("the reg of the tenstorrent,blackhole-mailbox node is not the address of the tenstorrent-mailbox module");
        if (place.loader != tm.loader)
            @compileError("the tenstorrent,loader of the mailbox node is not the loader of the tenstorrent-mailbox module");
        if (soc.hart_id_limit > tm.harts)
            @compileError("the tree has a hart number that has no request in the mailbox");
    }
}

/// Weir sends its own device accesses from the boot hart.
const device_hart = 0;

const mstatus_mie: usize = 1 << 3;
const mstatus_mprv: usize = 1 << 17;

const sbi_hsm = 0x48534D;
const sbi_hart_stop = 1;

fn mailbox() *volatile tm.Mailbox {
    return @ptrFromInt(place.base);
}

/// Jumps to the loader when the host did not set the mailbox up. It writes no output first.
pub fn check() void {
    if (!box.valid(mailbox())) jump();
}

pub fn enter(hart: usize) void {
    box.setState(mailbox(), hart, .running);
}

/// Gives the host `state` for this hart and jumps to the loader in M-mode.
pub fn exit(hart: usize, state: State) noreturn {
    box.setState(mailbox(), hart, state);
    jump();
}

pub fn fail(hart: usize, cause: u64, pc: u64, value: u64) noreturn {
    box.setFault(mailbox(), hart, cause, pc, value);
    exit(hart, .failed);
}

/// Exits with `stopped` when the host asks the harts to stop. The host sets
/// `stop` before its software interrupt, so the read comes after a fence.
pub fn checkStop(hart: usize) void {
    box.fence();
    if (box.stopping(mailbox())) exit(hart, .stopped);
}

/// One device access through the request of the boot hart. A fault reads as all ones.
pub fn access(write: bool, bytes: u32, address: u64, data: u64) u64 {
    return box.access(mailbox(), device_hart, .{
        .write = write,
        .bytes = bytes,
        .address = address,
        .data = data,
    }) catch stopped();
}

/// Puts one console byte in the output ring. It waits while the ring is full.
pub fn putByte(byte: u8) void {
    box.put(mailbox(), byte) catch stopped();
}

pub fn getByte() ?u8 {
    return box.get(mailbox());
}

pub fn outputEmpty() bool {
    return box.outputEmpty(mailbox());
}

pub fn outputRoom() u32 {
    return box.room(mailbox());
}

pub fn inputReady() bool {
    return box.inputReady(mailbox());
}

/// Writes `bytes` only when the output ring has room for all of them, so it
/// never waits for the host. The fatal trap report uses it.
pub fn writeIfRoom(bytes: []const u8) void {
    if (box.room(mailbox()) < bytes.len) return;
    for (bytes) |b| box.put(mailbox(), b) catch return;
}

/// Register access for the virtio transport, through `access`.
pub const factory: conduit.driver.virtio_transport.MmioFactory = .{ .ctx = null, .make = makeRegs };

/// The registers of the virtio-mmio device at `base`.
pub fn regs(base: u64) conduit.Mmio {
    return factory.make(factory.ctx, base);
}

fn makeRegs(_: ?*anyopaque, cpu_addr: u64) conduit.Mmio {
    return .{
        .ctx = @ptrFromInt(@as(usize, @intCast(cpu_addr))),
        .base = cpu_addr,
        .read_fn = readReg,
        .write_fn = writeReg,
    };
}

fn widthBytes(width: conduit.Mmio.Width) u32 {
    return switch (width) {
        .byte => 1,
        .half => 2,
        .word => 4,
        .dword => 8,
    };
}

fn readReg(ctx: ?*anyopaque, off: usize, width: conduit.Mmio.Width) u64 {
    return access(false, widthBytes(width), @intFromPtr(ctx) + off, 0);
}

fn writeReg(ctx: ?*anyopaque, off: usize, width: conduit.Mmio.Width, value: u64) void {
    _ = access(true, widthBytes(width), @intFromPtr(ctx) + off, value); // zippy:ignore discarded_error -- a write gives no value
}

/// Ends a wait that saw `stop`. S-mode cannot jump to the loader, so the hart
/// calls the SBI hart_stop, which also works from M-mode. The hart then parks in
/// `hsm.wait`, which checks `stop` before its first wfi and after each wake.
fn stopped() noreturn {
    asm volatile ("ecall"
        :
        : [fid] "{a6}" (@as(usize, sbi_hart_stop)),
          [eid] "{a7}" (@as(usize, sbi_hsm)),
        : .{ .memory = true });
    unreachable;
}

/// Gives the host `failed` for a panic, from M-mode or S-mode.
pub fn panicked(ret_addr: usize) noreturn {
    asm volatile ("ecall"
        :
        : [ret] "{a0}" (ret_addr),
          [fid] "{a6}" (rt_abi.fid_panic),
          [eid] "{a7}" (rt_abi.eid),
        : .{ .memory = true });
    unreachable;
}

/// Gives the host `failed` for a fatal S-mode trap.
pub fn faulted(cause: usize, pc: usize, value: usize) noreturn {
    asm volatile ("ecall"
        :
        : [cause] "{a0}" (cause),
          [pc] "{a1}" (pc),
          [value] "{a2}" (value),
          [fid] "{a6}" (rt_abi.fid_fault),
          [eid] "{a7}" (rt_abi.eid),
        : .{ .memory = true });
    unreachable;
}

fn jump() noreturn {
    csr.write("mie", 0);
    csr.clear("mstatus", mstatus_mie | mstatus_mprv);
    csr.write("satp", 0);
    asm volatile ("jr %[loader]"
        :
        : [loader] "r" (place.loader),
        : .{ .memory = true });
    unreachable;
}
