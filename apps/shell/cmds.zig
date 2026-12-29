//! The table of shell commands.

const std = @import("std");

const Shell = @import("shell.zig").Shell;

pub const Command = struct {
    name: []const u8,
    help: []const u8,
    run: *const fn (sh: *Shell, args: []const []const u16) anyerror!void,
};

pub const table = [_]Command{
    .{ .name = "map", .help = "list the volumes, fsN and blkN", .run = @import("cmd/map.zig").run },
    .{ .name = "cd", .help = "change the directory, or show it", .run = @import("cmd/cd.zig").run },
    .{ .name = "ls", .help = "list a directory", .run = @import("cmd/ls.zig").run },
    .{ .name = "cat", .help = "print files", .run = @import("cmd/cat.zig").run },
    .{ .name = "echo", .help = "print the arguments", .run = @import("cmd/echo.zig").run },
    .{ .name = "set", .help = "list, set or remove (-d) variables", .run = @import("cmd/set.zig").run },
    .{ .name = "memmap", .help = "list the memory map", .run = @import("cmd/memmap.zig").run },
    .{ .name = "dh", .help = "list the handles and their protocols", .run = @import("cmd/dh.zig").run },
    .{ .name = "mm", .help = "read or write memory: mm addr [value] [-w 1|2|4|8], numbers are decimal or 0x hex", .run = @import("cmd/mm.zig").run },
    .{ .name = "dmpstore", .help = "dump the EFI variables", .run = @import("cmd/dmpstore.zig").run },
    .{ .name = "reset", .help = "reset (-c, -w) or shut down (-s) the system", .run = @import("cmd/reset.zig").run },
    .{ .name = "help", .help = "list the commands", .run = @import("cmd/help.zig").run },
    .{ .name = "exit", .help = "leave the shell with the last error", .run = @import("cmd/exit.zig").run },
};

/// Compares a command name to a typed word, ignoring ASCII case.
pub fn nameMatches(name: []const u8, word: []const u16) bool {
    if (name.len != word.len) return false;
    for (name, word) |n, w| {
        if (w > 0x7f or std.ascii.toLower(@intCast(w)) != n) return false;
    }
    return true;
}
