//! UEFI-style boot manager. It boots BootNext, then the BootOrder options,
//! then on each device (the ESP of a GPT, or the whole disk) a kernel from an
//! extlinux configuration or the removable-media path
//! \EFI\BOOT\BOOTRISCV64.EFI. When that file is not there, it boots a Linux
//! Image from \EFI\BOOT\Image. An image that returns goes on to the next
//! entry. The last entry is the Weir Shell on the apps volume.

const std = @import("std");
const storage = @import("../block/storage.zig");
const block = @import("../block/block.zig");
const gpt = @import("../block/gpt.zig");
const fat = @import("../fs/fat.zig");
const fs = @import("../fs/fs.zig");
const pe = @import("../loader/pe.zig");
const extlinux = @import("extlinux.zig");
const image_boot = @import("image_boot.zig");
const load_option = @import("load_option.zig");
const order = @import("order.zig");
const boot_vars = @import("vars.zig");
const uefi = @import("../uefi/uefi.zig");
const initrd = @import("../uefi/initrd.zig");
const appvol = @import("../uefi/appvol.zig");
const simplefs = @import("../uefi/simplefs.zig");
const blockio = @import("../uefi/blockio.zig");
const handledb = @import("../uefi/handledb.zig");
const console = @import("../console/console.zig");
const mem = @import("../mem.zig");
const measure = @import("../measure/measure.zig");
const config = @import("../config.zig");
const format = @import("../apps/format.zig");

// Kernel and initrd read into high RAM, not a small firmware buffer: a NixOS
// kernel + initramfs are tens of MiB (use -m 2G on QEMU). The layout comes
// from the RAM size (see mem.zig).

/// The part of a staging buffer that lies inside RAM. Empty when none does.
fn staging(base: usize, size: usize) []u8 {
    const end = mem.usable_end;
    const len = if (base < end) @min(size, end - base) else 0;
    return @as([*]u8, @ptrFromInt(base))[0..len];
}

/// Log a file at `path` that does not fit in `capacity` bytes. Returns true
/// when it logged.
fn reportTooLarge(path: []const u8, capacity: usize) bool {
    const size = fat.fileSize(path) orelse return false;
    if (size <= capacity) return false;
    console.err.print(
        "[boot] {s} is {d} bytes, the staging buffer holds {d}\n",
        .{ path, size, capacity },
    ) catch {};
    return true;
}

const FALLBACK_PATH = "\\EFI\\BOOT\\BOOTRISCV64.EFI";

// Each device loader sets dev before gpt reads it. block.Device is a vtable, so
// zero-init would leave null function pointers.
var dev: block.Device = undefined; // zippy:ignore unsafe_undefined

/// A loaded boot entry. Key input is on for an app and off for an OS loader,
/// so that a noisy console line does not stop the countdown of a boot loader.
pub const Entry = struct {
    image: pe.Loaded,
    key_input: bool = false,
};

/// A loaded entry of the boot order: an EFI image, or a Linux Image that
/// boots with no EFI tables.
pub const Next = union(enum) {
    efi: Entry,
    image: image_boot.Loaded,
};

/// The next boot entry: the boot options, then a device and the first
/// source on it to try.
pub const Cursor = struct {
    walk: order.Walk = .{},
    options_done: bool = false,
    device: usize = 0,
    source: Source = .extlinux,

    pub const Source = enum { extlinux, fallback };
};

/// The cursor at the start of the boot. It takes BootNext, so that option boots once.
pub fn first() Cursor {
    return .{ .walk = .{ .boot_next = boot_vars.takeBootNext() } };
}

/// Load the next entry from `at`: a boot option, then a file on a block
/// device. On success `at` names the entry after it, so a returned image goes
/// on from there. Returns null when no entry is left.
pub fn loadNext(at: *Cursor) ?Next {
    const buf = staging(mem.kernel_read_base, mem.kernel_read_size);
    if (!at.options_done) {
        if (nextOption(at, buf)) |entry| return .{ .efi = entry };
        at.options_done = true;
    }
    if (!storage.init()) {
        console.out.writeAll("[boot] no block device found\n") catch {};
        return null;
    }
    const devices = storage.devices();
    while (at.device < devices.len) {
        const i = at.device;
        if (tryDevice(devices[i], i, buf, at)) |next| return next;
        console.out.print(
            "[boot] device {d} has no bootable image, trying the next\n",
            .{i},
        ) catch {};
        at.device = i + 1;
        at.source = .extlinux;
    }
    console.out.writeAll("[boot] no device held a bootable image\n") catch {};
    return null;
}

