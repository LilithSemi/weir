//! MADT ("APIC") body construction for a RISC-V platform with a PLIC or an AIA.
//!
//! The body follows the 36-byte SDT header. It starts with an 8-byte fixed part
//! and continues with a list of interrupt controller structures, each one a
//! type/length record. Weir emits one RINTC per hart and then one PLIC structure,
//! or one IMSIC and one APLIC structure.
//! All four layouts are from ACPI 6.6: "RISC-V Interrupt Controller (RINTC)
//! Structure" (type 0x18), "RISC-V Incoming MSI Controller (IMSIC) Structure"
//! (type 0x19), "RISC-V Advanced Platform-Level Interrupt Controller (APLIC)
//! Structure" (type 0x1A), and "RISC-V Platform-Level Interrupt Controller
//! (PLIC) Structure" (type 0x1B).
//!
//! On the ACPI path an OS gets the GSI base, source count and register window
//! of the PLIC or the APLIC from this table, not from the DSDT. The DSDT only
//! holds the device with its _HID and its `_GSB`. The OS ties the PLIC record to
//! the `RSCV0001` device, and the APLIC record to the `RSCV0002` device, by the
//! GSI base. So the values here must agree with the hardware.
//!
//! This file has no dependencies on the platform, so its tests run on the host.

const std = @import("std");
const structs = @import("structs.zig");

/// MADT subtable type: RISC-V Interrupt Controller.
pub const type_rintc: u8 = structs.MadtRintc.type_id;
/// MADT subtable type: RISC-V Platform-Level Interrupt Controller.
pub const type_plic: u8 = structs.MadtPlic.type_id;

pub const rintc_len: u8 = @sizeOf(structs.MadtRintc);
pub const plic_len: u8 = @sizeOf(structs.MadtPlic);

pub const type_imsic: u8 = structs.MadtImsic.type_id;
pub const type_aplic: u8 = structs.MadtAplic.type_id;
pub const imsic_len: u8 = @sizeOf(structs.MadtImsic);
pub const aplic_len: u8 = @sizeOf(structs.MadtAplic);

/// The size of one IMSIC interrupt file.
pub const imsic_file_size: u64 = 0x1000;

/// The fixed part of the body: the local interrupt controller address and the
/// multiple-APIC flags. Both are zero on RISC-V.
pub const fixed_len: usize = 8;

/// MADT revision. ACPI 6.6 is the first revision that defines the RISC-V
/// structures this file writes, and its MADT revision is 7. An older claimed
/// revision would describe a table that cannot hold a type 0x18 or 0x1B record.
pub const revision: u8 = 7;

/// RISC-V local interrupt causes, from the privileged specification. A PLIC
/// context drives exactly one of them on one hart.
pub const cause_supervisor_external: u32 = 9;
pub const cause_machine_external: u32 = 11;

/// One PLIC context, in the order the PLIC declares its contexts. The index in
/// that list is the context number the PLIC decodes in its register space.
pub const Context = struct {
    hart_id: u64,
    cause: u32,
};

/// A hart, as one RINTC record.
///
/// Emit exactly one RINTC per hart. An OS counts the RINTC records to count the
/// CPUs, and counts the ones that name a given PLIC to count that PLIC's
/// contexts. A second RINTC for the same hart would make the OS see a second
/// CPU that does not exist.
pub const Hart = struct {
    hart_id: u64,
    /// ACPI processor UID, the value a DSDT processor device's `_UID` must have.
    uid: u32,
    /// The PLIC context that interrupts this hart, or null when it has none.
    context: ?u16 = null,
    /// The position of the hart in the supervisor IMSIC, on an AIA system.
    imsic_index: u32 = 0,
};

pub const Plic = struct {
    /// PLIC ID. The RINTC records name this value to link a hart to this PLIC.
    id: u8 = 0,
    /// Hardware ID. It is informational, and no OS driver reads it today.
    hw_id: [8]u8 = @splat(0),
    /// Number of external interrupt sources the PLIC implements (`riscv,ndev`
    /// in the device tree). An OS sizes its interrupt domain from it, so too
    /// large a value makes the OS write to registers that do not exist.
    num_irqs: u16,
    /// Highest interrupt priority the PLIC accepts.
    max_priority: u16,
    /// Size of the PLIC register space.
    size: u32,
    base: u64,
    /// First global system interrupt this PLIC owns. It must equal the `_GSB`
    /// of the DSDT device for the same PLIC. The OS matches the two to attach
    /// this record to that device.
    gsi_base: u32 = 0,
};

