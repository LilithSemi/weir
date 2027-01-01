//! The hwtest settings: the profile defaults, then \hwtest.zon, then the flags.

const std = @import("std");
const record = @import("hwtest_abi").record;

pub const Profile = record.Profile;
pub const Test = record.TestId;

pub const Hash = struct { lba: u64, count: u64, sha256: [32]u8 };

pub const Config = struct {
    profile: Profile,
    tests: []const Test,
    loops: u32,
    seed: u64,
    fail_fast: bool,
    /// The production profile runs the short forms of memtest and sd_dma.
    short: bool,
    /// The most MiB that memtest covers. 0 covers all that it can get.
    memtest_mib: u32 = 0,
    sd_device: u32 = 0,
    scratch_from_end: u64 = 1 << 30,
    scratch_len: u64 = 64 << 20,
    hash: ?Hash = null,
    net_target: []const u8 = "",
    net_port: u16 = 0,
    sd_read_min_kib_s: u32 = 0,
    memtest_max_errors: u32 = 0,
};

const bringup_tests = [_]Test{ .memtest, .sd_dma, .sd_scratch, .sd_hash };
const production_tests = [_]Test{ .sd_dma, .sd_scratch, .memtest };

pub fn defaults(profile: Profile) Config {
    return switch (profile) {
        .bringup => .{ .profile = .bringup, .tests = &bringup_tests, .loops = 1, .seed = 0x1234, .fail_fast = false, .short = false },
        .production => .{ .profile = .production, .tests = &production_tests, .loops = 1, .seed = 0x1234, .fail_fast = true, .short = true },
    };
}

const FileHash = struct { lba: u64, count: u64, sha256: []const u8 };
const FileSd = struct {
    device: ?u32 = null,
    scratch_from_end: ?u64 = null,
    scratch_len: ?u64 = null,
    hash: ?FileHash = null,
};
const FileNet = struct { target: ?[]const u8 = null, port: ?u16 = null };
const FileLimits = struct { sd_read_min_kib_s: ?u32 = null, memtest_max_errors: ?u32 = null };

const File = struct {
    profile: ?Profile = null,
    tests: ?[]const Test = null,
    loops: ?u32 = null,
    seed: ?u64 = null,
    fail_fast: ?bool = null,
    memtest_mib: ?u32 = null,
    sd: ?FileSd = null,
    net: ?FileNet = null,
    limits: ?FileLimits = null,
};

pub const Flags = struct {
    profile: ?Profile = null,
    tests: ?[]const Test = null,
    loops: ?u32 = null,
    seed: ?u64 = null,
    fail_fast: bool = false,
    scratch_end: ?u64 = null,
    scratch_len: ?u64 = null,
};

pub const max_tests = 8;

pub const Problem = struct {
    /// The line of a bad file, from 1. 0 when the problem has no line.
    line: u32 = 0,
    msg: []const u8 = "",
    /// The profile from the flags or the file. Null when the file did not parse and no flag gave one.
    profile: ?Profile = null,
};

/// A run that stops at the settings waits for the host unless the profile is bringup.
pub fn setupWait(profile: ?Profile) bool {
    return profile != .bringup;
}

/// Parses the flags. The test list of `-t` goes into `tests`.
pub fn parseFlags(args: []const []const u8, tests: *[max_tests]Test) error{BadFlag}!Flags {
    var f: Flags = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const name = args[i];
        if (std.mem.eql(u8, name, "-f")) {
            f.fail_fast = true;
            continue;
        }
        i += 1;
        if (i == args.len) return error.BadFlag;
        const v = args[i];
        if (std.mem.eql(u8, name, "-p")) {
            f.profile = std.meta.stringToEnum(Profile, v) orelse return error.BadFlag;
        } else if (std.mem.eql(u8, name, "-t")) {
            f.tests = try parseTests(v, tests);
        } else if (std.mem.eql(u8, name, "-n")) {
            f.loops = std.fmt.parseInt(u32, v, 0) catch return error.BadFlag;
        } else if (std.mem.eql(u8, name, "-s")) {
            f.seed = std.fmt.parseInt(u64, v, 0) catch return error.BadFlag;
        } else if (std.mem.eql(u8, name, "--sd-scratch-end")) {
            f.scratch_end = std.fmt.parseInt(u64, v, 0) catch return error.BadFlag;
        } else if (std.mem.eql(u8, name, "--sd-scratch-len")) {
            f.scratch_len = std.fmt.parseInt(u64, v, 0) catch return error.BadFlag;
        } else return error.BadFlag;
    }
    return f;
}

fn parseTests(text: []const u8, tests: *[max_tests]Test) error{BadFlag}![]const Test {
    var n: usize = 0;
    var it = std.mem.tokenizeScalar(u8, text, ',');
    while (it.next()) |name| {
        if (n == tests.len) return error.BadFlag;
        tests[n] = std.meta.stringToEnum(Test, name) orelse return error.BadFlag;
        n += 1;
    }
    if (n == 0) return error.BadFlag;
    return tests[0..n];
}