const boot_order_max = 256;

fn nextOption(at: *Cursor, buf: []u8) ?Entry {
    var order_buf: [boot_order_max]u8 = undefined;
    const boot_order = boot_vars.readBootOrder(&order_buf);
    while (at.walk.next(boot_order, Options{})) |step| switch (step) {
        .boot => |num| if (loadOption(num, buf)) |entry| return entry,
        .skip => |s| console.out.print("[boot] Boot{X:0>4} {s}, skipped\n", .{ s.num, switch (s.why) {
            .missing => "does not exist or is not valid",
            .inactive => "is not active",
            .app => "is an app option",
        } }) catch {},
    };
    return null;
}

/// The attributes of each Boot#### option, for the walk.
const Options = struct {
    pub fn attributes(_: Options, num: u16) ?u32 {
        const data = boot_vars.readOption(num) orelse return null;
        const opt = load_option.parse(data) catch return null;
        return opt.attributes;
    }
};

// The image reads its load options while it runs, so they stay here. The
// copy is aligned for the UCS-2 reads of the Linux EFI stub.
var options_copy: [boot_vars.option_max]u8 align(8) = undefined;

/// Load the image of Boot#### `num`. Returns null, after a log line, when the
/// option or its file cannot be used.
fn loadOption(num: u16, buf: []u8) ?Entry {
    const data = boot_vars.readOption(num) orelse {
        console.out.print("[boot] Boot{X:0>4} does not exist\n", .{num}) catch {};
        return null;
    };
    const opt = load_option.parse(data) catch |e| {
        console.err.print("[boot] Boot{X:0>4} is not a valid load option, {s}\n", .{ num, @errorName(e) }) catch {};
        return null;
    };
    var text: [64]u8 = undefined;
    const description = opt.descriptionAscii(&text);
    const target = load_option.target(opt.file_path_list) orelse {
        console.out.print("[boot] Boot{X:0>4} {s}: Weir cannot boot its device path\n", .{ num, description }) catch {};
        return null;
    };
    var path_buf: [256]u8 = undefined;
    const path = load_option.ascii(target.file, &path_buf, null) orelse {
        console.out.print("[boot] Boot{X:0>4} {s}: the file path is not ASCII or is too long\n", .{ num, description }) catch {};
        return null;
    };
    console.out.print("[boot] Boot{X:0>4}: {s}, {s}\n", .{ num, description, path }) catch {};
    const image = switch (target.volume) {
        .apps => loadApp(path, description),
        .partition => |guid| loadOnPartition(&guid, path, buf),
        .disk => |node| loadOnDisk(&node, path, buf),
        .any => loadOnAnyDevice(path, buf),
    } orelse return null;
    const extra = opt.optional_data;
    @memcpy(options_copy[0..extra.len], extra);
    uefi.setLoadOptions(if (extra.len == 0) null else options_copy[0..extra.len]);
    // The first image does not go through StartImage, so its options go to the log here.
    if (extra.len != 0) measure.loadOptions(options_copy[0..extra.len]);
    boot_vars.setBootCurrent(num);
    return .{
        .image = image,
        .key_input = target.volume == .apps or opt.category() == load_option.category_app,
    };
}

/// The ESP of a GPT disk, else the whole disk.
fn volumeOf(d: *const block.Device) block.Partition {
    return gpt.findEsp(d) orelse .{ .dev = d, .base_lba = 0, .num_blocks = d.num_blocks };
}

