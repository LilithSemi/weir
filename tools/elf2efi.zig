//! Convert a riscv64 position-independent ELF into a PE32+ EFI application.
//!
//! Usage: elf2efi <in.elf> <out.efi>
//!
//! Zig cannot link a riscv64 PE, so the apps link as a static PIE and this tool
//! writes the PE. Each PT_LOAD segment becomes one section, moved up by one page
//! to make room for the PE headers. Each R_RISCV_RELATIVE and R_RISCV_64 becomes
//! an IMAGE_REL_BASED_DIR64 entry in .reloc. The image base is 0.

const std = @import("std");
const builtin = @import("builtin");
const coff = std.coff;
const elf = std.elf;
const Allocator = std.mem.Allocator;

comptime {
    // The PE structures go to the file in host byte order.
    if (builtin.cpu.arch.endian() != .little) @compileError("elf2efi needs a little-endian host");
}

const section_align = 0x1000;
const file_align = 0x200;
/// The PE headers use the first page, so every ELF address moves up by this.
const shift = section_align;
const max_segments = 16;
const max_image = 256 * 1024 * 1024;

const dos_size = 0x40;
const pe_offset = dos_size;
const headers_end_without_sections = pe_offset + 4 + @sizeOf(coff.Header) +
    @sizeOf(coff.OptionalHeader.@"PE32+") +
    coff.IMAGE_NUMBEROF_DIRECTORY_ENTRIES * @sizeOf(coff.ImageDataDirectory);

comptime {
    const max_headers = headers_end_without_sections + (max_segments + 1) * @sizeOf(coff.SectionHeader);
    if (std.mem.alignForward(usize, max_headers, file_align) > shift) {
        @compileError("the PE headers must fit in the page below the first section");
    }
}

pub const Error = error{
    NotElf,
    NotRiscv64,
    NotPie,
    BadElf,
    TooManySegments,
    UnsupportedRelocation,
    UndefinedSymbol,
    OutOfMemory,
};

/// Details of a refused input, for the message main prints.
pub const Diagnostic = struct {
    reloc_type: u32 = 0,
    symbol: []const u8 = "",
};

const Segment = struct {
    vaddr: u64,
    offset: u64,
    filesz: u64,
    memsz: u64,
    flags: elf.PF,
};

fn read(comptime T: type, bytes: []const u8, offset: u64) Error!T {
    const end = std.math.add(u64, offset, @sizeOf(T)) catch return error.BadElf;
    if (end > bytes.len) return error.BadElf;
    return std.mem.readInt(T, bytes[@intCast(offset)..][0..@sizeOf(T)], .little);
}

/// The bytes of a table of `count` entries of `size` bytes at file `offset`.
fn table(input: []const u8, offset: u64, count: u64, size: u64) Error![]const u8 {
    const len = std.math.mul(u64, count, size) catch return error.BadElf;
    const end = std.math.add(u64, offset, len) catch return error.BadElf;
    if (end > input.len) return error.BadElf;
    return input[@intCast(offset)..@intCast(end)];
}

fn segmentAt(segments: []const Segment, vaddr: u64, len: u64) ?Segment {
    for (segments) |s| {
        if (vaddr >= s.vaddr and vaddr - s.vaddr <= s.filesz and s.filesz - (vaddr - s.vaddr) >= len) return s;
    }
    return null;
}

/// The file bytes at `vaddr`, `len` long, from a PT_LOAD segment.
fn bytesAt(input: []const u8, segments: []const Segment, vaddr: u64, len: u64) Error![]const u8 {
    const s = segmentAt(segments, vaddr, len) orelse return error.BadElf;
    const start = s.offset + (vaddr - s.vaddr);
    return input[@intCast(start)..][0..@intCast(len)];
}

fn symbolName(input: []const u8, segments: []const Segment, strtab: u64, name: u32) []const u8 {
    if (strtab == 0) return "";
    const vaddr = std.math.add(u64, strtab, name) catch return "";
    const s = segmentAt(segments, vaddr, 1) orelse return "";
    const start: usize = @intCast(s.offset + (vaddr - s.vaddr));
    const end: usize = @intCast(s.offset + s.filesz);
    const tail = input[start..end];
    return tail[0 .. std.mem.findScalar(u8, tail, 0) orelse tail.len];
}

