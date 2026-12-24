const std = @import("std");
const efi = std.os.uefi;
const Shell = @import("../shell.zig").Shell;

const type_names = [_][]const u8{
    "reserved",  "loader_code",  "loader_data", "bs_code",
    "bs_data",   "rt_code",      "rt_data",     "conventional",
    "unusable",  "acpi_reclaim", "acpi_nvs",    "mmio",
    "mmio_port", "pal_code",     "persistent",  "unaccepted",
};

/// Room for descriptors that a pool allocation adds between the two calls.
const spare_descriptors = 8;

pub fn run(sh: *Shell, args: []const []const u16) anyerror!void {
    if (args.len != 0) return error.InvalidParameter;
    const map_info = try sh.bs.getMemoryMapInfo();
    const size = (map_info.len + spare_descriptors) * map_info.descriptor_size;
    const buf = try sh.bs.allocatePool(.boot_services_data, size);
    defer sh.bs.freePool(buf.ptr) catch {};
    const map = try sh.bs.getMemoryMap(buf);
    try sh.out.writeAll("type          start             pages             attributes\n");
    for (0..map.info.len) |i| {
        // The type is read as a number. A value that MemoryType does not name
        // is not valid in the enum.
        const d = map.getUnchecked(i);
        const bytes: [*]const u8 = @ptrCast(d);
        const kind = std.mem.readInt(u32, bytes[0..4], .little);
        if (kind < type_names.len) {
            try sh.out.print("{s:<13}", .{type_names[kind]});
        } else {
            try sh.out.print("0x{x:0>8}   ", .{kind});
        }
        try sh.out.print(" {x:0>16}  {x:0>16}  {x:0>16}\n", .{
            d.physical_start,
            d.number_of_pages,
            @as(u64, @bitCast(d.attribute)),
        });
    }
}
