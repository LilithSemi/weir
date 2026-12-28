//! The SMBIOS structure table, assembled at compile time.
//!
//! `assemble` turns a `BoardInfo` into one byte blob. Only the values that
//! depend on the RAM found at boot stay open, and `patchRam` fills them. This
//! file has no platform imports, so its tests run on the host.

const std = @import("std");
const structs = @import("structs.zig");
const board_info = @import("board_info.zig");
const BoardInfo = board_info.BoardInfo;
const Memory = board_info.Memory;

/// Facts about the firmware build and the SoC that the tables carry.
pub const Firmware = struct {
    major: u8,
    minor: u8,
    patch: u8,
    /// BIOS release date, as MM/DD/YYYY.
    release_date: []const u8,
    soc_model: []const u8 = "River",
    cpu_model: []const u8 = "River",
    /// Arguments that systemd-boot and the systemd stub add to the kernel
    /// command line, from OEM strings. Empty adds none.
    kernel_cmdline_extra: []const u8 = "",
    /// The SoC reads the SPD of its memory, so type 17 gets the module at boot.
    spd_module: bool = false,
    onboard: []const Onboard = &.{},
    /// Each hart gets a type 44 structure.
    hart_ids: []const u64 = &.{0},
    l1i: ?Cache = null,
    l1d: ?Cache = null,
};

/// The geometry of one cache of each hart, in bytes and sets.
pub const Cache = struct { size: u32, line: u32, sets: u32 };

/// A device on the board that the firmware controls.
pub const Onboard = struct {
    pub const Kind = enum(u8) {
        other = 0x01,
        ethernet = 0x05,
        wireless_lan = 0x0b,
    };

    kind: Kind,
    designation: []const u8,
};

pub const Assembled = struct {
    bytes: []const u8,
    /// Offset of the type 16 structure, when its capacity is the RAM size at boot.
    runtime_array: ?usize,
    /// Offset of the type 17 structure whose size is the RAM size at boot.
    runtime_device: ?usize,
    /// Offset of the type 1 structure.
    system: usize,
    /// Offset of the 16 serial number characters of type 1.
    system_serial: usize,
    /// The memory that `patchModule` fills, when the SoC reads its SPD.
    runtime_module: ?ModuleSlots,
    /// Offsets of the type 44 structures, which get the CPU IDs at boot.
    cpu_blocks: []const usize,
};

/// Offsets of a type 17 structure and of its string slots.
pub const ModuleSlots = struct {
    device: usize,
    maker: usize,
    serial: usize,
    part: usize,
};

/// The identity of the module in the socket, from its SPD.
pub const Module = struct {
    maker: []const u8,
    serial: [4]u8,
    part: []const u8,
    ranks: u4,
    /// The module size in MiB. 0 keeps the size that the table has.
    size_mb: u16,
    /// SPD byte 3 bits 3:0. 0 keeps the form factor that the table has.
    module_type: u4,
};

/// The form factor of a DDR3 module type from SPD byte 3.
fn formFactor(module_type: u4) ?structs.FormFactor {
    return switch (module_type) {
        0x0 => null,
        0x1, 0x2, 0xb => .dimm,
        0x3, 0x8, 0x9, 0xc, 0xd => .sodimm,
        else => .other,
    };
}

const handle = struct {
    const bios: u16 = 0x0000;
    const system: u16 = 0x0100;
    const baseboard: u16 = 0x0200;
    const chassis: u16 = 0x0300;
    const processor: u16 = 0x0400;
    const l1i: u16 = 0x0700;
    const l1d: u16 = 0x0701;
    const oem_strings: u16 = 0x0b00;
    const memory_array: u16 = 0x1000;
    const memory_device: u16 = 0x1100;
    const onboard: u16 = 0x2900;
    const processor_additional: u16 = 0x2c00;
    const end: u16 = 0x7f00;
};

/// The UUID of a board with no unit ID.
const default_uuid = [16]u8{
    0x57, 0x65, 0x69, 0x72, 0x00, 0x01, 0x40, 0x00,
    0x80, 0x00, 0x52, 0x69, 0x76, 0x65, 0x72, 0x00,
};

/// The maker of the firmware and of the CPU core. A board file does not change it.
const firmware_vendor = "Lilith Semiconductor";

// Fixed-width strings that firmware can overwrite in place at boot.
const system_serial_slot: [16]u8 = @splat('0');
const module_serial_slot: [8]u8 = @splat('0');
const module_part_slot = "Unknown" ++ @as([13]u8, @splat(' '));
const module_maker_slot: [24]u8 = @splat(' ');

const default_memory = [_]Memory{
    .{ .type = .unknown, .form_factor = .dimm, .width_bits = structs.MemoryDevice.width_unknown },
};

/// The string set of one structure. `add` gives each string the next number.
/// An empty string gets 0, the SMBIOS value for no string.
const Strings = struct {
    bytes: []const u8 = "",
    count: u8 = 0,

    fn add(comptime self: *Strings, comptime s: []const u8) structs.String {
        if (s.len == 0) return 0;
        self.bytes = self.bytes ++ s ++ "\x00";
        self.count += 1;
        return self.count;
    }

    /// The bytes after the formatted area. A set with no strings is two NUL bytes.
    fn finish(comptime self: Strings) []const u8 {
        return if (self.count == 0) "\x00\x00" else self.bytes ++ "\x00";
    }
};

const Assembler = struct {
    bytes: []const u8 = "",

    /// Append a structure and its strings. Return the offset of the structure.
    fn add(comptime self: *Assembler, comptime value: anytype, comptime strings: Strings) usize {
        const off = self.bytes.len;
        self.bytes = self.bytes ++ std.mem.toBytes(value) ++ strings.finish();
        return off;
    }
};

const ArrayCapacity = struct { kb: u32, ext: u64 };

fn arrayCapacity(bytes: u64) ArrayCapacity {
    const kb = bytes / 1024;
    if (kb < structs.MemoryArray.use_ext_capacity) return .{ .kb = @intCast(kb), .ext = 0 };
    return .{ .kb = structs.MemoryArray.use_ext_capacity, .ext = bytes };
}

fn deviceSizeMb(bytes: u64) u16 {
    return @intCast(@min(bytes / (1024 * 1024), structs.MemoryDevice.size_mb_max));
}

/// The type 7 associativity code for the ways of `c`.
fn associativity(c: Cache) u8 {
    const ways = c.size / @max(1, @as(u64, c.sets) * c.line);
    if (ways == 0) return 0x02;
    if (ways == 1) return 0x03;
    if (ways == c.size / c.line) return 0x06;
    return switch (ways) {
        2 => 0x04,
        4 => 0x05,
        8 => 0x07,
        16 => 0x08,
        12 => 0x09,
        24 => 0x0a,
        32 => 0x0b,
        48 => 0x0c,
        64 => 0x0d,
        20 => 0x0e,
        else => 0x01,
    };
}

/// A type 7 size in 1 KiB units, or in 64 KiB units with bit 15 set.
fn cacheSize(kb: u32) u16 {
    if (kb <= 0x7fff) return @intCast(kb);
    return 0x8000 | @as(u16, @intCast(@min(kb / 64, 0x7fff)));
}

fn cacheInfo(comptime c: Cache, comptime h: u16, comptime kind: structs.CacheInfo.Kind, comptime name: []const u8) struct { structs.CacheInfo, Strings } {
    var s: Strings = .{};
    const kb = c.size / 1024;
    return .{ .{
        .header = .of(structs.CacheInfo, h),
        .designation = s.add(name),
        .configuration = structs.CacheInfo.l1_internal_enabled,
        .max_size = cacheSize(kb),
        .installed_size = cacheSize(kb),
        .kind = kind,
        .associativity = associativity(c),
        .max_size2 = kb,
        .installed_size2 = kb,
    }, s };
}

