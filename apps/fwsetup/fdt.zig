//! Reads the system facts that the setup app shows from a flattened device
//! tree. It uses no UEFI call.

const std = @import("std");

const magic: u32 = 0xd00dfeed;
const token_begin: u32 = 1;
const token_end: u32 = 2;
const token_prop: u32 = 3;
const token_nop: u32 = 4;
const token_finish: u32 = 9;

pub const Facts = struct {
    isa: []const u8 = "",
    mmu: []const u8 = "",
    timebase_hz: u32 = 0,
    macs: [4][6]u8 = undefined,
    mac_count: u8 = 0,
    wifi: bool = false,
    serial: []const u8 = "",
};

/// The facts in `blob`. A built ISA string goes into `isa_buf`. A bad or
/// short blob gives empty facts.
pub fn read(blob: []const u8, isa_buf: []u8) Facts {
    return parse(blob, isa_buf) catch .{};
}

const Bad = error{BadTree};

/// The properties of the open node that give a fact. A node has its
/// properties before its children, so they are complete at the next token
/// that opens or closes a node.
const Node = struct {
    cpu: bool = false,
    cpus: bool = false,
    harbor_eth: bool = false,
    esp_at: bool = false,
    root: bool = false,
    serial: []const u8 = "",
    disabled: bool = false,
    isa: []const u8 = "",
    isa_base: []const u8 = "",
    isa_ext: []const u8 = "",
    mmu: []const u8 = "",
    timebase: ?u32 = null,
    local_mac: ?*const [6]u8 = null,
    mac: ?*const [6]u8 = null,
};

fn be32(bytes: []const u8, at: usize) Bad!u32 {
    if (at > bytes.len or bytes.len - at < 4) return error.BadTree;
    return std.mem.readInt(u32, bytes[at..][0..4], .big);
}

fn block(blob: []const u8, off: u32, size: u32) Bad![]const u8 {
    if (off > blob.len or size > blob.len - off) return error.BadTree;
    return blob[off..][0..size];
}

fn parse(blob: []const u8, isa_buf: []u8) Bad!Facts {
    if (try be32(blob, 0) != magic) return error.BadTree;
    const total = try be32(blob, 4);
    if (total > blob.len or total < 40) return error.BadTree;
    const tree = blob[0..total];
    const st = try block(tree, try be32(tree, 8), try be32(tree, 36));
    const strs = try block(tree, try be32(tree, 12), try be32(tree, 32));

    var f: Facts = .{};
    var node: ?Node = null;
    var cpu_seen = false;
    var cpu_timebase: ?u32 = null;
    var depth: u32 = 0;
    var in_cpus = false;
    var at: usize = 0;
    while (true) {
        const token = try be32(st, at);
        at += 4;
        switch (token) {
            token_begin, token_end => {
                if (node) |*n| {
                    if (n.cpu and !cpu_seen) {
                        cpu_seen = true;
                        cpu_timebase = n.timebase;
                        f.isa = if (n.isa.len > 0) n.isa else buildIsa(n.isa_base, n.isa_ext, isa_buf);
                        f.mmu = if (std.mem.startsWith(u8, n.mmu, "riscv,")) n.mmu[6..] else n.mmu;
                    }
                    if (n.cpus) f.timebase_hz = n.timebase orelse 0;
                    if (n.harbor_eth and !n.disabled) addMac(&f, n.*);
                    if (n.esp_at and !n.disabled) f.wifi = true;
                    if (n.root) f.serial = n.serial;
                    node = null;
                }
                if (token == token_end) {
                    if (depth == 0) return error.BadTree;
                    depth -= 1;
                    if (depth < 2) in_cpus = false;
                    continue;
                }
                const rest = st[at..];
                const len = std.mem.indexOfScalar(u8, rest, 0) orelse return error.BadTree;
                const name = rest[0..len];
                at += std.mem.alignForward(usize, len + 1, 4);
                depth += 1;
                node = .{
                    .root = depth == 1,
                    .cpus = depth == 2 and std.mem.eql(u8, name, "cpus"),
                    .cpu = depth == 3 and in_cpus and (std.mem.eql(u8, name, "cpu") or std.mem.startsWith(u8, name, "cpu@")),
                };
                if (node.?.cpus) in_cpus = true;
            },
            token_prop => {
                const len = try be32(st, at);
                const name_off = try be32(st, at + 4);
                at += 8;
                if (len > st.len - at) return error.BadTree;
                const value = st[at..][0..len];
                at += std.mem.alignForward(usize, len, 4);
                if (name_off >= strs.len) return error.BadTree;
                const name_len = std.mem.indexOfScalar(u8, strs[name_off..], 0) orelse return error.BadTree;
                if (node) |*n| property(n, strs[name_off..][0..name_len], value);
            },
            token_nop => {},
            token_finish => break,
            else => return error.BadTree,
        }
    }
    if (depth != 0) return error.BadTree;
    if (f.timebase_hz == 0) f.timebase_hz = cpu_timebase orelse 0;
    return f;
}