const Dynamic = struct {
    rela: u64 = 0,
    relasz: u64 = 0,
    jmprel: u64 = 0,
    pltrelsz: u64 = 0,
    symtab: u64 = 0,
    strtab: u64 = 0,
};

fn readDynamic(input: []const u8, offset: u64, size: u64) Error!Dynamic {
    var dynamic: Dynamic = .{};
    const count = size / @sizeOf(elf.Elf64_Dyn);
    const entries = try table(input, offset, count, @sizeOf(elf.Elf64_Dyn));
    var i: u64 = 0;
    while (i < count) : (i += 1) {
        const at = i * @sizeOf(elf.Elf64_Dyn);
        const tag = try read(i64, entries, at);
        const value = try read(u64, entries, at + 8);
        switch (tag) {
            elf.DT_NULL => break,
            elf.DT_RELA => dynamic.rela = value,
            elf.DT_RELASZ => dynamic.relasz = value,
            elf.DT_RELAENT => if (value != @sizeOf(elf.Elf64.Rela)) return error.BadElf,
            elf.DT_JMPREL => dynamic.jmprel = value,
            elf.DT_PLTRELSZ => dynamic.pltrelsz = value,
            elf.DT_PLTREL => if (value != elf.DT_RELA) return error.UnsupportedRelocation,
            elf.DT_SYMTAB => dynamic.symtab = value,
            elf.DT_SYMENT => if (value != @sizeOf(elf.Elf64.Sym)) return error.BadElf,
            elf.DT_STRTAB => dynamic.strtab = value,
            elf.DT_REL, elf.DT_RELR => return error.UnsupportedRelocation,
            else => {},
        }
    }
    return dynamic;
}

/// Refuse an undefined entry in any SHT_DYNSYM section. Index 0 is the null symbol.
fn checkDynsym(input: []const u8, segments: []const Segment, dynamic: Dynamic, diag: *Diagnostic) Error!void {
    const shoff = try read(u64, input, 0x28);
    const shentsize = try read(u16, input, 0x3a);
    const shnum = try read(u16, input, 0x3c);
    if (shnum == 0) return;
    if (shentsize != @sizeOf(elf.Elf64.Shdr)) return error.BadElf;
    const headers = try table(input, shoff, shnum, shentsize);
    var i: u64 = 0;
    while (i < shnum) : (i += 1) {
        const sh = i * shentsize;
        if (try read(u32, headers, sh + 4) != elf.SHT_DYNSYM) continue;
        const size = try read(u64, headers, sh + 0x20);
        const symbols = try table(input, try read(u64, headers, sh + 0x18), size / @sizeOf(elf.Elf64.Sym), @sizeOf(elf.Elf64.Sym));
        var at: u64 = @sizeOf(elf.Elf64.Sym);
        while (at < symbols.len) : (at += @sizeOf(elf.Elf64.Sym)) {
            if (try read(u16, symbols, at + 6) == elf.SHN_UNDEF) {
                diag.symbol = symbolName(input, segments, dynamic.strtab, try read(u32, symbols, at));
                return error.UndefinedSymbol;
            }
        }
    }
}

const Fixup = struct {
    /// The ELF address of the 8-byte slot.
    vaddr: u64,
    value: u64,
    /// False for a symbol with an absolute value. That slot gets no DIR64 entry.
    relocate: bool,
};