/// The type 1 product. fwupd puts it in the instance ID of the firmware
/// partition, so it must not change between builds for a board.
pub fn productName(comptime info: BoardInfo, comptime soc_model: []const u8) []const u8 {
    if (info.product) |p| return p;
    const soc = info.soc orelse return soc_model;
    const board = info.board orelse return soc_model;
    if (board.name.len == 0) return soc_model;
    const soc_name = if (soc.variant.len > 0) soc.family ++ " " ++ soc.variant else soc.family;
    return soc_name ++ " (" ++ board.name ++ ")";
}

pub fn assemble(comptime info: BoardInfo, comptime fw: Firmware) Assembled {
    @setEvalBranchQuota(200_000);
    var a: Assembler = .{};
    const product = productName(info, fw.soc_model);
    var system_off: usize = 0;
    var system_serial: usize = 0;

    {
        var s: Strings = .{};
        const bios: structs.Bios = .{
            .header = .of(structs.Bios, handle.bios),
            .vendor = s.add(firmware_vendor),
            .version = s.add(std.fmt.comptimePrint("{d}.{d}.{d}", .{ fw.major, fw.minor, fw.patch })),
            .release_date = s.add(fw.release_date),
            .characteristics = structs.Bios.characteristics_not_supported,
            .major_release = fw.major,
            .minor_release = fw.minor,
        };
        _ = a.add(bios, s);
    }
    {
        var s: Strings = .{};
        const system: structs.System = .{
            .header = .of(structs.System, handle.system),
            .manufacturer = s.add(info.vendor),
            .product = s.add(product),
            .version = s.add(info.version),
            .serial = serial: {
                system_serial = @sizeOf(structs.System) + s.bytes.len;
                break :serial s.add(&system_serial_slot);
            },
            .uuid = default_uuid,
            .sku = s.add(info.sku),
            .family = s.add(info.family),
        };
        system_off = a.add(system, s);
        system_serial += system_off;
    }
    {
        var s: Strings = .{};
        const baseboard: structs.Baseboard = .{
            .header = .of(structs.Baseboard, handle.baseboard),
            .manufacturer = s.add(info.vendor),
            .product = s.add(if (info.board) |b| b.preset else product),
            .version = s.add(info.version),
            .serial = s.add("0"),
            .asset_tag = s.add("0"),
            .location = s.add("Onboard"),
            .chassis_handle = handle.chassis,
        };
        _ = a.add(baseboard, s);
    }
    {
        var s: Strings = .{};
        const chassis: structs.Chassis = .{
            .header = .of(structs.Chassis, handle.chassis),
            .manufacturer = s.add(info.vendor),
            .type = info.chassis_type,
            .version = s.add(info.version),
            .serial = s.add("0"),
            .asset_tag = s.add("0"),
        };
        _ = a.add(chassis, s);
    }
    // SMBIOS gives cache sizes in 1 KiB units, so a smaller cache gets no type 7.
    const l1i: ?Cache = if (fw.l1i) |c| if (c.size >= 1024) c else null else null;
    const l1d: ?Cache = if (fw.l1d) |c| if (c.size >= 1024) c else null else null;
    {
        var s: Strings = .{};
        const cores: u8 = if (info.cpu) |c| @intCast(@min(c.harts, 255)) else 0;
        const mhz: u16 = if (info.cpu) |c| @intCast(@min(c.clock_hz / 1_000_000, 0xffff)) else 0;
        const isa = if (info.cpu) |c| c.isa else "";
        const model = if (info.cpu) |c| c.model else "";
        const processor: structs.Processor = .{
            .header = .of(structs.Processor, handle.processor),
            .socket = s.add("CPU0"),
            .manufacturer = s.add(firmware_vendor),
            .version = s.add(if (model.len > 0) model else fw.cpu_model),
            .max_speed_mhz = mhz,
            .current_speed_mhz = mhz,
            .serial = s.add("0"),
            .asset_tag = s.add("0"),
            .part_number = s.add(if (isa.len > 0) isa else "River-RV64"),
            .core_count = cores,
            .core_enabled = cores,
            .thread_count = cores,
            .l1_cache = if (l1d != null) handle.l1d else if (l1i != null) handle.l1i else structs.Processor.no_cache,
        };
        _ = a.add(processor, s);
    }
    if (l1i) |c| {
        const cache, const s = cacheInfo(c, handle.l1i, .instruction, "L1 Instruction");
        _ = a.add(cache, s);
    }
    if (l1d) |c| {
        const cache, const s = cacheInfo(c, handle.l1d, .data, "L1 Data");
        _ = a.add(cache, s);
    }
    var cpu_blocks: []const usize = &.{};
    for (fw.hart_ids, 0..) |id, i| {
        const additional: structs.ProcessorAdditional = .{
            .header = .of(structs.ProcessorAdditional, handle.processor_additional + i),
            .ref_handle = handle.processor,
            .hart_id = id,
        };
        cpu_blocks = cpu_blocks ++ &[1]usize{a.add(additional, Strings{})};
    }
    for (fw.onboard, 0..) |d, i| {
        var instance: u8 = 0;
        for (fw.onboard[0 .. i + 1]) |e| {
            if (e.kind == d.kind) instance += 1;
        }
        var s: Strings = .{};
        const device: structs.OnboardDevice = .{
            .header = .of(structs.OnboardDevice, handle.onboard + i),
            .designation = s.add(d.designation),
            .kind = @backingInt(d.kind) | structs.OnboardDevice.enabled,
            .instance = instance,
        };
        _ = a.add(device, s);
    }
    {
        var s: Strings = .{};
        if (info.board) |b| if (b.fpga_part.len > 0) {
            _ = s.add("fpga=" ++ b.fpga_part);
        };
        if (fw.kernel_cmdline_extra.len > 0) {
            _ = s.add("io.systemd.boot.kernel-cmdline-extra=" ++ fw.kernel_cmdline_extra);
            _ = s.add("io.systemd.stub.kernel-cmdline-extra=" ++ fw.kernel_cmdline_extra);
        }
        if (s.count > 0) {
            const oem: structs.OemStrings = .{
                .header = .of(structs.OemStrings, handle.oem_strings),
                .count = s.count,
            };
            _ = a.add(oem, s);
        }
    }

    const memories: []const Memory = if (info.memory.len == 0) &default_memory else info.memory;
    if (fw.spd_module and memories.len != 1) {
        @compileError("board info: a board with an SPD reader must give exactly one memory");
    }

    // The array capacity is known at build time only when every memory gives a size.
    var capacity: ?u64 = 0;
    for (memories) |m| {
        const c: ?u64 = m.max_size_bytes orelse m.size_bytes;
        capacity = if (capacity != null and c != null) capacity.? + c.? else null;
    }
    const fixed: ArrayCapacity = if (capacity) |c| arrayCapacity(c) else .{ .kb = 0, .ext = 0 };
    const array: structs.MemoryArray = .{
        .header = .of(structs.MemoryArray, handle.memory_array),
        .max_capacity_kb = fixed.kb,
        .device_count = @intCast(memories.len),
        .ext_max_capacity = fixed.ext,
    };
    const array_off = a.add(array, Strings{});

    var runtime_device: ?usize = null;
    var runtime_module: ?ModuleSlots = null;
    for (memories, 0..) |m, i| {
        var s: Strings = .{};
        const socketed = m.max_size_bytes != null;
        var slots: ModuleSlots = undefined;
        const device: structs.MemoryDevice = .{
            .header = .of(structs.MemoryDevice, handle.memory_device + i),
            .array_handle = handle.memory_array,
            .total_width = m.width_bits,
            .data_width = m.width_bits,
            .size_mb = if (m.size_bytes) |size| deviceSizeMb(size) else 0,
            .form_factor = m.form_factor,
            .device_locator = s.add(std.fmt.comptimePrint("DIMM {d}", .{i})),
            .bank_locator = s.add("BANK 0"),
            .memory_type = if (fw.spd_module and m.type == .unknown) .ddr3 else m.type,
            .manufacturer = maker: {
                slots.maker = @sizeOf(structs.MemoryDevice) + s.bytes.len;
                break :maker s.add(if (fw.spd_module) &module_maker_slot else info.vendor);
            },
            .serial = serial: {
                slots.serial = @sizeOf(structs.MemoryDevice) + s.bytes.len;
                break :serial s.add(if (fw.spd_module or socketed) &module_serial_slot else "0");
            },
            .asset_tag = s.add("0"),
            .part_number = part: {
                slots.part = @sizeOf(structs.MemoryDevice) + s.bytes.len;
                break :part s.add(if (fw.spd_module or socketed) module_part_slot else "River-RAM");
            },
        };
        const off = a.add(device, s);
        if (fw.spd_module) {
            runtime_module = .{
                .device = off,
                .maker = off + slots.maker,
                .serial = off + slots.serial,
                .part = off + slots.part,
            };
        }
        if (m.size_bytes == null) {
            if (runtime_device != null) {
                @compileError("board info: only one memory can take its size from the RAM found at boot");
            }
            runtime_device = off;
        }
    }

    _ = a.add(structs.End{ .header = .of(structs.End, handle.end) }, Strings{});

    return .{
        .bytes = a.bytes,
        .runtime_array = if (capacity == null) array_off else null,
        .runtime_device = runtime_device,
        .system = system_off,
        .system_serial = system_serial,
        .runtime_module = runtime_module,
        .cpu_blocks = cpu_blocks,
    };
}