fn property(n: *Node, name: []const u8, value: []const u8) void {
    const text = std.mem.sliceTo(value, 0);
    if (std.mem.eql(u8, name, "serial-number")) n.serial = text;
    if (std.mem.eql(u8, name, "compatible")) {
        var it = std.mem.splitScalar(u8, value, 0);
        while (it.next()) |c| {
            if (std.mem.eql(u8, c, "harbor,ethernet-1")) n.harbor_eth = true;
            if (std.mem.eql(u8, c, "espressif,esp-at")) n.esp_at = true;
        }
    } else if (std.mem.eql(u8, name, "status")) {
        n.disabled = std.mem.eql(u8, text, "disabled") or std.mem.eql(u8, text, "fail") or std.mem.startsWith(u8, text, "fail-");
    } else if (std.mem.eql(u8, name, "riscv,isa")) {
        n.isa = text;
    } else if (std.mem.eql(u8, name, "riscv,isa-base")) {
        n.isa_base = text;
    } else if (std.mem.eql(u8, name, "riscv,isa-extensions")) {
        n.isa_ext = value;
    } else if (std.mem.eql(u8, name, "mmu-type")) {
        n.mmu = text;
    } else if (std.mem.eql(u8, name, "timebase-frequency")) {
        if (value.len == 4) n.timebase = std.mem.readInt(u32, value[0..4], .big);
    } else if (std.mem.eql(u8, name, "local-mac-address")) {
        if (value.len == 6) n.local_mac = value[0..6];
    } else if (std.mem.eql(u8, name, "mac-address")) {
        if (value.len == 6) n.mac = value[0..6];
    }
}

fn addMac(f: *Facts, n: Node) void {
    if (f.mac_count == f.macs.len) return;
    for ([_]?*const [6]u8{ n.local_mac, n.mac }) |m| {
        const mac = m orelse continue;
        if (std.mem.allEqual(u8, mac, 0)) continue;
        f.macs[f.mac_count] = mac.*;
        f.mac_count += 1;
        return;
    }
}

/// The ISA string from `riscv,isa-base` and the `riscv,isa-extensions` list:
/// the single letters first, then each longer name after a "_". It stops at
/// the last whole name that fits in `out`.
fn buildIsa(base: []const u8, exts: []const u8, out: []u8) []const u8 {
    if (base.len == 0 or base.len > out.len) return "";
    @memcpy(out[0..base.len], base);
    var len = base.len;
    for ([_]bool{ true, false }) |letters| {
        var it = std.mem.splitScalar(u8, exts, 0);
        while (it.next()) |ext| {
            if (ext.len == 0 or (ext.len == 1) != letters) continue;
            if (letters and std.mem.indexOfScalar(u8, out[@min(4, len)..len], ext[0]) != null) continue;
            const sep: usize = if (letters) 0 else 1;
            if (out.len - len < ext.len + sep) return out[0..len];
            if (!letters) out[len] = '_';
            @memcpy(out[len + sep ..][0..ext.len], ext);
            len += ext.len + sep;
        }
    }
    return out[0..len];
}

