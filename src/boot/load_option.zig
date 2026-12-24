//! EFI_LOAD_OPTION, the data of a Boot#### variable (UEFI 2.10 section
//! 3.1.3), and the names of the numbered boot variables. It uses no firmware
//! state, so the firmware and the apps both use it.

const std = @import("std");

pub const active: u32 = 0x1;
pub const hidden: u32 = 0x8;
pub const category_mask: u32 = 0x1f00;
pub const category_boot: u32 = 0x0;
pub const category_app: u32 = 0x100;

/// The vendor GUID of the Weir apps volume, a0052214-7a62-431d-9d55-8a21b357efa6, in EFI byte order.
pub const apps_guid = [16]u8{ 0x14, 0x22, 0x05, 0xa0, 0x62, 0x7a, 0x1d, 0x43, 0x9d, 0x55, 0x8a, 0x21, 0xb3, 0x57, 0xef, 0xa6 };

const type_hardware = 0x01;
const subtype_vendor = 0x04;
const type_media = 0x04;
const subtype_hard_drive = 0x01;
const subtype_media_vendor = 0x03;
const subtype_file_path = 0x04;
const type_end = 0x7f;
const hard_drive_len = 42;
const vendor_len = 20;

pub const Error = error{ Truncated, NoDescriptionEnd, PathPastEnd, BadPath };

pub const Option = struct {
    attributes: u32,
    /// The UCS-2 description without its terminator, as little-endian bytes.
    description: []const u8,
    file_path_list: []const u8,
    optional_data: []const u8,

    pub fn isActive(o: Option) bool {
        return o.attributes & active != 0;
    }

    pub fn isHidden(o: Option) bool {
        return o.attributes & hidden != 0;
    }

    pub fn category(o: Option) u32 {
        return o.attributes & category_mask;
    }

    /// The description as ASCII, cut to `out`. A unit above 0x7f gives `?`.
    pub fn descriptionAscii(o: Option, out: []u8) []const u8 {
        const len = @min(o.description.len, out.len * 2);
        return ascii(o.description[0..len], out, '?').?;
    }
};

pub fn parse(data: []const u8) Error!Option {
    if (data.len < 6) return error.Truncated;
    const path_len = std.mem.readInt(u16, data[4..6], .little);
    var at: usize = 6;
    while (at + 2 <= data.len) : (at += 2) {
        if (data[at] == 0 and data[at + 1] == 0) break;
    } else return error.NoDescriptionEnd;
    const path_start = at + 2;
    const path_end = std.math.add(usize, path_start, path_len) catch return error.PathPastEnd;
    if (path_end > data.len) return error.PathPastEnd;
    const list = data[path_start..path_end];
    var nodes: Nodes = .{ .path = list };
    while (try nodes.next()) |_| {}
    return .{
        .attributes = std.mem.readInt(u32, data[0..4], .little),
        .description = data[6..at],
        .file_path_list = list,
        .optional_data = data[path_end..],
    };
}

/// Writes an EFI_LOAD_OPTION into `out`. `description` is ASCII. Null when `out` is too small.
pub fn encode(out: []u8, attributes: u32, description: []const u8, file_path_list: []const u8, optional_data: []const u8) ?[]u8 {
    const len = 6 + (description.len + 1) * 2 + file_path_list.len + optional_data.len;
    if (len > out.len or file_path_list.len > std.math.maxInt(u16)) return null;
    std.mem.writeInt(u32, out[0..4], attributes, .little);
    std.mem.writeInt(u16, out[4..6], @intCast(file_path_list.len), .little);
    var at: usize = 6;
    for (description) |c| {
        std.debug.assert(c < 0x80);
        std.mem.writeInt(u16, out[at..][0..2], c, .little);
        at += 2;
    }
    std.mem.writeInt(u16, out[at..][0..2], 0, .little);
    at += 2;
    @memcpy(out[at..][0..file_path_list.len], file_path_list);
    at += file_path_list.len;
    @memcpy(out[at..][0..optional_data.len], optional_data);
    return out[0 .. at + optional_data.len];
}

