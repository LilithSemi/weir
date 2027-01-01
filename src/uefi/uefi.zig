//! UEFI boot-services environment built on the real UEFI ABI.
//!
//! Fills the genuine EFI System/Boot/Runtime Services layouts (std.os.uefi,
//! which matches the spec) so an external EFI binary like Limine's
//! BOOTRISCV64.EFI calls our services at the offsets it expects. Unneeded
//! services stub to unsupported/not-found. Routines run in S-mode alongside the
//! app (the PMP grant lets them reach MMIO directly), as real boot services do.

const std = @import("std");
const uefi = std.os.uefi;
const console = @import("../console/console.zig");
const clint = @import("../arch/riscv/clint.zig");
const cpu = @import("../arch/riscv/cpu.zig");
const csr = @import("../arch/riscv/csr.zig");
const var_store = @import("../var/store.zig");
const rt = @import("rt.zig");
const keys = @import("keys.zig");
const handledb = @import("handledb.zig");
const blockio = @import("blockio.zig");
const simplefs = @import("simplefs.zig");
const initrd = @import("initrd.zig");
const page_alloc = @import("page_alloc.zig");
const pe = @import("../loader/pe.zig");
const soc = @import("soc");
const smbios = @import("../smbios/smbios.zig");
const jedec = @import("../smbios/jedec.zig");
const spd_info = @import("../fsbl/spd_info.zig");
const ddr3_window = @import("../fsbl/ddr3_window.zig");
const display = @import("display.zig");
const pci = @import("../pci/pci.zig");
const netboot = @import("../net/netboot.zig");
const unit_id = @import("../drivers/unit_id.zig");
const acpi_qemu = @import("../acpi/qemu.zig");
const mem = @import("../mem.zig");
const measure = @import("../measure/measure.zig");
const tcg2 = @import("../tpm/tcg2.zig");
const cc_measure = @import("cc_measure.zig");
const hwtest_uefi = @import("hwtest.zig");
const time = @import("../time.zig");
const copy_mem = @import("copy_mem.zig");
const config = @import("../config.zig");
const images = @import("images.zig");
const image_ctx = @import("image_ctx.zig");
const timer = @import("timer.zig");
const devpath = @import("devpath.zig");
const builtin = @import("builtin");
const appvol = @import("appvol.zig");
const mode = @import("../arch/riscv/mode.zig");
const rt_abi = @import("../var/rt_abi.zig");
const capsule_format = @import("../capsule/format.zig");
const capsule_apply = @import("../capsule/apply.zig");
const uswid = @import("../uswid.zig");

const Status = uefi.Status;
const tables = uefi.tables;

const SbiReset = enum(usize) { shutdown = 0, cold_reboot = 1, warm_reboot = 2 };

/// Asks the SBI layer for a system reset. The devices that do it are in M-mode.
fn sbiReset(kind: SbiReset) noreturn {
    asm volatile ("ecall"
        :
        : [kind] "{x10}" (@backingInt(kind)),
          [reason] "{x11}" (0),
          [fid] "{x16}" (0),
          [eid] "{x17}" (0x53525354),
        : .{ .x10 = true, .x11 = true, .memory = true });
    cpu.halt();
}

// Memory layout advertised to the app, derived from build-time ram_base (see
// mem.zig). Firmware and loaded image sit low. Pages come from the pool above.
const RAM_BASE = mem.ram_base;
// Usable RAM ceiling. The 256 MiB default is too small for a large netboot
// initrd, so prepare() replaces it with real top-of-RAM from the DTB /memory.
var RAM_END: usize = mem.ram_end_default;
// prepare() sets it. See poolBase.
var page_pool_base: usize = mem.page_pool_base orelse mem.load_base;

// prepare() builds these EFI tables and protocol structs before the app can
// read them, so an undefined start is safe. Zero-init would only add cost.
var system_table: tables.SystemTable = undefined; // zippy:ignore unsafe_undefined
var boot_services: tables.BootServices = undefined; // zippy:ignore unsafe_undefined
var con_out: uefi.protocol.SimpleTextOutput = undefined; // zippy:ignore unsafe_undefined
var con_out_mode: uefi.protocol.SimpleTextOutput.Mode = undefined; // zippy:ignore unsafe_undefined
var con_in: uefi.protocol.SimpleTextInput = undefined; // zippy:ignore unsafe_undefined
var config_table: [16]tables.ConfigurationTable = undefined;
var config_count: usize = 0;
var image_marker: u8 = 0;
var vendor = std.unicode.utf8ToUtf16LeStringLiteral("Lilith Semiconductor Weir").*;

// State an EFI app (the Linux kernel stub) needs: its loaded image, the boot
// hartid, the device tree, and a kernel command line. prepare() fills the
// structs below before the app can read them.
var loaded_image: uefi.protocol.LoadedImage = undefined; // zippy:ignore unsafe_undefined
var end_path: uefi.protocol.DevicePath = undefined; // zippy:ignore unsafe_undefined
var riscv_boot: RiscvBootProtocol = undefined; // zippy:ignore unsafe_undefined
var boot_hartid: usize = 0;
var dtb_addr: usize = 0;
var cmdline = std.unicode.utf8ToUtf16LeStringLiteral("earlycon=sbi console=ttyS0 keep_bootcon").*;
// The size of a sentinel array has the terminator, as LoadedImage wants.
const default_options: []const u8 = std.mem.asBytes(&cmdline);
var load_options: ?[]const u8 = default_options;

/// Set the load options of the first image, as the bytes that LoadedImage
/// gives. Null gives none. The bytes must stay valid while the image runs.
pub fn setLoadOptions(options: ?[]const u8) void {
    load_options = options;
}

// Device tree handed to the OS via the EFI configuration table.
const DEVICE_TREE_GUID = uefi.Guid{
    .time_low = 0xb1b621d5,
    .time_mid = 0xf19c,
    .time_high_and_version = 0x41a5,
    .clock_seq_high_and_reserved = 0x83,
    .clock_seq_low = 0x0b,
    .node = .{ 0xd9, 0x15, 0x2c, 0x69, 0xaa, 0xe0 },
};

// RISCV_EFI_BOOT_PROTOCOL: how the Linux EFI stub learns the boot hartid.
const RISCV_BOOT_GUID = uefi.Guid{
    .time_low = 0xccd15fec,
    .time_mid = 0x6f73,
    .time_high_and_version = 0x4eec,
    .clock_seq_high_and_reserved = 0x83,
    .clock_seq_low = 0x95,
    .node = .{ 0x3e, 0x69, 0xe4, 0xb9, 0x40, 0xbf },
};

// EFI_RT_PROPERTIES_TABLE: tells the OS which runtime services work after
// ExitBootServices. Only the variable services work, and only with a store.
// SetVirtualAddressMap is not in the list, so the OS keeps the runtime region
// at its physical address.
const RT_PROPERTIES_GUID = uefi.Guid{
    .time_low = 0xeb66918a,
    .time_mid = 0x7eef,
    .time_high_and_version = 0x402a,
    .clock_seq_high_and_reserved = 0x84,
    .clock_seq_low = 0x2e,
    .node = .{ 0x93, 0x1d, 0x21, 0xc3, 0x8a, 0xe9 },
};

// ACPI_20_TABLE_GUID: how the OS finds the RSDP in the EFI configuration table.
const ACPI_20_GUID = uefi.Guid{
    .time_low = 0x8868e871,
    .time_mid = 0xe4f1,
    .time_high_and_version = 0x11d3,
    .clock_seq_high_and_reserved = 0xbc,
    .clock_seq_low = 0x22,
    .node = .{ 0x00, 0x80, 0xc7, 0x3c, 0x88, 0x81 },
};

// EFI_SYSTEM_RESOURCE_TABLE_GUID: how the OS finds the ESRT.
const ESRT_GUID = std.mem.bytesToValue(uefi.Guid, &capsule_format.esrt_guid);

const esrt_class = capsule_format.guidFromText(&uswid.tag_id);
const esrt_version = capsule_format.fwVersion(config.version);

/// The OS reads the ESRT after ExitBootServices, so it is in the runtime region.
/// `.rt_data` is no-load, and `prepare` fills it.
var esrt_table: [56]u8 align(8) linksection(".rt_data") = undefined; // zippy:ignore unsafe_undefined

fn setEsrt(last: capsule_format.LastResult) void {
    esrt_table = capsule_format.esrt(esrt_class, esrt_version, last.version, last.status);
}

/// Reads the result that M-mode stored through the S-mode variable path.
fn refreshEsrt() void {
    var data: [8]u8 = undefined;
    var size: usize = data.len;
    var attributes: u32 = 0;
    const found = rt.getVariable(capsule_apply.result_name, &var_store.weir_guid, &attributes, &size, &data) == ok;
    setEsrt(if (found) capsule_format.lastResultOf(attributes, data[0..size]) else capsule_format.lastResultOf(0, &.{}));
}

const RtPropertiesTable = extern struct {
    version: u16,
    length: u16,
    runtime_services_supported: u32,
};

var rt_properties: RtPropertiesTable = .{
    .version = 1,
    .length = 8,
    .runtime_services_supported = 0,
};

const RiscvBootProtocol = extern struct {
    revision: u64,
    get_boot_hartid: *const fn (*RiscvBootProtocol, *usize) callconv(.c) Status,
};

// One allocator over [page_pool_base, RAM_END), shared by AllocatePool and
// AllocatePages. The Linux EFI stub asks for multi-MiB buffers (2 MiB FDT, the
// relocated kernel), so it lives in conventional RAM, not a firmware array.
// prepare() sets it up. Until then it holds no memory.
var pages: page_alloc.PageAllocator = .init(0, 0);
var pool: page_alloc.Pool = .init(&pages);

const Region = struct { start: usize, end: usize };

// The first image, below the pool. The memory map reports it as loader code.
var first_image: Region = .{ .start = 0, .end = 0 };

const image_tag: page_alloc.Tag = .{ .kind = .loader_code, .owner = .firmware };
const boot_data_tag: page_alloc.Tag = .{ .kind = .boot_services_data, .owner = .firmware };
const reserved_tag: page_alloc.Tag = .{ .kind = .reserved, .owner = .firmware };