fn collectFixups(
    gpa: Allocator,
    input: []const u8,
    segments: []const Segment,
    dynamic: Dynamic,
    rela_addr: u64,
    size: u64,
    fixups: *std.ArrayList(Fixup),
    diag: *Diagnostic,
) Error!void {
    if (size == 0) return;
    if (size % @sizeOf(elf.Elf64.Rela) != 0) return error.BadElf;
    const rela = try bytesAt(input, segments, rela_addr, size);
    var at: u64 = 0;
    while (at < size) : (at += @sizeOf(elf.Elf64.Rela)) {
        const offset = try read(u64, rela, at);
        const info = try read(u64, rela, at + 8);
        const addend: u64 = @bitCast(try read(i64, rela, at + 16));
        const kind: u32 = @truncate(info);
        const sym: u32 = @truncate(info >> 32);
        if (segmentAt(segments, offset, 8) == null) return error.BadElf;
        switch (kind) {
            @backingInt(elf.R_RISCV.NONE) => {},
            @backingInt(elf.R_RISCV.RELATIVE) => try fixups.append(gpa, .{
                .vaddr = offset,
                .value = addend +% shift,
                .relocate = true,
            }),
            @backingInt(elf.R_RISCV.@"64") => {
                if (sym == 0 or dynamic.symtab == 0) return error.UndefinedSymbol;
                const at_sym = std.math.add(u64, dynamic.symtab, @as(u64, sym) * @sizeOf(elf.Elf64.Sym)) catch return error.BadElf;
                const entry = try bytesAt(input, segments, at_sym, @sizeOf(elf.Elf64.Sym));
                const shndx = try read(u16, entry, 6);
                const value = try read(u64, entry, 8);
                if (shndx == elf.SHN_UNDEF) {
                    diag.symbol = symbolName(input, segments, dynamic.strtab, try read(u32, entry, 0));
                    return error.UndefinedSymbol;
                }
                const absolute = shndx == elf.SHN_ABS;
                try fixups.append(gpa, .{
                    .vaddr = offset,
                    .value = value +% addend +% (if (absolute) @as(u64, 0) else shift),
                    .relocate = !absolute,
                });
            },
            else => {
                diag.reloc_type = kind;
                return error.UnsupportedRelocation;
            },
        }
    }
}

/// Build the .reloc data from sorted RVAs: one block per 4 KiB page, 2-byte
/// entries, and an ABSOLUTE entry to pad an odd block to 4 bytes.
fn buildRelocs(gpa: Allocator, rvas: []const u32) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < rvas.len) {
        const page = rvas[i] & ~@as(u32, section_align - 1);
        var end = i;
        while (end < rvas.len and rvas[end] & ~@as(u32, section_align - 1) == page) end += 1;
        const count = end - i;
        const padded = std.mem.alignForward(usize, count, 2);
        const block: coff.BaseRelocationDirectoryEntry = .{
            .page_rva = page,
            .block_size = @intCast(@sizeOf(coff.BaseRelocationDirectoryEntry) + padded * 2),
        };
        try out.appendSlice(gpa, std.mem.asBytes(&block));
        for (rvas[i..end]) |rva| {
            const entry: coff.BaseRelocation = .{ .offset = @truncate(rva), .type = .DIR64 };
            try out.appendSlice(gpa, std.mem.asBytes(&entry));
        }
        if (padded != count) try out.appendSlice(gpa, &.{ 0, 0 });
        i = end;
    }
    return out.toOwnedSlice(gpa);
}

const Section = struct {
    name: []const u8,
    rva: u32,
    virtual_size: u32,
    raw: []const u8,
    flags: coff.SectionHeader.Flags,
};

