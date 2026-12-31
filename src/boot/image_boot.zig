//! Boots a Linux riscv Image from the removable path of an ESP with no EFI
//! tables. The kernel starts in S-mode with the boot hart in a0 and a device
//! tree in a1. The tree holds the initrd, the command line and the memory that
//! the kernel must not use.

const std = @import("std");
const soc = @import("soc");
const early = @import("../display/early.zig");
const fat = @import("../fs/fat.zig");
const fs = @import("../fs/fs.zig");
const linux_image = @import("linux_image.zig");
const fdt_edit = @import("fdt_edit.zig");
const mem = @import("../mem.zig");
const measure = @import("../measure/measure.zig");
const console = @import("../console/console.zig");
const uefi = @import("../uefi/uefi.zig");
const page_alloc = @import("../uefi/page_alloc.zig");
const var_store = @import("../var/store.zig");
const privilege = @import("../arch/riscv/mode.zig");

pub const image_path = "\\EFI\\BOOT\\Image";
const initrd_path = "\\EFI\\BOOT\\initrd";
const cmdline_path = "\\EFI\\BOOT\\cmdline";

const two_mib = 2 << 20;
const page_size = page_alloc.page_size;
const code_tag: page_alloc.Tag = .{ .kind = .loader_code, .owner = .firmware };
const data_tag: page_alloc.Tag = .{ .kind = .loader_data, .owner = .firmware };

// The command line stays here until start copies it into the tree.
var cmdline_buf: [linux_image.cmdline_max]u8 = undefined;

/// An Image in RAM, ready for start.
pub const Loaded = struct {
    pages: *page_alloc.PageAllocator,
    /// The 2 MiB aligned load base, and the page rounded bytes from it.
    base: usize,
    size: usize,
    entry: usize,
    /// The bytes of the Image file at the entry.
    kernel: []const u8,
    initrd: ?[]const u8,
    cmdline: ?[]const u8,
};

/// Loads `\EFI\BOOT\Image` from the mounted ESP of device `device` (for the
/// logs), with the initrd and the command line files. Gives null with no log
/// when there is no Image, and after a log line when Weir cannot use it.
pub fn load(device: usize, filesystem: fs.Fs) ?Loaded {
    const file_size = fat.fileSize(image_path) orelse return null;
    var head: [linux_image.header_len]u8 = undefined;
    const head_len = fat.readHead(image_path, &head) orelse {
        console.err.print("[boot] device {d}: the read of {s} failed\n", .{ device, image_path }) catch {};
        return null;
    };
    const layout = linux_image.parse(head[0..head_len], file_size) catch |e| {
        console.err.print("[boot] device {d}: {s} is not a Linux riscv Image, {s}\n", .{ device, image_path, headerError(e) }) catch {};
        return null;
    };
    const pages = uefi.bootPages();
    const text_offset: usize = @intCast(layout.text_offset);
    const image_size: usize = @intCast(layout.image_size);
    const size = std.mem.alignForward(usize, text_offset + image_size, page_size);
    const base = pages.alloc(size, two_mib, mem.usable_end, code_tag) orelse {
        console.err.print("[boot] device {d}: {s} needs {d} bytes and does not fit in RAM\n", .{ device, image_path, size }) catch {};
        return null;
    };
    const dst = @as([*]u8, @ptrFromInt(base + text_offset))[0..image_size];
    const n = filesystem.readFile(image_path, dst) orelse 0;
    if (n != file_size) {
        console.err.print("[boot] device {d}: the read of {s} failed\n", .{ device, image_path }) catch {};
        return null;
    }
    // The kernel finds zeros after the file, up to its image size.
    @memset(dst[n..], 0);
    console.out.print("[boot] booting {s} from device {d}, read {d} bytes\n", .{ image_path, device, n }) catch {};
    console.out.print("[boot] Image: entry {x}, {d} bytes reserved at {x}\n", .{ base + text_offset, size, base }) catch {};
    return .{
        .pages = pages,
        .base = base,
        .size = size,
        .entry = base + text_offset,
        .kernel = dst[0..n],
        .initrd = loadInitrd(filesystem, pages),
        .cmdline = readCmdline(filesystem),
    };
}