/// The page pool base for a first image that ends at `image_end`. The small
/// layout has no fixed base. There the pool starts after the image, 2 MiB aligned.
fn poolBase(image_end: usize) usize {
    if (mem.page_pool_base) |base| return base;
    return std.mem.alignForward(usize, @max(image_end, mem.load_base), 0x200000);
}

// The part of [start, end) that lies in the pool, or null.
fn poolPart(start: usize, end: usize) ?Region {
    const s = @max(start, pages.base);
    const e = @min(end, pages.end);
    return if (s < e) .{ .start = s, .end = e } else null;
}

// Linux reserves its image up to the next 2 MiB boundary. A large allocation
// that starts below that boundary would overlap it.
fn pageAlignment(size: usize) usize {
    return if (size >= 0x200000) 0x200000 else 4096;
}

fn wholePages(size: usize) ?usize {
    const padded = std.math.add(usize, size, 4095) catch return null;
    return padded & ~@as(usize, 4095);
}

const ok = @backingInt(Status.success);

// Images loaded through the LoadImage boot service. Each keeps a LoadedImage
// protocol that the caller reads and edits (systemd-boot sets the kernel
// command line on it before StartImage).
var loaded_images: images.Table = .{};

/// Toggle to trace the app's boot-service call sequence.
const trace = false;
fn tr(comptime name: []const u8) void {
    if (trace) console.out.writeAll("[uefi] " ++ name ++ "\n") catch {};
}

/// Generic stub for unimplemented services: returns unsupported.
fn stub() callconv(.c) usize {
    tr("<unimplemented boot service>");
    return @backingInt(Status.unsupported);
}

const not_found = @backingInt(Status.not_found);
const invalid_parameter = @backingInt(Status.invalid_parameter);

fn guidEql(a: *const uefi.Guid, b: *const uefi.Guid) bool {
    return std.mem.eql(u8, std.mem.asBytes(a), std.mem.asBytes(b));
}

fn getBootHartid(self: *RiscvBootProtocol, out: *usize) callconv(.c) usize {
    _ = self;
    out.* = boot_hartid;
    return ok;
}

/// HandleProtocol: look up a protocol interface on a handle in the database.
fn handleProtocol(
    handle: uefi.Handle,
    guid: *const uefi.Guid,
    out: *?*anyopaque,
) callconv(.c) usize {
    const h: *handledb.Handle = @ptrCast(@alignCast(handle));
    if (handledb.handleProtocol(h, guid)) |iface| {
        out.* = iface;
        return ok;
    }
    return not_found;
}

/// OpenProtocol: like HandleProtocol but the out-param may be null (presence test).
fn openProtocol( // zippy:ignore too_many_params UEFI OpenProtocol ABI is fixed
    handle: uefi.Handle,
    guid: *const uefi.Guid,
    out: ?*?*anyopaque,
    agent: uefi.Handle,
    controller: uefi.Handle,
    attr: u32,
) callconv(.c) usize {
    _ = agent;
    _ = controller;
    _ = attr;
    const h: *handledb.Handle = @ptrCast(@alignCast(handle));
    const iface = handledb.handleProtocol(h, guid) orelse return not_found;
    if (out) |o| o.* = iface;
    return ok;
}

/// LocateProtocol: find the first handle carrying `guid` and return its interface.
fn locateProtocol(
    guid: *const uefi.Guid,
    registration: ?*anyopaque,
    out: *?*anyopaque,
) callconv(.c) usize {
    _ = registration;
    if (handledb.locateProtocol(guid)) |iface| {
        out.* = iface;
        return ok;
    }
    return not_found;
}

const search_all_handles: u32 = 0;
const search_by_protocol: u32 = 2;

/// The handles of a LocateHandle search, or null for a search type that Weir
/// does not do. A search by protocol needs a GUID.
fn findHandles(search_type: u32, guid: ?*const uefi.Guid, buf: []*handledb.Handle) ?usize {
    return switch (search_type) {
        search_all_handles => handledb.allHandles(buf),
        search_by_protocol => handledb.locateHandles(guid orelse return null, buf),
        else => null,
    };
}

/// LocateHandle: fill the caller's buffer with matching handles.
fn locateHandle(
    search_type: u32,
    guid: ?*const uefi.Guid,
    key: ?*anyopaque,
    buffer_size: *usize,
    buffer: ?[*]uefi.Handle,
) callconv(.c) usize {
    _ = key;
    var tmp: [32]*handledb.Handle = undefined;
    const n = findHandles(search_type, guid, &tmp) orelse return @backingInt(Status.invalid_parameter);
    const needed = n * @sizeOf(uefi.Handle);
    if (buffer == null or buffer_size.* < needed) {
        buffer_size.* = needed;
        return @backingInt(Status.buffer_too_small);
    }
    var i: usize = 0;
    while (i < n) : (i += 1) buffer.?[i] = @ptrCast(tmp[i]);
    buffer_size.* = needed;
    return if (n > 0) ok else not_found;
}

/// LocateHandleBuffer: like LocateHandle but allocates the result buffer.
fn locateHandleBuffer(
    search_type: u32,
    guid: ?*const uefi.Guid,
    key: ?*anyopaque,
    num: *usize,
    buffer: *[*]uefi.Handle,
) callconv(.c) usize {
    _ = key;
    var tmp: [32]*handledb.Handle = undefined;
    const n = findHandles(search_type, guid, &tmp) orelse return @backingInt(Status.invalid_parameter);
    if (n == 0) return not_found;
    var out: ?*anyopaque = null;
    if (allocatePool(@backingInt(tables.MemoryType.boot_services_data), n * @sizeOf(uefi.Handle), &out) != ok) {
        return @backingInt(Status.out_of_resources);
    }
    const handles: [*]uefi.Handle = @ptrCast(@alignCast(out.?));
    var i: usize = 0;
    while (i < n) : (i += 1) handles[i] = @ptrCast(tmp[i]);
    buffer.* = handles;
    num.* = n;
    return ok;
}

/// ProtocolsPerHandle: the GUIDs on a handle, in a pool buffer.
fn protocolsPerHandle(
    handle: ?uefi.Handle,
    buffer: *[*]*const uefi.Guid,
    count: *usize,
) callconv(.c) usize {
    const h = handledb.fromAddress(@intFromPtr(handle orelse return @backingInt(Status.invalid_parameter))) orelse
        return @backingInt(Status.invalid_parameter);
    const entries = handledb.protocols(h) orelse return @backingInt(Status.invalid_parameter);
    var out: ?*anyopaque = null;
    if (allocatePool(@backingInt(tables.MemoryType.boot_services_data), @max(entries.len, 1) * @sizeOf(*const uefi.Guid), &out) != ok) {
        return @backingInt(Status.out_of_resources);
    }
    const guids: [*]*const uefi.Guid = @ptrCast(@alignCast(out.?));
    for (entries, 0..) |*e, i| guids[i] = @ptrCast(@alignCast(&e.guid));
    buffer.* = guids;
    count.* = entries.len;
    return ok;
}

/// LocateDevicePath: the handle with `guid` whose device path is the longest
/// prefix of `dp.*`, as UEFI says. `dp.*` moves past the prefix. The Linux EFI
/// stub finds its initrd this way, from Weir or from a boot loader.
fn locateDevicePath(
    guid: ?*const uefi.Guid,
    dp: ?*?*const anyopaque,
    device: ?*?uefi.Handle,
) callconv(.c) usize {
    const g = guid orelse return invalid_parameter;
    const path_ptr = dp orelse return invalid_parameter;
    const start = path_ptr.* orelse return invalid_parameter;
    const view = @as([*]const u8, @ptrCast(start))[0..devpath.max_len];
    const path = view[0 .. devpath.totalLen(view) orelse return invalid_parameter];
    var hs: [handledb.max_handles]*handledb.Handle = undefined;
    const n = @min(handledb.locateHandles(g, &hs), hs.len);
    var prefixes: [hs.len][]const u8 = undefined;
    for (hs[0..n], prefixes[0..n]) |h, *p| p.* = handlePath(h);
    const i = devpath.longestNodePrefix(path, prefixes[0..n]) orelse return not_found;
    const out = device orelse return invalid_parameter;
    out.* = @ptrCast(hs[i]);
    path_ptr.* = @ptrFromInt(@intFromPtr(start) + prefixes[i].len);
    return ok;
}

/// The device path of `h` without its end node. Empty when it has none.
fn handlePath(h: *handledb.Handle) []const u8 {
    const iface: [*]const u8 = @ptrCast(handledb.handleProtocol(h, &uefi.protocol.DevicePath.guid) orelse return &.{});
    const own = iface[0..devpath.max_len];
    return own[0 .. devpath.instanceLen(own) orelse 0];
}

/// InstallProtocolInterface: a driver (or Weir) adds a protocol to a handle.
fn installProtocolInterface(
    handle: *?*anyopaque,
    guid: *const uefi.Guid,
    itype: u32,
    interface: *anyopaque,
) callconv(.c) usize {
    _ = itype;
    const existing: ?*handledb.Handle = if (handle.*) |hp| handledb.fromAddress(@intFromPtr(hp)) orelse return invalid_parameter else null;
    const h = handledb.install(existing, guid, interface) orelse
        return @backingInt(Status.out_of_resources);
    handle.* = @ptrCast(h);
    return ok;
}

/// InstallMultipleProtocolInterfaces: install a null-terminated list of
/// (guid, interface) pairs on one handle, creating it when `*handle` is null.
/// systemd-boot registers the Linux initrd with it (a Device Path plus a
/// LoadFile2 on a fresh handle).
fn installMultipleProtocolInterfaces(handle: *?*anyopaque, ...) callconv(.c) usize {
    var va = @cVaStart();
    defer @cVaEnd(&va);
    while (true) {
        const guid = @cVaArg(&va, ?*const uefi.Guid) orelse break;
        const interface = @cVaArg(&va, *anyopaque);
        const existing: ?*handledb.Handle = if (handle.*) |hp| handledb.fromAddress(@intFromPtr(hp)) orelse return invalid_parameter else null;
        const h = handledb.install(existing, guid, interface) orelse
            return @backingInt(Status.out_of_resources);
        handle.* = @ptrCast(h);
    }
    return ok;
}

/// A handle with no protocol left is gone, as UEFI says. The handles of the
/// images stay until UnloadImage.
fn dropIfEmpty(h: *handledb.Handle) void {
    if (h == image_handle or loaded_images.find(h) != null) return;
    if (handledb.protocols(h).?.len == 0) handledb.destroy(h);
}