const testing = std.testing;

const TestTree = struct {
    st: [1024]u8 = undefined,
    st_len: usize = 0,
    strs: [256]u8 = undefined,
    strs_len: usize = 0,

    fn word(t: *TestTree, v: u32) void {
        std.mem.writeInt(u32, t.st[t.st_len..][0..4], v, .big);
        t.st_len += 4;
    }

    fn data(t: *TestTree, b: []const u8, nul: bool) void {
        @memcpy(t.st[t.st_len..][0..b.len], b);
        t.st_len += b.len;
        if (nul) {
            t.st[t.st_len] = 0;
            t.st_len += 1;
        }
        while (t.st_len % 4 != 0) : (t.st_len += 1) t.st[t.st_len] = 0;
    }

    fn begin(t: *TestTree, name: []const u8) void {
        t.word(token_begin);
        t.data(name, true);
    }

    fn end(t: *TestTree) void {
        t.word(token_end);
    }

    fn prop(t: *TestTree, name: []const u8, value: []const u8) void {
        t.word(token_prop);
        t.word(@intCast(value.len));
        t.word(@intCast(t.strs_len));
        @memcpy(t.strs[t.strs_len..][0..name.len], name);
        t.strs[t.strs_len + name.len] = 0;
        t.strs_len += name.len + 1;
        t.data(value, false);
    }

    fn blob(t: *TestTree, out: []u8) []u8 {
        t.word(token_finish);
        const st_off = 40 + 16;
        const strs_off = st_off + t.st_len;
        const total = strs_off + t.strs_len;
        @memset(out[0..st_off], 0);
        const fields = [_]u32{ magic, @intCast(total), st_off, @intCast(strs_off), 40, 17, 16, 0, @intCast(t.strs_len), @intCast(t.st_len) };
        for (fields, 0..) |v, i| std.mem.writeInt(u32, out[i * 4 ..][0..4], v, .big);
        @memcpy(out[st_off..][0..t.st_len], t.st[0..t.st_len]);
        @memcpy(out[strs_off..][0..t.strs_len], t.strs[0..t.strs_len]);
        return out[0..total];
    }
};

fn sampleTree(out: []u8) []u8 {
    var t: TestTree = .{};
    t.begin("");
    t.prop("compatible", "lilith,kc705\x00");
    t.prop("serial-number", "0x5a17\x00");
    t.begin("cpus");
    t.prop("timebase-frequency", &.{ 0x00, 0x0f, 0x42, 0x40 });
    t.begin("cpu@0");
    t.prop("device_type", "cpu\x00");
    t.prop("riscv,isa", "rv64imac_zicsr\x00");
    t.prop("mmu-type", "riscv,sv39\x00");
    t.end();
    t.begin("cpu@1");
    t.prop("riscv,isa", "rv64i\x00");
    t.prop("mmu-type", "riscv,sv48\x00");
    t.end();
    t.end();
    t.begin("ethernet@40000000");
    t.prop("local-mac-address", &.{ 0, 0, 0, 0, 0, 0 });
    t.prop("mac-address", &.{ 0x02, 0x00, 0x5e, 0x10, 0x20, 0x30 });
    t.prop("compatible", "harbor,ethernet-1\x00");
    t.end();
    t.begin("ethernet@40010000");
    t.prop("compatible", "harbor,ethernet-1\x00");
    t.prop("status", "disabled\x00");
    t.prop("local-mac-address", &.{ 0x02, 0, 0, 0, 0, 9 });
    t.end();
    t.begin("serial@50000000");
    t.prop("compatible", "vendor,uart\x00");
    t.begin("wifi");
    t.prop("compatible", "espressif,esp32\x00espressif,esp-at\x00");
    t.end();
    t.end();
    t.end();
    return t.blob(out);
}