/// Writes the device tree for `image` from the tree at `dtb`, measures the
/// boot files, stops the boot devices and sets the S-mode state for the
/// kernel. Gives the address of the new tree, or null after a log line when
/// Weir cannot write it.
pub fn start(image: Loaded, dtb: usize) ?usize {
    const src = treeAt(dtb) orelse {
        console.err.writeAll("[boot] Image: there is no device tree to give the kernel\n") catch {};
        return null;
    };
    // The bootargs property holds the command line and a NUL.
    const bootargs_len = if (image.cmdline) |line| line.len + 1 else 0;
    const room = std.mem.alignForward(usize, src.len + fdt_edit.growth_max + bootargs_len, page_size);
    var initrd = image.initrd;
    const fdt = image.pages.alloc(room, page_size, mem.usable_end, data_tag) orelse blk: {
        // A large initrd can take the RAM that the tree needs.
        const bytes = initrd orelse break :blk null;
        const block = std.mem.alignForward(usize, bytes.len, page_size);
        _ = image.pages.free(@intFromPtr(bytes.ptr), block, .firmware);
        initrd = null;
        console.err.print("[boot] Image: {s} is {d} bytes and does not fit in free RAM, booting without it\n", .{ initrd_path, bytes.len }) catch {};
        break :blk image.pages.alloc(room, page_size, mem.usable_end, data_tag);
    } orelse {
        console.err.writeAll("[boot] Image: there is no RAM for the device tree\n") catch {};
        return null;
    };
    // growth_max holds for at most 8 reserve nodes.
    var reserve: [4 + early.count]fdt_edit.Reserve = undefined;
    comptime std.debug.assert(reserve.len <= 8);
    var count: usize = 0;
    reserve[count] = .{ .name = "firmware", .region = .{ .base = mem.ram_base, .size = mem.fw_reserved_end - mem.ram_base }, .no_map = true };
    count += 1;
    reserve[count] = .{ .name = "image", .region = .{ .base = image.base, .size = image.size } };
    count += 1;
    if (initrd) |bytes| {
        reserve[count] = .{ .name = "initrd", .region = .{ .base = @intFromPtr(bytes.ptr), .size = bytes.len } };
        count += 1;
    }
    reserve[count] = .{ .name = "fdt", .region = .{ .base = fdt, .size = room } };
    count += 1;
    // The displays keep their scanout after the handoff, so the kernel must
    // not use the framebuffers. The SoC tree reserves a fixed framebuffer
    // with its memory-region, and a framebuffer outside the pool is not RAM.
    for (0..early.count) |index| {
        const fb = early.framebuffer(index) orelse continue;
        if (index < soc.displays.len and soc.displays[index].fixed != null) continue;
        if (fb.address + fb.size <= image.pages.base or fb.address >= image.pages.end) continue;
        reserve[count] = .{ .name = "framebuffer", .region = .{ .base = fb.address, .size = fb.size }, .no_map = true };
        count += 1;
    }
    const edits: fdt_edit.Edits = .{
        .initrd = if (initrd) |bytes| .{ .base = @intFromPtr(bytes.ptr), .size = bytes.len } else null,
        .bootargs = image.cmdline,
        .reserve = reserve[0..count],
        .disable = soc.aia_hidden,
    };
    const tree = fdt_edit.edit(src, edits, @as([*]u8, @ptrFromInt(fdt))[0..room]) catch |e| {
        console.err.print("[boot] Image: the device tree edit failed, {s}\n", .{@errorName(e)}) catch {};
        return null;
    };
    console.out.print("[boot] Image: device tree at {x}, {d} bytes\n", .{ fdt, tree.len }) catch {};
    measure.measure(measure.PCR_BOOT_CONFIG, image_path, "boot path");
    measure.measure(measure.PCR_BOOT_LOADER, image.kernel, "kernel");
    if (initrd) |bytes| measure.measure(measure.PCR_BOOT_LOADER, bytes, "initrd");
    if (image.cmdline) |line| measure.measure(measure.PCR_BOOT_CONFIG, line, "kernel command line");
    uefi.stopBootDevices();
    var_store.seal();
    privilege.clearSupervisorState();
    console.out.writeAll("[boot] Image: starting the kernel in S-mode\n") catch {};
    return fdt;
}

// The initrd goes in a page pool block of its own size, so it works on every
// layout. The EFI path uses its staging buffer.
fn loadInitrd(filesystem: fs.Fs, pages: *page_alloc.PageAllocator) ?[]const u8 {
    const size = fat.fileSize(initrd_path) orelse return null;
    if (size == 0) return null;
    const block = std.mem.alignForward(usize, size, page_size);
    const base = pages.alloc(block, page_size, mem.usable_end, data_tag) orelse {
        console.err.print("[boot] Image: {s} is {d} bytes and does not fit in free RAM, booting without it\n", .{ initrd_path, size }) catch {};
        return null;
    };
    const buf = @as([*]u8, @ptrFromInt(base))[0..block];
    const n = filesystem.readFile(initrd_path, buf) orelse 0;
    if (n != size) {
        _ = pages.free(base, block, .firmware);
        console.err.print("[boot] Image: the read of {s} failed, booting without it\n", .{initrd_path}) catch {};
        return null;
    }
    console.out.print("[boot] Image: initrd {d} bytes from {s}\n", .{ n, initrd_path }) catch {};
    return buf[0..n];
}

fn readCmdline(filesystem: fs.Fs) ?[]const u8 {
    const size = fat.fileSize(cmdline_path) orelse return null;
    if (size > cmdline_buf.len) {
        console.err.print(
            "[boot] Image: {s} is longer than {d} bytes, the tree keeps its bootargs\n",
            .{ cmdline_path, cmdline_buf.len },
        ) catch {};
        return null;
    }
    const n = filesystem.readFile(cmdline_path, &cmdline_buf) orelse {
        console.err.print("[boot] Image: the read of {s} failed, the tree keeps its bootargs\n", .{cmdline_path}) catch {};
        return null;
    };
    const line = linux_image.cmdline(cmdline_buf[0..n]) orelse {
        console.err.print("[boot] Image: {s} is not one line of text, the tree keeps its bootargs\n", .{cmdline_path}) catch {};
        return null;
    };
    console.out.print("[boot] Image: cmdline {s}\n", .{line}) catch {};
    return line;
}

fn treeAt(addr: usize) ?[]const u8 {
    if (addr == 0) return null;
    const head: *const [8]u8 = @ptrFromInt(addr);
    if (std.mem.readInt(u32, head[0..4], .big) != fdt_edit.magic) return null;
    return @as([*]const u8, @ptrFromInt(addr))[0..std.mem.readInt(u32, head[4..8], .big)];
}

fn headerError(e: linux_image.Error) []const u8 {
    return switch (e) {
        error.TooShort => "the file is shorter than 64 bytes",
        error.BadMagic => "the header has no RSC magic",
        error.SizeBelowFile => "the image size is less than the file size",
        error.TooLarge => "the load range is larger than 1 TiB",
    };
}