/// Convert `input` and return the PE file. The caller frees it with `gpa`.
pub fn convert(gpa: Allocator, input: []const u8, diag: *Diagnostic) Error![]u8 {
    if (input.len < @sizeOf(elf.Elf64.Ehdr) or !std.mem.eql(u8, input[0..4], elf.MAGIC)) return error.NotElf;
    if (input[elf.EI.CLASS] != elf.ELFCLASS64 or input[elf.EI.DATA] != elf.ELFDATA2LSB) return error.NotElf;
    if (try read(u16, input, 0x12) != @backingInt(elf.EM.RISCV)) return error.NotRiscv64;
    if (try read(u16, input, 0x10) != @backingInt(elf.ET.DYN)) return error.NotPie;
    const entry = try read(u64, input, 0x18);
    const phoff = try read(u64, input, 0x20);
    const phentsize = try read(u16, input, 0x36);
    const phnum = try read(u16, input, 0x38);
    if (phentsize != @sizeOf(elf.Elf64.Phdr)) return error.BadElf;
    const headers = try table(input, phoff, phnum, phentsize);

    var segments_buf: [max_segments]Segment = undefined;
    var segment_count: usize = 0;
    var dynamic: Dynamic = .{};
    var i: u64 = 0;
    while (i < phnum) : (i += 1) {
        const ph = i * phentsize;
        const kind = try read(u32, headers, ph);
        const offset = try read(u64, headers, ph + 0x08);
        const filesz = try read(u64, headers, ph + 0x20);
        if (kind == @backingInt(elf.PT.LOAD)) {
            if (segment_count == max_segments) return error.TooManySegments;
            const s: Segment = .{
                .vaddr = try read(u64, headers, ph + 0x10),
                .offset = offset,
                .filesz = filesz,
                .memsz = try read(u64, headers, ph + 0x28),
                .flags = @bitCast(try read(u32, headers, ph + 4)),
            };
            const file_end = std.math.add(u64, offset, filesz) catch return error.BadElf;
            const mem_end = std.math.add(u64, s.vaddr, s.memsz) catch return error.BadElf;
            if (file_end > input.len or filesz > s.memsz or mem_end > max_image) return error.BadElf;
            if (segment_count > 0) {
                const prev = segments_buf[segment_count - 1];
                const prev_end = std.mem.alignForward(u64, prev.vaddr + prev.memsz, section_align);
                if (std.mem.alignBackward(u64, s.vaddr, section_align) < prev_end) return error.BadElf;
            }
            segments_buf[segment_count] = s;
            segment_count += 1;
        }
    }
    const segments = segments_buf[0..segment_count];
    if (segments.len == 0) return error.BadElf;

    i = 0;
    while (i < phnum) : (i += 1) {
        const ph = i * phentsize;
        if (try read(u32, headers, ph) != @backingInt(elf.PT.DYNAMIC)) continue;
        dynamic = try readDynamic(input, try read(u64, headers, ph + 0x08), try read(u64, headers, ph + 0x20));
    }

    const entry_segment = segmentAt(segments, entry, 1) orelse return error.BadElf;
    if (!entry_segment.flags.X) return error.BadElf;

    try checkDynsym(input, segments, dynamic, diag);

    var fixups: std.ArrayList(Fixup) = .empty;
    defer fixups.deinit(gpa);
    try collectFixups(gpa, input, segments, dynamic, dynamic.rela, dynamic.relasz, &fixups, diag);
    try collectFixups(gpa, input, segments, dynamic, dynamic.jmprel, dynamic.pltrelsz, &fixups, diag);

    // The loaded image as the PE sees it, with every fixup applied.
    const last = segments[segments.len - 1];
    const image_end: usize = @intCast(std.mem.alignForward(u64, last.vaddr + last.memsz, section_align) + shift);
    const image = try gpa.alloc(u8, image_end);
    defer gpa.free(image);
    @memset(image, 0);
    for (segments) |s| {
        const at: usize = @intCast(s.vaddr + shift);
        @memcpy(image[at..][0..@intCast(s.filesz)], input[@intCast(s.offset)..][0..@intCast(s.filesz)]);
    }

    var rvas: std.ArrayList(u32) = .empty;
    defer rvas.deinit(gpa);
    for (fixups.items) |f| {
        const rva: u32 = @intCast(f.vaddr + shift);
        std.mem.writeInt(u64, image[rva..][0..8], f.value, .little);
        if (f.relocate) try rvas.append(gpa, rva);
    }
    std.mem.sort(u32, rvas.items, {}, std.sort.asc(u32));
    const relocs = try buildRelocs(gpa, rvas.items);
    defer gpa.free(relocs);

    var sections_buf: [max_segments + 1]Section = undefined;
    var section_count: usize = 0;
    for (segments) |s| {
        const start = std.mem.alignBackward(u64, s.vaddr, section_align);
        const lead = s.vaddr - start;
        const rva: u32 = @intCast(start + shift);
        const raw_size = if (s.filesz == 0) 0 else std.mem.alignForward(u64, lead + s.filesz, file_align);
        sections_buf[section_count] = .{
            .name = if (s.flags.X) ".text" else if (s.flags.W) ".data" else ".rdata",
            .rva = rva,
            .virtual_size = @intCast(lead + s.memsz),
            .raw = image[rva..][0..@intCast(raw_size)],
            .flags = .{
                .CNT_CODE = s.flags.X,
                .CNT_INITIALIZED_DATA = !s.flags.X,
                .MEM_EXECUTE = s.flags.X,
                .MEM_READ = true,
                .MEM_WRITE = s.flags.W,
            },
        };
        section_count += 1;
    }
    var reloc_dir: coff.ImageDataDirectory = .{ .virtual_address = 0, .size = 0 };
    if (relocs.len != 0) {
        reloc_dir = .{ .virtual_address = @intCast(image_end), .size = @intCast(relocs.len) };
        sections_buf[section_count] = .{
            .name = ".reloc",
            .rva = @intCast(image_end),
            .virtual_size = @intCast(relocs.len),
            .raw = relocs,
            .flags = .{ .CNT_INITIALIZED_DATA = true, .MEM_DISCARDABLE = true, .MEM_READ = true },
        };
        section_count += 1;
    }
    const sections = sections_buf[0..section_count];

    const headers_size = std.mem.alignForward(usize, headers_end_without_sections + sections.len * @sizeOf(coff.SectionHeader), file_align);
    std.debug.assert(headers_size <= shift);
    var file_size = headers_size;
    var size_of_code: u32 = 0;
    var size_of_data: u32 = 0;
    var size_of_bss: u32 = 0;
    var base_of_code: u32 = 0;
    for (sections) |s| {
        const padded = std.mem.alignForward(usize, s.raw.len, file_align);
        file_size += padded;
        if (s.flags.CNT_CODE) {
            size_of_code += @intCast(padded);
            if (base_of_code == 0) base_of_code = s.rva;
        } else {
            size_of_data += @intCast(padded);
        }
        if (s.virtual_size > s.raw.len) size_of_bss += @intCast(s.virtual_size - s.raw.len);
    }
    const final = sections[sections.len - 1];
    const size_of_image = std.mem.alignForward(u32, final.rva + final.virtual_size, section_align);

    const out = try gpa.alloc(u8, file_size);
    errdefer gpa.free(out);
    @memset(out, 0);
    out[0] = 'M';
    out[1] = 'Z';
    std.mem.writeInt(u32, out[coff.pe_pointer_offset..][0..4], pe_offset, .little);
    var w: usize = pe_offset;
    @memcpy(out[w..][0..4], coff.pe_signature);
    w += 4;

    const header: coff.Header = .{
        .machine = .RISCV64,
        .number_of_sections = @intCast(sections.len),
        .time_date_stamp = 0,
        .pointer_to_symbol_table = 0,
        .number_of_symbols = 0,
        .size_of_optional_header = @sizeOf(coff.OptionalHeader.@"PE32+") +
            coff.IMAGE_NUMBEROF_DIRECTORY_ENTRIES * @sizeOf(coff.ImageDataDirectory),
        .flags = .{ .EXECUTABLE_IMAGE = true, .LARGE_ADDRESS_AWARE = true, .DEBUG_STRIPPED = true },
    };
    @memcpy(out[w..][0..@sizeOf(coff.Header)], std.mem.asBytes(&header));
    w += @sizeOf(coff.Header);

    const optional: coff.OptionalHeader.@"PE32+" = .{
        .standard = .{
            .magic = .@"PE32+",
            .major_linker_version = 0,
            .minor_linker_version = 0,
            .size_of_code = size_of_code,
            .size_of_initialized_data = size_of_data,
            .size_of_uninitialized_data = size_of_bss,
            .address_of_entry_point = @intCast(entry + shift),
            .base_of_code = base_of_code,
        },
        .image_base = 0,
        .section_alignment = section_align,
        .file_alignment = file_align,
        .major_operating_system_version = 0,
        .minor_operating_system_version = 0,
        .major_image_version = 0,
        .minor_image_version = 0,
        .major_subsystem_version = 0,
        .minor_subsystem_version = 0,
        .win32_version_value = 0,
        .size_of_image = size_of_image,
        .size_of_headers = @intCast(headers_size),
        .checksum = 0,
        .subsystem = .EFI_APPLICATION,
        .dll_flags = .{ .DYNAMIC_BASE = true },
        .size_of_stack_reserve = 0,
        .size_of_stack_commit = 0,
        .size_of_heap_reserve = 0,
        .size_of_heap_commit = 0,
        .loader_flags = 0,
        .number_of_rva_and_sizes = coff.IMAGE_NUMBEROF_DIRECTORY_ENTRIES,
    };
    @memcpy(out[w..][0..@sizeOf(@TypeOf(optional))], std.mem.asBytes(&optional));
    w += @sizeOf(@TypeOf(optional));

    var directories: [coff.IMAGE_NUMBEROF_DIRECTORY_ENTRIES]coff.ImageDataDirectory = @splat(.{ .virtual_address = 0, .size = 0 });
    directories[@backingInt(coff.IMAGE.DIRECTORY_ENTRY.BASERELOC)] = reloc_dir;
    @memcpy(out[w..][0..@sizeOf(@TypeOf(directories))], std.mem.asBytes(&directories));
    w += @sizeOf(@TypeOf(directories));

    var raw_at: usize = headers_size;
    for (sections) |s| {
        var name: [8]u8 = @splat(0);
        @memcpy(name[0..s.name.len], s.name);
        const section: coff.SectionHeader = .{
            .name = name,
            .virtual_size = s.virtual_size,
            .virtual_address = s.rva,
            .size_of_raw_data = @intCast(std.mem.alignForward(usize, s.raw.len, file_align)),
            .pointer_to_raw_data = if (s.raw.len == 0) 0 else @intCast(raw_at),
            .pointer_to_relocations = 0,
            .pointer_to_linenumbers = 0,
            .number_of_relocations = 0,
            .number_of_linenumbers = 0,
            .flags = s.flags,
        };
        @memcpy(out[w..][0..@sizeOf(coff.SectionHeader)], std.mem.asBytes(&section));
        w += @sizeOf(coff.SectionHeader);
        @memcpy(out[raw_at..][0..s.raw.len], s.raw);
        raw_at += std.mem.alignForward(usize, s.raw.len, file_align);
    }
    std.debug.assert(raw_at == file_size);
    return out;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    var args = try init.minimal.args.iterateAllocator(gpa);
    defer args.deinit();
    _ = args.skip(); // zippy:ignore discarded_error -- the tool ignores the program name arg
    const in_path = args.next() orelse return error.Usage;
    const out_path = args.next() orelse return error.Usage;

    const input = try std.Io.Dir.cwd().readFileAlloc(io, in_path, gpa, .unlimited);
    defer gpa.free(input);

    var diag: Diagnostic = .{};
    const output = convert(gpa, input, &diag) catch |err| {
        switch (err) {
            error.UnsupportedRelocation => std.debug.print("elf2efi: {s}: unsupported dynamic relocation type {d}\n", .{ in_path, diag.reloc_type }),
            error.UndefinedSymbol => std.debug.print("elf2efi: {s}: undefined symbol '{s}'\n", .{ in_path, diag.symbol }),
            else => std.debug.print("elf2efi: {s}: {s}\n", .{ in_path, @errorName(err) }),
        }
        std.process.exit(1);
    };
    defer gpa.free(output);

    const out = try std.Io.Dir.cwd().createFile(io, out_path, .{});
    defer out.close(io);
    try out.writePositionalAll(io, output, 0);
}