fn view(comptime T: type, table: []u8, off: usize) *T {
    return @ptrCast(table[off..][0..@sizeOf(T)]);
}

/// Write the values that depend on the RAM found at boot. Safe to call again.
pub fn patchRam(comptime a: Assembled, table: *[a.bytes.len]u8, ram_bytes: u64) void {
    if (a.runtime_array) |off| {
        const capacity = arrayCapacity(ram_bytes);
        const array = view(structs.MemoryArray, table, off);
        array.max_capacity_kb = capacity.kb;
        array.ext_max_capacity = capacity.ext;
    }
    if (a.runtime_device) |off| {
        view(structs.MemoryDevice, table, off).size_mb = deviceSizeMb(ram_bytes);
    }
}

/// Write the serial number and the UUID of a unit. The UUID is version 8 of
/// RFC 9562, in the byte order of SMBIOS: the first 4 bytes stay, then come
/// the high 16 bits of the ID, and the node field has the low 48 bits.
pub fn patchUnitId(comptime a: Assembled, table: *[a.bytes.len]u8, id: u64) void {
    _ = std.fmt.bufPrint(table[a.system_serial..][0..system_serial_slot.len], "{X:0>16}", .{id}) catch unreachable;
    const uuid = &view(structs.System, table, a.system).uuid;
    std.mem.writeInt(u16, uuid[4..6], @truncate(id >> 48), .little);
    std.mem.writeInt(u16, uuid[6..8], 0x8000, .little);
    uuid[8..10].* = .{ 0x80, 0x00 };
    std.mem.writeInt(u48, uuid[10..16], @truncate(id), .big);
}

/// Write the module identity to the memory. Safe to call again.
pub fn patchModule(comptime a: Assembled, table: *[a.bytes.len]u8, m: Module) void {
    const slots = a.runtime_module orelse return;
    fillSlot(table[slots.maker..][0..module_maker_slot.len], m.maker);
    _ = std.fmt.bufPrint(table[slots.serial..][0..module_serial_slot.len], "{X:0>8}", .{std.mem.readInt(u32, &m.serial, .big)}) catch unreachable;
    fillSlot(table[slots.part..][0..module_part_slot.len], m.part);
    const device = view(structs.MemoryDevice, table, slots.device);
    device.attributes = m.ranks;
    if (m.size_mb != 0) device.size_mb = deviceSizeMb(@as(u64, m.size_mb) << 20);
    if (formFactor(m.module_type)) |form| device.form_factor = form;
}

/// Write the mvendorid, marchid and mimpid of the harts. Safe to call again.
pub fn patchCpuIds(comptime a: Assembled, table: *[a.bytes.len]u8, vendor: u64, arch: u64, impl: u64) void {
    inline for (a.cpu_blocks) |off| {
        const block = view(structs.ProcessorAdditional, table, off);
        block.vendor_id = vendor;
        block.arch_id = arch;
        block.impl_id = impl;
    }
}

/// Copy `s` to a string slot, cut to the slot and padded with spaces. A byte
/// that is not printable becomes a space, because a NUL ends the string set.
fn fillSlot(slot: []u8, s: []const u8) void {
    @memset(slot, ' ');
    const n = @min(slot.len, s.len);
    for (slot[0..n], s[0..n]) |*d, c| d.* = if (std.ascii.isPrint(c)) c else ' ';
}

/// Point the entry point at the table and set its checksum.
pub fn seal(entry: *structs.EntryPoint, table_address: u64) void {
    entry.table_address = table_address;
    entry.checksum = 0;
    var sum: u8 = 0;
    for (std.mem.asBytes(entry)) |b| sum +%= b;
    entry.checksum = 0 -% sum;
}

const test_fw: Firmware = .{ .major = 0, .minor = 1, .patch = 0, .release_date = "01/01/2026" };
const spd_fw: Firmware = .{ .major = 0, .minor = 1, .patch = 0, .release_date = "01/01/2026", .spd_module = true };
const gib: u64 = 1 << 30;

const Found = struct {
    formatted: []const u8,
    strings: []const u8,

    fn string(self: Found, index: u8) []const u8 {
        var it = std.mem.splitScalar(u8, self.strings, 0);
        var i: u8 = 1;
        while (it.next()) |s| : (i += 1) {
            if (i == index) return s;
        }
        return "";
    }
};

/// Walk the table as an OS does and return the `nth` structure of a type.
fn find(table: []const u8, type_id: u8, nth: usize) ?Found {
    var off: usize = 0;
    var seen: usize = 0;
    while (off + 4 <= table.len) {
        const len = table[off + 1];
        var end = off + len;
        while (end + 1 < table.len and !(table[end] == 0 and table[end + 1] == 0)) end += 1;
        if (table[off] == type_id) {
            if (seen == nth) return .{
                .formatted = table[off..][0..len],
                .strings = table[off + len .. end + 1],
            };
            seen += 1;
        }
        off = end + 2;
    }
    return null;
}

fn defaultTable() [assemble(.{}, test_fw).bytes.len]u8 {
    const a = comptime assemble(.{}, test_fw);
    var table = a.bytes[0..a.bytes.len].*;
    patchRam(a, &table, 2 * gib);
    return table;
}

