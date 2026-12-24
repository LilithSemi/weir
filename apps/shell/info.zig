//! File information helpers of the shell commands.

const std = @import("std");
const File = std.os.uefi.protocol.File;

/// Room for the information of one file, with a name of 255 characters.
pub const buffer_size = 768;
pub const Buffer = [buffer_size]u8;

pub fn isDir(f: *File) !bool {
    var buf: Buffer align(8) = undefined;
    const i = try f.getInfo(.file, &buf);
    return i.attribute.directory;
}