fn loadOnPartition(guid: *const [16]u8, path: []const u8, buf: []u8) ?pe.Loaded {
    if (!storage.init()) return null;
    for (storage.devices(), 0..) |sd, i| {
        dev = sd.dev;
        const part = gpt.findPartition(&dev, guid) orelse continue;
        const filesystem = fat.mount(part) orelse {
            console.out.print("[boot] device {d}: the partition of the option has no FAT filesystem\n", .{i}) catch {};
            return null;
        };
        return loadEfiFile(sd, i, part, filesystem, path, buf);
    }
    console.out.writeAll("[boot] no device has the partition of the option\n") catch {};
    return null;
}

fn loadOnDisk(node: *const [20]u8, path: []const u8, buf: []u8) ?pe.Loaded {
    if (!storage.init()) return null;
    for (storage.devices(), 0..) |sd, i| {
        if (!std.mem.eql(u8, &blockio.diskPath(@backingInt(sd.kind), sd.base), node)) continue;
        dev = sd.dev;
        const part = volumeOf(&dev);
        const filesystem = fat.mount(part) orelse {
            console.out.print("[boot] device {d}: no FAT filesystem\n", .{i}) catch {};
            return null;
        };
        return loadEfiFile(sd, i, part, filesystem, path, buf);
    }
    console.out.writeAll("[boot] no device has the disk path of the option\n") catch {};
    return null;
}

/// An option with only a file path boots from the first device that has the file.
fn loadOnAnyDevice(path: []const u8, buf: []u8) ?pe.Loaded {
    if (!storage.init()) return null;
    for (storage.devices(), 0..) |sd, i| {
        dev = sd.dev;
        const part = volumeOf(&dev);
        const filesystem = fat.mount(part) orelse continue;
        if (fat.fileSize(path) == null) continue;
        return loadEfiFile(sd, i, part, filesystem, path, buf);
    }
    console.out.print("[boot] no device has {s}\n", .{path}) catch {};
    return null;
}

/// Try the source that `at` names on device `sd` (index `i`, for logs): the
/// extlinux file, then the removable-media path, then a Linux Image when the
/// removable-media path has no file. Returns null to let the caller try the
/// next device. Weir measures and publishes only once it commits to a device,
/// so a device it skips leaves no trace in the TPM.
fn tryDevice(sd: storage.Device, i: usize, buf: []u8, at: *Cursor) ?Next {
    dev = sd.dev;

    const part = gpt.findEsp(&dev) orelse blk: {
        console.out.print("[boot] device {d}: no GPT ESP, using the whole disk\n", .{i}) catch {};
        break :blk block.Partition{ .dev = &dev, .base_lba = 0, .num_blocks = dev.num_blocks };
    };
    const filesystem = fat.mount(part) orelse {
        console.out.print("[boot] device {d}: no FAT filesystem\n", .{i}) catch {};
        return null;
    };

    if (at.source == .extlinux) {
        at.source = .fallback;
        if (loadExtlinux(sd, part, filesystem, buf)) |loaded| return .{ .efi = .{ .image = loaded } };
    }
    at.device = i + 1;
    at.source = .extlinux;
    if (loadEfiFile(sd, i, part, filesystem, FALLBACK_PATH, buf)) |loaded| return .{ .efi = .{ .image = loaded } };
    if (fat.fileSize(FALLBACK_PATH) != null) return null;
    const image = image_boot.load(i, filesystem) orelse return null;
    return .{ .image = image };
}

const shell_path = "\\EFI\\apps\\shell.efi";