/// The supervisor-level IMSIC.
pub const Imsic = struct {
    base: u64,
    num_ids: u16,
    num_guest_ids: u16,
    guest_index_bits: u8,
    hart_index_bits: u8,
    group_index_shift: u8,

    /// The size of the files of one hart: its supervisor file and its guest files.
    pub fn hartSize(m: Imsic) u64 {
        return imsic_file_size << @intCast(m.guest_index_bits);
    }
};

/// The supervisor-level APLIC domain.
pub const Aplic = struct {
    num_sources: u16,
    base: u64,
    size: u32,
    /// It must equal the `_GSB` of the DSDT device for the same APLIC.
    gsi_base: u32 = 0,
};

pub const Aia = struct {
    imsic: Imsic,
    aplic: ?Aplic,
};

pub const Controller = union(enum) {
    plic: Plic,
    aia: Aia,
};

/// Bytes `build` writes for `hart_count` harts.
pub fn bodyLen(hart_count: usize, controller: Controller) usize {
    const tail: usize = switch (controller) {
        .plic => plic_len,
        .aia => |a| imsic_len + @as(usize, if (a.aplic != null) aplic_len else 0),
    };
    return fixed_len + hart_count * rintc_len + tail;
}

/// The PLIC context that interrupts `hart_id` at its supervisor external
/// interrupt, or null when the PLIC declares none for that hart.
///
/// An OS runs in S-mode, so this is the context its RINTC must name. Weir keeps
/// the machine context of the same hart for itself.
pub fn supervisorContext(contexts: []const Context, hart_id: u64) ?u16 {
    for (contexts, 0..) |c, i| {
        if (c.hart_id != hart_id or c.cause != cause_supervisor_external) continue;
        // The field is 16 bits wide. A larger index cannot be encoded.
        if (i > std.math.maxInt(u16)) return null;
        return @intCast(i);
    }
    return null;
}

/// The RINTC external interrupt controller ID: which PLIC interrupts the hart,
/// and through which of that PLIC's contexts. Linux reads the low 16 bits as
/// the context number and bits 31:24 as the PLIC ID (drivers/irqchip/
/// irq-riscv-intc.c, `struct rintc_data`).
pub fn extIntcId(plic_id: u8, context: u16) u32 {
    return (@as(u32, plic_id) << 24) | context;
}

/// Write the MADT body into `buf` and return the bytes written. `buf` must hold
/// at least `bodyLen(harts.len, controller)` bytes.
pub fn build(buf: []u8, harts: []const Hart, controller: Controller) []const u8 {
    const len = bodyLen(harts.len, controller);
    std.debug.assert(buf.len >= len);
    const body = buf[0..len];
    // The local interrupt controller address and the flags stay zero. RISC-V
    // has no such controller and no PC-AT compatibility.
    @memset(body[0..fixed_len], 0);
    var off: usize = fixed_len;
    for (harts) |h| {
        var rintc: structs.MadtRintc = .{
            .flags = structs.MadtRintc.flag_enabled,
            .hart_id = h.hart_id,
            .uid = h.uid,
            .ext_intc_id = 0,
        };
        switch (controller) {
            .plic => |p| rintc.ext_intc_id = if (h.context) |c| extIntcId(p.id, c) else 0,
            .aia => |a| {
                rintc.imsic_base = a.imsic.base + h.imsic_index * a.imsic.hartSize();
                rintc.imsic_size = @intCast(a.imsic.hartSize());
            },
        }
        put(body, &off, std.mem.asBytes(&rintc));
    }
    switch (controller) {
        .plic => |p| {
            const record: structs.MadtPlic = .{
                .id = p.id,
                .hw_id = p.hw_id,
                .num_irqs = p.num_irqs,
                .max_priority = p.max_priority,
                .size = p.size,
                .base = p.base,
                .gsi_base = p.gsi_base,
            };
            put(body, &off, std.mem.asBytes(&record));
        },
        .aia => |a| {
            const imsic: structs.MadtImsic = .{
                .num_ids = a.imsic.num_ids,
                .num_guest_ids = a.imsic.num_guest_ids,
                .guest_index_bits = a.imsic.guest_index_bits,
                .hart_index_bits = a.imsic.hart_index_bits,
                .group_index_shift = a.imsic.group_index_shift,
            };
            put(body, &off, std.mem.asBytes(&imsic));
            if (a.aplic) |ap| {
                const aplic: structs.MadtAplic = .{
                    .id = 0,
                    .hw_id = "RSCV0002".*,
                    .num_sources = ap.num_sources,
                    .gsi_base = ap.gsi_base,
                    .base = ap.base,
                    .size = ap.size,
                };
                put(body, &off, std.mem.asBytes(&aplic));
            }
        },
    }
    std.debug.assert(off == body.len);
    return body;
}

