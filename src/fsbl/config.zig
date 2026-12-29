//! FSBL configuration. Hardware addresses come from the `soc` module at
//! comptime. The flash layout (where the main image sits) comes from the
//! `river-firmware` device-tree partition. One source targets different SoC
//! families via -Ddtb with no build flags.

const soc = @import("soc");

/// UART base for early FSBL logging (no DTB parsed at runtime yet at this stage).
pub const uart_base: usize = soc.uart_base;

/// Access to the UART by register number.
pub const uart_mmio = soc.uartMmio();

/// The shift from a UART register number to its byte offset.
pub const uart_reg_shift = soc.uart_reg_shift;

/// The bytes in one access to a UART register: 1 or 4.
pub const uart_io_width = soc.uart_io_width;

/// Baud divisor for 115200. The Harbor UART sends nothing while the divisor is
/// 0, so the FSBL must program it before its first print.
pub const uart_divisor: u16 = soc.uartDivisor(115200) orelse
    @compileError("the UART clock is too low for 115200 baud");

/// Where the main Weir image runs from once DRAM is up (its link base).
pub const dram_base: usize = soc.ram_base;

/// Usable DRAM size from the device tree. It excludes the training window at
/// the top of the array, so memtest stops below `dram_base + dram_size`.
pub const dram_size: usize = soc.ram_size;

/// The memory of the display, which shows it from reset.
pub const framebuffer = soc.framebuffer;

/// The hart count from the device tree. It selects the handoff page.
pub const hart_count: usize = soc.hart_count;

/// Every hart id in the tree. The FSBL starts all but hart 0 in main Weir.
pub const harts: []const u64 = soc.harts;

/// The compatible ids of the memory controller. ddr.zig gets the memory type
/// from them.
pub const sdram_ids: []const []const u8 = soc.sdram_ids;

/// The DDR3 training window. Null when the controller has none.
pub const ddr3_training = soc.ddr3_training;

/// The spd_info block of the DDR3 controller. Null when the build reads no SPD.
pub const spd_info_base = soc.spd_info_base;

/// The status words of the DDR3 controller. Null when the build has none.
pub const ddr3_status = soc.ddr3_status;

/// The `river,ctrl-proto` device. Null when the build has none.
pub const rcp_base = soc.rcp_base;

/// The Albion enclave of the host. Null when the tree has none.
pub const albion = soc.albion;

/// The CLINT timer gives the FSBL its time base.
pub const clint_base: usize = soc.clint_base;
pub const timebase_hz: u64 = soc.timebase_hz;

/// The FSBL keeps its state in on-chip SRAM, not DRAM.
pub const sram_present = soc.sram_present;

comptime {
    if (albion != null and !sram_present)
        @compileError("an Albion tree needs an mmio-sram node for the boot loader state");
}

/// Memory-mapped (XIP) base of the SPI flash holding the main image.
pub const flash_base: usize = soc.flash_base;

/// Whether this SoC has a TPM the FSBL should measure into, and its base.
pub const tpm_present: bool = soc.tpm_present;
pub const tpm_base: usize = soc.tpm_base;

/// Offset + max size of the main Weir image within flash, from the
/// `river-firmware` device-tree partition. tools/fdt_ld.zig lowers the
/// partition's reg into these absolute linker symbols, so the symbol VALUE is
/// the offset/size and it is read via the symbol's address (same trick as
/// _data_lma in start.zig). No build flag.
extern const _fsbl_main_offset: u8;
extern const _fsbl_main_max: u8;

pub inline fn mainOffset() usize {
    return @intFromPtr(&_fsbl_main_offset);
}

pub inline fn mainMax() usize {
    return @intFromPtr(&_fsbl_main_max);
}