/// Load `path` from the apps volume and make that volume the boot device.
/// `name` is for the log. Returns null, after a log line, when the file is not there.
fn loadApp(path: []const u8, name: []const u8) ?pe.Loaded {
    const image = config.apps_image orelse {
        console.out.print("[boot] {s}: this build has no apps volume\n", .{name}) catch {};
        return null;
    };
    const apps = appvol.install(image) orelse {
        console.out.print("[boot] apps image is not valid, no {s}\n", .{name}) catch {};
        return null;
    };
    var bytes: []const u8 = &.{};
    if (!appvol.readTo(path, staging(mem.kernel_read_base, mem.kernel_read_size), &bytes)) {
        if (!appvol.has(path)) console.out.print("[boot] the apps volume has no {s}\n", .{path}) catch {};
        return null;
    }
    uefi.setVolumeReader(apps, appvol.read);
    publishDisks();
    const loaded = pe.load(bytes) catch |e| {
        console.err.print("[boot] {s}: PE load failed: {s}\n", .{ name, @errorName(e) }) catch {};
        return null;
    };
    console.out.print("[boot] {s}: {s} from the apps volume, {d} bytes\n", .{ name, path, bytes.len }) catch {};
    uefi.setBootDevice(apps);
    measure.measure(measure.PCR_BOOT_CONFIG, path, "boot path");
    measure.measureImage(measure.PCR_BOOT_LOADER, measure.EV_EFI_BOOT_SERVICES_APPLICATION, bytes, "boot loader");
    return loaded;
}

/// The Weir Shell entry. Null with no apps volume or no shell in it.
pub fn loadShell() ?Entry {
    if (config.apps_image == null) return null;
    const image = loadApp(shell_path, "Weir Shell") orelse return null;
    return .{ .image = image, .key_input = true };
}

/// The boot apps that the firmware gives a hidden app option, as EDK2 does
/// for its boot manager menu and its setup app.
pub const App = enum {
    bootmgr,
    fwsetup,

    fn path(app: App) []const u8 {
        return switch (app) {
            .bootmgr => "\\EFI\\apps\\bootmgr.efi",
            .fwsetup => "\\EFI\\apps\\fwsetup.efi",
        };
    }

    fn description(app: App) []const u8 {
        return switch (app) {
            .bootmgr => "Weir Boot Manager",
            .fwsetup => "Weir Setup",
        };
    }

    fn filePathList(app: App) []const u8 {
        return switch (app) {
            .bootmgr => &bootmgr_path,
            .fwsetup => &fwsetup_path,
        };
    }
};

const bootmgr_path = load_option.appPath("\\EFI\\apps\\bootmgr.efi");
const fwsetup_path = load_option.appPath("\\EFI\\apps\\fwsetup.efi");
const app_attributes = load_option.active | load_option.hidden | load_option.category_app;

/// Writes the option of each boot app that the apps volume has. It writes
/// only a missing or changed option, so the flash is not written on each boot.
pub fn registerApps() void {
    const image = config.apps_image orelse return;
    if (!boot_vars.available()) return;
    const volume = format.parse(image) catch return;
    for (std.enums.values(App)) |app| {
        if (volume.lookup(app.path()[1..]) == null) continue;
        var want_buf: [128]u8 = undefined;
        const want = load_option.encode(&want_buf, app_attributes, app.description(), app.filePathList(), &.{}).?;
        const num = boot_vars.findOption(app.filePathList()) orelse boot_vars.freeOption() orelse {
            console.err.print("[boot] no free Boot#### number for {s}\n", .{app.path()}) catch {};
            continue;
        };
        if (boot_vars.optionEquals(num, want)) continue;
        var name: load_option.Name = undefined;
        if (boot_vars.write(load_option.varName("Boot", num, &name), boot_vars.stored_attributes, want))
            console.out.print("[boot] wrote Boot{X:0>4} for {s}\n", .{ num, app.path() }) catch {};
    }
}

/// The entry of `app`: its option when there is one, else the file on the
/// apps volume. Null, after a log line, when the apps volume does not have it.
pub fn loadAppEntry(app: App) ?Entry {
    if (boot_vars.findOption(app.filePathList())) |num| {
        if (loadOption(num, staging(mem.kernel_read_base, mem.kernel_read_size))) |entry| return entry;
    }
    const image = loadApp(app.path(), app.description()) orelse return null;
    return .{ .image = image, .key_input = true };
}

/// True when `loadAppEntry` can find `app`: it has an option, or the apps
/// volume has its file.
pub fn hasApp(app: App) bool {
    if (boot_vars.findOption(app.filePathList()) != null) return true;
    const image = config.apps_image orelse return false;
    const volume = format.parse(image) catch return false;
    return volume.lookup(app.path()[1..]) != null;
}