/// UninstallProtocolInterface: remove a protocol that an app installed.
fn uninstallProtocolInterface(handle: ?*anyopaque, guid: ?*const uefi.Guid, interface: ?*anyopaque) callconv(.c) usize {
    const h = handledb.fromAddress(@intFromPtr(handle orelse return invalid_parameter)) orelse return invalid_parameter;
    const g = guid orelse return invalid_parameter;
    if (!handledb.uninstall(h, g, interface orelse return not_found)) return not_found;
    dropIfEmpty(h);
    return ok;
}

const Pair = struct { guid: *const uefi.Guid, interface: *anyopaque };

/// UninstallMultipleProtocolInterfaces: remove a null-terminated list of
/// (guid, interface) pairs. It removes all of them or none.
fn uninstallMultipleProtocolInterfaces(handle: ?*anyopaque, ...) callconv(.c) usize {
    var va = @cVaStart();
    defer @cVaEnd(&va);
    const h = handledb.fromAddress(@intFromPtr(handle orelse return invalid_parameter)) orelse return invalid_parameter;
    var pairs: [handledb.max_protocols]Pair = undefined;
    var n: usize = 0;
    while (@cVaArg(&va, ?*const uefi.Guid)) |guid| {
        const interface = @cVaArg(&va, ?*anyopaque) orelse return invalid_parameter;
        if (n == pairs.len) return invalid_parameter;
        pairs[n] = .{ .guid = guid, .interface = interface };
        n += 1;
    }
    for (pairs[0..n], 0..) |p, i| {
        if (!handledb.has(h, p.guid, p.interface)) return invalid_parameter;
        // A pair that comes twice can not be removed twice.
        for (pairs[0..i]) |q| if (q.interface == p.interface and guidEql(q.guid, p.guid)) return invalid_parameter;
    }
    for (pairs[0..n]) |p| _ = handledb.uninstall(h, p.guid, p.interface);
    dropIfEmpty(h);
    return ok;
}

/// InstallConfigurationTable: add, replace, or remove a config table entry. The
/// Linux EFI stub uses it for the memreserve table and to update the device tree.
fn installConfigurationTable(guid: *const uefi.Guid, table: ?*anyopaque) callconv(.c) usize {
    var i: usize = 0;
    while (i < config_count) : (i += 1) {
        if (!guidEql(&config_table[i].vendor_guid, guid)) continue;
        if (table) |t| {
            config_table[i].vendor_table = t;
        } else {
            var j = i;
            while (j + 1 < config_count) : (j += 1) config_table[j] = config_table[j + 1];
            config_count -= 1;
        }
        system_table.number_of_table_entries = config_count;
        return ok;
    }
    if (table) |t| {
        if (config_count >= config_table.len) return @backingInt(Status.out_of_resources);
        config_table[config_count] = .{ .vendor_guid = guid.*, .vendor_table = t };
        config_count += 1;
        system_table.number_of_table_entries = config_count;
        return ok;
    }
    return not_found;
}

/// Stub for the SimpleTextOutput controls we treat as no-ops.
fn textOk() callconv(.c) usize {
    return ok;
}

/// Point every pointer field of a table at a stub, leaving `hdr` alone.
fn stubAll(comptime T: type, table: *T) void {
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, field_type| {
        if (comptime std.mem.eql(u8, name, "hdr")) continue;
        if (comptime @typeInfo(field_type) == .pointer) {
            @field(table.*, name) = @ptrFromInt(@intFromPtr(&stub));
        }
    }
}

/// Install typed implementations into a service table. Each field of `impls`
/// names the table field it fills.
fn install(table: anytype, impls: anytype) void {
    inline for (@typeInfo(@TypeOf(impls)).@"struct".field_names) |name| {
        @field(table.*, name) = @ptrFromInt(@intFromPtr(@field(impls, name)));
    }
}

// --- Simple Text Output -----------------------------------------------------

fn outResetOut(self: *uefi.protocol.SimpleTextOutput, extended: bool) callconv(.c) usize {
    _ = self;
    _ = extended;
    return ok;
}

// --- Simple Text Input (a bootloader needs an input device to exist) --------

fn inReset(self: *uefi.protocol.SimpleTextInput, verify: bool) callconv(.c) usize {
    _ = self;
    _ = verify;
    return ok;
}

// EFI_INPUT_KEY: the 4-byte keystroke the basic Simple Text Input fills. Kept
// local so it stays 4 bytes, apart from the wider Ex key data.
const InputKey = extern struct { scan_code: u16, unicode_char: u16 };

fn inReadKey(self: *uefi.protocol.SimpleTextInput, key: *anyopaque) callconv(.c) usize {
    _ = self;
    fillKeys();
    if (key_queue.len == 0) return @backingInt(Status.not_ready);

    // Give a partial escape sequence the same window as the keys at boot. Past
    // the window a lone ESC is the Escape key.
    const deadline = clint.time() + timerTicks(keys.sequence_window_us * 10);
    var dec = key_queue.take(false);
    while (dec.used == 0) {
        fillKeys();
        if (key_queue.len == 0) return @backingInt(Status.not_ready);
        dec = key_queue.take(clint.time() >= deadline);
    }

    const k: *InputKey = @ptrCast(@alignCast(key));
    k.* = .{ .scan_code = dec.scan, .unicode_char = dec.char };
    // A consumed-but-unmapped sequence (scan and char both zero) is not a key.
    if (dec.scan == 0 and dec.char == 0) return @backingInt(Status.not_ready);
    return ok;
}

fn outString(self: *uefi.protocol.SimpleTextOutput, str: [*:0]const u16) callconv(.c) usize {
    _ = self;
    var i: usize = 0;
    while (str[i] != 0) : (i += 1) {
        const c = str[i];
        console.out.writeByte(if (c < 0x80) @truncate(c) else '?') catch {};
    }
    return ok;
}

// --- Boot Services ----------------------------------------------------------

fn allocatePool(pool_type: u32, size: usize, buffer: *?*anyopaque) callconv(.c) usize {
    tr("allocatePool");
    const kind = page_alloc.Kind.fromEfi(pool_type) orelse return @backingInt(Status.invalid_parameter);
    const addr = pool.alloc(size, kind) orelse return @backingInt(Status.out_of_resources);
    buffer.* = @ptrFromInt(addr);
    if (trace) console.out.print("[uefi]   -> pool at {x} size={d}\n", .{ addr, size }) catch {};
    return ok;
}

fn freePool(buffer: *anyopaque) callconv(.c) usize {
    const addr = @intFromPtr(buffer);
    if (trace) console.out.print("[uefi] freePool at={x}\n", .{addr}) catch {};
    return if (pool.free(addr)) ok else @backingInt(Status.invalid_parameter);
}

fn allocatePages(alloc_type: u32, mem_type: u32, page_count: usize, memory: *usize) callconv(.c) usize {
    const kind = page_alloc.Kind.fromEfi(mem_type) orelse return @backingInt(Status.invalid_parameter);
    const tag: page_alloc.Tag = .{ .kind = kind, .owner = .caller };
    const out_of_resources = @backingInt(Status.out_of_resources);
    if (trace) console.out.print(
        "[uefi] allocatePages type={d} pages={d} at={x}\n",
        .{ alloc_type, page_count, memory.* },
    ) catch {};
    const size = std.math.mul(usize, page_count, 4096) catch return out_of_resources;
    const limit: usize = switch (alloc_type) {
        // AllocateAnyPages
        0 => pages.end,
        // AllocateMaxAddress: the block ends at or below memory.*.
        1 => memory.* +| 1,
        // AllocateAddress: reject placements outside RAM or onto the running
        // firmware. The part in the pool must be free and page aligned. The
        // part below the pool is not managed.
        2 => {
            const req = memory.*;
            const end = std.math.add(usize, req, size) catch return out_of_resources;
            if (req < FW_RESERVED_END or end > RAM_END) return out_of_resources;
            if (poolPart(req, end)) |p| {
                if (!pages.allocAt(p.start, p.end - p.start, tag)) return not_found;
            }
            if (trace) console.out.print("[uefi]   -> pages at {x}\n", .{req}) catch {};
            return ok;
        },
        else => return @backingInt(Status.invalid_parameter),
    };
    const addr = pages.alloc(size, pageAlignment(size), limit, tag) orelse return out_of_resources;
    memory.* = addr;
    if (trace) console.out.print("[uefi]   -> pages at {x}\n", .{addr}) catch {};
    return ok;
}

// A range outside the pool is accepted and left alone. In the pool, only pages
// that AllocatePages gave out can be freed.
fn freePages(memory: usize, page_count: usize) callconv(.c) usize {
    if (trace) console.out.print("[uefi] freePages at={x} pages={d}\n", .{ memory, page_count }) catch {};
    if (memory % 4096 != 0) return @backingInt(Status.invalid_parameter);
    const size = std.math.mul(usize, page_count, 4096) catch return @backingInt(Status.invalid_parameter);
    const end = std.math.add(usize, memory, size) catch return @backingInt(Status.invalid_parameter);
    if (poolPart(memory, end)) |p| {
        if (!pages.free(p.start, p.end - p.start, .caller)) return not_found;
    }
    return ok;
}

// Weir itself (code + bss) lives below this line. The firmware keeps running in
// M-mode after the OS starts, so the OS must reserve this region.
const FW_RESERVED_END = mem.fw_reserved_end;

/// The runtime region, when it lies in order inside the firmware reserved
/// window. Else the memory map reports the window as one reserved region.
fn runtimeRegion() ?rt.Bounds {
    const r = rt.bounds();
    const in_place = RAM_BASE <= r.text_start and r.text_start <= r.text_end and
        r.text_end == r.data_start and r.data_start <= r.data_end and r.data_end <= FW_RESERVED_END;
    return if (in_place) r else null;
}

// EFI_MEMORY_WB: ordinary writeback cacheable RAM. EFI_MEMORY_RUNTIME: the OS
// maps the range to call the runtime services.
const attr_wb: u64 = 0x8;
const attr_runtime: u64 = 1 << 63;

