//! Boots Weir on Mirage's River machine for a test and reads its console.

const std = @import("std");
const Machine = @import("mirage-machine").river;
const paths = @import("mirage_paths");

/// Instructions one wait may run before it fails.
pub const default_budget: u64 = 1_000_000_000;
/// Instructions between two checks of the console.
const slice: u64 = 1_000_000;
const tail_len = 2048;
const file_limit: std.Io.Limit = .limited(1 << 30);

pub const Session = struct {
    gpa: std.mem.Allocator,
    machine: *Machine,
    out: std.Io.Writer.Allocating,
    /// The console offset after the last match.
    seen: usize = 0,
    budget: u64 = default_budget,
    /// Text that must not come before the next match.
    forbidden: ?[]const u8 = null,
    /// The machine keeps pointers into the tree, so it lives as long as the machine.
    blob: []u8,
    /// The card, padded so the machine uses it where it is and never frees it.
    card: ?[]u8 = null,

    pub fn deinit(s: *Session) void {
        s.machine.destroy();
        s.out.deinit();
        s.gpa.free(s.blob);
        if (s.card) |c| s.gpa.free(c);
        s.gpa.destroy(s);
    }

    /// Runs until `text` is on the console after the last match.
    pub fn expect(s: *Session, text: []const u8) !void {
        var ran: u64 = 0;
        while (true) : (ran += slice) {
            if (try s.matched(text)) return;
            if (ran >= s.budget) break;
            const reason = s.machine.go(slice, null) catch |err| switch (err) {
                error.ExitsExhausted => continue,
                else => {
                    s.report(@errorName(err), text);
                    return err;
                },
            };
            if (try s.matched(text)) return;
            s.report(@tagName(reason), text);
            return error.TestUnexpectedResult;
        }
        s.report("timeout waiting for", text);
        return error.TestUnexpectedResult;
    }

    /// Types `text` and a carriage return.
    pub fn send(s: *Session, text: []const u8) !void {
        try s.typeIn(text);
        try s.typeIn("\r");
    }

    /// Types the bytes of `hex`, such as "1b" for ESC or "03" for Ctrl-C.
    pub fn bytes(s: *Session, comptime hex: []const u8) !void {
        const raw = comptime decode(hex);
        try s.typeIn(&raw);
    }

    /// Types the bytes of `hex` again after each slice until `text` comes.
    pub fn sendUntil(s: *Session, comptime hex: []const u8, text: []const u8) !void {
        const raw = comptime decode(hex);
        var ran: u64 = 0;
        while (ran < s.budget) : (ran += slice) {
            if (try s.matched(text)) return;
            try s.typeIn(&raw);
            _ = s.machine.go(slice, null) catch |err| switch (err) {
                error.ExitsExhausted => continue,
                else => {
                    s.report(@errorName(err), text);
                    return err;
                },
            };
        }
        if (try s.matched(text)) return;
        s.report("timeout waiting for", text);
        return error.TestUnexpectedResult;
    }

    /// Makes the next match fail when `text` comes before it.
    pub fn absent(s: *Session, text: []const u8) void {
        s.forbidden = text;
    }

    /// Runs until the machine stops by itself.
    pub fn exited(s: *Session) !void {
        var ran: u64 = 0;
        while (ran < s.budget) : (ran += slice) {
            const reason = s.machine.go(slice, null) catch |err| switch (err) {
                error.ExitsExhausted => continue,
                else => {
                    s.report(@errorName(err), "the machine to stop");
                    return err;
                },
            };
            if (reason == .shutdown) return;
            s.report(@tagName(reason), "the machine to stop");
            return error.TestUnexpectedResult;
        }
        s.report("timeout waiting for", "the machine to stop");
        return error.TestUnexpectedResult;
    }

    /// Turns the machine off and on. The flash and the card keep what the
    /// guest wrote.
    pub fn restart(s: *Session) !void {
        const flash = try s.gpa.dupe(u8, s.machine.flash_bytes);
        defer s.gpa.free(flash);
        const next = try Machine.create(s.gpa, s.blob, .{ .image = flash, .card = s.card }, &s.out.writer);
        s.machine.destroy();
        s.machine = next;
    }

    /// Tells if `text` is on the console, and moves past it when it is.
    fn matched(s: *Session, text: []const u8) !bool {
        const end = s.find(text) orelse return false;
        if (s.forbidden) |bad| {
            s.forbidden = null;
            const before = s.out.written()[0 .. end - text.len];
            if (std.mem.indexOfPos(u8, before, s.seen, bad) != null) {
                s.report("forbidden text came before", bad);
                return error.TestUnexpectedResult;
            }
        }
        s.seen = end;
        return true;
    }

    /// Hands the bytes to the UART, and runs the guest while its input is full.
    fn typeIn(s: *Session, raw: []const u8) !void {
        var rest = raw;
        var ran: u64 = 0;
        while (rest.len > 0) : (ran += slice) {
            const took = s.machine.uart.hears(rest);
            rest = rest[took..];
            if (rest.len == 0) return;
            if (ran >= s.budget) {
                s.report("timeout typing", raw);
                return error.TestUnexpectedResult;
            }
            const reason = s.machine.go(slice, null) catch |err| switch (err) {
                error.ExitsExhausted => continue,
                else => {
                    s.report(@errorName(err), raw);
                    return err;
                },
            };
            s.report(@tagName(reason), raw);
            return error.TestUnexpectedResult;
        }
    }

    fn find(s: *Session, text: []const u8) ?usize {
        const said = s.out.written();
        const at = std.mem.indexOfPos(u8, said, s.seen, text) orelse return null;
        return at + text.len;
    }

    fn report(s: *Session, reason: []const u8, text: []const u8) void {
        const said = s.out.written();
        const from = said.len -| tail_len;
        const hart = &s.machine.cpu.hart;
        std.debug.print("{s}: {s}\npc={x} mcause={x} mtval={x}\n--- last output ---\n{s}\n", .{
            reason, text, hart.pc, hart.mcause, hart.mtval, said[from..],
        });
    }
};

