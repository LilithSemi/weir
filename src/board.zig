//! The board identity, from the zon file `-Dboard-info` names.

pub const BoardInfo = @import("smbios/board_info.zig").BoardInfo;

/// With no `-Dboard-info` file, every field has its default.
pub const info: BoardInfo = @import("board_info");