test "a default board keeps the formatted areas of the old byte writer" {
    const table = defaultTable();
    const expect = std.testing.expectEqualSlices;

    try expect(u8, &.{
        0x00, 0x18, 0x00, 0x00, 0x01, 0x02, 0x00, 0x00, 0x03, 0x00, 0x08, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0xff, 0xff,
    }, find(&table, 0, 0).?.formatted);
    try expect(u8, &.{
        0x01, 0x1b, 0x00, 0x01, 0x01, 0x02, 0x03, 0x04, 0x57, 0x65, 0x69, 0x72, 0x00, 0x01,
        0x40, 0x00, 0x80, 0x00, 0x52, 0x69, 0x76, 0x65, 0x72, 0x00, 0x06, 0x05, 0x06,
    }, find(&table, 1, 0).?.formatted);
    try expect(u8, &.{
        0x02, 0x0f, 0x00, 0x02, 0x01, 0x02, 0x03, 0x04, 0x05, 0x09, 0x06, 0x00, 0x03, 0x0a, 0x00,
    }, find(&table, 2, 0).?.formatted);
    try expect(u8, &.{
        0x03, 0x15, 0x00, 0x03, 0x01, 0x03, 0x02, 0x03, 0x04, 0x03, 0x03,
        0x03, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    }, find(&table, 3, 0).?.formatted);
    try expect(u8, &.{
        0x04, 0x2a, 0x00, 0x04, 0x01, 0x03, 0xfe, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x03, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x41, 0x06, 0xff, 0xff,
        0xff, 0xff, 0xff, 0xff, 0x04, 0x05, 0x06, 0x00, 0x00, 0x00, 0x04, 0x00, 0x01, 0x02,
    }, find(&table, 4, 0).?.formatted);
    try expect(u8, &.{
        0x10, 0x17, 0x00, 0x10, 0x03, 0x03, 0x03, 0x00, 0x00, 0x20, 0x00, 0xfe,
        0xff, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    }, find(&table, 16, 0).?.formatted);
    try expect(u8, &.{
        0x11, 0x1c, 0x00, 0x11, 0x00, 0x10, 0xfe, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00, 0x08,
        0x09, 0x00, 0x01, 0x02, 0x02, 0x04, 0x00, 0x00, 0x00, 0x03, 0x04, 0x05, 0x06, 0x00,
    }, find(&table, 17, 0).?.formatted);
    try expect(u8, &.{ 0x7f, 0x04, 0x00, 0x7f }, find(&table, 127, 0).?.formatted);
}

test "a default board has no OEM strings structure" {
    const table = defaultTable();
    try std.testing.expect(find(&table, 11, 0) == null);
}

test "a default board keeps its strings, with a 16-digit system serial slot" {
    const table = defaultTable();
    const expect = std.testing.expectEqualStrings;

    const bios = find(&table, 0, 0).?;
    try expect("Lilith Semiconductor", bios.string(1));
    try expect("0.1.0", bios.string(2));
    try expect("01/01/2026", bios.string(3));

    const system = find(&table, 1, 0).?;
    try expect("Lilith Semiconductor", system.string(1));
    try expect("River", system.string(2));
    try expect("1.0", system.string(3));
    try expect("0000000000000000", system.string(4));
    try expect("0", system.string(5));
    try expect("River", system.string(6));

    try expect("Onboard", find(&table, 2, 0).?.string(6));
    try expect("River-RV64", find(&table, 4, 0).?.string(6));

    const dimm = find(&table, 17, 0).?;
    try expect("DIMM 0", dimm.string(1));
    try expect("0", dimm.string(4));
    try expect("River-RAM", dimm.string(6));
}

test "the table is a chain of structures that ends with type 127" {
    const table = defaultTable();
    var off: usize = 0;
    var last: u8 = 0;
    while (off < table.len) {
        try std.testing.expect(off + 4 <= table.len);
        const len = table[off + 1];
        try std.testing.expect(len >= 4);
        last = table[off];
        var end = off + len;
        while (!(table[end] == 0 and table[end + 1] == 0)) end += 1;
        off = end + 2;
    }
    try std.testing.expectEqual(table.len, off);
    try std.testing.expectEqual(@as(u8, 127), last);
}

test "RAM of 2 TiB or more goes in the extended capacity field" {
    const a = comptime assemble(.{}, test_fw);
    var table = a.bytes[0..a.bytes.len].*;
    patchRam(a, &table, 4096 * gib);

    const array = find(&table, 16, 0).?.formatted;
    try std.testing.expectEqual(@as(u32, 0x8000_0000), std.mem.readInt(u32, array[7..11], .little));
    try std.testing.expectEqual(4096 * gib, std.mem.readInt(u64, array[15..23], .little));
    // The 2.3 device layout cannot hold this size, so it stops at its maximum.
    const dimm = find(&table, 17, 0).?.formatted;
    try std.testing.expectEqual(@as(u16, 0x7fff), std.mem.readInt(u16, dimm[12..14], .little));
}

test "a Harbor board file fills the processor, memory and board structures" {
    const info: BoardInfo = @import("kc705_board");
    const a = comptime assemble(info, test_fw);
    var table = a.bytes[0..a.bytes.len].*;
    // A 512 MiB module sits in a socket that takes 1 GiB.
    patchRam(a, &table, gib / 2);

    try std.testing.expectEqualStrings("Estuary V1 (KC705)", find(&table, 1, 0).?.string(2));
    try std.testing.expectEqualStrings("river", find(&table, 1, 0).?.string(6));
    try std.testing.expectEqualStrings("kc705", find(&table, 2, 0).?.string(2));

    const cpu = find(&table, 4, 0).?;
    try std.testing.expectEqualStrings("River RV64", cpu.string(3));
    try std.testing.expectEqualStrings("rv64imac", cpu.string(6));
    try std.testing.expectEqual(@as(u16, 50), std.mem.readInt(u16, cpu.formatted[0x14..0x16], .little));
    try std.testing.expectEqual(@as(u16, 50), std.mem.readInt(u16, cpu.formatted[0x16..0x18], .little));
    try std.testing.expectEqual(@as(u8, 2), cpu.formatted[0x23]); // core count
    try std.testing.expectEqual(@as(u8, 2), cpu.formatted[0x24]); // cores enabled
    try std.testing.expectEqual(@as(u8, 2), cpu.formatted[0x25]); // thread count

    const oem = find(&table, 11, 0).?;
    try std.testing.expectEqual(@as(u8, 1), oem.formatted[4]);
    try std.testing.expectEqualStrings("fpga=xc7k325t-ffg900", oem.string(1));

    // The array capacity is the socket limit, not the fitted module.
    const array = find(&table, 16, 0).?.formatted;
    try std.testing.expectEqual(@as(u32, 1024 * 1024), std.mem.readInt(u32, array[7..11], .little));

    const dimm = find(&table, 17, 0).?;
    try std.testing.expectEqual(@as(u16, 64), std.mem.readInt(u16, dimm.formatted[8..10], .little));
    try std.testing.expectEqual(@as(u16, 64), std.mem.readInt(u16, dimm.formatted[10..12], .little));
    try std.testing.expectEqual(@as(u16, 512), std.mem.readInt(u16, dimm.formatted[12..14], .little));
    try std.testing.expectEqual(@as(u8, 0x0d), dimm.formatted[14]); // SODIMM
    try std.testing.expectEqual(@as(u8, 0x18), dimm.formatted[18]); // DDR3
    try std.testing.expectEqualStrings("00000000", dimm.string(4));
    try std.testing.expectEqual(@as(usize, 20), dimm.string(6).len);
}