/// Builds the memory map. With no buffer it only counts, so the size query and
/// the fill give the same map. A descriptor joins its lower neighbour when both
/// have the same type and attributes.
const MapWriter = struct {
    out: ?[*]tables.MemoryDescriptor,
    count: usize = 0,
    last_type: tables.MemoryType = .reserved_memory_type,
    last_attr: u64 = 0,
    last_end: usize = 0,

    fn add(w: *MapWriter, t: tables.MemoryType, start: usize, end: usize, attr: u64) void {
        std.debug.assert(start <= end);
        if (start == end) return;
        // The map has no gap and no overlap, from RAM_BASE through the pool.
        std.debug.assert(start == if (w.count == 0) RAM_BASE else w.last_end);
        const n = (end - start) / 4096;
        if (w.count > 0 and t == w.last_type and attr == w.last_attr and start == w.last_end) {
            if (w.out) |o| o[w.count - 1].number_of_pages += n;
        } else {
            if (w.out) |o| o[w.count] = .{
                .type = t,
                .physical_start = start,
                .virtual_start = 0,
                .number_of_pages = n,
                .attribute = @bitCast(attr),
            };
            w.count += 1;
        }
        w.last_type = t;
        w.last_attr = attr;
        w.last_end = end;
    }
};

fn memoryType(kind: page_alloc.Kind) tables.MemoryType {
    return switch (kind) {
        .reserved => .reserved_memory_type,
        .loader_code => .loader_code,
        .loader_data => .loader_data,
        .boot_services_code => .boot_services_code,
        .boot_services_data => .boot_services_data,
        .runtime_services_code => .runtime_services_code,
        .runtime_services_data => .runtime_services_data,
        .acpi_reclaim => .acpi_reclaim_memory,
        .acpi_nvs => .acpi_memory_nvs,
    };
}

fn writeMap(w: *MapWriter) void {
    const have_acpi = acpi_qemu.rsdp() != 0;
    // In the small layout the ACPI pool is the top of the firmware window.
    const acpi_in_window = mem.acpi_pool_base < FW_RESERVED_END;
    const reserved_end = if (have_acpi and acpi_in_window) acpi_qemu.POOL_BASE else FW_RESERVED_END;
    const acpi_end = acpi_qemu.POOL_BASE + acpi_qemu.POOL_SIZE;

    // The running firmware: reserved so the OS never reclaims it. The OS maps
    // the runtime code and data to call the variable services.
    if (runtimeRegion()) |r| {
        w.add(.reserved_memory_type, RAM_BASE, r.text_start, attr_wb);
        w.add(.runtime_services_code, r.text_start, r.text_end, attr_wb | attr_runtime);
        w.add(.runtime_services_data, r.data_start, r.data_end, attr_wb | attr_runtime);
        w.add(.reserved_memory_type, r.data_end, reserved_end, attr_wb);
    } else {
        w.add(.reserved_memory_type, RAM_BASE, reserved_end, attr_wb);
    }
    // The linked ACPI tables: reclaimable once the OS has parsed them.
    if (have_acpi and acpi_in_window) w.add(.acpi_reclaim_memory, acpi_qemu.POOL_BASE, acpi_end, attr_wb);
    // Low boot allocations up to the ACPI pool if present. The first image in
    // this region is loader code.
    const bsd_end = if (have_acpi and !acpi_in_window) acpi_qemu.POOL_BASE else page_pool_base;
    const image_start = @min(@max(first_image.start, FW_RESERVED_END), bsd_end);
    const image_end = @min(@max(first_image.end, image_start), bsd_end);
    w.add(.boot_services_data, FW_RESERVED_END, image_start, attr_wb);
    w.add(.loader_code, image_start, image_end, attr_wb);
    w.add(.boot_services_data, image_end, bsd_end, attr_wb);
    if (have_acpi and !acpi_in_window) w.add(.acpi_reclaim_memory, acpi_qemu.POOL_BASE, acpi_end, attr_wb);
    // The pool: free memory is conventional, allocated memory has its tag.
    var it = pages.walk();
    while (it.next()) |s| {
        const tag = s.tag orelse {
            w.add(.conventional_memory, s.start, s.end, attr_wb);
            continue;
        };
        const runtime = tag.kind == .runtime_services_code or tag.kind == .runtime_services_data;
        w.add(memoryType(tag.kind), s.start, s.end, if (runtime) attr_wb | attr_runtime else attr_wb);
    }
}

// The map key is the allocator generation, so any change to the map gives a new key.
fn getMemoryMap(
    mmap_size: *usize,
    mmap: ?[*]u8,
    map_key: *usize,
    desc_size: *usize,
    desc_ver: *u32,
) callconv(.c) usize {
    tr("getMemoryMap");
    var counter: MapWriter = .{ .out = null };
    writeMap(&counter);
    const needed = counter.count * @sizeOf(tables.MemoryDescriptor);
    desc_size.* = @sizeOf(tables.MemoryDescriptor);
    desc_ver.* = 1;
    if (mmap == null or mmap_size.* < needed) {
        mmap_size.* = needed;
        return @backingInt(Status.buffer_too_small);
    }
    var w: MapWriter = .{ .out = @ptrCast(@alignCast(mmap.?)) };
    writeMap(&w);
    std.debug.assert(w.count == counter.count);
    mmap_size.* = needed;
    map_key.* = pages.generation;
    return ok;
}

fn copyMem(dest: [*]u8, src: [*]const u8, len: usize) callconv(.c) void {
    // The Linux EFI stub routes memmove through CopyMem; preserve overlap
    // semantics while using aligned 64-bit operations on the River DDR path.
    copy_mem.copyMem(dest, src, len);
}

fn setMem(buffer: [*]u8, size: usize, value: u8) callconv(.c) void {
    @memset(buffer[0..size], value);
}

fn stall(microseconds: usize) callconv(.c) usize {
    tr("stall");
    // 1 microsecond is 10 UEFI timer units (100 ns each). timerTicks turns those
    // into CLINT ticks through the SoC timebase, so the delay holds on a board
    // whose mtime does not run at 10 MHz.
    const target = clint.time() + timerTicks(@as(u64, microseconds) * 10);
    while (clint.time() < target) pollTimers();
    return ok;
}

fn setWatchdogTimer(
    timeout: usize,
    code: u64,
    data_size: usize,
    data: ?[*]const u16,
) callconv(.c) usize {
    tr("setWatchdogTimer");
    _ = timeout;
    _ = code;
    _ = data_size;
    _ = data;
    return ok;
}

/// Stops the boot devices before an OS takes the machine. ExitBootServices
/// calls it, and so does a kernel that boots with no EFI tables.
pub fn stopBootDevices() void {
    display.stop();
    pci.exitBootServices();
}

fn exitBootServices(image: uefi.Handle, map_key: usize) callconv(.c) usize {
    tr("exitBootServices");
    _ = image;
    // A key from an earlier map: the caller gets the map again and retries.
    if (map_key != pages.generation) return @backingInt(Status.invalid_parameter);
    // The application takes over the machine. Only the variable services stay.
    // A second call does the same work again, so a retry is safe.
    stopBootDevices();
    _ = weir_exit_boot_services();
    rt.seal();
    // From here the first image cannot go back to the boot manager.
    mode.endImageReturn();
    const info = @typeInfo(tables.RuntimeServices).@"struct";
    inline for (info.field_names, info.field_types) |name, field_type| {
        if (comptime @typeInfo(field_type) == .pointer and !rt.keepsAtRuntime(name)) {
            @field(rt.table, name) = @ptrFromInt(@intFromPtr(&rt.unsupported));
        }
    }
    fixCrc(tables.RuntimeServices, &rt.table.hdr, &rt.table);
    return ok;
}

const CapsuleList = ?[*]const ?*const tables.CapsuleHeader;

/// Gives success when each header is an FMP capsule.
fn checkCapsules(headers: CapsuleList, count: usize) usize {
    const list = headers orelse return invalid_parameter;
    if (count == 0) return invalid_parameter;
    for (list[0..count]) |h| {
        const header = h orelse return invalid_parameter;
        if (!std.mem.eql(u8, std.mem.asBytes(&header.capsule_guid), &capsule_format.fmp_capsule_guid)) return @backingInt(Status.unsupported);
    }
    return ok;
}

fn capsuleCall(addr: usize, len: usize) Status {
    var value: usize = undefined;
    const err = asm volatile ("ecall"
        : [err] "={x10}" (-> usize),
          [value] "={x11}" (value),
        : [addr] "{x10}" (addr),
          [len] "{x11}" (len),
          [fid] "{x16}" (rt_abi.fid_capsule),
          [eid] "{x17}" (rt_abi.eid),
        : .{ .memory = true });
    return rt_abi.capsuleStatus(err, value);
}

/// UpdateCapsule: M-mode writes each capsule to flash before the call returns.
/// The scatter list is for a capsule that waits for a reset, so it is not used.
fn updateCapsule(headers: CapsuleList, count: usize, scatter: u64) callconv(.c) usize {
    _ = scatter;
    if (capsule_apply.region == null) return @backingInt(Status.unsupported);
    const checked = checkCapsules(headers, count);
    if (checked != ok) return checked;
    var first: Status = .success;
    for (headers.?[0..count]) |h| {
        const header = h.?;
        const status = capsuleCall(@intFromPtr(header), header.capsule_image_size);
        if (first == .success) first = status;
    }
    refreshEsrt();
    return @backingInt(first);
}

fn queryCapsuleCapabilities(headers: CapsuleList, count: usize, max_size: *u64, reset_type: *u32) callconv(.c) usize {
    const r = capsule_apply.region orelse return @backingInt(Status.unsupported);
    const checked = checkCapsules(headers, count);
    if (checked != ok) return checked;
    max_size.* = r.size + 4096;
    reset_type.* = 0;
    return ok;
}

fn raiseTpl(new_tpl: usize) callconv(.c) usize {
    _ = new_tpl;
    return 0; // old TPL
}

fn restoreTpl(old_tpl: usize) callconv(.c) void {
    _ = old_tpl;
}

extern fn weirPayloadReturn() callconv(.c) noreturn;