/// The FilePathList of `file` on the apps volume.
pub fn appPath(comptime file: []const u8) [vendor_len + 4 + (file.len + 1) * 2 + 4]u8 {
    var path: [vendor_len + 4 + (file.len + 1) * 2 + 4]u8 = undefined;
    path[0..4].* = .{ type_media, subtype_media_vendor, vendor_len, 0 };
    path[4..vendor_len].* = apps_guid;
    path[vendor_len] = type_media;
    path[vendor_len + 1] = subtype_file_path;
    std.mem.writeInt(u16, path[vendor_len + 2 ..][0..2], 4 + (file.len + 1) * 2, .little);
    for (file, 0..) |c, i| std.mem.writeInt(u16, path[vendor_len + 4 + i * 2 ..][0..2], c, .little);
    std.mem.writeInt(u16, path[vendor_len + 4 + file.len * 2 ..][0..2], 0, .little);
    path[path.len - 4 ..][0..4].* = .{ type_end, 0xff, 4, 0 };
    return path;
}

/// What names the volume of a boot option.
pub const Volume = union(enum) {
    apps,
    /// The GPT partition with this unique partition GUID.
    partition: [16]u8,
    /// A whole disk by the Hardware/Vendor node that Weir gives it.
    disk: [20]u8,
    /// No volume node. The file is looked for on each device.
    any,
};

pub const Target = struct {
    volume: Volume,
    /// The UCS-2 name of the file path node without its terminator, as bytes.
    file: []const u8,
};

/// Where the FilePathList `path` points. Null for a path that Weir cannot
/// boot: no file node, more than one file node, or a node that Weir does not
/// know with no volume node that it knows after it, before the file node.
pub fn target(path: []const u8) ?Target {
    var volume: Volume = .any;
    var unknown = false;
    var nodes: Nodes = .{ .path = path };
    while (nodes.next() catch return null) |node| {
        if (node.type == type_media and node.subtype == subtype_file_path) {
            if (volume == .any and unknown) return null;
            if ((nodes.next() catch return null) != null) return null;
            return .{ .volume = volume, .file = untilZero(node.bytes[4..]) };
        }
        if (isWeirDisk(node)) {
            if (volume == .any) volume = .{ .disk = node.bytes[0..vendor_len].* };
        } else if (node.type == type_media and node.subtype == subtype_hard_drive) {
            if (gptSignature(node)) |sig| {
                volume = .{ .partition = sig };
            } else if (volume == .any) unknown = true;
        } else if (isAppsVolume(node)) {
            volume = .apps;
        } else unknown = true;
    }
    return null;
}

/// Decodes little-endian UCS-2 `units` to ASCII in `out`. A unit above 0x7f
/// becomes `replace`, or fails the decode when `replace` is null. Null when
/// the text does not fit.
pub fn ascii(units: []const u8, out: []u8, replace: ?u8) ?[]const u8 {
    if (units.len / 2 > out.len) return null;
    var n: usize = 0;
    var i: usize = 0;
    while (i + 2 <= units.len) : (i += 2) {
        const unit = std.mem.readInt(u16, units[i..][0..2], .little);
        out[n] = if (unit < 0x80) @intCast(unit) else replace orelse return null;
        n += 1;
    }
    return out[0..n];
}

/// A Boot#### or Key#### name with its terminator.
pub const Name = [9]u16;

/// Builds `prefix` and four upper-case hex digits, such as Boot001F, in `out`.
pub fn varName(comptime prefix: []const u8, num: u16, out: *Name) [*:0]const u16 {
    comptime if (prefix.len > 4) @compileError("a Name holds a prefix of at most 4 letters");
    for (prefix, 0..) |c, i| out[i] = c;
    for (0..4) |i| {
        const digit: u8 = @intCast((num >> @intCast(12 - 4 * i)) & 0xf);
        out[prefix.len + i] = std.fmt.digitToChar(digit, .upper);
    }
    out[prefix.len + 4] = 0;
    return out[0 .. prefix.len + 4 :0].ptr;
}

/// The number of a `prefix`#### name. Null for another name. UEFI uses upper-case hex digits.
pub fn varNumber(comptime prefix: []const u8, name: []const u16) ?u16 {
    if (name.len != prefix.len + 4) return null;
    for (prefix, name[0..prefix.len]) |c, unit| if (unit != c) return null;
    var num: u16 = 0;
    for (name[prefix.len..]) |unit| {
        const digit: u16 = switch (unit) {
            '0'...'9' => unit - '0',
            'A'...'F' => unit - 'A' + 10,
            else => return null,
        };
        num = num << 4 | digit;
    }
    return num;
}