const testing = std.testing;

/// A synthetic PIE: a code segment at 0, a data segment at 0x1100 with the
/// dynamic table, the relocations and a symbol table, and bss up to 0x3100.
fn testElf(extra_rela: ?[3]u64) [0x1100]u8 {
    var b: [0x1100]u8 = @splat(0);
    const put = struct {
        fn f(buf: []u8, comptime T: type, at: usize, v: T) void {
            std.mem.writeInt(T, buf[at..][0..@sizeOf(T)], v, .little);
        }
    }.f;
    @memcpy(b[0..4], elf.MAGIC);
    b[elf.EI.CLASS] = elf.ELFCLASS64;
    b[elf.EI.DATA] = elf.ELFDATA2LSB;
    b[elf.EI.VERSION] = 1;
    put(&b, u16, 0x10, @backingInt(elf.ET.DYN));
    put(&b, u16, 0x12, @backingInt(elf.EM.RISCV));
    put(&b, u64, 0x18, 0xf0);
    put(&b, u64, 0x20, 0x40);
    put(&b, u16, 0x36, @sizeOf(elf.Elf64.Phdr));
    put(&b, u16, 0x38, 3);

    const phdrs = [_][7]u64{
        .{ @backingInt(elf.PT.LOAD), 0x5, 0x0, 0x0, 0x100, 0x100, 0x1000 },
        .{ @backingInt(elf.PT.LOAD), 0x6, 0x100, 0x1100, 0x1000, 0x2000, 0x1000 },
        .{ @backingInt(elf.PT.DYNAMIC), 0x6, 0x200, 0x1200, 0x60, 0x60, 8 },
    };
    for (phdrs, 0..) |p, n| {
        const at = 0x40 + n * @sizeOf(elf.Elf64.Phdr);
        put(&b, u32, at, @intCast(p[0]));
        put(&b, u32, at + 4, @intCast(p[1]));
        put(&b, u64, at + 0x08, p[2]);
        put(&b, u64, at + 0x10, p[3]);
        put(&b, u64, at + 0x18, p[3]);
        put(&b, u64, at + 0x20, p[4]);
        put(&b, u64, at + 0x28, p[5]);
        put(&b, u64, at + 0x30, p[6]);
    }

    const rela_count: u64 = if (extra_rela == null) 3 else 4;
    const dyn = [_][2]u64{
        .{ elf.DT_RELA, 0x1300 },
        .{ elf.DT_RELASZ, rela_count * 24 },
        .{ elf.DT_RELAENT, 24 },
        .{ elf.DT_SYMTAB, 0x1400 },
        .{ elf.DT_SYMENT, 24 },
        .{ elf.DT_NULL, 0 },
    };
    for (dyn, 0..) |d, n| {
        put(&b, u64, 0x200 + n * 16, d[0]);
        put(&b, u64, 0x200 + n * 16 + 8, d[1]);
    }

    const rela = [_][3]u64{
        .{ 0x1100, @backingInt(elf.R_RISCV.RELATIVE), 0xf0 },
        .{ 0x2008, @backingInt(elf.R_RISCV.RELATIVE), 0x1500 },
        .{ 0x2010, (1 << 32) | @as(u64, @backingInt(elf.R_RISCV.@"64")), 8 },
        extra_rela orelse .{ 0, 0, 0 },
    };
    for (rela[0..@intCast(rela_count)], 0..) |r, n| {
        put(&b, u64, 0x300 + n * 24, r[0]);
        put(&b, u64, 0x300 + n * 24 + 8, r[1]);
        put(&b, u64, 0x300 + n * 24 + 16, r[2]);
    }

    // Symbol 1 is defined at 0x1500. Symbol 2 is undefined.
    put(&b, u16, 0x400 + 24 + 6, 2);
    put(&b, u64, 0x400 + 24 + 8, 0x1500);
    return b;
}

