//! Firmware memory layout, derived from `ram_base` and the RAM size.
//!
//! ram_base and the RAM size come from the SoC tree's /memory node at comptime.
//! See soc.zig. layout.zig turns the size into offsets. The linker script
//! generator reads the same tree and uses the same layout.zig, so the link
//! checks and the firmware agree.

const std = @import("std");
const soc = @import("soc");
const layout = @import("layout.zig");
const boot_handoff = @import("boot_handoff.zig");

comptime {
    if (soc.ram_size < layout.min_ram)
        @compileError("Weir needs at least 16 MiB of RAM. The /memory node of the device tree gives less.");
}

comptime {
    for (soc.reserved) |r| {
        const soc_end = soc.ram_base + soc.ram_size;
        if (r.size == 0 or r.base + r.size <= soc.ram_base or r.base >= soc_end) continue;
        const start = @max(r.base, soc.ram_base) - soc.ram_base;
        const end = @min(r.base + r.size, soc_end) - soc.ram_base;
        if (layout.clash(plan(), start, end)) |part| @compileError(std.fmt.comptimePrint(
            "the /reserved-memory range at 0x{x} overlaps the {t} part of the Weir memory layout",
            .{ r.base, part },
        ));
    }
}

fn plan() layout.Layout {
    return layout.compute(soc.ram_size, soc.hart_count);
}

/// Start of the RAM the firmware is linked into and runs from.
pub const ram_base: usize = soc.ram_base;
/// True for RAM under 128 MiB. See layout.zig.
pub const small_layout = plan().page_pool == null;

/// End of the reserved firmware window. The firmware stays in M-mode after the
/// OS starts, so the OS must not use this memory.
pub const fw_reserved_end: usize = ram_base + plan().fw_window;
/// PE/COFF load base of the first image.
pub const load_base: usize = ram_base + plan().load_base;
/// The first image must end at or below this address.
pub const load_limit: usize = ram_base + plan().loadLimit();
/// Linked ACPI tables, reclaimable by the OS.
pub const acpi_pool_base: usize = ram_base + plan().acpi_pool;
pub const acpi_pool_size: usize = plan().acpi_pool_size;
/// Start of the EFI page pool. Null when the pool starts after the loaded
/// first image. See uefi.prepare.
pub const page_pool_base: ?usize = if (plan().page_pool) |off| ram_base + off else null;
/// Boot manager file staging buffer.
pub const kernel_read_base: usize = ram_base + plan().staging;
pub const kernel_read_size: usize = plan().staging_size;
/// Staging buffer for `\EFI\BOOT\initrd`. A size of 0 disables it.
pub const initrd_base: usize = ram_base + plan().initrd;
pub const initrd_size: usize = plan().initrd_size;
/// Number of 1 MiB S-mode payload stacks.
pub const payload_stack_count: usize = plan().payload_stacks;
/// Number of M-mode stacks. The reset and trap code select one by hart ID.
pub const boot_stack_count: usize = layout.bootStacks(soc.ram_size, soc.hart_id_limit);

/// End of RAM from the SoC tree's /memory size.
pub const ram_end_default = ram_base + soc.ram_size;
/// The end of the RAM that the boot can use. The framebuffers of the displays
/// are above it.
pub var usable_end: usize = ram_end_default;
/// End of RAM. The FSBL can find less RAM than the tree gives. See useFsblSize.
pub var ram_end: usize = ram_end_default;

/// Takes the RAM size that the FSBL found when it is less than the tree size.
/// Call it before anything takes memory from the top of RAM. Gives the size it
/// took, or null when the tree size stays.
pub fn useFsblSize() ?usize {
    const found = boot_handoff.fsblRamSize(ram_base, soc.ram_size, soc.hart_count) orelse return null;
    if (found >= soc.ram_size or found < layout.minSize(soc.ram_size)) return null;
    const size: usize = @intCast(found);
    ram_end = ram_base + size;
    usable_end = @min(usable_end, ram_end);
    return size;
}

/// The region for device DMA structs, outside the image.
pub const dma_base: usize = ram_base + plan().dma;
pub const dma_size: usize = layout.dma_size;
