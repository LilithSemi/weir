//! The uSWID blob of this build. The linker puts it at offset 0x100 of the
//! image, where fwupd reads the installed version from the flash.

const std = @import("std");
const soc = @import("soc");
const config = @import("config.zig");
const board = @import("board.zig");
const table = @import("smbios/table.zig");
const blob = @import("uswid/blob.zig");

const version = config.version;

const build_text = std.fmt.comptimePrint("{d}.{d}.{d}", .{ version.major, version.minor, version.patch }) ++
    (if (version.pre) |pre| "-" ++ pre else "") ++
    (if (version.build) |b| "+" ++ b else "");

const product = table.productName(board.info, soc.model);

/// The tag ID text that the blob holds.
pub const tag_id: [36]u8 = blob.tagId(product);

const bytes = blob.build(.{
    .product = product,
    .major = version.major,
    .minor = version.minor,
    .patch = version.patch,
    .build = build_text,
});

export const weir_uswid: [bytes.len]u8 linksection(".uswid") = bytes[0..bytes.len].*;