test "a kernel command line extra adds the systemd OEM strings after the fpga string" {
    const info: BoardInfo = @import("kc705_board");
    const fw: Firmware = .{ .major = 0, .minor = 1, .patch = 0, .release_date = "01/01/2026", .kernel_cmdline_extra = "mtdparts=spi0.0:11M(fpga-bitstream)" };
    const a = comptime assemble(info, fw);
    const oem = find(a.bytes, 11, 0).?;
    try std.testing.expectEqual(@as(u8, 3), oem.formatted[4]);
    try std.testing.expectEqualStrings("fpga=xc7k325t-ffg900", oem.string(1));
    try std.testing.expectEqualStrings("io.systemd.boot.kernel-cmdline-extra=mtdparts=spi0.0:11M(fpga-bitstream)", oem.string(2));
    try std.testing.expectEqualStrings("io.systemd.stub.kernel-cmdline-extra=mtdparts=spi0.0:11M(fpga-bitstream)", oem.string(3));
}

test "a soldered memory keeps its build-time size at boot" {
    const info: BoardInfo = .{ .memory = &.{
        .{ .type = .ddr3, .form_factor = .chip, .width_bits = 16, .size_bytes = 256 << 20 },
    } };
    const a = comptime assemble(info, test_fw);
    try std.testing.expect(a.runtime_array == null);
    try std.testing.expect(a.runtime_device == null);

    var table = a.bytes[0..a.bytes.len].*;
    patchRam(a, &table, 2 * gib);
    const chip = find(&table, 17, 0).?.formatted;
    try std.testing.expectEqual(@as(u16, 256), std.mem.readInt(u16, chip[12..14], .little));
    const array = find(&table, 16, 0).?.formatted;
    try std.testing.expectEqual(@as(u32, 256 * 1024), std.mem.readInt(u32, array[7..11], .little));
}

test "each memory gets its own device structure and handle" {
    const info: BoardInfo = .{ .memory = &.{
        .{ .type = .ddr3, .form_factor = .chip, .width_bits = 16, .size_bytes = 256 << 20 },
        .{ .type = .sram, .form_factor = .chip, .width_bits = 8, .size_bytes = 1 << 20 },
    } };
    const a = comptime assemble(info, test_fw);
    const table = a.bytes;

    try std.testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, find(table, 16, 0).?.formatted[13..15], .little));
    const second = find(table, 17, 1).?;
    try std.testing.expectEqual(@as(u16, 0x1101), std.mem.readInt(u16, second.formatted[2..4], .little));
    try std.testing.expectEqual(@as(u8, 0x06), second.formatted[18]); // SRAM
    try std.testing.expectEqualStrings("DIMM 1", second.string(1));
    try std.testing.expect(find(table, 17, 2) == null);
}

test "a sealed entry point sums to zero and names the table" {
    var entry: structs.EntryPoint = .{ .major = 3, .minor = 6, .table_max_size = 445, .table_address = 0 };
    seal(&entry, 0x8123_4560);
    var sum: u8 = 0;
    for (std.mem.asBytes(&entry)) |b| sum +%= b;
    try std.testing.expectEqual(@as(u8, 0), sum);
    try std.testing.expectEqual(@as(u64, 0x8123_4560), entry.table_address);

    // A second seal at a new address stays valid.
    seal(&entry, 0x9000_0000);
    sum = 0;
    for (std.mem.asBytes(&entry)) |b| sum +%= b;
    try std.testing.expectEqual(@as(u8, 0), sum);
}

test "an empty board string becomes string 0 and keeps the later strings" {
    const a = comptime assemble(.{ .sku = "" }, test_fw);
    const system = find(a.bytes, 1, 0).?;
    try std.testing.expectEqual(@as(u8, 0), system.formatted[0x19]); // SKU
    try std.testing.expectEqual(@as(u8, 5), system.formatted[0x1a]); // family
    try std.testing.expectEqualStrings("River", system.string(5));
    try std.testing.expectEqualStrings("River", find(a.bytes, 2, 0).?.string(2));
}

test "a board vendor does not rename the maker of the firmware or the CPU" {
    const a = comptime assemble(.{ .vendor = "Acme Boards" }, test_fw);
    try std.testing.expectEqualStrings("Lilith Semiconductor", find(a.bytes, 0, 0).?.string(1));
    try std.testing.expectEqualStrings("Lilith Semiconductor", find(a.bytes, 4, 0).?.string(2));
    try std.testing.expectEqualStrings("Acme Boards", find(a.bytes, 1, 0).?.string(1));
    try std.testing.expectEqualStrings("Acme Boards", find(a.bytes, 2, 0).?.string(1));
    try std.testing.expectEqualStrings("Acme Boards", find(a.bytes, 3, 0).?.string(1));
}

test "an empty CPU model falls back to the device tree model" {
    const info: BoardInfo = .{ .cpu = .{ .model = "", .harts = 4 } };
    const fw: Firmware = .{ .major = 0, .minor = 1, .patch = 0, .release_date = "01/01/2026", .cpu_model = "River Core" };
    const a = comptime assemble(info, fw);
    const cpu = find(a.bytes, 4, 0).?;
    try std.testing.expectEqual(@as(u8, 3), cpu.formatted[0x10]); // version string number
    try std.testing.expectEqualStrings("River Core", cpu.string(3));
    try std.testing.expectEqual(@as(u8, 4), cpu.formatted[0x23]); // core count
}

test "a unit ID sets the serial number and a version 8 UUID" {
    const a = comptime assemble(.{}, test_fw);
    var table = a.bytes[0..a.bytes.len].*;
    patchUnitId(a, &table, 0x01ab_cdef_0123_4567);

    const system = find(&table, 1, 0).?;
    try std.testing.expectEqualStrings("01ABCDEF01234567", system.string(4));
    try std.testing.expectEqualStrings("0", system.string(5));
    try std.testing.expectEqualSlices(u8, &.{
        0x57, 0x65, 0x69, 0x72, 0xab, 0x01, 0x00, 0x80,
        0x80, 0x00, 0xcd, 0xef, 0x01, 0x23, 0x45, 0x67,
    }, system.formatted[@offsetOf(structs.System, "uuid")..][0..16]);
}

test "a unit ID goes to the serial slot of a board with its own strings" {
    const a = comptime assemble(.{ .vendor = "Acme", .product = "Board 7", .version = "" }, test_fw);
    var table = a.bytes[0..a.bytes.len].*;
    patchUnitId(a, &table, 0x1f);

    const system = find(&table, 1, 0).?;
    try std.testing.expectEqualStrings("Acme", system.string(1));
    try std.testing.expectEqualStrings("Board 7", system.string(2));
    try std.testing.expectEqualStrings("000000000000001F", system.string(3));
}

test "the BIOS version is the plain major.minor.patch of the build" {
    const fw: Firmware = .{ .major = 1, .minor = 12, .patch = 3, .release_date = "01/01/2026" };
    const bios = find(comptime assemble(.{}, fw).bytes, 0, 0).?;
    try std.testing.expectEqualStrings("1.12.3", bios.string(2));
    try std.testing.expectEqual(@as(u8, 1), bios.formatted[0x14]); // major release
    try std.testing.expectEqual(@as(u8, 12), bios.formatted[0x15]); // minor release
}

/// The instance ID that the fwupd MTD plugin makes for the river-firmware
/// partition, from the type 1 manufacturer and product.
fn mtdInstanceId(comptime vendor: []const u8, comptime product: []const u8) []const u8 {
    return "MTD\\VENDOR_" ++ fwupdSafe(vendor) ++ "&PRODUCT_" ++ fwupdSafe(product) ++ "&NAME_river-firmware";
}