fn bad(problem: *Problem, msg: []const u8) error{BadFile} {
    problem.line = 0;
    problem.msg = msg;
    return error.BadFile;
}

fn hexHash(text: []const u8) ?[32]u8 {
    var out: [32]u8 = undefined;
    if (text.len != 64) return null;
    _ = std.fmt.hexToBytes(&out, text) catch return null;
    return out;
}

/// The settings from the profile, the file and the flags, in this order.
/// `source` is null when there is no file. A bad file gives error.BadFile with
/// the line and the message in `problem`.
pub fn load(arena: std.mem.Allocator, source: ?[:0]const u8, flags: Flags, problem: *Problem) error{ BadFile, OutOfMemory }!Config {
    var file: File = .{};
    problem.profile = flags.profile;
    if (source) |text| {
        var diag: std.zon.parse.Diagnostics = undefined;
        file = std.zon.parse.fromSlice(File, .{ .gpa = arena, .arena = arena, .source = text, .diagnostics = &diag }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseZon => {
                problem.msg = "does not parse";
                if (diag.errors.len > 0) {
                    problem.line = @intCast(diag.errors[0].loc.line + 1);
                    problem.msg = diag.errors[0].msg;
                }
                return error.BadFile;
            },
        };
    }
    var c = defaults(flags.profile orelse file.profile orelse .bringup);
    problem.profile = c.profile;
    if (file.tests) |v| c.tests = v;
    if (file.loops) |v| c.loops = v;
    if (file.seed) |v| c.seed = v;
    if (file.fail_fast) |v| c.fail_fast = v;
    if (file.memtest_mib) |v| c.memtest_mib = v;
    if (file.sd) |sd| {
        if (sd.device) |v| c.sd_device = v;
        if (sd.scratch_from_end) |v| c.scratch_from_end = v;
        if (sd.scratch_len) |v| c.scratch_len = v;
        if (sd.hash) |h| c.hash = .{
            .lba = h.lba,
            .count = h.count,
            .sha256 = hexHash(h.sha256) orelse return bad(problem, "sd.hash.sha256 must be 64 hex digits"),
        };
    }
    if (file.net) |n| {
        if (n.target) |v| c.net_target = v;
        if (n.port) |v| c.net_port = v;
    }
    if (file.limits) |l| {
        if (l.sd_read_min_kib_s) |v| c.sd_read_min_kib_s = v;
        if (l.memtest_max_errors) |v| c.memtest_max_errors = v;
    }
    if (flags.tests) |v| c.tests = v;
    if (flags.loops) |v| c.loops = v;
    if (flags.seed) |v| c.seed = v;
    if (flags.fail_fast) c.fail_fast = true;
    if (flags.scratch_end) |v| c.scratch_from_end = v;
    if (flags.scratch_len) |v| c.scratch_len = v;
    if (c.tests.len == 0 or c.tests.len > record.slot_count) return bad(problem, "tests must list 1 to 16 tests");
    return c;
}

/// The words of the load options from the first word that starts with `-`.
/// Weir gives the first image a Linux command line, which has no flag.
pub fn optionWords(text: []const u8, out: [][]const u8) []const []const u8 {
    var n: usize = 0;
    var it = std.mem.tokenizeScalar(u8, text, ' ');
    while (it.next()) |word| {
        if (n == 0 and word[0] != '-') continue;
        if (n == out.len) break;
        out[n] = word;
        n += 1;
    }
    return out[0..n];
}

pub const Range = struct { lba: u64, count: u64 };

/// The `len` bytes that start `from_end` bytes before the card end.
pub fn scratchRange(blocks: u64, block_size: u32, from_end: u64, len: u64) ?Range {
    if (len == 0 or from_end % block_size != 0 or len % block_size != 0) return null;
    const back = from_end / block_size;
    const count = len / block_size;
    if (back > blocks or count > back) return null;
    return .{ .lba = blocks - back, .count = count };
}

const testing = std.testing;

test "no file and no flags give the bringup profile" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var problem: Problem = .{};
    const c = try load(arena.allocator(), null, .{}, &problem);
    try testing.expectEqual(Profile.bringup, c.profile);
    try testing.expectEqualSlices(Test, &bringup_tests, c.tests);
    try testing.expect(!c.fail_fast);
    try testing.expectEqual(@as(u64, 1 << 30), c.scratch_from_end);
    try testing.expectEqual(@as(?Hash, null), c.hash);
}