test "the facts come from the cpus, the ethernet and the esp-at nodes" {
    var buf: [2048]u8 = undefined;
    var isa: [64]u8 = undefined;
    const f = read(sampleTree(&buf), &isa);
    try testing.expectEqualStrings("rv64imac_zicsr", f.isa);
    try testing.expectEqualStrings("sv39", f.mmu);
    try testing.expectEqual(@as(u32, 1_000_000), f.timebase_hz);
    try testing.expectEqual(@as(u8, 1), f.mac_count);
    try testing.expectEqualSlices(u8, &.{ 0x02, 0x00, 0x5e, 0x10, 0x20, 0x30 }, &f.macs[0]);
    try testing.expect(f.wifi);
    try testing.expectEqualStrings("0x5a17", f.serial);
}

test "the ISA is built from the base and the extensions when riscv,isa is absent" {
    var t: TestTree = .{};
    t.begin("");
    t.begin("cpus");
    t.begin("cpu@0");
    t.prop("riscv,isa-extensions", "i\x00m\x00a\x00c\x00zicsr\x00zifencei\x00");
    t.prop("riscv,isa-base", "rv64i\x00");
    t.end();
    t.end();
    t.begin("wifi");
    t.prop("compatible", "espressif,esp32\x00");
    t.end();
    t.end();
    var buf: [1024]u8 = undefined;
    var isa: [64]u8 = undefined;
    const blob = t.blob(&buf);
    const f = read(blob, &isa);
    try testing.expectEqualStrings("rv64imac_zicsr_zifencei", f.isa);
    try testing.expect(!f.wifi);
    try testing.expectEqual(@as(u8, 0), f.mac_count);
    var small: [12]u8 = undefined;
    try testing.expectEqualStrings("rv64imac", read(blob, &small).isa);
    var tiny: [4]u8 = undefined;
    try testing.expectEqualStrings("", read(blob, &tiny).isa);
}

test "a node with a fail status gives no MAC" {
    for ([_][]const u8{ "fail\x00", "fail-sss\x00", "disabled\x00" }) |status| {
        var t: TestTree = .{};
        t.begin("");
        t.begin("ethernet@40000000");
        t.prop("compatible", "harbor,ethernet-1\x00");
        t.prop("status", status);
        t.prop("local-mac-address", &.{ 0x02, 0, 0, 0, 0, 1 });
        t.end();
        t.end();
        var buf: [1024]u8 = undefined;
        var isa: [64]u8 = undefined;
        try testing.expectEqual(@as(u8, 0), read(t.blob(&buf), &isa).mac_count);
    }
}

test "any one byte of the tree set to an edge value reads without a safety panic" {
    var buf: [2048]u8 = undefined;
    var isa: [64]u8 = undefined;
    const sample = sampleTree(&buf);
    var copy: [2048]u8 = undefined;
    for (0..sample.len) |i| {
        for ([_]u8{ 0x00, 0x01, 0x03, 0x09, 0x7f, 0x80, 0xfe, 0xff }) |v| {
            @memcpy(copy[0..sample.len], sample);
            copy[i] = v;
            _ = read(copy[0..sample.len], &isa);
            _ = read(copy[0..sample.len], isa[0..0]);
        }
    }
}

test "a truncated or bad blob gives empty facts" {
    var buf: [2048]u8 = undefined;
    var isa: [64]u8 = undefined;
    const blob = sampleTree(&buf);
    for (0..blob.len) |n| {
        const copy = try testing.allocator.dupe(u8, blob[0..n]);
        defer testing.allocator.free(copy);
        const f = read(copy, &isa);
        try testing.expectEqualStrings("", f.isa);
        try testing.expectEqual(@as(u32, 0), f.timebase_hz);
        try testing.expectEqual(@as(u8, 0), f.mac_count);
    }
    blob[0] = 0;
    try testing.expectEqual(@as(u32, 0), read(blob, &isa).timebase_hz);
}

test "a struct block cut inside a property gives empty facts" {
    var buf: [2048]u8 = undefined;
    var isa: [64]u8 = undefined;
    const blob = sampleTree(&buf);
    const st_size = std.mem.readInt(u32, blob[36..40], .big);
    std.mem.writeInt(u32, blob[36..40], st_size - 28, .big);
    try testing.expectEqualStrings("", read(blob, &isa).isa);
}