/// The rule of fu_device_strsafe_instance_id in fwupd: each run of space,
/// `_&/\-(),` and control characters becomes one `-`. Then one leading and
/// one trailing `-` go, and then the whitespace at the two ends.
fn fwupdSafe(comptime s: []const u8) []const u8 {
    @setEvalBranchQuota(10_000);
    var out: []const u8 = "";
    var content = false;
    for (s) |c| {
        if (std.mem.indexOfScalar(u8, " _&/\\-(),", c) != null or !std.ascii.isPrint(c)) {
            if (content) out = out ++ "-";
            content = false;
        } else {
            out = out ++ &[1]u8{c};
            content = true;
        }
    }
    if (out.len > 0 and out[0] == '-') out = out[1..];
    if (out.len > 0 and out[out.len - 1] == '-') out = out[0 .. out.len - 1];
    return std.mem.trim(u8, out, &std.ascii.whitespace);
}

test "fwupd makes one dash of each run of the characters it does not keep" {
    try std.testing.expectEqualStrings("Estuary-V1-KC705", comptime fwupdSafe("Estuary V1 (KC705)"));
    try std.testing.expectEqualStrings("Acme-Rev-2-Board", comptime fwupdSafe("Acme (Rev 2), Board"));
    try std.testing.expectEqualStrings("river-firmware", comptime fwupdSafe("river-firmware"));
    try std.testing.expectEqualStrings("Lilith-Semiconductor", comptime fwupdSafe(" Lilith  Semiconductor_"));
    try std.testing.expectEqualStrings("a-b", comptime fwupdSafe("(a) -- (b)"));
}

test "the product name comes from the SoC and the board name" {
    const info: BoardInfo = .{
        .soc = .{ .family = "Estuary", .variant = "V1" },
        .board = .{ .preset = "kc705", .name = "KC705" },
    };
    try std.testing.expectEqualStrings("Estuary V1 (KC705)", comptime productName(info, "River"));
    const a = comptime assemble(info, test_fw);
    try std.testing.expectEqualStrings("Estuary V1 (KC705)", find(a.bytes, 1, 0).?.string(2));
}

test "the product name falls back to the override and then the device tree model" {
    const soc_board: BoardInfo = .{
        .product = "Custom Board",
        .soc = .{ .family = "Estuary", .variant = "V1" },
        .board = .{ .preset = "kc705", .name = "KC705" },
    };
    try std.testing.expectEqualStrings("Custom Board", comptime productName(soc_board, "River"));
    try std.testing.expectEqualStrings("River Virt", comptime productName(.{}, "River Virt"));
    const no_name: BoardInfo = .{ .soc = .{ .family = "Estuary" }, .board = .{ .preset = "kc705" } };
    try std.testing.expectEqualStrings("River Virt", comptime productName(no_name, "River Virt"));
    const no_variant: BoardInfo = .{ .soc = .{ .family = "Estuary" }, .board = .{ .preset = "kc705", .name = "KC705" } };
    try std.testing.expectEqualStrings("Estuary (KC705)", comptime productName(no_variant, "River Virt"));
}

const BoardFile = struct { info: BoardInfo, instance_id: []const u8 };

/// Each board file in test/boards. A change to these IDs breaks the match of
/// the fwupd quirk file on the boards in the field.
const board_files = [_]BoardFile{
    .{
        .info = @import("kc705_board"),
        .instance_id = "MTD\\VENDOR_Lilith-Semiconductor&PRODUCT_Estuary-V1-KC705&NAME_river-firmware",
    },
};

test "the fwupd instance ID of each board file stays the same" {
    inline for (board_files) |f| {
        const id = comptime mtdInstanceId(f.info.vendor, productName(f.info, "River"));
        try std.testing.expectEqualStrings(f.instance_id, id);
    }
}

const socketed_ddr3: BoardInfo = .{ .memory = &.{
    .{ .type = .ddr3, .form_factor = .sodimm, .width_bits = 64, .max_size_bytes = gib },
} };

const micron: Module = .{
    .maker = "Micron",
    .serial = .{ 0x12, 0x34, 0x56, 0x78 },
    .part = "MT8JTF12864AZ-1G4F",
    .ranks = 1,
    .size_mb = 1024,
    .module_type = 0x2,
};

fn dimmSizeMb(dimm: Found) u16 {
    return std.mem.readInt(u16, dimm.formatted[12..14], .little);
}

fn trimmed(s: []const u8) []const u8 {
    return std.mem.trimEnd(u8, s, " ");
}

test "a module patch fills the maker, serial, part and ranks of the memory" {
    const a = comptime assemble(socketed_ddr3, spd_fw);
    var table = a.bytes[0..a.bytes.len].*;
    patchModule(a, &table, micron);

    const dimm = find(&table, 17, 0).?;
    try std.testing.expectEqualStrings("Micron", trimmed(dimm.string(3)));
    try std.testing.expectEqualStrings("12345678", dimm.string(4));
    try std.testing.expectEqualStrings("MT8JTF12864AZ-1G4F", trimmed(dimm.string(6)));
    try std.testing.expectEqual(@as(u8, 1), dimm.formatted[0x1b]);
    // The slots keep their length, so the strings after them do not move.
    try std.testing.expectEqual(@as(usize, 24), dimm.string(3).len);
    try std.testing.expectEqualStrings("0", dimm.string(5));
}

test "a memory with an spd reader has a maker slot of spaces before the patch" {
    const a = comptime assemble(socketed_ddr3, spd_fw);
    const dimm = find(a.bytes, 17, 0).?;
    try std.testing.expectEqualStrings(&@as([24]u8, @splat(' ')), dimm.string(3));
    try std.testing.expectEqual(@as(u8, 0), dimm.formatted[0x1b]);
}

test "a second module patch clears the longer strings of the first" {
    const a = comptime assemble(socketed_ddr3, spd_fw);
    var table = a.bytes[0..a.bytes.len].*;
    patchModule(a, &table, .{ .maker = "Smart Modular", .serial = @splat(0xff), .part = "LONG-PART-NUMBER-18", .ranks = 2, .size_mb = 2048, .module_type = 0 });
    patchModule(a, &table, micron);

    const dimm = find(&table, 17, 0).?;
    try std.testing.expectEqualStrings("Micron", trimmed(dimm.string(3)));
    try std.testing.expectEqualStrings("MT8JTF12864AZ-1G4F", trimmed(dimm.string(6)));
    try std.testing.expectEqual(@as(u8, 1), dimm.formatted[0x1b]);
    try std.testing.expectEqual(@as(u16, 1024), dimmSizeMb(dimm));
}

test "module strings longer than their slots are cut to the slots" {
    const a = comptime assemble(socketed_ddr3, spd_fw);
    var table = a.bytes[0..a.bytes.len].*;
    patchModule(a, &table, .{
        .maker = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123",
        .serial = micron.serial,
        .part = "0123456789abcdefghijKLMNO",
        .ranks = 1,
        .size_mb = 0,
        .module_type = 0,
    });

    const dimm = find(&table, 17, 0).?;
    try std.testing.expectEqualStrings("ABCDEFGHIJKLMNOPQRSTUVWX", dimm.string(3));
    try std.testing.expectEqualStrings("0123456789abcdefghij", dimm.string(6));
    try std.testing.expectEqualStrings("0", dimm.string(5));
}

test "module bytes that are not printable become spaces" {
    const a = comptime assemble(socketed_ddr3, spd_fw);
    var table = a.bytes[0..a.bytes.len].*;
    patchModule(a, &table, .{ .maker = "Micron", .serial = micron.serial, .part = "MT\x00\x00\xffZ", .ranks = 1, .size_mb = 0, .module_type = 0 });

    const dimm = find(&table, 17, 0).?;
    try std.testing.expectEqualStrings("MT   Z", trimmed(dimm.string(6)));
    try std.testing.expectEqualStrings("0", dimm.string(5));
    try std.testing.expect(find(&table, 127, 0) != null);
}