test "the file changes the profile defaults and the flags change the file" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const text =
        \\.{
        \\    .profile = .production,
        \\    .loops = 3,
        \\    .seed = 5,
        \\    .sd = .{
        \\        .scratch_len = 1048576,
        \\        .hash = .{ .lba = 1, .count = 33, .sha256 = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff" },
        \\    },
        \\}
    ;
    var tests: [max_tests]Test = undefined;
    const flags = try parseFlags(&.{ "-s", "9", "--sd-scratch-end", "0x200000" }, &tests);
    var problem: Problem = .{};
    const c = try load(arena.allocator(), text, flags, &problem);
    try testing.expectEqual(Profile.production, c.profile);
    try testing.expectEqualSlices(Test, &production_tests, c.tests);
    try testing.expectEqual(@as(u32, 3), c.loops);
    try testing.expect(c.fail_fast);
    try testing.expectEqual(@as(u64, 9), c.seed);
    try testing.expectEqual(@as(u64, 1048576), c.scratch_len);
    try testing.expectEqual(@as(u64, 0x200000), c.scratch_from_end);
    try testing.expectEqual(@as(u64, 33), c.hash.?.count);
    try testing.expectEqual(@as(u8, 0x11), c.hash.?.sha256[1]);
}

test "a flag profile wins over the file profile" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tests: [max_tests]Test = undefined;
    const flags = try parseFlags(&.{ "-p", "production", "-t", "memtest,sd_hash", "-n", "2", "-f" }, &tests);
    var problem: Problem = .{};
    const c = try load(arena.allocator(), ".{ .profile = .bringup, .fail_fast = false }", flags, &problem);
    try testing.expectEqual(Profile.production, c.profile);
    try testing.expectEqualSlices(Test, &.{ .memtest, .sd_hash }, c.tests);
    try testing.expectEqual(@as(u32, 2), c.loops);
    try testing.expect(c.fail_fast);
}

test "a file that does not parse gives its line" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var problem: Problem = .{};
    const text = ".{\n    .loops = 1,\n    .seed = .bad,\n}\n";
    try testing.expectError(error.BadFile, load(arena.allocator(), text, .{}, &problem));
    try testing.expectEqual(@as(u32, 3), problem.line);
    try testing.expectError(error.BadFile, load(arena.allocator(), ".{ .sd = .{ .hash = .{ .lba = 0, .count = 1, .sha256 = \"00\" } } }", .{}, &problem));
}

test "a bad flag gives an error" {
    var tests: [max_tests]Test = undefined;
    try testing.expectError(error.BadFlag, parseFlags(&.{ "-x", "1" }, &tests));
    try testing.expectError(error.BadFlag, parseFlags(&.{ "-t", "nope" }, &tests));
    try testing.expectError(error.BadFlag, parseFlags(&.{"-n"}, &tests));
}

test "the option words start at the first flag" {
    var words: [8][]const u8 = undefined;
    try testing.expectEqual(@as(usize, 0), optionWords("earlycon=sbi console=ttyS0 keep_bootcon", &words).len);
    const w = optionWords("hwtest.efi -p production", &words);
    try testing.expectEqual(@as(usize, 2), w.len);
    try testing.expectEqualStrings("-p", w[0]);
    try testing.expectEqualStrings("production", w[1]);
}

test "the scratch range counts back from the card end" {
    const r = scratchRange(16384, 512, 1 << 20, 512 << 10).?;
    try testing.expectEqual(@as(u64, 14336), r.lba);
    try testing.expectEqual(@as(u64, 1024), r.count);
    try testing.expectEqual(@as(?Range, null), scratchRange(16384, 512, 1 << 20, 2 << 20));
    try testing.expectEqual(@as(?Range, null), scratchRange(1000, 512, 1 << 20, 4096));
    try testing.expectEqual(@as(?Range, null), scratchRange(16384, 512, 1000, 512));
}

test "a settings fail waits unless the profile is bringup" {
    try testing.expect(setupWait(null));
    try testing.expect(setupWait(.production));
    try testing.expect(!setupWait(.bringup));

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var problem: Problem = .{};
    try testing.expectError(error.BadFile, load(arena.allocator(), ".{ .seed = .bad }", .{}, &problem));
    try testing.expectEqual(@as(?Profile, null), problem.profile);
    problem = .{};
    try testing.expectError(error.BadFile, load(arena.allocator(), ".{ .seed = .bad }", .{ .profile = .bringup }, &problem));
    try testing.expectEqual(@as(?Profile, .bringup), problem.profile);
    const bad_hash = ".{ .profile = .production, .sd = .{ .hash = .{ .lba = 0, .count = 1, .sha256 = \"00\" } } }";
    problem = .{};
    try testing.expectError(error.BadFile, load(arena.allocator(), bad_hash, .{}, &problem));
    try testing.expectEqual(@as(?Profile, .production), problem.profile);
    problem = .{};
    try testing.expectError(error.BadFile, load(arena.allocator(), ".{ .tests = .{} }", .{}, &problem));
    try testing.expectEqual(@as(?Profile, .bringup), problem.profile);
}