const Node = struct { type: u8, subtype: u8, bytes: []const u8 };

/// Walks the nodes of the first instance of a device path. An end node stops it.
const Nodes = struct {
    path: []const u8,
    at: usize = 0,

    fn next(it: *Nodes) error{BadPath}!?Node {
        if (it.path.len - it.at < 4) return error.BadPath;
        const len = std.mem.readInt(u16, it.path[it.at + 2 ..][0..2], .little);
        if (len < 4 or len > it.path.len - it.at) return error.BadPath;
        const node: Node = .{ .type = it.path[it.at], .subtype = it.path[it.at + 1], .bytes = it.path[it.at..][0..len] };
        if (node.type == type_end) return null;
        it.at += len;
        return node;
    }
};

fn isWeirDisk(node: Node) bool {
    return node.type == type_hardware and node.subtype == subtype_vendor and
        node.bytes.len == vendor_len and std.mem.eql(u8, node.bytes[4..8], "Weir");
}

fn isAppsVolume(node: Node) bool {
    return node.type == type_media and node.subtype == subtype_media_vendor and
        node.bytes.len == vendor_len and std.mem.eql(u8, node.bytes[4..vendor_len], &apps_guid);
}

/// The signature of a Hard Drive node of a GPT partition. Null for an MBR
/// partition or a zero signature.
fn gptSignature(node: Node) ?[16]u8 {
    if (node.bytes.len != hard_drive_len) return null;
    if (node.bytes[40] != 2 or node.bytes[41] != 2) return null;
    const sig = node.bytes[24..40].*;
    if (std.mem.allEqual(u8, &sig, 0)) return null;
    return sig;
}

fn untilZero(name: []const u8) []const u8 {
    var i: usize = 0;
    while (i + 2 <= name.len) : (i += 2) {
        if (name[i] == 0 and name[i + 1] == 0) return name[0..i];
    }
    return name[0 .. name.len & ~@as(usize, 1)];
}

const testing = std.testing;

// Boot0001 as efibootmgr -c writes it for partition 1 of a GPT disk, with
// the option data `root=/dev/vda2` in UCS-2. Built by hand from UEFI 2.10.
const efibootmgr_linux = [_]u8{
    0x01, 0x00, 0x00, 0x00, 0x5c, 0x00, 0x4c, 0x00, 0x69, 0x00, 0x6e, 0x00,
    0x75, 0x00, 0x78, 0x00, 0x00, 0x00, 0x04, 0x01, 0x2a, 0x00, 0x01, 0x00,
    0x00, 0x00, 0x00, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x10, 0x00, 0x00, 0x00, 0x00, 0x00, 0x9f, 0x3c, 0x1e, 0x6b, 0x2a, 0x7d,
    0x4e, 0x48, 0x8c, 0x55, 0x1b, 0x0e, 0xa3, 0x61, 0xd2, 0x47, 0x02, 0x02,
    0x04, 0x04, 0x2e, 0x00, 0x5c, 0x00, 0x45, 0x00, 0x46, 0x00, 0x49, 0x00,
    0x5c, 0x00, 0x4c, 0x00, 0x69, 0x00, 0x6e, 0x00, 0x75, 0x00, 0x78, 0x00,
    0x5c, 0x00, 0x6c, 0x00, 0x69, 0x00, 0x6e, 0x00, 0x75, 0x00, 0x78, 0x00,
    0x2e, 0x00, 0x65, 0x00, 0x66, 0x00, 0x69, 0x00, 0x00, 0x00, 0x7f, 0xff,
    0x04, 0x00, 0x72, 0x00, 0x6f, 0x00, 0x6f, 0x00, 0x74, 0x00, 0x3d, 0x00,
    0x2f, 0x00, 0x64, 0x00, 0x65, 0x00, 0x76, 0x00, 0x2f, 0x00, 0x76, 0x00,
    0x64, 0x00, 0x61, 0x00, 0x32, 0x00,
};
const linux_guid = [16]u8{ 0x9f, 0x3c, 0x1e, 0x6b, 0x2a, 0x7d, 0x4e, 0x48, 0x8c, 0x55, 0x1b, 0x0e, 0xa3, 0x61, 0xd2, 0x47 };

