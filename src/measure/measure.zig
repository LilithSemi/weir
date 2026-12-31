//! The front end of measured boot. The backend extends each event first: the
//! PCRs of a TPM, or reports 0 and 1 of the Albion enclave through the SBI
//! extend call. The event log then gets the event.

const std = @import("std");
const soc = @import("soc");
const console = @import("../console/console.zig");
const tpm = @import("../tpm/tpm.zig");
const rt_abi = @import("../var/rt_abi.zig");
const log_format = @import("log.zig");
const authenticode = @import("authenticode.zig");
const map = @import("map.zig");
const acpi_qemu = @import("../acpi/qemu.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Backend = enum { tpm, albion };
pub const backend: Backend = if (soc.albion != null) .albion else .tpm;

pub const PCR_FIRMWARE = 0;
pub const PCR_PLATFORM_CONFIG = 1;
pub const PCR_DRIVER = 2;
pub const PCR_BOOT_LOADER = 4;
pub const PCR_BOOT_CONFIG = 5;
pub const PCR_COMMAND_LINE = 12;
pub const PCR_DEBUG = 16;

pub const EV_POST_CODE = log_format.EV_POST_CODE;
pub const EV_SEPARATOR = log_format.EV_SEPARATOR;
pub const EV_EVENT_TAG = log_format.EV_EVENT_TAG;
pub const EV_PLATFORM_CONFIG_FLAGS = log_format.EV_PLATFORM_CONFIG_FLAGS;
pub const EV_TABLE_OF_DEVICES = log_format.EV_TABLE_OF_DEVICES;
pub const EV_IPL = log_format.EV_IPL;
pub const EV_EFI_BOOT_SERVICES_APPLICATION = log_format.EV_EFI_BOOT_SERVICES_APPLICATION;
pub const EV_EFI_BOOT_SERVICES_DRIVER = log_format.EV_EFI_BOOT_SERVICES_DRIVER;
pub const EV_EFI_RUNTIME_SERVICES_DRIVER = log_format.EV_EFI_RUNTIME_SERVICES_DRIVER;

var available = false;
// The log stays here when the platform gives no area for it.
var log_static: [16384]u8 = undefined;
var log_area: []u8 = &log_static;
var log: log_format.Log = .{ .buf = &.{} };

/// Puts the log in an area that an ACPI table points at, so the OS finds it.
/// Call it before init.
pub fn setLogArea(addr: usize, len: usize) void {
    if (len < 512 or addr == 0) return;
    log_area = @as([*]u8, @ptrFromInt(addr))[0..len];
}

// After the first GetEventLog, events also go here. The table is a version
// and an event count, then the events.
var final: ?log_format.FinalEvents = null;
var final_started = false;

pub fn setFinalArea(addr: usize, len: usize) void {
    if (len < 512 or addr == 0) return;
    final = .init(@as([*]u8, @ptrFromInt(addr))[0..len]);
}

/// The CC GetEventLog gives the log up to now. Later events also go to the
/// final events table.
pub fn startFinalEvents() void {
    final_started = final != null;
}

pub fn finalEventsTable() ?usize {
    return if (final) |f| @intFromPtr(f.area.ptr) else null;
}

pub fn init() void {
    switch (backend) {
        .tpm => if (!tpm.init()) return,
        .albion => {},
    }
    available = true;
    log = .init(log_area);
}

pub fn isAvailable() bool {
    return available;
}

fn indexOf(pcr: u32) ?u32 {
    return switch (backend) {
        .tpm => pcr,
        .albion => map.mrIndex(pcr),
    };
}

fn backendExtend(index: u32, digest: *const [32]u8) bool {
    return switch (backend) {
        .tpm => tpm.extend(index, digest),
        .albion => extendReport(map.report(index) orelse return false, digest),
    };
}

// M-mode makes the same ecall as S-mode, so all hashes take the one gate.
fn extendReport(report: u8, digest: *const [32]u8) bool {
    var words: [4]usize = undefined;
    for (&words, 0..) |*w, i| w.* = std.mem.readInt(u64, digest[i * 8 ..][0..8], .little);
    const err = asm volatile ("ecall"
        : [err] "={x10}" (-> usize),
        : [report] "{x10}" (@as(usize, report)),
          [w0] "{x11}" (words[0]),
          [w1] "{x12}" (words[1]),
          [w2] "{x13}" (words[2]),
          [w3] "{x14}" (words[3]),
          [fid] "{x16}" (rt_abi.fid_extend),
          [eid] "{x17}" (rt_abi.eid),
        : .{ .memory = true, .x11 = true });
    return err == 0;
}

/// Extends the register of an event, then logs it. `index` is a PCR with a TPM
/// and a CC register with Albion.
pub fn logExtendIndex(index: u32, event_type: u32, digest: *const [32]u8, event: []const u8) bool {
    if (!available) return false;
    if (!backendExtend(index, digest)) return false;
    log.append(index, event_type, digest, event);
    if (final_started) final.?.append(index, event_type, digest, event);
    return true;
}

pub fn logExtend(pcr: u32, event_type: u32, digest: *const [32]u8, event: []const u8) bool {
    return logExtendIndex(indexOf(pcr) orelse return false, event_type, digest, event);
}

/// Extends a register and adds no event to the log.
pub fn extendOnly(index: u32, digest: *const [32]u8) bool {
    return available and backendExtend(index, digest);
}

/// Logs a hash that an earlier stage put in a PCR, with no extend.
pub fn recordPrior(pcr: u32, event_type: u32, digest: *const [32]u8, desc: []const u8) void {
    if (!available) return;
    log.append(pcr, event_type, digest, desc);
    console.out.print("[tpm] {s} measured by earlier stage -> PCR{d} sha256:", .{ desc, pcr }) catch {};
    tpm.printHex(digest[0..8]);
    console.out.writeAll("...\n") catch {};
}

pub fn measure(pcr: u32, data: []const u8, desc: []const u8) void {
    measureTyped(pcr, EV_EFI_BOOT_SERVICES_APPLICATION, data, desc);
}

pub fn measureTyped(pcr: u32, event_type: u32, data: []const u8, desc: []const u8) void {
    if (!available) return;
    var digest: [32]u8 = undefined;
    Sha256.hash(data, &digest, .{});
    measureDigest(pcr, event_type, &digest, desc, data.len, desc);
}

/// Measures a PE image by its Authenticode hash, so a tool can give the value
/// from the file. Bytes that are not a PE image get a plain SHA-256.
pub fn measureImage(pcr: u32, event_type: u32, image: []const u8, desc: []const u8) void {
    if (!available) return;
    var digest: [32]u8 = undefined;
    authenticode.hash(image, &digest) catch Sha256.hash(image, &digest, .{});
    measureDigest(pcr, event_type, &digest, desc, image.len, desc);
}

/// Measures the load options of an image into PCR 12. The event data is the
/// options, as GRUB logs them.
pub fn loadOptions(options: []const u8) void {
    if (!available) return;
    var digest: [32]u8 = undefined;
    Sha256.hash(options, &digest, .{});
    measureDigest(PCR_COMMAND_LINE, EV_IPL, &digest, options, options.len, "load options");
}

/// An image from LoadImage. A driver goes to PCR 2 and an application to PCR 4.
pub fn loadedImage(image: []const u8) void {
    switch (authenticode.subsystem(image) orelse 0) {
        11 => measureImage(PCR_DRIVER, EV_EFI_BOOT_SERVICES_DRIVER, image, "efi driver"),
        12 => measureImage(PCR_DRIVER, EV_EFI_RUNTIME_SERVICES_DRIVER, image, "efi driver"),
        else => measureImage(PCR_BOOT_LOADER, EV_EFI_BOOT_SERVICES_APPLICATION, image, "efi application"),
    }
}

fn measureDigest(pcr: u32, event_type: u32, digest: *const [32]u8, event: []const u8, len: usize, desc: []const u8) void {
    if (!available) return;
    const done = logExtend(pcr, event_type, digest, event);
    if (backend != .tpm) return;
    if (!done) {
        console.err.print("[tpm] PCR{d} extend failed for {s}\n", .{ pcr, desc }) catch {};
        return;
    }
    console.out.print("[tpm] measured {s} ({d} bytes) -> PCR{d} sha256:", .{ desc, len, pcr }) catch {};
    tpm.printHex(digest[0..8]);
    console.out.writeAll("...\n") catch {};
}

extern var __rodata_end: u8;

/// Measures the code and rodata of Weir into PCR 0, when no earlier stage did.
pub fn measureSelf(ram_base: usize) void {
    const end = @intFromPtr(&__rodata_end);
    if (end <= ram_base) return;
    measureTyped(PCR_FIRMWARE, EV_POST_CODE, @as([*]const u8, @ptrFromInt(ram_base))[0 .. end - ram_base], "weir firmware");
}

/// Extends a known value and reads it back.
pub fn selfTest() void {
    if (backend != .tpm or !available) return;
    measure(PCR_DEBUG, "Weir measured-boot self-test", "self-test");
    tpm.printPcr(PCR_DEBUG);
}

/// Measures the copy of the FSBL handoff record into report 1. The event data
/// is the record, so a verifier checks the digest from the log alone.
pub fn handoff(record: []const u8) void {
    if (backend != .albion or !available) return;
    var digest: [32]u8 = undefined;
    Sha256.hash(record, &digest, .{});
    if (logExtend(PCR_PLATFORM_CONFIG, EV_PLATFORM_CONFIG_FLAGS, &digest, record))
        console.out.writeAll("[measure] handoff -> report 1\n") catch {};
}

var separators_done = false;
var first_program_done = false;
const fdt_magic: u32 = 0xd00dfeed;

// One separator for each register that the backend has for PCR 0 to 7.
const separator_pcrs: []const u32 = switch (backend) {
    .tpm => &.{ 0, 1, 2, 3, 4, 5, 6, 7 },
    .albion => &.{ 0, 4 },
};

/// Logs the separators one time. The call must come before the first boot
/// manager event for PCR 4 or PCR 5.
pub fn separators() void {
    if (!available or separators_done) return;
    separators_done = true;
    logSeparators(false);
}

// The tree and the ACPI tables go into PCR 1 before its separator, so the
// register of PCR 1 gets its separator after them.
fn logSeparators(config: bool) void {
    const separator: [4]u8 = @splat(0);
    var digest: [32]u8 = undefined;
    Sha256.hash(&separator, &digest, .{});
    const config_index = indexOf(PCR_PLATFORM_CONFIG);
    for (separator_pcrs) |pcr| {
        if ((indexOf(pcr) == config_index) == config)
            _ = logExtend(pcr, EV_SEPARATOR, &digest, &separator);
    }
}

/// Measures the tree and the ACPI tables one time, before the first program
/// that Weir starts. A program that changes the tree or a table must measure
/// the change itself.
pub fn beforeFirstProgram(dtb: usize) void {
    if (!available or first_program_done) return;
    first_program_done = true;
    if (dtb != 0) {
        const tree: [*]const u8 = @ptrFromInt(dtb);
        if (std.mem.readInt(u32, tree[0..4], .big) == fdt_magic)
            measureTyped(PCR_PLATFORM_CONFIG, EV_TABLE_OF_DEVICES, tree[0..std.mem.readInt(u32, tree[4..8], .big)], "device tree");
    }
    measureAcpi(acpi_qemu.rsdp());
    logSeparators(true);
}

fn measureAcpi(rsdp: usize) void {
    if (rsdp == 0) return;
    const r: [*]const u8 = @ptrFromInt(rsdp);
    const xsdt: usize = @intCast(std.mem.readInt(u64, r[24..32], .little));
    if (xsdt == 0) return;
    measureTable(xsdt);
    const x: [*]const u8 = @ptrFromInt(xsdt);
    const count = (std.mem.readInt(u32, x[4..8], .little) -| 36) / 8;
    for (0..count) |i| {
        const table: usize = @intCast(std.mem.readInt(u64, x[36 + i * 8 ..][0..8], .little));
        measureTable(table);
        if (table == 0) continue;
        const t: [*]const u8 = @ptrFromInt(table);
        // The FADT points at the DSDT, which is not in the XSDT.
        if (std.mem.eql(u8, t[0..4], "FACP") and std.mem.readInt(u32, t[4..8], .little) >= 148)
            measureTable(@intCast(std.mem.readInt(u64, t[140..148], .little)));
    }
}

fn measureTable(addr: usize) void {
    if (addr == 0) return;
    const t: [*]const u8 = @ptrFromInt(addr);
    var desc = "acpi XXXX".*;
    @memcpy(desc[5..9], t[0..4]);
    measureTyped(PCR_PLATFORM_CONFIG, EV_PLATFORM_CONFIG_FLAGS, t[0..std.mem.readInt(u32, t[4..8], .little)], &desc);
}

pub fn eventLogStart() usize {
    return @intFromPtr(log.buf.ptr);
}

pub fn eventLogLastEntry() usize {
    return @intFromPtr(log.buf.ptr) + log.last_entry;
}

pub fn eventLogLen() usize {
    return log.len;
}

/// True when an event did not fit the log. TCG2 GetEventLog gives it to the OS.
pub fn logTruncated() bool {
    return log.truncated;
}

pub fn eventCount() u32 {
    return log.events;
}
