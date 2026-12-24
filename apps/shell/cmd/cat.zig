const std = @import("std");
const Shell = @import("../shell.zig").Shell;
const info = @import("../info.zig");
const text = @import("../text.zig");

const chunk = 512;

pub fn run(sh: *Shell, args: []const []const u16) anyerror!void {
    if (args.len == 0) return error.InvalidParameter;
    for (args) |arg| try show(sh, arg);
}

fn show(sh: *Shell, arg: []const u16) !void {
    const t = try sh.target(arg);
    const f = try sh.open(&t, .read);
    defer f.close() catch {};
    if (try info.isDir(f)) return error.InvalidParameter;
    var buf: [chunk + 4]u8 = undefined;
    var kept: usize = 0;
    var wide = false;
    var first = true;
    var last: u16 = '\n';
    while (true) {
        if (sh.ctrlC()) {
            try sh.out.writeAll("^C\n");
            return error.Aborted;
        }
        const n = try f.read(buf[kept..][0..chunk]);
        if (n == 0) break;
        var data: []const u8 = buf[0 .. kept + n];
        if (first) {
            first = false;
            if (text.hasUtf16Bom(data)) {
                wide = true;
                data = data[2..];
            }
        }
        const tail = if (wide) text.utf16Tail(data) else text.utf8Tail(data);
        const body = data[0 .. data.len - tail];
        if (wide) {
            var units: [chunk / 2 + 2]u16 = undefined;
            const count = body.len / 2;
            for (0..count) |i| units[i] = std.mem.readInt(u16, body[i * 2 ..][0..2], .little);
            try sh.writeWide(units[0..count]);
            if (count != 0) last = units[count - 1];
        } else {
            try sh.out.writeAll(body);
            if (body.len != 0) last = body[body.len - 1];
        }
        std.mem.copyForwards(u8, buf[0..tail], data[data.len - tail ..]);
        kept = tail;
    }
    if (kept != 0) {
        if (wide) {
            var unit: [1]u16 = undefined;
            if (kept >= 2) {
                unit[0] = std.mem.readInt(u16, buf[0..2], .little);
                try sh.writeWide(&unit);
            }
            if (kept % 2 == 1) try sh.writeWide(&.{0xfffd});
            last = 0xfffd;
        } else {
            try sh.out.writeAll(buf[0..kept]);
            last = buf[kept - 1];
        }
    }
    if (last != '\n') try sh.out.writeAll("\n");
}
