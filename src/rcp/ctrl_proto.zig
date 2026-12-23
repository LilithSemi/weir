//! The `river,ctrl-proto` device: a byte FIFO pair that the host reaches over a
//! JTAG chain, and a status page that the host reads with `riverctl info`.
//! After a reset the FIFOs stay in reset until the host clocks TCK, so a
//! writer must read the free count before each push.

pub const compatible = "river,ctrl-proto";

pub const Stage = enum(u32) { offline = 0, maskrom = 1, fsbl = 2, past_fsbl = 3 };

/// The bytes that each FIFO holds.
pub const fifo_depth = 512;

/// The status page and the build constants, as the registers give them.
pub const Status = struct {
    stage: u32,
    mem_size: u64,
    mode: u32,
    soc_name: [32]u8,
    /// [7:0] core type, [15:8] hart count.
    core: u32,
    transports: u32,
};

pub const Device = struct {
    base: usize,

    const magic: u32 = 0x31504352;

    const reg_magic = 0x000;
    const reg_rxdata = 0x010;
    const reg_txdata = 0x014;
    const reg_levels = 0x018;
    const reg_stage = 0x100;
    const reg_memsize_lo = 0x104;
    const reg_memsize_hi = 0x108;
    const reg_mode = 0x10c;
    const reg_soc_name = 0x200;
    const reg_core = 0x220;
    const reg_transports = 0x224;

    const rx_valid: u32 = 1 << 8;
    const mode_request: u32 = 1 << 0;

    fn read(self: Device, offset: usize) u32 {
        return @as(*volatile u32, @ptrFromInt(self.base + offset)).*;
    }

    fn write(self: Device, offset: usize, value: u32) void {
        @as(*volatile u32, @ptrFromInt(self.base + offset)).* = value;
    }

    /// False when the address has no device, for example with an older bitstream.
    pub fn present(self: Device) bool {
        return self.read(reg_magic) == magic;
    }

    pub fn setStage(self: Device, stage: Stage) void {
        self.write(reg_stage, @backingInt(stage));
    }

    pub fn setMemSize(self: Device, bytes: u64) void {
        self.write(reg_memsize_lo, @truncate(bytes));
        self.write(reg_memsize_hi, @truncate(bytes >> 32));
    }

    /// The host asks for the RCP loop in place of the boot manager.
    pub fn modeRequested(self: Device) bool {
        return self.read(reg_mode) & mode_request != 0;
    }

    pub fn clearMode(self: Device) void {
        self.write(reg_mode, 0);
    }

    /// Pops one byte from the host. Null when the FIFO is empty.
    pub fn rxByte(self: Device) ?u8 {
        const value = self.read(reg_rxdata);
        if (value & rx_valid == 0) return null;
        return @truncate(value);
    }

    pub fn txFree(self: Device) u32 {
        return (self.read(reg_levels) >> 16) & 0x3ff;
    }

    /// The device drops the byte when the FIFO is full.
    pub fn txByte(self: Device, byte: u8) void {
        self.write(reg_txdata, byte);
    }

    pub fn status(self: Device) Status {
        var name: [32]u8 = undefined;
        for (0..name.len / 4) |i| {
            const word = self.read(reg_soc_name + i * 4);
            name[i * 4 ..][0..4].* = @bitCast(word);
        }
        return .{
            .stage = self.read(reg_stage),
            .mem_size = @as(u64, self.read(reg_memsize_hi)) << 32 | self.read(reg_memsize_lo),
            .mode = self.read(reg_mode),
            .soc_name = name,
            .core = self.read(reg_core),
            .transports = self.read(reg_transports),
        };
    }
};