// The SBI image returned call of the first image. M-mode accepts the call only
// from the ecall at weir_image_returned_ecall.
comptime {
    if (builtin.cpu.arch == .riscv64) asm (std.fmt.comptimePrint(
            \\.pushsection .text.weir_image_returned, "ax", @progbits
            \\.balign 4
            \\.globl weir_image_returned
            \\.type weir_image_returned, @function
            \\weir_image_returned:
            \\  li a6, {d}
            \\  li a7, {d}
            \\.globl weir_image_returned_ecall
            \\weir_image_returned_ecall:
            \\  ecall
            \\  ret
            \\.size weir_image_returned, . - weir_image_returned
            \\.popsection
        , .{ rt_abi.fid_image_returned, rt_abi.eid }));
}

extern fn weir_image_returned(status: usize) callconv(.c) usize;

// The SBI call that gives load and store access faults back to S-mode.
comptime {
    if (builtin.cpu.arch == .riscv64) asm (std.fmt.comptimePrint(
            \\.pushsection .text.weir_exit_boot_services, "ax", @progbits
            \\.balign 4
            \\.globl weir_exit_boot_services
            \\.type weir_exit_boot_services, @function
            \\weir_exit_boot_services:
            \\  li a6, {d}
            \\  li a7, {d}
            \\  ecall
            \\  ret
            \\.size weir_exit_boot_services, . - weir_exit_boot_services
            \\.popsection
        , .{ rt_abi.fid_exit_boot_services, rt_abi.eid }));
}

extern fn weir_exit_boot_services() callconv(.c) usize;

// The call that runFirst made into the first image.
var first_ctx: image_ctx.Context = undefined; // zippy:ignore unsafe_undefined
var first_entry: usize = 0;
var first_running = false;

/// Sets the entry that runFirst calls.
pub fn setFirstImage(entry: usize) void {
    first_entry = entry;
}

/// The S-mode entry of the first image. It calls the image, and a return or
/// an Exit gives the status to the boot manager in M-mode through the SBI.
/// After ExitBootServices M-mode refuses the call, and Weir asks for a shutdown.
pub fn runFirst(image: uefi.Handle, table: *anyopaque) callconv(.c) noreturn {
    first_running = true;
    pci.guardSelftest("s-mode");
    const status = image_ctx.call(&first_ctx, first_entry, image, table);
    first_running = false;
    _ = weir_image_returned(status);
    weirPayloadReturn();
}

/// Exit: return from the StartImage call of the running image, with `status`
/// and the exit data. The data is pool memory that the StartImage caller frees.
fn exitApp(
    image: uefi.Handle,
    status: usize,
    data_size: usize,
    data: ?*const anyopaque,
) callconv(.c) usize {
    tr("exit");
    // The first image has no StartImage call to return to. Its Exit does what
    // a return from its entry does.
    if (loaded_images.current == null and image == imageHandle()) {
        if (first_running) image_ctx.restore(&first_ctx, status);
        weirPayloadReturn();
    }
    const h = handledb.fromAddress(@intFromPtr(image)) orelse return @backingInt(Status.invalid_parameter);
    const slot = loaded_images.exiting(h) orelse return @backingInt(Status.invalid_parameter);
    // Exit data comes with an error status only.
    const keep_data = status != ok and data != null;
    slot.exit_data_size = if (keep_data) data_size else 0;
    slot.exit_data = if (keep_data) data else null;
    image_ctx.restore(&slot.ctx, status);
}

// --- Image loading ----------------------------------------------------------

/// Reads a whole file of a volume that has no FAT driver. It sets `out` to the
/// file bytes, which must stay valid until LoadImage returns.
pub const VolumeReader = *const fn (path: []const u8, out: *[]const u8) bool;

var reader_volume: ?*handledb.Handle = null;
var volume_reader: ?VolumeReader = null;

/// LoadImage reads a path on the volume of `handle` through `read`. The other
/// paths go to the FAT volume that the path names.
pub fn setVolumeReader(handle: *handledb.Handle, read: VolumeReader) void {
    reader_volume = handle;
    volume_reader = read;
}

// The handle that the boot manager published for the boot device.
var boot_device: ?*handledb.Handle = null;

pub fn setBootDevice(handle: *handledb.Handle) void {
    boot_device = handle;
}

/// Where a LoadImage device path points: the volume handle whose device path
/// is the longest prefix, or null, and the offset of the file path node.
const ImageSource = struct { volume: ?*handledb.Handle, path: []const u8, file_at: usize };

fn imageSource(device_path: *const anyopaque) ?ImageSource {
    const view = @as([*]const u8, @ptrCast(device_path))[0..devpath.max_len];
    const path = view[0 .. devpath.totalLen(view) orelse return null];
    var hs: [32]*handledb.Handle = undefined;
    const guid = &uefi.protocol.DevicePath.guid;
    const n = @min(handledb.locateHandles(guid, &hs), hs.len);
    var prefixes: [hs.len][]const u8 = undefined;
    for (hs[0..n], prefixes[0..n]) |h, *p| p.* = handlePath(h);
    if (devpath.longestPrefix(path, prefixes[0..n])) |i| {
        return .{ .volume = hs[i], .path = path, .file_at = prefixes[i].len };
    }
    const file_at = devpath.firstFilePath(path) orelse return null;
    return .{ .volume = null, .path = path, .file_at = file_at };
}

/// LoadImage: load an EFI image from an explicit source buffer or from the file
/// that `device_path` names. The image lands in a fresh region so it never
/// overwrites the still-running caller at LOAD_BASE.
fn loadImage( // zippy:ignore too_many_params UEFI LoadImage ABI is fixed
    boot_policy: bool,
    parent: uefi.Handle,
    device_path: ?*const anyopaque,
    source_buffer: ?[*]const u8,
    source_size: usize,
    out_handle: *uefi.Handle,
) callconv(.c) usize {
    _ = boot_policy;
    tr("loadImage");

    const source: ?ImageSource = if (device_path) |dp| imageSource(dp) else null;
    // A file path too long for the slot fails a load by path. A load from a
    // buffer gives the image the end path.
    const path_fits = if (source) |s| s.path.len - s.file_at <= images.file_path_max else false;
    if (source != null and source_buffer == null and !path_fits) return @backingInt(Status.out_of_resources);

    // The image bytes: an explicit buffer, or the file the device path names.
    // A FAT file goes to a scratch block that is freed once the image is loaded.
    var scratch: ?Region = null;
    defer if (scratch) |s| {
        _ = pages.free(s.start, s.end - s.start, .firmware);
    };
    const src: []const u8 = if (source_buffer) |sb| blk: {
        if (source_size == 0) return @backingInt(Status.invalid_parameter);
        break :blk sb[0..source_size];
    } else blk: {
        if (device_path == null) return @backingInt(Status.invalid_parameter);
        const s = source orelse return not_found;
        var name_buf: [256]u8 = undefined;
        const path = devpath.fileName(s.path, s.file_at, &name_buf) orelse return not_found;
        if (s.volume != null and s.volume == reader_volume) {
            var bytes: []const u8 = &.{};
            if (!volume_reader.?(path, &bytes)) return not_found;
            break :blk bytes;
        }
        const fsize = simplefs.fileSize(s.volume, path) orelse return not_found;
        const ssize = wholePages(fsize) orelse return @backingInt(Status.out_of_resources);
        const sbase = pages.alloc(ssize, 4096, pages.end, boot_data_tag) orelse return @backingInt(Status.out_of_resources);
        scratch = .{ .start = sbase, .end = sbase + ssize };
        const sbuf = @as([*]u8, @ptrFromInt(sbase))[0..fsize];
        const got = simplefs.readFile(s.volume, path, sbuf) orelse return @backingInt(Status.device_error);
        if (got != fsize) return @backingInt(Status.device_error);
        break :blk sbuf;
    };

    // Place the image in a fresh pool block, aligned as AllocatePages aligns a
    // block of its size. The block stays allocated until UnloadImage.
    // The hash is of the bytes that the load reads next, before relocation.
    measure.loadedImage(src);
    const image_size = pe.sizeOf(src) catch return @backingInt(Status.load_error);
    const block_size = wholePages(image_size) orelse return @backingInt(Status.out_of_resources);
    const base = pages.alloc(block_size, pageAlignment(block_size), pages.end, image_tag) orelse return @backingInt(Status.out_of_resources);
    var keep_image = false;
    defer if (!keep_image) {
        _ = pages.free(base, block_size, .firmware);
    };
    const loaded = pe.loadAt(src, base, image_size) catch return @backingInt(Status.load_error);

    const slot = loaded_images.claim() orelse return @backingInt(Status.out_of_resources);
    const h = slot.handle.?;
    keep_image = true;
    slot.entry = loaded.entry;
    slot.block_start = base;
    slot.block_end = base + block_size;
    var file_path: *uefi.protocol.DevicePath = &end_path;
    var device_handle = loaded_image.device_handle;
    if (source) |s| {
        if (path_fits) {
            const node = s.path[s.file_at..];
            @memcpy(slot.file_path[0..node.len], node);
            file_path = @ptrCast(&slot.file_path);
        }
        if (s.volume) |v| device_handle = @ptrCast(v);
    }
    // The caller reads the LoadedImage of the new image and sets its load
    // options before StartImage, so publish one on the new handle.
    slot.li = .{
        .revision = 0x1000,
        .parent_handle = parent,
        .system_table = &system_table,
        .device_handle = device_handle,
        .file_path = file_path,
        .reserved = @ptrCast(&image_marker),
        .load_options_size = 0,
        .load_options = null,
        .image_base = @ptrFromInt(loaded.base),
        .image_size = loaded.size,
        .image_code_type = .loader_code,
        .image_data_type = .loader_data,
        ._unload = @ptrFromInt(@intFromPtr(&stub)),
    };
    addProtocol(h, &uefi.protocol.LoadedImage.guid, &slot.li);
    out_handle.* = @ptrCast(h);
    return ok;
}

fn ticksToUs(ticks: u64) u64 {
    return if (soc.timebase_hz == 0) 0 else ticks * 1_000_000 / soc.timebase_hz;
}

