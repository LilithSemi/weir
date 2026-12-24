const std = @import("std");
const efi = std.os.uefi;
const Shell = @import("../shell.zig").Shell;

/// The most data bytes that a variable shows.
const dump_limit = 256;
const max_name_units = 512;

var name: [max_name_units:0]u16 = undefined;

pub fn run(sh: *Shell, args: []const []const u16) anyerror!void {
    if (args.len != 0) return error.InvalidParameter;
    const rs = efi.system_table.runtime_services;
    name[0] = 0;
    var guid: efi.Guid = std.mem.zeroes(efi.Guid);
    var count: usize = 0;
    while (true) {
        if (sh.ctrlC()) {
            try sh.out.writeAll("^C\n");
            return error.Aborted;
        }
        var name_size: usize = max_name_units * 2;
        switch (rs._getNextVariableName(&name_size, &name, &guid)) {
            .success => {},
            .not_found => break,
            else => |status| return status.err(),
        }
        try show(sh, rs, &guid);
        count += 1;
    }
    try sh.out.print("{d} variables\n", .{count});
}

fn show(sh: *Shell, rs: *efi.tables.RuntimeServices, guid: *const efi.Guid) !void {
    const text = std.mem.sliceTo(&name, 0);
    try sh.out.writeAll("Variable ");
    try sh.writeWide(text);
    try sh.out.print(" {f}", .{guid.*});
    var size: usize = 0;
    var attributes: efi.tables.RuntimeServices.VariableAttributes = undefined;
    switch (rs._getVariable(&name, guid, &attributes, &size, null)) {
        .success, .buffer_too_small => {},
        else => |status| {
            try sh.out.print(" {s}\n", .{std.enums.tagName(efi.Status, status) orelse "unknown"});
            return;
        },
    }
    if (size == 0) {
        try sh.out.writeAll(" size 0\n");
        return;
    }
    const data = try sh.bs.allocatePool(.boot_services_data, size);
    defer sh.bs.freePool(data.ptr) catch {};
    var got = size;
    switch (rs._getVariable(&name, guid, &attributes, &got, data.ptr)) {
        .success => {},
        else => |status| {
            try sh.out.print(" {s}\n", .{std.enums.tagName(efi.Status, status) orelse "unknown"});
            return;
        },
    }
    try sh.out.print(" attributes 0x{x} size {d}\n", .{ @as(u32, @bitCast(attributes)), got });
    const shown = data[0..@min(got, dump_limit)];
    var at: usize = 0;
    while (at < shown.len) : (at += 16) {
        const row = shown[at..@min(at + 16, shown.len)];
        try sh.out.print("  {x:0>4}:", .{at});
        for (row) |b| try sh.out.print(" {x:0>2}", .{b});
        try sh.out.writeAll("\n");
    }
    if (got > dump_limit) try sh.out.print("  ({d} more bytes not shown)\n", .{got - dump_limit});
}
