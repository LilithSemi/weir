//! The command line parser of the shell.

const std = @import("std");

pub const max_args = 32;

/// Splits a line into words on space and tab. A double quote groups text, and
/// `\"` inside quotes is a quote. `%name%` expands from `env.get`, and `%%` is
/// a percent sign. The words point into `scratch`.
pub fn split(
    line: []const u16,
    out: *[max_args][]const u16,
    scratch: []u16,
    env: anytype,
) error{ TooMany, Quote }!usize {
    var used: usize = 0;
    var count: usize = 0;
    var start: usize = 0;
    var in_word = false;
    var in_quote = false;
    var quoted = false;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (!in_quote and (c == ' ' or c == '\t')) {
            if (in_word and (used > start or quoted)) try finish(out, &count, scratch[start..used]);
            in_word = false;
            continue;
        }
        if (!in_word) {
            quoted = false;
            in_word = true;
            start = used;
        }
        if (c == '"') {
            in_quote = !in_quote;
            quoted = true;
        } else if (c == '\\' and in_quote and i + 1 < line.len and line[i + 1] == '"') {
            i += 1;
            try append(scratch, &used, &.{'"'});
        } else if (c == '%') {
            const rest = line[i + 1 ..];
            const close = std.mem.indexOfScalar(u16, rest, '%') orelse {
                try append(scratch, &used, &.{'%'});
                continue;
            };
            const name = rest[0..close];
            if (close == 0) {
                try append(scratch, &used, &.{'%'});
                i += 1;
            } else if (hasBreak(name)) {
                try append(scratch, &used, &.{'%'});
            } else {
                if (env.get(name)) |value| try append(scratch, &used, value);
                i += close + 1;
            }
        } else {
            try append(scratch, &used, &.{c});
        }
    }
    if (in_quote) return error.Quote;
    if (in_word and (used > start or quoted)) try finish(out, &count, scratch[start..used]);
    return count;
}

fn hasBreak(name: []const u16) bool {
    for (name) |c| if (c == ' ' or c == '\t' or c == '"') return true;
    return false;
}

fn append(scratch: []u16, used: *usize, text: []const u16) error{TooMany}!void {
    if (scratch.len - used.* < text.len) return error.TooMany;
    @memcpy(scratch[used.*..][0..text.len], text);
    used.* += text.len;
}

fn finish(out: *[max_args][]const u16, count: *usize, word: []const u16) error{TooMany}!void {
    if (count.* == max_args) return error.TooMany;
    out[count.*] = word;
    count.* += 1;
}

const testing = std.testing;
const L = std.unicode.utf8ToUtf16LeStringLiteral;

const TestEnv = struct {
    pub fn get(_: TestEnv, name: []const u16) ?[]const u16 {
        if (std.mem.eql(u16, name, L("path"))) return L("fs0:\\bin");
        if (std.mem.eql(u16, name, L("two"))) return L("a b");
        return null;
    }
};

fn run(text: []const u8, out: *[max_args][]const u16, scratch: []u16) !usize {
    var wide: [512]u16 = undefined;
    for (text, 0..) |c, i| wide[i] = c;
    return split(wide[0..text.len], out, scratch, TestEnv{});
}

fn expectWords(out: []const []const u16, want: []const []const u8) !void {
    try testing.expectEqual(want.len, out.len);
    for (want, out) |w, got| {
        var wide: [64]u16 = undefined;
        for (w, 0..) |c, i| wide[i] = c;
        try testing.expectEqualSlices(u16, wide[0..w.len], got);
    }
}

test "plain words and a path" {
    var out: [max_args][]const u16 = undefined;
    var scratch: [128]u16 = undefined;
    const n = try run("ls  fs0:\\x", &out, &scratch);
    try expectWords(out[0..n], &.{ "ls", "fs0:\\x" });
}

test "tabs split words and edges are trimmed" {
    var out: [max_args][]const u16 = undefined;
    var scratch: [128]u16 = undefined;
    const n = try run(" \ta\tb  ", &out, &scratch);
    try expectWords(out[0..n], &.{ "a", "b" });
    try testing.expectEqual(@as(usize, 0), try run("   ", &out, &scratch));
}

test "quotes group words" {
    var out: [max_args][]const u16 = undefined;
    var scratch: [128]u16 = undefined;
    const n = try run("echo \"a b\" c", &out, &scratch);
    try expectWords(out[0..n], &.{ "echo", "a b", "c" });
}

test "an empty quote is an empty word" {
    var out: [max_args][]const u16 = undefined;
    var scratch: [128]u16 = undefined;
    const n = try run("a \"\" b", &out, &scratch);
    try expectWords(out[0..n], &.{ "a", "", "b" });
}

test "a quote inside quotes and a plain backslash" {
    var out: [max_args][]const u16 = undefined;
    var scratch: [128]u16 = undefined;
    const n = try run("\"say \\\"hi\\\"\" a\\b \\c", &out, &scratch);
    try expectWords(out[0..n], &.{ "say \"hi\"", "a\\b", "\\c" });
}

test "variables expand" {
    var out: [max_args][]const u16 = undefined;
    var scratch: [128]u16 = undefined;
    var n = try run("echo %path%", &out, &scratch);
    try expectWords(out[0..n], &.{ "echo", "fs0:\\bin" });
    n = try run("x%path%y %none% z %two%", &out, &scratch);
    try expectWords(out[0..n], &.{ "xfs0:\\biny", "z", "a b" });
    n = try run("\"%two%\"", &out, &scratch);
    try expectWords(out[0..n], &.{"a b"});
}

test "percent signs" {
    var out: [max_args][]const u16 = undefined;
    var scratch: [128]u16 = undefined;
    var n = try run("100%% %path", &out, &scratch);
    try expectWords(out[0..n], &.{ "100%", "%path" });
    n = try run("50% done", &out, &scratch);
    try expectWords(out[0..n], &.{ "50%", "done" });
}

test "an unclosed quote" {
    var out: [max_args][]const u16 = undefined;
    var scratch: [128]u16 = undefined;
    try testing.expectError(error.Quote, run("echo \"a b", &out, &scratch));
}

test "too many words and a small scratch" {
    var out: [max_args][]const u16 = undefined;
    var scratch: [128]u16 = undefined;
    const words = "a a a a a a a a a a a a a a a a a a a a a a a a a a a a a a a a";
    try testing.expectEqual(@as(usize, 32), try run(words, &out, &scratch));
    try testing.expectError(error.TooMany, run(words ++ " a", &out, &scratch));
    var small: [3]u16 = undefined;
    try testing.expectError(error.TooMany, run("abcd", &out, &small));
}