/// StartImage: enter a loaded image in S-mode with a0 = its image handle and
/// a1 = the system table. A return from the entry and an Exit both come back
/// here with the status. A kernel that calls ExitBootServices never returns.
fn startImage(image: uefi.Handle, exit_data_size: ?*usize, exit_data: ?*?*const anyopaque) callconv(.c) usize {
    tr("startImage");
    const slot = loaded_images.findAddress(@intFromPtr(image)) orelse return @backingInt(Status.invalid_parameter);
    if (slot.started) return @backingInt(Status.invalid_parameter);
    slot.exit_data_size = 0;
    slot.exit_data = null;
    if (slot.li.load_options) |options| if (slot.li.load_options_size != 0) {
        measure.loadOptions(@as([*]const u8, @ptrCast(options))[0..slot.li.load_options_size]);
    };
    // An Exit from a timer notify skips the end of pollTimers.
    const notifying = in_timer_notify;
    loaded_images.enter(slot);
    const status = image_ctx.call(&slot.ctx, slot.entry, image, &system_table);
    loaded_images.leave(slot);
    in_timer_notify = notifying;
    if (exit_data_size) |s| s.* = slot.exit_data_size;
    if (exit_data) |d| d.* = slot.exit_data;
    return status;
}

/// UnloadImage: free the slot, the handle and the image block of an image
/// that does not run. A started driver stays in memory.
fn unloadImage(image: uefi.Handle) callconv(.c) usize {
    const slot = loaded_images.findAddress(@intFromPtr(image)) orelse return @backingInt(Status.invalid_parameter);
    const block = @as([*]const u8, @ptrFromInt(slot.block_start))[0 .. slot.block_end - slot.block_start];
    switch (images.unloadRule(slot.running, slot.started, images.peSubsystem(block))) {
        .running => return @backingInt(Status.invalid_parameter),
        .resident => return @backingInt(Status.unsupported),
        .free => {},
    }
    // Close the events of the image, and the events whose notify function is
    // in the freed block.
    for (&events) |*e| {
        if (!e.used or e == wait_key_event) continue;
        const f: ?usize = if (e.notify_fn) |n| @intFromPtr(n) else null;
        if (slot.ownsEvent(e.owner, f)) e.used = false;
    }
    _ = pages.free(slot.block_start, slot.block_end - slot.block_start, .firmware);
    loaded_images.release(slot);
    return ok;
}

// --- Events and the timer ---------------------------------------------------
//
// A bootloader creates a timer event, arms it, and waits on it together with the
// console's key event to run a menu countdown. Weir keeps a small event pool.
// The timer runs off the CLINT, the key event off the UART. Neither uses an
// interrupt: WaitForEvent polls both until one is ready. The polls of
// CheckEvent, WaitForEvent and Stall also call the notify function of each
// due notify signal timer.

const EVT_TIMER: u32 = 0x8000_0000;
const EVT_NOTIFY_SIGNAL: u32 = 0x0000_0200;
const EventNotify = *const fn (*anyopaque, ?*anyopaque) callconv(.c) void;

const Event = struct {
    used: bool = false,
    is_timer: bool = false,
    is_wait_key: bool = false,
    notify_signal: bool = false,
    signaled: bool = false, // set by an explicit SignalEvent
    notify_fn: ?EventNotify = null,
    notify_ctx: ?*anyopaque = null,
    timer: timer.Timer = .{},
    /// The image that made the event, or null for the first image.
    owner: ?*images.Slot = null,
    group: ?[16]u8 = null,
};

// True while a signal notify function runs. A notify that signals an event
// then only marks it, so a notify that signals its own group can not recurse.
var in_signal_notify = false;

fn signalOne(e: *Event) void {
    e.signaled = true;
    if (in_signal_notify) return;
    const f = e.notify_fn orelse return;
    in_signal_notify = true;
    defer in_signal_notify = false;
    f(@ptrCast(e), e.notify_ctx);
}

/// Signals each event of the group `guid`. A notify function can close an
/// event, so the walk checks each slot when it comes to it.
pub fn signalGroup(guid: *const [16]u8) void {
    for (&events) |*e| {
        if (!e.used) continue;
        const g = e.group orelse continue;
        if (std.mem.eql(u8, &g, guid)) signalOne(e);
    }
}

// True while a timer notify function runs. A notify that polls an event then
// does not call notify functions again.
var in_timer_notify = false;

fn pollTimers() void {
    if (in_timer_notify) return;
    in_timer_notify = true;
    defer in_timer_notify = false;
    const now = clint.time();
    display.poll(now);
    for (&events) |*e| {
        if (!e.used or !e.is_timer or !e.notify_signal) continue;
        const f = e.notify_fn orelse continue;
        if (!e.timer.take(now)) continue;
        f(@ptrCast(e), e.notify_ctx);
        e.timer.catchUp(clint.time());
    }
}

const MAX_EVENTS = 16;
var events: [MAX_EVENTS]Event = undefined;
// The one key event ConIn exposes as WaitForKey. prepare() allocates it.
var wait_key_event: *Event = undefined; // zippy:ignore unsafe_undefined

// Raw console bytes read from the UART but not yet decoded into keystrokes.
var key_queue: keys.Queue = .{};

// Console input is off by default during the UEFI phase. A floating or noisy
// UART RX line otherwise delivers phantom bytes that a boot manager
// (systemd-boot) reads as keystrokes, which cancel its auto-boot countdown and
// leave the machine parked at the menu forever. The OS reads the UART directly
// after handoff, so its own console still works. Weir turns input on with
// setKeyInput before it starts an app that reads keys, such as a shell.
var key_input = false;

pub fn setKeyInput(on: bool) void {
    key_input = on;
}

/// Pull every waiting UART byte into the queue, up to its capacity, while key
/// input is on. Non-blocking.
fn fillKeys() void {
    if (!key_input) return;
    var chunk: [keys.Queue.capacity]u8 = undefined;
    const len = console.readInto(chunk[0..key_queue.free()]);
    const quiet = timerTicks(keys.sequence_window_us * 10);
    const lost = console.takeLost();
    if (lost and !lost_reported) {
        lost_reported = true;
        console.out.writeAll("[console] input lost, keys dropped\n") catch {};
    }
    key_queue.add(chunk[0..len], lost, clint.time(), quiet);
}

// Set after the first input loss of a boot, so that the message comes once.
var lost_reported = false;

/// True when console input is waiting. Drains the UART into the queue first.
fn keyReady() bool {
    fillKeys();
    return key_queue.len > 0;
}

// UEFI timer units are 100 ns. Convert to CLINT ticks via the SoC timebase, so
// the timing holds on a board whose mtime does not run at 10 MHz.
fn timerTicks(hundred_ns: u64) u64 {
    return hundred_ns * soc.timebase_hz / 10_000_000;
}

fn eventAlloc() ?*Event {
    for (&events) |*e| {
        if (!e.used) {
            e.* = .{};
            e.used = true;
            return e;
        }
    }
    return null;
}

/// Validate an EFI_EVENT before dereferencing it: a bogus handle must not deref
/// wild. Checks the pointer lands on a live slot of the event pool.
fn eventOf(handle: ?*anyopaque) ?*Event {
    const e: *Event = @ptrCast(@alignCast(handle orelse return null));
    const base = @intFromPtr(&events[0]);
    const p = @intFromPtr(e);
    if (p < base or p >= base + @sizeOf(Event) * MAX_EVENTS) return null;
    if ((p - base) % @sizeOf(Event) != 0) return null;
    return if (e.used) e else null;
}

/// Is the event ready (its wait would return it now)? Advances a periodic timer
/// and disarms a one-shot timer that has just fired. pollTimers takes the due
/// times of a notify signal timer.
fn eventReady(e: *Event) bool {
    if (e.signaled) return true;
    if (e.is_wait_key) return keyReady();
    if (e.is_timer and !e.notify_signal) {
        const now = clint.time();
        if (!e.timer.take(now)) return false;
        e.timer.catchUp(now);
        return true;
    }
    return false;
}

fn createEvent(
    etype: u32,
    notify_tpl: usize,
    notify_fn: ?EventNotify,
    notify_ctx: ?*anyopaque,
    out: *?*anyopaque,
) callconv(.c) usize {
    _ = notify_tpl;
    const e = eventAlloc() orelse return @backingInt(Status.out_of_resources);
    e.is_timer = (etype & EVT_TIMER) != 0;
    e.notify_signal = (etype & EVT_NOTIFY_SIGNAL) != 0;
    e.notify_fn = notify_fn;
    e.notify_ctx = notify_ctx;
    e.owner = loaded_images.current;
    out.* = @ptrCast(e);
    return ok;
}

fn createEventEx( // zippy:ignore too_many_params UEFI CreateEventEx ABI is fixed
    etype: u32,
    notify_tpl: usize,
    notify_fn: ?EventNotify,
    notify_ctx: ?*anyopaque,
    group: ?*const anyopaque,
    out: *?*anyopaque,
) callconv(.c) usize {
    const status = createEvent(etype, notify_tpl, notify_fn, notify_ctx, out);
    if (status != ok) return status;
    if (group) |g| eventOf(out.*).?.group = @as(*const [16]u8, @ptrCast(g)).*;
    return ok;
}

fn setTimer(event: ?*anyopaque, delay: u32, trigger_time: u64) callconv(.c) usize {
    const e = eventOf(event) orelse return @backingInt(Status.invalid_parameter);
    switch (delay) {
        0 => e.timer.cancel(),
        1 => e.timer.armPeriodic(clint.time(), timerTicks(trigger_time)),
        2 => e.timer.armRelative(clint.time(), timerTicks(trigger_time)),
        else => return @backingInt(Status.invalid_parameter),
    }
    return ok;
}

fn waitForEvent(event_len: usize, evs: [*]const ?*anyopaque, index: *usize) callconv(.c) usize {
    if (event_len == 0) return @backingInt(Status.invalid_parameter);
    var i: usize = 0;
    while (i < event_len) : (i += 1) {
        const e = eventOf(evs[i]);
        // The spec does not let a caller wait on a notify signal event.
        if (e == null or e.?.notify_signal) {
            index.* = i;
            return @backingInt(Status.invalid_parameter);
        }
    }
    // Poll the events until one is ready. This blocks, as WaitForEvent must.
    while (true) {
        pollTimers();
        i = 0;
        while (i < event_len) : (i += 1) {
            const e = eventOf(evs[i]) orelse {
                // A notify function closed the event.
                index.* = i;
                return @backingInt(Status.invalid_parameter);
            };
            if (eventReady(e)) {
                e.signaled = false;
                index.* = i;
                return ok;
            }
        }
    }
}

