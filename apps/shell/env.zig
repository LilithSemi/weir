//! The variables of the shell.

const std = @import("std");

pub const max_vars = 32;
pub const max_name = 32;
pub const max_value = 128;

pub const Env = struct {
    names: [max_vars][max_name]u16 = undefined,
    name_len: [max_vars]u8 = @splat(0),
    values: [max_vars][max_value]u16 = undefined,
    value_len: [max_vars]u8 = @splat(0),
    count: usize = 0,

    pub fn nameAt(self: *const Env, i: usize) []const u16 {
        return self.names[i][0..self.name_len[i]];
    }

    pub fn valueAt(self: *const Env, i: usize) []const u16 {
        return self.values[i][0..self.value_len[i]];
    }

    fn find(self: *const Env, name: []const u16) ?usize {
        for (0..self.count) |i| {
            if (eqlIgnoreCase(self.nameAt(i), name)) return i;
        }
        return null;
    }

    pub fn get(self: *const Env, name: []const u16) ?[]const u16 {
        const i = self.find(name) orelse return null;
        return self.valueAt(i);
    }

    pub fn set(self: *Env, name: []const u16, value: []const u16) error{ InvalidParameter, OutOfResources }!void {
        if (name.len == 0 or name.len > max_name or value.len > max_value) return error.InvalidParameter;
        const i = self.find(name) orelse blk: {
            if (self.count == max_vars) return error.OutOfResources;
            self.count += 1;
            @memcpy(self.names[self.count - 1][0..name.len], name);
            self.name_len[self.count - 1] = @intCast(name.len);
            break :blk self.count - 1;
        };
        @memcpy(self.values[i][0..value.len], value);
        self.value_len[i] = @intCast(value.len);
    }

    /// Returns false when the name is not set.
    pub fn unset(self: *Env, name: []const u16) bool {
        const i = self.find(name) orelse return false;
        const last = self.count - 1;
        self.names[i] = self.names[last];
        self.name_len[i] = self.name_len[last];
        self.values[i] = self.values[last];
        self.value_len[i] = self.value_len[last];
        self.count = last;
        return true;
    }
};

pub fn eqlIgnoreCase(a: []const u16, b: []const u16) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (fold(x) != fold(y)) return false;
    }
    return true;
}

fn fold(c: u16) u16 {
    return if (c >= 'A' and c <= 'Z') c + 32 else c;
}

const testing = std.testing;

fn wide(comptime text: []const u8) []const u16 {
    return std.unicode.utf8ToUtf16LeStringLiteral(text);
}

test "set then get gives the value" {
    var env: Env = .{};
    try env.set(wide("a"), wide("one"));
    try testing.expectEqualSlices(u16, wide("one"), env.get(wide("a")).?);
    try testing.expectEqual(@as(?[]const u16, null), env.get(wide("b")));
}

test "set replaces a value and ignores the case of the name" {
    var env: Env = .{};
    try env.set(wide("Name"), wide("one"));
    try env.set(wide("nAME"), wide("two"));
    try testing.expectEqual(@as(usize, 1), env.count);
    try testing.expectEqualSlices(u16, wide("two"), env.get(wide("NAME")).?);
}

test "unset removes only the named variable" {
    var env: Env = .{};
    try env.set(wide("a"), wide("1"));
    try env.set(wide("b"), wide("2"));
    try env.set(wide("c"), wide("3"));
    try testing.expect(env.unset(wide("a")));
    try testing.expect(!env.unset(wide("a")));
    try testing.expectEqual(@as(usize, 2), env.count);
    try testing.expectEqualSlices(u16, wide("2"), env.get(wide("b")).?);
    try testing.expectEqualSlices(u16, wide("3"), env.get(wide("c")).?);
}

test "set fails on an empty name, a long value and a full table" {
    var env: Env = .{};
    try testing.expectError(error.InvalidParameter, env.set(&.{}, wide("x")));
    const long: [max_value + 1]u16 = @splat('v');
    try testing.expectError(error.InvalidParameter, env.set(wide("a"), &long));
    for (0..max_vars) |i| {
        const name = [_]u16{ 'v', @intCast('a' + i) };
        try env.set(&name, wide("x"));
    }
    try testing.expectError(error.OutOfResources, env.set(wide("zz"), wide("x")));
    try env.set(wide("va"), wide("y"));
}