test "a board with no spd reader has no module slots" {
    const a = comptime assemble(.{}, test_fw);
    try std.testing.expect(a.runtime_module == null);
    var table = a.bytes[0..a.bytes.len].*;
    patchModule(a, &table, micron);
    try std.testing.expectEqualSlices(u8, a.bytes, &table);
}

const soldered_ddr3: BoardInfo = .{ .memory = &.{
    .{ .type = .ddr3, .size_bytes = 1073737728, .width_bits = 64, .form_factor = .chip },
} };

test "a soldered memory with an spd reader gets the module, the spd size and the spd form factor" {
    const a = comptime assemble(soldered_ddr3, spd_fw);
    try std.testing.expect(a.runtime_module != null);
    var table = a.bytes[0..a.bytes.len].*;
    patchRam(a, &table, 512 << 20);
    patchModule(a, &table, micron);

    const dimm = find(&table, 17, 0).?;
    try std.testing.expectEqualStrings("Micron", trimmed(dimm.string(3)));
    try std.testing.expectEqualStrings("12345678", dimm.string(4));
    try std.testing.expectEqualStrings("MT8JTF12864AZ-1G4F", trimmed(dimm.string(6)));
    try std.testing.expectEqual(@as(u8, 1), dimm.formatted[0x1b]);
    try std.testing.expectEqual(@as(u8, 0x09), dimm.formatted[14]); // DIMM
    try std.testing.expectEqual(@as(u16, 1024), dimmSizeMb(dimm));
}

test "a module with no spd size keeps the board size" {
    const a = comptime assemble(soldered_ddr3, spd_fw);
    var table = a.bytes[0..a.bytes.len].*;
    var module = micron;
    module.size_mb = 0;
    patchModule(a, &table, module);
    try std.testing.expectEqual(@as(u16, 1023), dimmSizeMb(find(&table, 17, 0).?));
}

test "the spd module type sets the form factor" {
    const a = comptime assemble(soldered_ddr3, spd_fw);
    var table = a.bytes[0..a.bytes.len].*;
    var module = micron;
    for ([_][2]u8{ .{ 0x3, 0x0d }, .{ 0x4, 0x01 }, .{ 0x0, 0x01 }, .{ 0x1, 0x09 } }) |c| {
        module.module_type = @intCast(c[0]);
        patchModule(a, &table, module);
        try std.testing.expectEqual(c[1], find(&table, 17, 0).?.formatted[14]);
    }
}

test "a module type of 0 keeps the board form factor" {
    const a = comptime assemble(soldered_ddr3, spd_fw);
    var table = a.bytes[0..a.bytes.len].*;
    var module = micron;
    module.module_type = 0;
    patchModule(a, &table, module);
    try std.testing.expectEqual(@as(u8, 0x05), find(&table, 17, 0).?.formatted[14]);
}

test "a soldered memory with no spd reader keeps the board size" {
    const a = comptime assemble(soldered_ddr3, test_fw);
    var table = a.bytes[0..a.bytes.len].*;
    patchRam(a, &table, 512 << 20);
    patchModule(a, &table, micron);
    try std.testing.expectEqual(@as(u16, 1023), dimmSizeMb(find(&table, 17, 0).?));
}

test "the spd size replaces the RAM size of a socketed memory" {
    const a = comptime assemble(socketed_ddr3, spd_fw);
    var table = a.bytes[0..a.bytes.len].*;
    patchRam(a, &table, 512 << 20);
    try std.testing.expectEqual(@as(u16, 512), dimmSizeMb(find(&table, 17, 0).?));
    patchModule(a, &table, micron);
    try std.testing.expectEqual(@as(u16, 1024), dimmSizeMb(find(&table, 17, 0).?));
}

test "an spd size too large for the size field is cut to the largest value" {
    const a = comptime assemble(socketed_ddr3, spd_fw);
    var table = a.bytes[0..a.bytes.len].*;
    var module = micron;
    module.size_mb = 0xffff;
    patchModule(a, &table, module);
    try std.testing.expectEqual(structs.MemoryDevice.size_mb_max, dimmSizeMb(find(&table, 17, 0).?));
}

test "a board with an spd reader and no memory list gets the module" {
    const a = comptime assemble(.{}, spd_fw);
    var table = a.bytes[0..a.bytes.len].*;
    patchModule(a, &table, micron);
    try std.testing.expectEqualStrings("Micron", trimmed(find(&table, 17, 0).?.string(3)));
}

test "a socketed memory with no spd reader keeps the board vendor and the old slots" {
    const a = comptime assemble(socketed_ddr3, test_fw);
    try std.testing.expect(a.runtime_module == null);
    var table = a.bytes[0..a.bytes.len].*;
    patchModule(a, &table, micron);

    const dimm = find(&table, 17, 0).?;
    try std.testing.expectEqualStrings("Lilith Semiconductor", dimm.string(3));
    try std.testing.expectEqualStrings("00000000", dimm.string(4));
    try std.testing.expectEqualStrings("Unknown", trimmed(dimm.string(6)));
    try std.testing.expectEqual(@as(u8, 0), dimm.formatted[0x1b]);
}

test "each hart gets a type 44 structure that points at the processor" {
    const fw: Firmware = .{ .major = 0, .minor = 1, .patch = 0, .release_date = "01/01/2026", .hart_ids = &.{ 0, 1 } };
    const a = comptime assemble(.{}, fw);
    inline for (.{ 0, 1 }) |i| {
        const s = find(a.bytes, 44, i).?;
        try std.testing.expectEqual(@as(u8, 0x2a), s.formatted[1]);
        try std.testing.expectEqual(@as(u16, 0x2c00 + i), std.mem.readInt(u16, s.formatted[2..4], .little));
        try std.testing.expectEqual(@as(u16, 0x0400), std.mem.readInt(u16, s.formatted[4..6], .little));
        try std.testing.expectEqual(@as(u8, 34), s.formatted[6]); // block length
        try std.testing.expectEqual(@as(u8, 0x07), s.formatted[7]); // RV64
        try std.testing.expectEqual(@as(u16, 0x0100), std.mem.readInt(u16, s.formatted[8..10], .little));
        try std.testing.expectEqual(@as(u64, i), std.mem.readInt(u64, s.formatted[0x0a..0x12], .little));
        try std.testing.expectEqualStrings("\x00", s.strings); // no strings
    }
    try std.testing.expect(find(a.bytes, 44, 2) == null);
}

test "a CPU ID patch writes the IDs into each type 44 structure" {
    const fw: Firmware = .{ .major = 0, .minor = 1, .patch = 0, .release_date = "01/01/2026", .hart_ids = &.{ 0, 1 } };
    const a = comptime assemble(.{}, fw);
    var table = a.bytes[0..a.bytes.len].*;
    patchCpuIds(a, &table, 0x489, 0x8000_0000_0000_0007, 0x2024_0101);

    inline for (.{ 0, 1 }) |i| {
        const s = find(&table, 44, i).?.formatted;
        try std.testing.expectEqual(@as(u64, i), std.mem.readInt(u64, s[0x0a..0x12], .little));
        try std.testing.expectEqual(@as(u64, 0x489), std.mem.readInt(u64, s[0x12..0x1a], .little));
        try std.testing.expectEqual(@as(u64, 0x8000_0000_0000_0007), std.mem.readInt(u64, s[0x1a..0x22], .little));
        try std.testing.expectEqual(@as(u64, 0x2024_0101), std.mem.readInt(u64, s[0x22..0x2a], .little));
    }
    try std.testing.expect(find(&table, 127, 0) != null);
}