fn readAt(comptime T: type, bytes: []const u8, at: usize) T {
    return std.mem.readInt(T, bytes[at..][0..@sizeOf(T)], .little);
}

test "the PE header has the riscv64 EFI application fields" {
    const input = testElf(null);
    var diag: Diagnostic = .{};
    const pe = try convert(testing.allocator, &input, &diag);
    defer testing.allocator.free(pe);

    var parsed = try coff.Coff.init(pe, false);
    try testing.expect(parsed.is_image);
    try testing.expectEqual(coff.IMAGE.FILE.MACHINE.RISCV64, parsed.getHeader().machine);
    try testing.expectEqual(@as(u16, 0x5064), readAt(u16, pe, pe_offset + 4));
    const opt = parsed.getOptionalHeader64();
    try testing.expectEqual(@as(u16, coff.IMAGE_NT_OPTIONAL_HDR64_MAGIC), @backingInt(opt.standard.magic));
    try testing.expectEqual(coff.Subsystem.EFI_APPLICATION, opt.subsystem);
    try testing.expectEqual(@as(u32, 0x10f0), opt.standard.address_of_entry_point);
    try testing.expectEqual(@as(u64, 0), opt.image_base);
    try testing.expectEqual(@as(u32, 0x1000), opt.section_alignment);
    try testing.expectEqual(@as(u32, 0x200), opt.file_alignment);
    try testing.expectEqual(@as(u32, 0x200), opt.size_of_headers);
    try testing.expectEqual(@as(u32, 0x6000), opt.size_of_image);

    const sections = parsed.getSectionHeaders();
    try testing.expectEqual(@as(usize, 3), sections.len);
    try testing.expectEqualStrings(".text", sections[0].getName().?);
    try testing.expectEqual(@as(u32, 0x1000), sections[0].virtual_address);
    try testing.expectEqualStrings(".data", sections[1].getName().?);
    try testing.expectEqual(@as(u32, 0x2000), sections[1].virtual_address);
    // The data segment starts 0x100 into its page and ends in 0x2000 bytes of bss.
    try testing.expectEqual(@as(u32, 0x2100), sections[1].virtual_size);
    try testing.expectEqual(@as(u32, 0x1200), sections[1].size_of_raw_data);
    try testing.expectEqualStrings(".reloc", sections[2].getName().?);
    try testing.expectEqual(@as(u32, 0x5000), sections[2].virtual_address);
}

