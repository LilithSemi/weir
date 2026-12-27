//! Draws the setup model as text on the console.

const std = @import("std");
const model = @import("model.zig");
const Model = model.Model;

const page_names = [_][]const u8{ "Info", "Boot", "Exit" };

pub fn draw(out: *std.Io.Writer, m: *const Model) void {
    write(out, m) catch {};
}

fn write(out: *std.Io.Writer, m: *const Model) std.Io.Writer.Error!void {
    try out.writeAll("\x1b[2J\x1b[H");
    try out.print("Weir Setup{s}\n", .{if (m.dirty()) " *" else ""});
    for (page_names, 0..) |name, i| {
        if (i == @backingInt(m.page)) try out.print(" [{s}]", .{name}) else try out.print("  {s} ", .{name});
    }
    try out.writeAll("\n\n");
    switch (m.page) {
        .info => {
            const info = m.info;
            try out.writeAll("  Firmware: ");
            try writeSafe(out, info.vendor);
            try out.writeByte(' ');
            try writeSafe(out, info.version);
            try out.writeByte(' ');
            try writeSafe(out, info.date);
            try out.writeAll("\n  System: ");
            try writeSafe(out, info.manufacturer);
            try out.writeByte(' ');
            try writeSafe(out, info.product);
            try out.writeAll("\n  CPU: ");
            try writeSafe(out, info.cpu);
            try out.print(", {d} harts\n", .{info.harts});
            try out.print("  Memory: {d} MiB\n", .{info.ram_mib});
        },
        .boot => {
            for (m.entries[0..m.count], 0..) |*e, i| {
                try out.print("{s} [{s}] Boot{X:0>4} ", .{ cursor(m, i), if (e.active) "x" else " ", e.num });
                try writeSafe(out, e.text());
                try out.print("{s}\n", .{if (m.boot_next == e.num) " (next)" else ""});
            }
            try out.print("{s} Timeout: {d} s\n", .{ cursor(m, m.count), m.timeout });
        },
        .exit => for (model.exit_rows, 0..) |row, i| {
            try out.print("{s} {s}\n", .{ cursor(m, i), row });
        },
    }
    try out.writeAll("\n");
    try out.print("{s}\n", .{if (m.confirm) confirm_hint else hint(m.page)});
}

pub const confirm_hint = "Unsaved changes. Enter leaves without saving, ESC stays.";

pub fn hint(page: model.Page) []const u8 {
    return switch (page) {
        .info => "Tab: next page, ESC: leave",
        .boot => "Up/Down: select, Enter: on/off, +/-: move, N: boot next, 0-9: timeout, Tab: next page",
        .exit => "Up/Down: select, Enter: do it, Tab: next page",
    };
}

// Writes the text with control bytes as "?".
fn writeSafe(out: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    for (s) |c| try out.writeByte(if (c < 0x20 or c == 0x7f) '?' else c);
}

fn cursor(m: *const Model, row: usize) []const u8 {
    return if (m.row == row) ">" else " ";
}

const testing = std.testing;

fn render(m: *const Model, buf: []u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    draw(&w, m);
    return w.buffered();
}

fn withEntries() Model {
    var m: Model = .{ .page = .boot, .timeout = 3 };
    m.entries[0] = .{ .num = 1, .active = true, .saved_active = true };
    @memcpy(m.entries[0].label[0..3], "One");
    m.entries[0].label_len = 3;
    m.entries[1] = .{ .num = 0x2a, .active = false, .saved_active = false };
    @memcpy(m.entries[1].label[0..3], "Two");
    m.entries[1].label_len = 3;
    m.count = 2;
    return m;
}

test "the boot page marks the row, active and boot next" {
    var m = withEntries();
    m.boot_next = 0x2a;
    var buf: [1024]u8 = undefined;
    const text = render(&m, &buf);
    try testing.expect(std.mem.indexOf(u8, text, "Weir Setup *\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "  Info  [Boot]  Exit \n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "> [x] Boot0001 One\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "  [ ] Boot002A Two (next)\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "  Timeout: 3 s\n") != null);
}

test "the info page shows the smbios facts" {
    var m: Model = .{};
    m.info = .{ .vendor = "Lilith", .version = "1.2", .date = "12/26/2026", .manufacturer = "LilithSemi", .product = "KC705", .cpu = "River", .harts = 2, .ram_mib = 2048 };
    var buf: [1024]u8 = undefined;
    const text = render(&m, &buf);
    try testing.expect(std.mem.indexOf(u8, text, "Weir Setup\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "  Firmware: Lilith 1.2 12/26/2026\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "  CPU: River, 2 harts\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "  Memory: 2048 MiB\n") != null);
}

test "the confirm line replaces the hint" {
    var m: Model = .{ .page = .exit, .row = 2, .confirm = true };
    var buf: [1024]u8 = undefined;
    const text = render(&m, &buf);
    try testing.expect(std.mem.indexOf(u8, text, "> Exit\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Unsaved changes. Enter leaves without saving, ESC stays.\n") != null);
}

test "a full buffer cuts the text and does not fail" {
    const m = withEntries();
    var buf: [16]u8 = undefined;
    try testing.expectEqual(@as(usize, 16), render(&m, &buf).len);
}

test "the info and exit pages name their page" {
    var info: Model = .{};
    var buf: [1024]u8 = undefined;
    const info_text = render(&info, &buf);
    try testing.expect(std.mem.indexOf(u8, info_text, "Weir Setup\n") != null);
    try testing.expect(std.mem.indexOf(u8, info_text, " [Info]") != null);

    var ex: Model = .{ .page = .exit };
    const exit_text = render(&ex, &buf);
    try testing.expect(std.mem.indexOf(u8, exit_text, " [Exit]") != null);
}

test "the timeout row shows the marker" {
    var m = withEntries();
    m.row = m.count;
    var buf: [1024]u8 = undefined;
    const text = render(&m, &buf);
    try testing.expect(std.mem.indexOf(u8, text, "> Timeout: 3 s\n") != null);
}

test "control bytes in a label show as question marks" {
    var m = withEntries();
    const raw = "a\x1b[2Jb\nc\x7f";
    @memcpy(m.entries[0].label[0..raw.len], raw);
    m.entries[0].label_len = raw.len;
    var buf: [1024]u8 = undefined;
    const text = render(&m, &buf);
    try testing.expect(std.mem.indexOf(u8, text, "Boot0001 a?[2Jb?c?\n") != null);
}

test "control bytes in an smbios string show as question marks" {
    var m: Model = .{};
    m.info = .{ .vendor = "Li\rlith" };
    var buf: [1024]u8 = undefined;
    const text = render(&m, &buf);
    try testing.expect(std.mem.indexOf(u8, text, "  Firmware: Li?lith  \n") != null);
}
