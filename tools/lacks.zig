//! Fails when a file has one of the texts. Usage: lacks <file> <text>...
//! The build uses it to check that firmware with no Albion tree has no report code.

const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    var args = try init.minimal.args.iterateAllocator(gpa);
    defer args.deinit();
    _ = args.skip(); // zippy:ignore discarded_error -- the tool ignores the program name arg
    const path = args.next() orelse return error.Usage;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited);
    defer gpa.free(bytes);
    var count: usize = 0;
    while (args.next()) |text| : (count += 1) {
        if (std.mem.indexOf(u8, bytes, text) != null) return error.TextFound;
    }
    if (count == 0) return error.Usage;
}