test "the relocation blocks cover one page each and pad an odd block to 4 bytes" {
    const input = testElf(null);
    var diag: Diagnostic = .{};
    const pe = try convert(testing.allocator, &input, &diag);
    defer testing.allocator.free(pe);

    var parsed = try coff.Coff.init(pe, false);
    const dir = parsed.getDataDirectories()[@backingInt(coff.IMAGE.DIRECTORY_ENTRY.BASERELOC)];
    try testing.expectEqual(@as(u32, 0x5000), dir.virtual_address);
    try testing.expectEqual(@as(u32, 24), dir.size);

    const reloc = parsed.getSectionHeaders()[2];
    const r = pe[reloc.pointer_to_raw_data..][0..24];
    try testing.expectEqual(@as(u32, 0x2000), readAt(u32, r, 0));
    try testing.expectEqual(@as(u32, 12), readAt(u32, r, 4));
    try testing.expectEqual(@as(u16, 0xa100), readAt(u16, r, 8));
    try testing.expectEqual(@as(u16, 0x0000), readAt(u16, r, 10));
    try testing.expectEqual(@as(u32, 0x3000), readAt(u32, r, 12));
    try testing.expectEqual(@as(u32, 12), readAt(u32, r, 16));
    try testing.expectEqual(@as(u16, 0xa008), readAt(u16, r, 20));
    try testing.expectEqual(@as(u16, 0xa010), readAt(u16, r, 22));
}