fn checkEvent(event: ?*anyopaque) callconv(.c) usize {
    const e = eventOf(event) orelse return @backingInt(Status.invalid_parameter);
    if (e.notify_signal) return @backingInt(Status.invalid_parameter);
    pollTimers();
    if (!e.used) return @backingInt(Status.invalid_parameter);
    if (eventReady(e)) {
        e.signaled = false;
        return ok;
    }
    return @backingInt(Status.not_ready);
}

fn signalEvent(event: ?*anyopaque) callconv(.c) usize {
    const e = eventOf(event) orelse return @backingInt(Status.invalid_parameter);
    if (e.group) |g| {
        signalGroup(&g);
    } else signalOne(e);
    return ok;
}

fn closeEvent(event: ?*anyopaque) callconv(.c) usize {
    const e = eventOf(event) orelse return @backingInt(Status.invalid_parameter);
    // The key event belongs to ConIn, not the app: keep it alive.
    if (e != wait_key_event) e.used = false;
    return ok;
}

// --- Runtime Services -------------------------------------------------------

fn getTime(t: *uefi.Time, caps: ?*uefi.TimeCapabilities) callconv(.c) usize {
    const dt = time.now();
    t.* = .{
        .year = dt.year,
        .month = dt.month,
        .day = dt.day,
        .hour = dt.hour,
        .minute = dt.minute,
        .second = dt.second,
        ._pad1 = 0,
        .nanosecond = 0,
        // Weir keeps time in UTC and tracks no timezone or daylight offset.
        .timezone = uefi.Time.unspecified_timezone,
        .daylight = .{ .in_daylight = false, .adjust_daylight = false, ._ = 0 },
        ._pad2 = 0,
    };
    // 1 Hz resolution: Weir tracks whole seconds.
    if (caps) |c| c.* = .{ .resolution = 1, .accuracy = 0, .sets_to_zero = false };
    return ok;
}

fn setTime(t: *const uefi.Time) callconv(.c) usize {
    const written = time.set(.{
        .year = t.year,
        .month = t.month,
        .day = t.day,
        .hour = t.hour,
        .minute = t.minute,
        .second = t.second,
    });
    // A present but read-only RTC cannot take the write.
    return if (written) ok else @backingInt(Status.device_error);
}

const efi_reset_warm = 1;
const efi_reset_shutdown = 2;

fn resetSystem(
    reset_type: u32,
    status: usize,
    data_size: usize,
    data: ?[*]const u16,
) callconv(.c) noreturn {
    _ = status;
    _ = data_size;
    _ = data;
    sbiReset(switch (reset_type) {
        efi_reset_warm => .warm_reboot,
        efi_reset_shutdown => .shutdown,
        else => .cold_reboot,
    });
}

// --- Table construction -----------------------------------------------------

var image_handle: ?*handledb.Handle = null;

pub fn imageHandle() uefi.Handle {
    return @ptrCast(image_handle orelse @as(*handledb.Handle, @ptrCast(@alignCast(&image_marker))));
}

fn fixCrc(comptime T: type, hdr: *tables.TableHeader, table: *const T) void {
    hdr.crc32 = 0;
    const bytes = @as([*]const u8, @ptrCast(table))[0..@sizeOf(T)];
    hdr.crc32 = std.hash.Crc32.hash(bytes);
}

// The handle DB has spare capacity during table construction, so install never
// returns null here.
fn addProtocol(handle: ?*handledb.Handle, guid: *const uefi.Guid, iface: *anyopaque) void {
    _ = handledb.install(handle, guid, iface); // zippy:ignore discarded_error
}

/// Drops what the boot sources and the last first image left: every handle,
/// the loaded images, the boot device, the apps volume reader, the load
/// options and the key input. The next prepare builds the tables again.
pub fn reset() void {
    handledb.reset();
    blockio.reset();
    simplefs.reset();
    appvol.reset();
    initrd.reset();
    display.reset();
    loaded_images.reset();
    image_handle = null;
    boot_device = null;
    reader_volume = null;
    volume_reader = null;
    load_options = default_options;
    key_input = false;
    key_queue = .{};
    in_timer_notify = false;
}

/// Sets up the page pool above a first image at [image_base, image_base +
/// image_size). The initrd and the netboot disk stay out of it.
fn initPages(image_base: usize, image_size: usize) void {
    // Size the memory map to the RAM that the FSBL found, or the SoC tree size,
    // clamped above our page pool so a large kernel + initrd has room.
    page_pool_base = poolBase(image_base + image_size);
    first_image = .{ .start = image_base & ~@as(usize, 4095), .end = std.mem.alignForward(usize, image_base + image_size, 4096) };
    const ram_top = mem.ram_end;
    if (ram_top > page_pool_base + 0x100000) RAM_END = ram_top;

    // The boot sources install the initrd before they call prepare(), and the
    // first allocation comes later through a boot service. Take the page
    // rounded initrd out of the pool so nothing is allocated over it. It is
    // boot services data: the OS can reclaim it once the stub has copied it.
    pages = .init(page_pool_base, RAM_END);
    pool = .init(&pages);
    // The /reserved-memory ranges are reserved memory in the map. They go
    // first, so a first image over one of them halts below.
    inline for (soc.reserved) |r| {
        const s = r.base & ~@as(usize, 4095);
        const e = std.mem.alignForward(usize, r.base + r.size, 4096);
        if (r.size == 0) continue;
        if (poolPart(s, e)) |p| pages.reserveRange(p.start, p.end, reserved_tag);
    }
    // A kernel too large for the first image window loads in the pool. The
    // memory map then reports it through the pool walk.
    if (poolPart(first_image.start, first_image.end)) |p| {
        if (!pages.allocAt(p.start, p.end - p.start, image_tag)) {
            console.err.print("[uefi] the first image at {x} overlaps used pool memory, halting\n", .{image_base}) catch {};
            cpu.halt();
        }
    }
    if (initrd.region()) |r| {
        const s = r.base & ~@as(usize, 4095);
        const e = std.mem.alignForward(usize, r.base + r.len, 4096);
        if (poolPart(s, e)) |p| _ = pages.allocAt(p.start, p.end - p.start, boot_data_tag);
    }
    // A disk image from the netboot is at the top of RAM, below the
    // framebuffers. The boot loader reads it, so it stays until the OS has
    // the memory.
    if (netboot.region()) |r| {
        const s = r.base & ~@as(usize, 4095);
        const e = std.mem.alignForward(usize, r.base + r.len, 4096);
        if (poolPart(s, e)) |p| _ = pages.allocAt(p.start, p.end - p.start, boot_data_tag);
    }
}

/// Sets up the page pool for a kernel that boots with no EFI tables and gives
/// it. The next prepare sets the pool up again.
pub fn bootPages() *page_alloc.PageAllocator {
    initPages(0, 0);
    return &pages;
}

/// True when the range is AllocatePages memory of a caller in full.
pub fn callerPages(addr: usize, len: usize) bool {
    return pages.ownedBy(addr, len, .caller);
}

// Unpacked apps are boot services data in whole pages that Weir owns.
const unpack_vtable: std.mem.Allocator.VTable = .{
    .alloc = unpackAlloc,
    .resize = std.mem.Allocator.noResize,
    .remap = std.mem.Allocator.noRemap,
    .free = unpackFree,
};

fn unpackAlloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
    const size = wholePages(len) orelse return null;
    const base = pages.alloc(size, @max(alignment.toByteUnits(), 4096), pages.end, boot_data_tag) orelse return null;
    return @ptrFromInt(base);
}

fn unpackFree(_: *anyopaque, memory: []u8, _: std.mem.Alignment, _: usize) void {
    _ = pages.free(@intFromPtr(memory.ptr), wholePages(memory.len).?, .firmware);
}

/// The DDR3 module that the SPD names. The part and maker strings point into
/// `id` and `maker`. Null when the build reads no SPD.
fn spdModule(id: *spd_info.Identity, maker: *[jedec.name_max]u8) ?smbios.Module {
    const base = soc.spd_info_base orelse return null;
    const unknown: smbios.Module = .{ .maker = "Unknown", .serial = @splat(0), .part = "Unknown", .ranks = 0, .size_mb = 0, .module_type = 0 };
    const info: spd_info.Info(ddr3_window.Mmio) = .{ .bus = .{}, .base = base, .polls = 1 << 10 };
    _ = info.waitDone() orelse {
        console.out.writeAll("[smbios] spd module unknown, the read did not end\n") catch {};
        return unknown;
    };
    id.* = info.identity();
    if (!id.valid()) {
        console.out.print("[smbios] spd module unknown, status {d}\n", .{@backingInt(id.status.spd)}) catch {};
        return unknown;
    }
    return .{
        .maker = jedec.format(id.mfg[0], id.mfg[1], maker),
        .serial = id.serial,
        .part = &id.part,
        .ranks = id.ranks,
        .size_mb = id.size_mb,
        .module_type = id.status.module_type,
    };
}

