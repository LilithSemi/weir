//! Copy a PE32+ image and set the block size of its first base relocation block to "r_26".
//!
//! Usage: pe_corrupt_reloc <in> <out>

const std = @import("std");

const reloc_dir_index = 5;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    var args = try init.minimal.args.iterateAllocator(gpa);
    defer args.deinit();
    _ = args.skip(); // zippy:ignore discarded_error -- the tool ignores the program name arg
    const in_path = args.next() orelse return error.Usage;
    const out_path = args.next() orelse return error.Usage;

    const image = try std.Io.Dir.cwd().readFileAlloc(io, in_path, gpa, .unlimited);
    defer gpa.free(image);

    const pe_at = std.mem.readInt(u32, image[0x3c..][0..4], .little);
    const coff_at = pe_at + 4;
    const section_count = std.mem.readInt(u16, image[coff_at + 2 ..][0..2], .little);
    const opt_size = std.mem.readInt(u16, image[coff_at + 16 ..][0..2], .little);
    const opt_at = coff_at + 20;
    const dir_at = opt_at + 112 + reloc_dir_index * 8;
    const reloc_rva = std.mem.readInt(u32, image[dir_at..][0..4], .little);
    if (reloc_rva == 0) return error.NoRelocations;

    const sections_at = opt_at + opt_size;
    for (0..section_count) |i| {
        const sec = image[sections_at + i * 40 ..][0..40];
        const virtual_size = std.mem.readInt(u32, sec[8..12], .little);
        const virtual_address = std.mem.readInt(u32, sec[12..16], .little);
        const raw_pointer = std.mem.readInt(u32, sec[20..24], .little);
        if (reloc_rva < virtual_address or reloc_rva >= virtual_address + virtual_size) continue;
        const at = raw_pointer + (reloc_rva - virtual_address) + 4;
        @memcpy(image[at..][0..4], "r_26");
        const out = try std.Io.Dir.cwd().createFile(io, out_path, .{});
        defer out.close(io);
        try out.writePositionalAll(io, image, 0);
        return;
    }
    return error.NoRelocations;
}
