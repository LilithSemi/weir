//! The variable test app of the QEMU scripts. It reads, writes and deletes
//! EFI global variables from the Weir Shell:
//!   vartest get <name>
//!   vartest set <name> <attributes in hex> <data in hex>
//!   vartest del <name>

const std = @import("std");
const uefi = @import("uefi");

pub const std_options = uefi.std_options;
pub const panic = uefi.panic;

const efi = std.os.uefi;
const Status = efi.Status;
const RuntimeServices = efi.tables.RuntimeServices;
const guid = &efi.tables.global_variable;

const ShellParameters = extern struct {
    argv: [*]const [*:0]const u16,
    argc: usize,
    stdin: ?efi.FileHandle,
    stdout: ?efi.FileHandle,
    stderr: ?efi.FileHandle,

    pub const guid align(8) = efi.protocol.ShellParameters.guid;
};

var data_buf: [1024]u8 = undefined;
var text_buf: [2048]u8 = undefined;

pub fn main() Status {
    const out = uefi.init();
    const bs = efi.system_table.boot_services orelse return .aborted;
    const params = (bs.handleProtocol(ShellParameters, efi.handle) catch null) orelse return .invalid_parameter;
    const status = run(out, efi.system_table.runtime_services, params.argv[0..params.argc]);
    if (status != .success) out.print("vartest: {s}\n", .{std.enums.tagName(Status, status) orelse "unknown"}) catch {};
    return status;
}

fn run(out: *std.Io.Writer, rs: *RuntimeServices, args: []const [*:0]const u16) Status {
    if (args.len < 3) return .invalid_parameter;
    const op = ascii(std.mem.span(args[1]), &text_buf) orelse return .invalid_parameter;
    if (std.mem.eql(u8, op, "get")) return get(out, rs, args[2]);
    if (std.mem.eql(u8, op, "del")) return rs._setVariable(args[2], guid, .{}, 0, &data_buf);
    if (!std.mem.eql(u8, op, "set") or args.len != 5) return .invalid_parameter;
    const attr_text = ascii(std.mem.span(args[3]), &text_buf) orelse return .invalid_parameter;
    const attributes = std.fmt.parseInt(u32, attr_text, 16) catch return .invalid_parameter;
    const hex = ascii(std.mem.span(args[4]), &text_buf) orelse return .invalid_parameter;
    const data = std.fmt.hexToBytes(&data_buf, hex) catch return .invalid_parameter;
    return rs._setVariable(args[2], guid, @bitCast(attributes), data.len, data.ptr);
}

fn get(out: *std.Io.Writer, rs: *RuntimeServices, name: [*:0]const u16) Status {
    var attributes: RuntimeServices.VariableAttributes = .{};
    var size: usize = data_buf.len;
    const text = std.unicode.fmtUtf16Le(std.mem.span(name));
    switch (rs._getVariable(name, guid, &attributes, &size, &data_buf)) {
        .success => out.print("{f} attributes 0x{x} data {x}\n", .{ text, @as(u32, @bitCast(attributes)), data_buf[0..size] }) catch {},
        .not_found => out.print("{f} not_found\n", .{text}) catch {},
        else => |status| return status,
    }
    return .success;
}

fn ascii(units: []const u16, out: []u8) ?[]const u8 {
    if (units.len > out.len) return null;
    for (units, 0..) |u, i| out[i] = std.math.cast(u8, u) orelse return null;
    return out[0..units.len];
}