/// Build the EFI System Table and return its address (passed to the app in a1).
/// `dtb`/`hartid` are published to the OS (config table + RISC-V boot protocol).
/// `image_base`/`image_size` describe the loaded app for LoadedImage.
pub fn prepare(dtb: usize, hartid: usize, image_base: usize, image_size: usize) usize {
    dtb_addr = dtb;
    boot_hartid = hartid;
    image_handle = handledb.create();
    loaded_images.reset();
    initPages(image_base, image_size);
    appvol.setAllocator(.{ .ptr = @ptrCast(&pages), .vtable = &unpack_vtable });
    display.setup(&pages, &pool);

    // Simple Text Output: real output, the rest succeed as no-ops.
    con_out_mode = .{
        .max_mode = 1,
        .mode = 0,
        .attribute = 0x07,
        .cursor_column = 0,
        .cursor_row = 0,
        .cursor_visible = true,
    };
    con_out = .{
        ._reset = @ptrFromInt(@intFromPtr(&outResetOut)),
        ._output_string = @ptrFromInt(@intFromPtr(&outString)),
        ._test_string = @ptrFromInt(@intFromPtr(&textOk)),
        ._query_mode = @ptrFromInt(@intFromPtr(&textOk)),
        ._set_mode = @ptrFromInt(@intFromPtr(&textOk)),
        ._set_attribute = @ptrFromInt(@intFromPtr(&textOk)),
        ._clear_screen = @ptrFromInt(@intFromPtr(&textOk)),
        ._set_cursor_position = @ptrFromInt(@intFromPtr(&textOk)),
        ._enable_cursor = @ptrFromInt(@intFromPtr(&textOk)),
        .mode = &con_out_mode,
    };

    // Event pool, and the single key event ConIn exposes as WaitForKey. The pool
    // is empty here, so the allocation cannot fail.
    for (&events) |*e| e.used = false;
    wait_key_event = eventAlloc().?;
    wait_key_event.is_wait_key = true;

    con_in = .{
        ._reset = @ptrFromInt(@intFromPtr(&inReset)),
        ._read_key_stroke = @ptrFromInt(@intFromPtr(&inReadKey)),
        .wait_for_key = @ptrCast(wait_key_event),
    };

    // Boot Services: stub everything, then install what a bootloader needs.
    stubAll(tables.BootServices, &boot_services);
    install(&boot_services, .{
        .raiseTpl = &raiseTpl,
        .restoreTpl = &restoreTpl,
        ._allocatePages = &allocatePages,
        ._freePages = &freePages,
        ._getMemoryMap = &getMemoryMap,
        ._allocatePool = &allocatePool,
        ._freePool = &freePool,
        ._handleProtocol = &handleProtocol,
        ._locateProtocol = &locateProtocol,
        ._openProtocol = &openProtocol,
        ._locateHandle = &locateHandle,
        ._locateHandleBuffer = &locateHandleBuffer,
        ._protocolsPerHandle = &protocolsPerHandle,
        ._installProtocolInterface = &installProtocolInterface,
        ._installMultipleProtocolInterfaces = &installMultipleProtocolInterfaces,
        ._uninstallProtocolInterface = &uninstallProtocolInterface,
        ._uninstallMultipleProtocolInterfaces = &uninstallMultipleProtocolInterfaces,
        ._loadImage = &loadImage,
        ._startImage = &startImage,
        ._unloadImage = &unloadImage,
        ._locateDevicePath = &locateDevicePath,
        ._installConfigurationTable = &installConfigurationTable,
        ._exit = &exitApp,
        ._exitBootServices = &exitBootServices,
        ._stall = &stall,
        ._setWatchdogTimer = &setWatchdogTimer,
        ._createEvent = &createEvent,
        ._createEventEx = &createEventEx,
        ._setTimer = &setTimer,
        ._waitForEvent = &waitForEvent,
        ._checkEvent = &checkEvent,
        ._signalEvent = &signalEvent,
        ._closeEvent = &closeEvent,
        ._copyMem = &copyMem,
        ._setMem = &setMem,
    });
    boot_services.hdr = .{
        .signature = tables.BootServices.signature,
        .revision = tables.SystemTable.revision_2_70,
        .header_size = @sizeOf(tables.BootServices),
        .crc32 = 0,
        .reserved = 0,
    };
    fixCrc(tables.BootServices, &boot_services.hdr, &boot_services);

    // Runtime Services: stub everything, then a working ResetSystem.
    stubAll(tables.RuntimeServices, &rt.table);
    install(&rt.table, .{
        ._resetSystem = &resetSystem,
        ._getVariable = &rt.getVariable,
        ._setVariable = &rt.setVariable,
        ._getNextVariableName = &rt.getNextVariableName,
        ._queryVariableInfo = &rt.queryVariableInfo,
        ._getTime = &getTime,
        ._setTime = &setTime,
        ._updateCapsule = &updateCapsule,
        ._queryCapsuleCapabilities = &queryCapsuleCapabilities,
    });
    rt.table.hdr = .{
        .signature = tables.RuntimeServices.signature,
        .revision = tables.SystemTable.revision_2_70,
        .header_size = @sizeOf(tables.RuntimeServices),
        .crc32 = 0,
        .reserved = 0,
    };
    fixCrc(tables.RuntimeServices, &rt.table.hdr, &rt.table);

    // RISC-V boot protocol (boot hartid) for the kernel stub.
    riscv_boot = .{
        .revision = 0x00010000,
        .get_boot_hartid = @ptrFromInt(@intFromPtr(&getBootHartid)),
    };

    // A bare End-of-Hardware device path for the loaded image.
    end_path = .{ .type = @fromBackingInt(@intCast(0x7f)), .subtype = 0xff, .length = 4 };

    // Loaded Image protocol: where the app sits and its command line.
    loaded_image = .{
        .revision = 0x1000,
        .parent_handle = imageHandle(),
        .system_table = &system_table,
        .device_handle = imageHandle(),
        .file_path = &end_path,
        .reserved = @ptrCast(&image_marker),
        .load_options_size = if (load_options) |o| @intCast(o.len) else 0,
        .load_options = if (load_options) |o| @ptrCast(@constCast(o.ptr)) else null,
        .image_base = @ptrFromInt(image_base),
        .image_size = image_size,
        .image_code_type = .loader_code,
        .image_data_type = .loader_data,
        ._unload = @ptrFromInt(@intFromPtr(&stub)),
    };

    // Hand the device tree to the OS through the configuration table.
    config_count = 0;
    if (dtb_addr != 0) {
        config_table[config_count] = .{
            .vendor_guid = DEVICE_TREE_GUID,
            .vendor_table = @ptrFromInt(dtb_addr),
        };
        config_count += 1;
    }

    // Tell the OS which runtime services it can call (see RT_PROPERTIES_GUID).
    // 0x2070 is GetVariable, GetNextVariableName, SetVariable and QueryVariableInfo.
    // The mask is 0 when there is no store or the runtime region is not in place.
    rt_properties.runtime_services_supported = if (var_store.available() and runtimeRegion() != null) 0x2070 else 0;
    config_table[config_count] = .{
        .vendor_guid = RT_PROPERTIES_GUID,
        .vendor_table = @ptrCast(&rt_properties),
    };
    config_count += 1;

    // Publish SMBIOS/DMI so the OS sees real board info (dmidecode, /sys dmi).
    var spd_id: spd_info.Identity = undefined;
    var spd_maker: [jedec.name_max]u8 = undefined;
    // The ID CSRs of the boot hart. This code runs in M-mode.
    smbios.build(RAM_END - RAM_BASE, unit_id.read(), spdModule(&spd_id, &spd_maker), .{
        .vendor = csr.read("mvendorid"),
        .arch = csr.read("marchid"),
        .impl = csr.read("mimpid"),
    });
    config_table[config_count] = .{
        .vendor_guid = smbios.SMBIOS3_GUID,
        .vendor_table = smbios.entryPoint(),
    };
    config_count += 1;

    // Publish the ACPI RSDP (if we linked QEMU's tables) so the OS can boot on
    // ACPI rather than the device tree.
    if (acpi_qemu.rsdp() != 0) {
        config_table[config_count] = .{
            .vendor_guid = ACPI_20_GUID,
            .vendor_table = @ptrFromInt(acpi_qemu.rsdp()),
        };
        config_count += 1;
    }

    // One ESRT entry for the firmware region that capsules write.
    if (capsule_apply.region != null) {
        setEsrt(capsule_apply.lastResult());
        config_table[config_count] = .{
            .vendor_guid = ESRT_GUID,
            .vendor_table = @ptrCast(&esrt_table),
        };
        config_count += 1;
    }

    if (measure.isAvailable()) if (measure.finalEventsTable()) |addr| {
        config_table[config_count] = .{
            .vendor_guid = cc_measure.FINAL_EVENTS_GUID,
            .vendor_table = @ptrFromInt(addr),
        };
        config_count += 1;
    };

    system_table = .{
        .hdr = .{
            .signature = tables.SystemTable.signature,
            .revision = tables.SystemTable.revision_2_70,
            .header_size = @sizeOf(tables.SystemTable),
            .crc32 = 0,
            .reserved = 0,
        },
        .firmware_vendor = &vendor,
        // Major in the high 16 bits, minor in the low 16, the usual layout an
        // OS reads from the system table.
        .firmware_revision = @as(u32, @intCast(config.version.major)) << 16 |
            @as(u32, @intCast(config.version.minor)),
        .console_in_handle = imageHandle(),
        .con_in = &con_in,
        .console_out_handle = imageHandle(),
        .con_out = &con_out,
        .standard_error_handle = imageHandle(),
        .std_err = &con_out,
        .runtime_services = &rt.table,
        .boot_services = &boot_services,
        .number_of_table_entries = config_count,
        .configuration_table = &config_table,
    };
    fixCrc(tables.SystemTable, &system_table.hdr, &system_table);

    // Populate the handle/protocol database: Loaded Image on the image handle,
    // and the RISC-V boot protocol.
    addProtocol(image_handle, &uefi.protocol.LoadedImage.guid, &loaded_image);
    addProtocol(null, &RISCV_BOOT_GUID, &riscv_boot);
    // The boot loader measures into the same event log, through TCG2 with a
    // TPM and through the CC measurement protocol with Albion.
    if (measure.isAvailable()) switch (measure.backend) {
        .tpm => tcg2.install(),
        .albion => cc_measure.install(),
    };
    if (config.hwtest) hwtest_uefi.install();
    // Install a whole-disk Block I/O only if the boot manager has not already
    // published the ESP partition as its own volume. Two Block I/O views of the
    // same data collide in a bootloader's unique-sector matching.
    var existing_bio: [4]*handledb.Handle = undefined;
    if (handledb.locateHandles(&uefi.protocol.BlockIo.guid, &existing_bio) == 0) {
        _ = blockio.install(); // zippy:ignore discarded_error - no disk is acceptable
    }

    // The loaded image's device handle is the ESP volume that the boot manager
    // published. systemd-boot opens Simple File System on it to read
    // \loader\entries, and Limine matches its Block I/O. With no boot device,
    // prefer a handle that carries Simple File System, then a bare Block I/O
    // handle.
    var sfs_hs: [4]*handledb.Handle = undefined;
    const n_sfs = handledb.locateHandles(&uefi.protocol.SimpleFileSystem.guid, &sfs_hs);
    var bio_hs: [4]*handledb.Handle = undefined;
    const n_bio = handledb.locateHandles(&uefi.protocol.BlockIo.guid, &bio_hs);
    if (boot_device) |h| {
        loaded_image.device_handle = @ptrCast(h);
    } else if (n_sfs > 0) {
        loaded_image.device_handle = @ptrCast(sfs_hs[0]);
    } else if (n_bio > 0) {
        loaded_image.device_handle = @ptrCast(bio_hs[0]);
    }

    return @intFromPtr(&system_table);
}
