//! Pack files into a WAPP volume image.
//!
//! Usage: appfs_pack <out> [<path> <file>]...
//!   path : the path inside the volume, with `\` separators
//!   file : the host file whose bytes go at that path

const std = @import("std");
const format = @import("format");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var args = try init.minimal.args.iterateAllocator(gpa);
    defer args.deinit();
    _ = args.skip(); // zippy:ignore discarded_error -- the tool ignores the program name arg
    const out_path = args.next() orelse return error.Usage;

    var files: std.ArrayList(format.File) = .empty;
    while (args.next()) |path| {
        const file_path = args.next() orelse return error.Usage;
        const data = try std.Io.Dir.cwd().readFileAlloc(io, file_path, arena, .unlimited);
        try files.append(arena, .{ .path = try arena.dupe(u8, path), .data = data });
    }

    const image = try format.pack(gpa, files.items, .{ .compress = false });
    defer gpa.free(image);

    const out = try std.Io.Dir.cwd().createFile(io, out_path, .{});
    defer out.close(io);
    try out.writePositionalAll(io, image, 0);
}