fn put(body: []u8, off: *usize, bytes: []const u8) void {
    @memcpy(body[off.*..][0..bytes.len], bytes);
    off.* += bytes.len;
}

// The delta_v1 hardware, from its generated device tree. The tests below pin the
// bytes Weir must emit for that board.
const delta_contexts = [_]Context{
    .{ .hart_id = 0, .cause = cause_machine_external },
    .{ .hart_id = 0, .cause = cause_supervisor_external },
};
const delta_plic = Plic{
    .num_irqs = 5,
    .max_priority = 7,
    .size = 0x0400_0000,
    .base = 0x0400_0000,
};

// QEMU virt with aia=aplic-imsic and two harts: the S IMSIC and the S APLIC.
const qemu_aia = Aia{
    .imsic = .{
        .base = 0x2800_0000,
        .num_ids = 255,
        .num_guest_ids = 255,
        .guest_index_bits = 0,
        .hart_index_bits = 1,
        .group_index_shift = 24,
    },
    .aplic = .{ .num_sources = 96, .base = 0x0d00_0000, .size = 0x8000 },
};
const qemu_harts = [_]Hart{
    .{ .hart_id = 0, .uid = 0, .imsic_index = 0 },
    .{ .hart_id = 1, .uid = 1, .imsic_index = 1 },
};

test "the supervisor context is chosen over the machine context of the same hart" {
    try std.testing.expectEqual(@as(?u16, 1), supervisorContext(&delta_contexts, 0));
}

test "a hart with no context in the list has no supervisor context" {
    try std.testing.expectEqual(@as(?u16, null), supervisorContext(&delta_contexts, 1));
}

test "a PLIC with only a machine context yields no supervisor context" {
    const only_machine = [_]Context{.{ .hart_id = 0, .cause = cause_machine_external }};
    try std.testing.expectEqual(@as(?u16, null), supervisorContext(&only_machine, 0));
}

test "extIntcId packs the PLIC id above the context number" {
    try std.testing.expectEqual(@as(u32, 0x0000_0001), extIntcId(0, 1));
    try std.testing.expectEqual(@as(u32, 0x0200_0003), extIntcId(2, 3));
}

test "the body is the fixed part plus one RINTC per hart plus one PLIC" {
    try std.testing.expectEqual(@as(usize, 8 + 36 + 36), bodyLen(1, .{ .plic = delta_plic }));
    try std.testing.expectEqual(@as(usize, 8 + 2 * 36 + 36), bodyLen(2, .{ .plic = delta_plic }));
}

test "the delta RINTC names PLIC 0 context 1, the supervisor context" {
    var buf: [256]u8 = undefined;
    const harts = [_]Hart{.{ .hart_id = 0, .uid = 0, .context = supervisorContext(&delta_contexts, 0) }};
    const body = build(&buf, &harts, .{ .plic = delta_plic });

    try std.testing.expectEqual(@as(usize, 80), body.len);
    try std.testing.expectEqual(type_rintc, body[8]);
    try std.testing.expectEqual(rintc_len, body[9]);
    try std.testing.expectEqual(@as(u8, 1), body[10]); // version
    try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, body[12..16], .little)); // enabled
    try std.testing.expectEqual(@as(u64, 0), std.mem.readInt(u64, body[16..24], .little)); // hart id
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, body[24..28], .little)); // UID
    try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, body[28..32], .little));
    // No IMSIC on a PLIC system.
    try std.testing.expectEqual(@as(u64, 0), std.mem.readInt(u64, body[32..40], .little));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, body[40..44], .little));
}