/// Load Boot#### `num`, for a key option.
pub fn loadOptionEntry(num: u16) ?Entry {
    return loadOption(num, staging(mem.kernel_read_base, mem.kernel_read_size));
}

/// Publish the block devices and their FAT volumes for the Weir Shell, after
/// the apps volume, so that the apps volume stays fs0. A volume is the one
/// that the boot entries use: the ESP, else the first GPT partition, else the
/// whole disk. A whole disk volume gets no second Block I/O for the disk.
fn publishDisks() void {
    if (!storage.init()) return;
    var disks: usize = 0;
    var volumes: usize = 0;
    for (storage.devices()) |*sd| {
        const path = blockio.diskPath(@backingInt(sd.kind), sd.base);
        const esp = gpt.findEsp(&sd.dev);
        const part = esp orelse block.Partition{ .dev = &sd.dev, .base_lba = 0, .num_blocks = sd.dev.num_blocks };
        const has_volume = if (handledb.create()) |h| blk: {
            if (simplefs.install(h, part, path)) break :blk true;
            handledb.destroy(h);
            break :blk false;
        } else false;
        if (has_volume) volumes += 1;
        if (has_volume and esp == null) {
            disks += 1;
        } else if (blockio.installDisk(&sd.dev, path) != null) {
            disks += 1;
        }
    }
    console.out.print("[boot] Weir Shell: {d} block devices, {d} FAT volumes\n", .{ disks, volumes }) catch {};
}

/// Name the disk in the device path after the real boot media (controller kind
/// and MMIO base), so the ESP handle carries a distinct path a boot loader can
/// match. Then publish the ESP via Simple File System so the loaded image reads
/// its files.
fn publish(sd: storage.Device, part: block.Partition) void {
    if (config.apps_image) |image| {
        if (appvol.install(image)) |apps| {
            uefi.setVolumeReader(apps, appvol.read);
        } else {
            console.out.writeAll("[boot] apps image is not valid, no apps volume\n") catch {};
        }
    }
    blockio.setBootMedia(@backingInt(sd.kind), sd.base);
    if (handledb.create()) |h| {
        if (simplefs.install(h, part, blockio.disk_base)) {
            uefi.setBootDevice(h);
            console.out.writeAll("[boot] ESP published via Simple File System\n") catch {};
        }
    }
}

fn loadEfiFile(
    sd: storage.Device,
    i: usize,
    part: block.Partition,
    filesystem: fs.Fs,
    path: []const u8,
    buf: []u8,
) ?pe.Loaded {
    const n = filesystem.readFile(path, buf) orelse {
        if (reportTooLarge(path, buf.len)) return null;
        console.out.print("[boot] device {d}: {s} not found on the ESP\n", .{ i, path }) catch {};
        return null;
    };
    console.out.print(
        "[boot] booting {s} from device {d}, read {d} bytes\n",
        .{ path, i, n },
    ) catch {};

    // Load first, so that an image that does not load leaves no published
    // disk, PCR event or initrd for the next entry.
    const loaded = pe.load(buf[0..n]) catch |e| {
        console.err.print("[boot] PE load failed: {s}\n", .{@errorName(e)}) catch {};
        return null;
    };

    publish(sd, part);

    // The boot path is part of the measured boot configuration.
    measure.measure(measure.PCR_BOOT_CONFIG, path, "boot path");
    // Measure the boot loader into PCR 4 before Weir runs it. This is the root of
    // the measured-boot chain Weir contributes. The loader then measures what it
    // loads through the TCG2 protocol.
    measure.measureImage(measure.PCR_BOOT_LOADER, measure.EV_EFI_BOOT_SERVICES_APPLICATION, buf[0..n], "boot loader");

    // Optional initramfs from the ESP, served to the kernel stub via LoadFile2.
    // The small layout has no initrd staging buffer.
    const initrd_path = "\\EFI\\BOOT\\initrd";
    const initrd_buf = staging(mem.initrd_base, mem.initrd_size);
    if (initrd_buf.len != 0) {
        if (filesystem.readFile(initrd_path, initrd_buf)) |in| {
            console.out.print("[boot] initrd: {d} bytes from {s}\n", .{ in, initrd_path }) catch {};
            measure.measure(measure.PCR_BOOT_LOADER, initrd_buf[0..in], "initrd");
            initrd.install(initrd_buf[0..in]);
        } else {
            _ = reportTooLarge(initrd_path, initrd_buf.len);
        }
    }

    return loaded;
}

