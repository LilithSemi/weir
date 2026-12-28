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
            var lines: [model.info_lines_max]model.Line = undefined;
            var text: [model.info_text_max]u8 = undefined;
            for (model.infoLines(m, &lines, &text)) |line| switch (line) {
                .heading => |name| try out.print("  {s}\n", .{name}),
                .fact => |f| {
                    // A continued value lines up under the value of "ISA: ".
                    if (f.name.len == 0) try out.writeAll("         ") else {
                        try out.writeAll("    ");
                        try writeSafe(out, f.name);
                        if (f.value.len != 0) try out.writeAll(": ");
                    }
                    try writeSafe(out, f.value);
                    try out.writeByte('\n');
                },
            };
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
        .info => "Up/Down: scroll, Tab: next page, ESC: leave",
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

test "the info page shows each section and fact in order" {
    const m = model.sampleModel();
    var buf: [4096]u8 = undefined;
    const text = render(&m, &buf);
    try testing.expect(std.mem.indexOf(u8, text, "Weir Setup\n") != null);
    const want = [_][]const u8{
        "  Firmware\n",
        "    Version: Weir 0.1.0\n",
        "    Vendor: Lilith Semiconductor\n",
        "  System\n",
        "  CPU\n",
        "    L1 cache: 32 KiB instruction, 32 KiB data\n",
        "  Memory\n",
        "    DIMM 0: 1024 MiB, Micron MT8JTF12864AZ, serial 12345678, 1 rank\n",
        "    DIMM 1: 1024 MiB\n",
        "  Storage\n",
        "    Disk 0: 31.9 GB, removable (ESP)\n",
        "  Network\n",
        "    Ethernet 0: aa:bb:cc:dd:ee:ff\n",
        "    WiFi: present\n",
        "Up/Down: scroll, Tab: next page, ESC: leave\n",
    };
    var at: usize = 0;
    for (want) |w| {
        const found = std.mem.indexOfPos(u8, text, at, w) orelse return error.TestExpectedLine;
        at = found + w.len;
    }
    try testing.expect(std.mem.indexOf(u8, text, "> ") == null);
}

test "the info page shows None found for an empty section" {
    const m: Model = .{};
    var buf: [4096]u8 = undefined;
    const text = render(&m, &buf);
    try testing.expect(std.mem.indexOf(u8, text, "  Memory\n    None found\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "  Storage\n    None found\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "  Network\n    None found\n") != null);
}

test "long values keep each info line inside 80 columns" {
    var m = model.sampleModel();
    var isa: [400]u8 = undefined;
    for (&isa, 0..) |*c, i| c.* = if (i % 9 == 8) '_' else 'z';
    m.facts.isa = &isa;
    const product: [200]u8 = @splat('y');
    const cpu: [90]u8 = @splat('c');
    const part: [60]u8 = @splat('p');
    m.info.product = &product;
    m.info.cpu = &cpu;
    m.info.dimms[0].part = &part;
    var buf: [8192]u8 = undefined;
    const text = render(&m, &buf);
    try testing.expect(std.mem.indexOf(u8, text, "    ISA: zzzzzzzz_") != null);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| try testing.expect(line.len <= 80);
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
    try testing.expect(std.mem.indexOf(u8, text, "    Vendor: Li?lith\n") != null);
}