test "the delta PLIC structure carries the device tree's base, size and ndev" {
    var buf: [256]u8 = undefined;
    const harts = [_]Hart{.{ .hart_id = 0, .uid = 0, .context = 1 }};
    const body = build(&buf, &harts, .{ .plic = delta_plic });
    const p = body[44..80];

    try std.testing.expectEqual(type_plic, p[0]);
    try std.testing.expectEqual(plic_len, p[1]);
    try std.testing.expectEqual(@as(u8, 1), p[2]); // version
    try std.testing.expectEqual(@as(u8, 0), p[3]); // PLIC id
    try std.testing.expectEqual(@as(u16, 5), std.mem.readInt(u16, p[12..14], .little));
    try std.testing.expectEqual(@as(u16, 7), std.mem.readInt(u16, p[14..16], .little));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, p[16..20], .little)); // flags
    try std.testing.expectEqual(@as(u32, 0x0400_0000), std.mem.readInt(u32, p[20..24], .little));
    try std.testing.expectEqual(@as(u64, 0x0400_0000), std.mem.readInt(u64, p[24..32], .little));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, p[32..36], .little)); // GSI base
}

test "a hart with no supervisor context gets a zero external controller id" {
    var buf: [256]u8 = undefined;
    const harts = [_]Hart{.{ .hart_id = 3, .uid = 3, .context = null }};
    const body = build(&buf, &harts, .{ .plic = delta_plic });
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, body[28..32], .little));
}

test "walking the subtables consumes the body exactly, as an OS does" {
    var buf: [512]u8 = undefined;
    const harts = [_]Hart{
        .{ .hart_id = 0, .uid = 0, .context = 1 },
        .{ .hart_id = 1, .uid = 1, .context = 3 },
    };
    const body = build(&buf, &harts, .{ .plic = delta_plic });

    var off: usize = fixed_len;
    var rintcs: usize = 0;
    var plics: usize = 0;
    while (off < body.len) {
        // An OS reads the 2-byte type/length prefix and steps by the length. A
        // zero length would make it loop forever.
        try std.testing.expect(off + 2 <= body.len);
        const len = body[off + 1];
        try std.testing.expect(len >= 2);
        try std.testing.expect(off + len <= body.len);
        switch (body[off]) {
            type_rintc => rintcs += 1,
            type_plic => plics += 1,
            else => return error.UnexpectedSubtable,
        }
        off += len;
    }
    try std.testing.expectEqual(body.len, off);
    try std.testing.expectEqual(@as(usize, 2), rintcs);
    try std.testing.expectEqual(@as(usize, 1), plics);
}

test "each hart gets its own RINTC with its own hart id and context" {
    var buf: [512]u8 = undefined;
    const harts = [_]Hart{
        .{ .hart_id = 0, .uid = 0, .context = 1 },
        .{ .hart_id = 1, .uid = 1, .context = 3 },
    };
    const body = build(&buf, &harts, .{ .plic = delta_plic });

    try std.testing.expectEqual(@as(u64, 0), std.mem.readInt(u64, body[16..24], .little));
    try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, body[28..32], .little));
    try std.testing.expectEqual(@as(u64, 1), std.mem.readInt(u64, body[52..60], .little));
    try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, body[60..64], .little)); // UID
    try std.testing.expectEqual(@as(u32, 3), std.mem.readInt(u32, body[64..68], .little));
}