const extlinux_paths = [_][]const u8{
    "\\extlinux\\extlinux.conf",
    "\\boot\\extlinux\\extlinux.conf",
};

// The `append` line as UTF-16 with a terminator. The kernel reads it through
// its loaded image protocol, so it lives in the firmware.
var kernel_cmdline: [extlinux.max_append + 1]u16 = undefined;

const two_mib = 2 << 20;

/// Boot a kernel with an EFI stub from an extlinux configuration on the ESP.
/// Returns null, after a log line, when there is no configuration or its entry
/// cannot be used.
fn loadExtlinux(sd: storage.Device, part: block.Partition, filesystem: fs.Fs, buf: []u8) ?pe.Loaded {
    const config_path = for (extlinux_paths) |p| {
        if (fat.fileSize(p) != null) break p;
    } else return null;
    if (buf.len <= extlinux.max_file) return null;

    // The configuration stays at the top of the staging buffer while the kernel
    // is read below it.
    const text_buf = buf[buf.len - extlinux.max_file ..];
    const kernel_buf = buf[0 .. buf.len - extlinux.max_file];
    const text_len = filesystem.readFile(config_path, text_buf) orelse {
        console.err.print(
            "[boot] extlinux: {s} cannot be read or is larger than {d} bytes\n",
            .{ config_path, extlinux.max_file },
        ) catch {};
        return null;
    };
    const text = text_buf[0..text_len];

    var paths: extlinux.Paths = .{};
    const entry = extlinux.parse(text, config_path, &paths) catch |e| {
        console.err.print("[boot] extlinux: {s} cannot be used, {s}\n", .{ config_path, parseError(e) }) catch {};
        return null;
    };
    console.out.print("[boot] extlinux: {s}, label {s}\n", .{ config_path, entry.label }) catch {};
    if (entry.include)
        console.out.writeAll("[boot] extlinux: include is not supported, the include lines are ignored\n") catch {};
    if (entry.extra_initrds)
        console.out.writeAll("[boot] extlinux: only the first initrd is used, the others are ignored\n") catch {};
    if (entry.fdt)
        console.out.writeAll("[boot] extlinux: the device tree keys are ignored, Weir passes its own tree\n") catch {};

    var options: ?[]const u8 = null;
    if (entry.append) |args| {
        std.debug.assert(args.len <= extlinux.max_append);
        const len = std.unicode.utf8ToUtf16Le(&kernel_cmdline, args) catch {
            console.err.writeAll("[boot] extlinux: the append line is not valid UTF-8\n") catch {};
            return null;
        };
        kernel_cmdline[len] = 0;
        options = std.mem.sliceAsBytes(kernel_cmdline[0 .. len + 1]);
    }

    const kernel_len = filesystem.readFile(entry.kernel, kernel_buf) orelse {
        if (fat.fileSize(entry.kernel)) |size| {
            if (size <= kernel_buf.len) {
                console.err.print("[boot] extlinux: the read of {s} failed\n", .{entry.kernel}) catch {};
            } else console.err.print(
                "[boot] extlinux: {s} is {d} bytes, the staging buffer holds {d}\n",
                .{ entry.kernel, size, kernel_buf.len },
            ) catch {};
        } else {
            console.err.print("[boot] extlinux: {s} not found\n", .{entry.kernel}) catch {};
        }
        return null;
    };
    console.out.print("[boot] extlinux: kernel {s}, {d} bytes\n", .{ entry.kernel, kernel_len }) catch {};
    const kernel = kernel_buf[0..kernel_len];
    const loaded = loadKernel(entry.kernel, kernel) orelse return null;

    publish(sd, part);
    uefi.setLoadOptions(options);
    measure.measure(measure.PCR_BOOT_CONFIG, config_path, "boot path");
    measure.measure(measure.PCR_BOOT_CONFIG, text, "extlinux config");
    if (entry.append) |args| measure.measure(measure.PCR_BOOT_CONFIG, args, "kernel command line");
    measure.measureImage(measure.PCR_BOOT_LOADER, measure.EV_EFI_BOOT_SERVICES_APPLICATION, kernel, "kernel");

    if (entry.append) |args|
        console.out.print("[boot] extlinux: append {s}\n", .{args}) catch {};
    // The staging buffer is free now. The initrd read can overwrite it, and
    // the configuration text with it.
    if (entry.initrd) |path| loadInitrd(filesystem, path, loaded);
    return loaded;
}