fn hardDrive(sig: [16]u8) [42]u8 {
    var node: [42]u8 = @splat(0);
    node[0] = 0x04;
    node[1] = 0x01;
    node[2] = 42;
    node[4] = 1;
    node[24..40].* = sig;
    node[40] = 2;
    node[41] = 2;
    return node;
}

fn fileNode(comptime name: []const u8) [4 + (name.len + 1) * 2]u8 {
    var node: [4 + (name.len + 1) * 2]u8 = undefined;
    node[0] = 0x04;
    node[1] = 0x04;
    std.mem.writeInt(u16, node[2..4], node.len, .little);
    for (name, 0..) |c, i| std.mem.writeInt(u16, node[4 + i * 2 ..][0..2], c, .little);
    std.mem.writeInt(u16, node[node.len - 2 ..][0..2], 0, .little);
    return node;
}

const end_node = [_]u8{ 0x7f, 0xff, 4, 0 };
const weir_disk = [_]u8{ 0x01, 0x04, 20, 0, 'W', 'e', 'i', 'r', 2, 0, 0, 0, 0, 0, 0, 0x10, 0, 0, 0, 0 };
const pci_node = [_]u8{ 0x01, 0x01, 6, 0, 0, 0 };

test "an efibootmgr option gives its attributes, description, path and option data" {
    const opt = try parse(&efibootmgr_linux);
    try testing.expectEqual(@as(u32, 1), opt.attributes);
    try testing.expect(opt.isActive() and !opt.isHidden());
    try testing.expectEqual(category_boot, opt.category());
    var text: [16]u8 = undefined;
    try testing.expectEqualStrings("Linux", opt.descriptionAscii(&text));
    try testing.expectEqual(@as(usize, 92), opt.file_path_list.len);
    const data = std.mem.sliceAsBytes(@as([]const u16, std.unicode.utf8ToUtf16LeStringLiteral("root=/dev/vda2")));
    try testing.expectEqualSlices(u8, data, opt.optional_data);
    const t = target(opt.file_path_list).?;
    try testing.expectEqualSlices(u8, &linux_guid, &t.volume.partition);
    var path: [64]u8 = undefined;
    try testing.expectEqualStrings("\\EFI\\Linux\\linux.efi", ascii(t.file, &path, null).?);
}

test "a short option, a missing description end and a path past the end fail" {
    try testing.expectError(error.Truncated, parse(efibootmgr_linux[0..5]));
    try testing.expectError(error.NoDescriptionEnd, parse(efibootmgr_linux[0..14]));
    var long = efibootmgr_linux;
    long[4] = 0xff;
    try testing.expectError(error.PathPastEnd, parse(&long));
    var bad = efibootmgr_linux;
    bad[20] = 2; // the Hard Drive node length
    try testing.expectError(error.BadPath, parse(&bad));
}

test "an encoded app option parses back and points at the apps volume" {
    var buf: [128]u8 = undefined;
    const path = appPath("\\EFI\\apps\\bootmgr.efi");
    const data = encode(&buf, active | hidden | category_app, "Weir Boot Manager", &path, &.{}).?;
    try testing.expectEqual(@as(usize, 114), data.len);
    const opt = try parse(data);
    try testing.expectEqual(@as(u32, 0x109), opt.attributes);
    try testing.expectEqual(category_app, opt.category());
    try testing.expectEqual(@as(usize, 0), opt.optional_data.len);
    const t = target(opt.file_path_list).?;
    try testing.expect(t.volume == .apps);
    var out: [64]u8 = undefined;
    try testing.expectEqualStrings("\\EFI\\apps\\bootmgr.efi", ascii(t.file, &out, null).?);
    var small: [64]u8 = undefined;
    try testing.expectEqual(@as(?[]u8, null), encode(&small, active, "Weir Boot Manager", &path, &.{}));
}

