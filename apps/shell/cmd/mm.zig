const std = @import("std");
const Shell = @import("../shell.zig").Shell;

const dash_w = std.unicode.utf8ToUtf16LeStringLiteral("-w");

/// `mm <addr> [value] [-w 1|2|4|8]`. A number is decimal, or hex after 0x.
pub fn run(sh: *Shell, args: []const []const u16) anyerror!void {
    var width: u8 = 4;
    var numbers: [2]u64 = undefined;
    var count: usize = 0;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u16, args[i], dash_w)) {
            i += 1;
            if (i == args.len) return error.InvalidParameter;
            width = switch (try number(args[i])) {
                1, 2, 4, 8 => |w| @intCast(w),
                else => return error.InvalidParameter,
            };
            continue;
        }
        if (count == numbers.len) return error.InvalidParameter;
        numbers[count] = try number(args[i]);
        count += 1;
    }
    if (count == 0) return error.InvalidParameter;
    const addr = numbers[0];
    if (addr % width != 0) return error.InvalidParameter;
    if (count == 2) {
        const value = numbers[1];
        if (width < 8 and value >> @intCast(width * 8) != 0) return error.InvalidParameter;
        // A write to a device can stop the board, so the line goes out first.
        try sh.out.print("write 0x{[v]x:0>[w]} to 0x{[a]x:0>16}\n", .{ .v = value, .w = width * 2, .a = addr });
        switch (width) {
            1 => store(u8, addr, @intCast(value)),
            2 => store(u16, addr, @intCast(value)),
            4 => store(u32, addr, @intCast(value)),
            8 => store(u64, addr, value),
            else => unreachable,
        }
        return;
    }
    const value: u64 = switch (width) {
        1 => load(u8, addr),
        2 => load(u16, addr),
        4 => load(u32, addr),
        8 => load(u64, addr),
        else => unreachable,
    };
    try sh.out.print("0x{[a]x:0>16}: 0x{[v]x:0>[w]}\n", .{ .a = addr, .v = value, .w = width * 2 });
}

fn load(comptime T: type, addr: u64) T {
    const p: *allowzero const volatile T = @ptrFromInt(addr);
    return p.*;
}

fn store(comptime T: type, addr: u64, value: T) void {
    const p: *allowzero volatile T = @ptrFromInt(addr);
    p.* = value;
}

fn number(word: []const u16) error{InvalidParameter}!u64 {
    var buf: [24]u8 = undefined;
    if (word.len > buf.len) return error.InvalidParameter;
    for (word, 0..) |c, i| buf[i] = if (c < 0x80) @intCast(c) else return error.InvalidParameter;
    return std.fmt.parseInt(u64, buf[0..word.len], 0) catch error.InvalidParameter;
}