fn parseError(e: extlinux.Error) []const u8 {
    return switch (e) {
        error.FileTooLarge => "the file is too large",
        error.LineTooLong => "a line is longer than 1024 bytes",
        error.PathTooLong => "a path is longer than 256 bytes",
        error.BadPath => "a path has no file name or goes above the root",
        error.MissingValue => "a key has no value",
        error.NoLabel => "it has no label",
        error.NoKernel => "the label has no kernel",
    };
}

/// Load the kernel in the first image window. When it does not fit there, the
/// large layout loads it above the file staging buffer, in the page pool.
fn loadKernel(path: []const u8, kernel: []const u8) ?pe.Loaded {
    const size = pe.sizeOf(kernel) catch {
        console.err.print("[boot] extlinux: {s} is not an EFI image\n", .{path}) catch {};
        return null;
    };
    const window = mem.load_limit - mem.load_base;
    const result = if (size <= window) pe.load(kernel) else blk: {
        if (mem.small_layout) {
            console.err.print(
                "[boot] extlinux: {s} needs {d} bytes, the load window holds {d}\n",
                .{ path, size, window },
            ) catch {};
            return null;
        }
        const base = std.mem.alignForward(usize, mem.kernel_read_base + mem.kernel_read_size, two_mib);
        const end = std.math.add(usize, base, size) catch mem.usable_end + 1;
        if (end > mem.usable_end) {
            console.err.print("[boot] extlinux: {s} needs {d} bytes and does not fit in RAM\n", .{ path, size }) catch {};
            return null;
        }
        break :blk pe.loadAt(kernel, base, size);
    };
    return result catch |e| {
        console.err.print("[boot] extlinux: {s} did not load, {s}\n", .{ path, @errorName(e) }) catch {};
        return null;
    };
}

/// Read the initrd to the first 2 MiB boundary after the kernel and serve it
/// through LoadFile2. uefi.prepare takes it out of the page pool. On failure
/// the kernel boots without an initrd.
fn loadInitrd(filesystem: fs.Fs, path: []const u8, kernel: pe.Loaded) void {
    // A kernel in the first image window of the large layout ends below the
    // ACPI pool, so the initrd starts at the page pool.
    const after = std.mem.alignForward(usize, kernel.base + kernel.size, two_mib);
    const base = @max(after, mem.page_pool_base orelse 0);
    const room = if (base < mem.usable_end) mem.usable_end - base else 0;
    const dst = @as([*]u8, @ptrFromInt(base))[0..room];
    const n = filesystem.readFile(path, dst) orelse {
        if (fat.fileSize(path)) |size| {
            if (size <= room) {
                console.err.print("[boot] extlinux: the read of initrd {s} failed, booting without it\n", .{path}) catch {};
            } else console.err.print(
                "[boot] extlinux: initrd {s} is {d} bytes, {d} bytes of RAM are free after the kernel, booting without it\n",
                .{ path, size, room },
            ) catch {};
        } else {
            console.err.print("[boot] extlinux: initrd {s} not found, booting without it\n", .{path}) catch {};
        }
        return;
    };
    console.out.print("[boot] extlinux: initrd {s}, {d} bytes\n", .{ path, n }) catch {};
    measure.measure(measure.PCR_BOOT_LOADER, dst[0..n], "initrd");
    initrd.install(dst[0..n]);
}