test "the AIA body is the RINTCs, one IMSIC and one APLIC, with no PLIC" {
    var buf: [256]u8 = undefined;
    const body = build(&buf, &qemu_harts, .{ .aia = qemu_aia });
    try std.testing.expectEqual(@as(usize, 8 + 2 * 36 + 16 + 36), body.len);
    try std.testing.expectEqual(body.len, bodyLen(2, .{ .aia = qemu_aia }));

    const want = [_]u8{ type_rintc, type_rintc, type_imsic, type_aplic };
    var off: usize = fixed_len;
    var n: usize = 0;
    while (off < body.len) : (n += 1) {
        try std.testing.expect(n < want.len);
        try std.testing.expectEqual(want[n], body[off]);
        try std.testing.expect(body[off + 1] >= 2);
        off += body[off + 1];
    }
    try std.testing.expectEqual(body.len, off);
    try std.testing.expectEqual(want.len, n);
}

test "each RINTC names the supervisor file of its hart" {
    var buf: [256]u8 = undefined;
    const body = build(&buf, &qemu_harts, .{ .aia = qemu_aia });
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, body[28..32], .little));
    try std.testing.expectEqual(@as(u64, 0x2800_0000), std.mem.readInt(u64, body[32..40], .little));
    try std.testing.expectEqual(@as(u32, 0x1000), std.mem.readInt(u32, body[40..44], .little));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, body[64..68], .little));
    try std.testing.expectEqual(@as(u64, 0x2800_1000), std.mem.readInt(u64, body[68..76], .little));
    try std.testing.expectEqual(@as(u32, 0x1000), std.mem.readInt(u32, body[76..80], .little));
}

test "a guest index bit doubles the files of each hart" {
    var aia = qemu_aia;
    aia.imsic.guest_index_bits = 1;
    var buf: [256]u8 = undefined;
    const body = build(&buf, &qemu_harts, .{ .aia = aia });
    try std.testing.expectEqual(@as(u64, 0x2800_2000), std.mem.readInt(u64, body[68..76], .little));
    try std.testing.expectEqual(@as(u32, 0x2000), std.mem.readInt(u32, body[76..80], .little));
}

test "the IMSIC and APLIC records carry the tree values" {
    var buf: [256]u8 = undefined;
    const body = build(&buf, &qemu_harts, .{ .aia = qemu_aia });
    const m = body[80..96];
    try std.testing.expectEqual(type_imsic, m[0]);
    try std.testing.expectEqual(imsic_len, m[1]);
    try std.testing.expectEqual(@as(u8, 1), m[2]); // version
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, m[4..8], .little)); // flags
    try std.testing.expectEqual(@as(u16, 255), std.mem.readInt(u16, m[8..10], .little));
    try std.testing.expectEqual(@as(u16, 255), std.mem.readInt(u16, m[10..12], .little));
    try std.testing.expectEqual(@as(u8, 0), m[12]); // guest index bits
    try std.testing.expectEqual(@as(u8, 1), m[13]); // hart index bits
    try std.testing.expectEqual(@as(u8, 0), m[14]); // group index bits
    try std.testing.expectEqual(@as(u8, 24), m[15]);

    const a = body[96..132];
    try std.testing.expectEqual(type_aplic, a[0]);
    try std.testing.expectEqual(aplic_len, a[1]);
    try std.testing.expectEqual(@as(u8, 1), a[2]); // version
    try std.testing.expectEqual(@as(u8, 0), a[3]); // APLIC id
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, a[4..8], .little)); // flags
    try std.testing.expectEqualStrings("RSCV0002", a[8..16]);
    try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, a[16..18], .little)); // IDCs
    try std.testing.expectEqual(@as(u16, 96), std.mem.readInt(u16, a[18..20], .little));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, a[20..24], .little)); // GSI base
    try std.testing.expectEqual(@as(u64, 0x0d00_0000), std.mem.readInt(u64, a[24..32], .little));
    try std.testing.expectEqual(@as(u32, 0x8000), std.mem.readInt(u32, a[32..36], .little));
}

test "an AIA with no APLIC has only the IMSIC after the RINTCs" {
    var aia = qemu_aia;
    aia.aplic = null;
    var buf: [256]u8 = undefined;
    const body = build(&buf, qemu_harts[0..1], .{ .aia = aia });
    try std.testing.expectEqual(@as(usize, 8 + 36 + 16), body.len);
    try std.testing.expectEqual(type_imsic, body[44]);
}
