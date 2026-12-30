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
    /// The machine keeps pointers into the tree, so it lives as long as the machine.
    blob: []u8,

    pub fn deinit(s: *Session) void {
        s.machine.destroy();
        s.out.deinit();
        s.gpa.free(s.blob);
        s.gpa.destroy(s);
    }

    /// Runs until `text` is on the console after the last match.
    pub fn expect(s: *Session, text: []const u8) !void {
        var ran: u64 = 0;
        while (true) : (ran += slice) {
            if (s.find(text)) |end| {
                s.seen = end;
                return;
            }
            if (ran >= s.budget) break;
            const reason = s.machine.go(slice, null) catch |err| switch (err) {
                error.ExitsExhausted => continue,
                else => {
                    s.report(@errorName(err), text);
                    return err;
                },
            };
            if (s.find(text)) |end| {
                s.seen = end;
                return;
            }
            s.report(@tagName(reason), text);
            return error.TestUnexpectedResult;
        }
        s.report("timeout waiting for", text);
        return error.TestUnexpectedResult;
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

fn read(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, gpa, file_limit);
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
    const card = if (disk) |d| try read(gpa, @field(paths, d ++ "_disk")) else null;
    defer if (card) |c| gpa.free(c);

    const s = try gpa.create(Session);
    errdefer gpa.destroy(s);
    s.* = .{ .gpa = gpa, .machine = undefined, .out = .init(gpa), .blob = blob };
    errdefer s.out.deinit();
    // The machine copies the media, so the files may go when it is made.
    s.machine = try Machine.create(gpa, blob, .{
        .fsbl = fsbl,
        .firmware = firmware,
        .card = card,
    }, &s.out.writer);
    return s;
}