test "a Weir disk path with no GPT signature names the whole disk" {
    const path = weir_disk ++ hardDrive(@splat(0)) ++ fileNode("\\BOOT.EFI") ++ end_node;
    const t = target(&path).?;
    try testing.expectEqualSlices(u8, &weir_disk, &t.volume.disk);
    const gpt_path = weir_disk ++ hardDrive(@splat(0x5a)) ++ fileNode("\\BOOT.EFI") ++ end_node;
    try testing.expectEqualSlices(u8, &@as([16]u8, @splat(0x5a)), &target(&gpt_path).?.volume.partition);
}

test "an unknown node before a Hard Drive node is skipped, with no volume node it fails" {
    const with_hd = pci_node ++ hardDrive(@splat(0x5a)) ++ fileNode("\\a.efi") ++ end_node;
    try testing.expect(target(&with_hd).?.volume == .partition);
    const no_volume = pci_node ++ fileNode("\\a.efi") ++ end_node;
    try testing.expectEqual(@as(?Target, null), target(&no_volume));
    const file_only = fileNode("\\a.efi") ++ end_node;
    try testing.expect(target(&file_only).?.volume == .any);
    const two_files = fileNode("\\a") ++ fileNode("\\b.efi") ++ end_node;
    try testing.expectEqual(@as(?Target, null), target(&two_files));
}

test "a file name above ascii fails and a description gets a question mark" {
    var units = [_]u8{ 'a', 0, 0xe9, 0, 'b', 0 };
    var out: [8]u8 = undefined;
    try testing.expectEqual(@as(?[]const u8, null), ascii(&units, &out, null));
    try testing.expectEqualStrings("a?b", ascii(&units, &out, '?').?);
    var tiny: [2]u8 = undefined;
    try testing.expectEqual(@as(?[]const u8, null), ascii(&units, &tiny, '?'));
    units[2] = 'c';
    try testing.expectEqualStrings("acb", ascii(&units, &out, null).?);
}

test "boot variable names use upper-case hex digits" {
    var name: Name = undefined;
    const boot = varName("Boot", 0x1f, &name);
    try testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("Boot001F"), std.mem.span(boot));
    try testing.expectEqual(@as(?u16, 0xa0), varNumber("Key", std.unicode.utf8ToUtf16LeStringLiteral("Key00A0")));
    try testing.expectEqual(@as(?u16, null), varNumber("Key", std.unicode.utf8ToUtf16LeStringLiteral("Key00a0")));
    try testing.expectEqual(@as(?u16, null), varNumber("Boot", std.unicode.utf8ToUtf16LeStringLiteral("Boot001")));
    try testing.expectEqual(@as(?u16, null), varNumber("Boot", std.unicode.utf8ToUtf16LeStringLiteral("BootOrder")));
}

test "zero bytes, an odd-length description and a terminator off the unit grid fail" {
    try testing.expectError(error.Truncated, parse(&.{}));
    try testing.expectError(error.Truncated, parse(&@as([5]u8, @splat(0))));
    try testing.expectError(error.NoDescriptionEnd, parse(&.{ 1, 0, 0, 0, 0, 0, 'a' }));
    try testing.expectError(error.NoDescriptionEnd, parse(&.{ 1, 0, 0, 0, 0, 0, 'a', 0, 0 }));
    try testing.expectError(error.NoDescriptionEnd, parse(&.{ 1, 0, 0, 0, 0, 0, 'a', 0, 'b' }));
}

test "a path list length past the end or a cut node fails" {
    try testing.expectError(error.PathPastEnd, parse(&.{ 1, 0, 0, 0, 0xff, 0xff, 0, 0 }));
    try testing.expectError(error.PathPastEnd, parse(&.{ 1, 0, 0, 0, 1, 0, 0, 0 }));
    try testing.expectError(error.BadPath, parse(&[_]u8{ 1, 0, 0, 0, 0, 0, 0, 0 }));
    const end_only = [_]u8{ 1, 0, 0, 0, 4, 0, 0, 0 } ++ end_node;
    try testing.expectEqual(@as(usize, 4), (try parse(&end_only)).file_path_list.len);
    var cut = efibootmgr_linux;
    cut[18 + 42 + 2] = 3;
    try testing.expectError(error.BadPath, parse(&cut));
}