test "each relocated slot holds its target address in the image" {
    const input = testElf(null);
    var diag: Diagnostic = .{};
    const pe = try convert(testing.allocator, &input, &diag);
    defer testing.allocator.free(pe);

    var parsed = try coff.Coff.init(pe, false);
    const data = parsed.getSectionHeaders()[1];
    const raw = pe[data.pointer_to_raw_data..][0..data.size_of_raw_data];
    try testing.expectEqual(@as(u64, 0x10f0), readAt(u64, raw, 0x100));
    try testing.expectEqual(@as(u64, 0x2500), readAt(u64, raw, 0x1008));
    try testing.expectEqual(@as(u64, 0x2508), readAt(u64, raw, 0x1010));
}

test "a jump slot relocation is refused with its type" {
    const input = testElf(.{ 0x2018, @backingInt(elf.R_RISCV.JUMP_SLOT), 0 });
    var diag: Diagnostic = .{};
    try testing.expectError(error.UnsupportedRelocation, convert(testing.allocator, &input, &diag));
    try testing.expectEqual(@as(u32, @backingInt(elf.R_RISCV.JUMP_SLOT)), diag.reloc_type);
}

test "an R_RISCV_64 against an undefined symbol is refused" {
    const input = testElf(.{ 0x2018, (2 << 32) | @as(u64, @backingInt(elf.R_RISCV.@"64")), 0 });
    var diag: Diagnostic = .{};
    try testing.expectError(error.UndefinedSymbol, convert(testing.allocator, &input, &diag));
}

test "an executable that is not position independent is refused" {
    var input = testElf(null);
    std.mem.writeInt(u16, input[0x10..0x12], @backingInt(elf.ET.EXEC), .little);
    var diag: Diagnostic = .{};
    try testing.expectError(error.NotPie, convert(testing.allocator, &input, &diag));
}