fn decode(comptime hex: []const u8) [hex.len / 2]u8 {
    var out: [hex.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, hex) catch @compileError("bad hex: " ++ hex);
    return out;
}

fn read(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, gpa, file_limit);
}

/// Reads a card image and pads it to a whole number of card units.
fn readCard(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    const file = try read(gpa, path);
    defer gpa.free(file);
    const card = try gpa.alloc(u8, std.mem.alignForward(usize, file.len, Machine.card_unit));
    @memcpy(card[0..file.len], file);
    @memset(card[file.len..], 0);
    return card;
}

/// Boots the tree, FSBL and firmware that the build gave as `image`, with the
/// disk `disk` in the card slot.
pub fn boot(comptime image: []const u8, comptime disk: ?[]const u8) !*Session {
    const gpa = std.testing.allocator;
    const blob = try read(gpa, @field(paths, image ++ "_tree"));
    errdefer gpa.free(blob);
    const fsbl = try read(gpa, @field(paths, image ++ "_fsbl"));
    defer gpa.free(fsbl);
    const firmware = try read(gpa, @field(paths, image ++ "_firmware"));
    defer gpa.free(firmware);
    const card: ?[]u8 = if (disk) |d| try readCard(gpa, @field(paths, d ++ "_disk")) else null;
    errdefer if (card) |c| gpa.free(c);

    const s = try gpa.create(Session);
    errdefer gpa.destroy(s);
    s.* = .{ .gpa = gpa, .machine = undefined, .out = .init(gpa), .blob = blob, .card = card };
    errdefer s.out.deinit();
    // The machine copies the flash files, so they may go when it is made.
    s.machine = try Machine.create(gpa, blob, .{
        .fsbl = fsbl,
        .firmware = firmware,
        .card = card,
    }, &s.out.writer);
    return s;
}