test "a default board has one type 44 structure for hart 0" {
    const table = defaultTable();
    const s = find(&table, 44, 0).?.formatted;
    try std.testing.expectEqual(@as(u64, 0), std.mem.readInt(u64, s[0x0a..0x12], .little));
    try std.testing.expect(find(&table, 44, 1) == null);
    try std.testing.expect(find(&table, 41, 0) == null);
}

test "each onboard device gets a type 41 structure with no PCI address" {
    const fw: Firmware = .{
        .major = 0,
        .minor = 1,
        .patch = 0,
        .release_date = "01/01/2026",
        .onboard = &.{
            .{ .kind = .ethernet, .designation = "Ethernet 0" },
            .{ .kind = .other, .designation = "SD 0" },
            .{ .kind = .other, .designation = "SD 1" },
        },
    };
    const a = comptime assemble(.{}, fw);

    const eth = find(a.bytes, 41, 0).?;
    try std.testing.expectEqualSlices(u8, &.{
        0x29, 0x0b, 0x00, 0x29, 0x01, 0x85, 0x01, 0xff, 0xff, 0xff, 0xff,
    }, eth.formatted);
    try std.testing.expectEqualStrings("Ethernet 0", eth.string(1));

    const sd1 = find(a.bytes, 41, 2).?;
    try std.testing.expectEqual(@as(u16, 0x2902), std.mem.readInt(u16, sd1.formatted[2..4], .little));
    try std.testing.expectEqual(@as(u8, 0x81), sd1.formatted[5]);
    try std.testing.expectEqual(@as(u8, 2), sd1.formatted[6]); // second of its kind
    try std.testing.expectEqualStrings("SD 1", sd1.string(1));
    try std.testing.expect(find(a.bytes, 41, 3) == null);
}

const l1_32k: Cache = .{ .size = 32768, .line = 32, .sets = 1024 };

test "each L1 cache gets a type 7 structure and the processor names the data cache" {
    const fw: Firmware = .{ .major = 0, .minor = 1, .patch = 0, .release_date = "01/01/2026", .l1i = l1_32k, .l1d = l1_32k };
    const a = comptime assemble(.{}, fw);

    const icache = find(a.bytes, 7, 0).?;
    try std.testing.expectEqualSlices(u8, &.{
        0x07, 0x1b, 0x00, 0x07, // header
        0x01, // designation
        0x80, 0x03, // L1, internal, enabled, mode unknown
        0x20, 0x00, 0x20, 0x00, // 32 KiB maximum and installed
        0x02, 0x00, 0x02, 0x00, // SRAM type unknown
        0x00, // speed unknown
        0x02, // error correction unknown
        0x03, // instruction
        0x03, // direct mapped
        0x20, 0x00, 0x00, 0x00, 0x20, 0x00, 0x00, 0x00, // size 2 fields
    }, icache.formatted);
    try std.testing.expectEqualStrings("L1 Instruction", icache.string(1));

    const dcache = find(a.bytes, 7, 1).?;
    try std.testing.expectEqual(@as(u16, 0x0701), std.mem.readInt(u16, dcache.formatted[2..4], .little));
    try std.testing.expectEqual(@as(u8, 0x04), dcache.formatted[0x11]);
    try std.testing.expectEqualStrings("L1 Data", dcache.string(1));
    try std.testing.expect(find(a.bytes, 7, 2) == null);

    const cpu = find(a.bytes, 4, 0).?.formatted;
    try std.testing.expectEqual(@as(u16, 0x0701), std.mem.readInt(u16, cpu[0x1a..0x1c], .little));
    try std.testing.expectEqual(@as(u16, 0xffff), std.mem.readInt(u16, cpu[0x1c..0x1e], .little));
    try std.testing.expectEqual(@as(u16, 0xffff), std.mem.readInt(u16, cpu[0x1e..0x20], .little));
}

test "a cache under 1 KiB gets no type 7 structure" {
    const fw: Firmware = .{
        .major = 0,
        .minor = 1,
        .patch = 0,
        .release_date = "01/01/2026",
        .l1i = .{ .size = 512, .line = 16, .sets = 32 },
        .l1d = .{ .size = 512, .line = 16, .sets = 32 },
    };
    const a = comptime assemble(.{}, fw);
    try std.testing.expect(find(a.bytes, 7, 0) == null);
    const cpu = find(a.bytes, 4, 0).?.formatted;
    try std.testing.expectEqual(@as(u16, 0xffff), std.mem.readInt(u16, cpu[0x1a..0x1c], .little));
}

test "a processor with only an instruction cache names that cache" {
    const fw: Firmware = .{ .major = 0, .minor = 1, .patch = 0, .release_date = "01/01/2026", .l1i = l1_32k };
    const a = comptime assemble(.{}, fw);
    try std.testing.expectEqualStrings("L1 Instruction", find(a.bytes, 7, 0).?.string(1));
    try std.testing.expect(find(a.bytes, 7, 1) == null);
    const cpu = find(a.bytes, 4, 0).?.formatted;
    try std.testing.expectEqual(@as(u16, 0x0700), std.mem.readInt(u16, cpu[0x1a..0x1c], .little));
}

test "a board with no caches keeps no cache in the processor and has no type 7" {
    const table = defaultTable();
    try std.testing.expect(find(&table, 7, 0) == null);
    const cpu = find(&table, 4, 0).?.formatted;
    try std.testing.expectEqual(structs.Processor.no_cache, std.mem.readInt(u16, cpu[0x1a..0x1c], .little));
}

test "the type 7 associativity comes from the ways of the cache" {
    const Case = struct { sets: u32, code: u8 };
    const cases = [_]Case{
        .{ .sets = 512, .code = 0x04 },
        .{ .sets = 256, .code = 0x05 },
        .{ .sets = 128, .code = 0x07 },
        .{ .sets = 64, .code = 0x08 },
        .{ .sets = 32, .code = 0x0b },
        .{ .sets = 1, .code = 0x06 },
    };
    for (cases) |c| {
        try std.testing.expectEqual(c.code, associativity(.{ .size = 32768, .line = 32, .sets = c.sets }));
    }
    try std.testing.expectEqual(@as(u8, 0x09), associativity(.{ .size = 12288, .line = 32, .sets = 32 }));
    try std.testing.expectEqual(@as(u8, 0x01), associativity(.{ .size = 3072, .line = 32, .sets = 32 }));
    try std.testing.expectEqual(@as(u8, 0x02), associativity(.{ .size = 1024, .line = 64, .sets = 32 }));
}

test "an spd reader makes an unknown memory type DDR3 and keeps a given type" {
    const unknown = comptime assemble(.{}, spd_fw);
    const given = comptime assemble(.{ .memory = &.{
        .{ .type = .sram, .form_factor = .chip, .width_bits = 8, .size_bytes = 1 << 20 },
    } }, spd_fw);
    const none = comptime assemble(.{}, test_fw);
    const memory_type = 0x12;
    try std.testing.expectEqual(@as(u8, 0x18), find(unknown.bytes, 17, 0).?.formatted[memory_type]);
    try std.testing.expectEqual(@as(u8, 0x06), find(given.bytes, 17, 0).?.formatted[memory_type]);
    try std.testing.expectEqual(@as(u8, 0x02), find(none.bytes, 17, 0).?.formatted[memory_type]);
}
