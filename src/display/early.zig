//! Starts each display early in the boot, before storage and netboot, with a
//! framebuffer and the boot splash. UEFI later reserves the same framebuffers
//! and puts the graphics output protocol on them.

const std = @import("std");
const soc = @import("soc");
const console = @import("../console/console.zig");
const mem = @import("../mem.zig");
const page_alloc = @import("../uefi/page_alloc.zig");
const placer = @import("../uefi/framebuffer_place.zig");
const bmp = @import("bmp.zig");
const gpu = @import("../virtio/gpu.zig");
const gop = @import("gop.zig");
const harbor = @import("harbor.zig");
const splash = @import("splash.zig");

pub const Framebuffer = struct {
    address: usize,
    /// Bytes, a whole number of pages.
    size: usize,
    surface: gop.Surface,
    /// The top left corner of the splash. Null when it was not drawn.
    splash: ?splash.Offset,
};

/// The splash image. The build fails when the file is not a BMP that Weir can draw.
pub const image: ?bmp.Image = if (count == 0) null else bmp.parse(@embedFile("boot_splash")) catch |err|
    @compileError("the boot splash is not an uncompressed 24 or 32 bit BMP: " ++ @errorName(err));

/// One slot for the virtio-gpu after the harbor displays, when the tree has
/// virtio-mmio or a PCI host.
pub const gpu_slots: usize = @intFromBool(soc.virtio_count > 0 or soc.pci_host != null);
pub const count = soc.displays.len + gpu_slots;

pub fn isGpu(index: usize) bool {
    return gpu_slots > 0 and index == soc.displays.len;
}

var framebuffers: [count]?Framebuffer = @splat(null);

// The framebuffers come from the top of RAM. The UEFI page pool does not exist
// yet, so a scratch allocator over the same memory chooses the addresses.
var scratch: page_alloc.PageAllocator = undefined; // zippy:ignore unsafe_undefined

/// Gives each display a framebuffer, draws the splash and starts the display.
/// RAM above the lowest framebuffer is then not free for the boot.
pub fn setup() void {
    scratch = .init(mem.load_limit, mem.ram_end);
    var top = mem.ram_end;
    for (soc.displays, framebuffers[0..soc.displays.len]) |display, *slot| {
        slot.* = null;
        const driver: harbor.Display(harbor.Mmio) = .{ .bus = .{ .base = display.base } };
        const mode = driver.mode() orelse {
            console.err.print("[display] no mode that Weir can draw at {x}\n", .{display.base}) catch {};
            continue;
        };
        const size = std.mem.alignForward(usize, mode.size(), page_alloc.page_size);
        const address = placer.place(&scratch, .{
            .size = size,
            .alignment = harbor.alignment(mode.stride),
            .fixed = range(display.fixed),
            .scanout = range(display.scanout),
        }, &top) orelse {
            console.err.print("[display] no memory for the framebuffer at {x}\n", .{display.base}) catch {};
            continue;
        };
        const fb = paint(address, size, mode);
        driver.start(@intCast(address));
        slot.* = fb;
        announce(fb);
    }
    if (gpu_slots > 0) setupGpu(&top);
    mem.usable_end = @min(mem.usable_end, top);
}

fn setupGpu(top: *usize) void {
    const slot = &framebuffers[soc.displays.len];
    slot.* = null;
    // QEMU without a virtio-gpu device is normal, so this is quiet.
    const display = gpu.init() orelse return;
    const mode: gop.Mode = .{
        .width = display.width,
        .height = display.height,
        .stride = display.width *| 4,
        .format = .xrgb8888,
    };
    if (!mode.valid()) {
        console.err.print("[display] no mode that Weir can draw on the virtio-gpu\n", .{}) catch {};
        return;
    }
    const size = std.mem.alignForward(usize, mode.size(), page_alloc.page_size);
    const address = placer.place(&scratch, .{ .size = size, .alignment = page_alloc.page_size }, top) orelse {
        console.err.print("[display] no memory for the framebuffer of the virtio-gpu\n", .{}) catch {};
        return;
    };
    const fb = paint(address, size, mode);
    if (!gpu.attach(fb.surface.pixels, mode.width, mode.height)) {
        console.err.print("[display] the virtio-gpu did not take the framebuffer\n", .{}) catch {};
        return;
    }
    gpu.present();
    slot.* = fb;
    announce(fb);
}

/// Clears the framebuffer at `address` and draws the splash on it.
fn paint(address: usize, size: usize, mode: gop.Mode) Framebuffer {
    const surface: gop.Surface = .{ .pixels = @ptrFromInt(address), .mode = mode };
    surface.clear();
    const offset = if (image) |picture| splash.draw(surface, picture) else null;
    return .{ .address = address, .size = size, .surface = surface, .splash = offset };
}

fn announce(fb: Framebuffer) void {
    const mode = fb.surface.mode;
    console.out.print(
        "[display] {d}x{d} {s}, framebuffer at {x}\n",
        .{ mode.width, mode.height, mode.format.name(), fb.address },
    ) catch {};
    if (image) |picture| if (fb.splash == null) console.err.print(
        "[display] the splash of {d}x{d} is larger than the screen\n",
        .{ picture.width, picture.height },
    ) catch {};
}

/// The framebuffer of display `index`, in the order of `soc.displays`, then the virtio-gpu.
pub fn framebuffer(index: usize) ?Framebuffer {
    return framebuffers[index];
}

/// Where the splash is on the first display that shows it, for the ACPI BGRT.
pub fn shownSplash() ?splash.Offset {
    for (framebuffers) |slot| {
        if (slot) |fb| if (fb.splash) |offset| return offset;
    }
    return null;
}

/// The bytes of the BMP file of the splash.
pub fn splashFile() []const u8 {
    return if (count == 0) &.{} else @embedFile("boot_splash");
}

fn range(memory: ?soc.Framebuffer) ?placer.Range {
    const m = memory orelse return null;
    return .{ .base = m.base, .size = m.size };
}
