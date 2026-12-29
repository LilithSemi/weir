//! A tiny AML encoder for the DSDT Weir builds from the device tree when the
//! platform supplies no AML. It translates each device-tree node into a
//! `PRP0001` ACPI device: the node's `reg` and `interrupts` become the `_CRS`,
//! and its `compatible` and other properties become the `_DSD`. Linux then binds
//! the same driver it would from the device tree (the PRP0001 / _DSD "compatible"
//! bridge). The byte encoding matches iasl, so the result disassembles cleanly.
//!
//! It also builds the SSDT with the PCI host bridge (`buildPciScope`).
//!
//! This is not a general AML compiler. It emits only the fixed device shapes
//! above. See the test vectors (from iasl) at the end.

const std = @import("std");

/// A device-tree property value, as it will appear in `_DSD`.
pub const Value = union(enum) {
    int: u64,
    str: []const u8,
    /// A list of strings, encoded as a package (used for `compatible`).
    strs: []const []const u8,
    /// An absolute name path of two segments, such as `\_SB_.MSI0`.
    ref: *const [10]u8,
};

pub const Prop = struct { key: []const u8, value: Value };
pub const MemRegion = struct { base: u32, size: u32 };
/// A bridge memory window. `min` is the bus address, and the CPU address is
/// `min + tra`.
pub const Window = struct { min: u64, len: u64, tra: u64 = 0 };

/// A PCI host bridge on segment 0 from bus 0, and the MSI device its
/// `msi-parent` names.
pub const HostBridge = struct {
    bus_end: u8,
    mem: ?Window,
    pref: ?Window,
    msi: ?Device,
};

/// The fixed CPPC values. The perf values are in kHz, the frequency in MHz.
pub const Cppc = struct {
    perf: u32,
    reference_perf: u32,
    freq_mhz: u32,
};

/// The harts, for the processor devices and their `_CPC`.
pub const Cpus = struct {
    /// The `_UID` of each hart, the same as its MADT and RHCT uid.
    uids: []const u32,
    values: Cppc,
};

/// One device translated from a device-tree node. Most nodes become a `PRP0001`
/// device whose driver matches on the `_DSD` "compatible" property. An interrupt
/// controller instead uses its native RISC-V ACPI HID (RSCV0001 PLIC / RSCV0002
/// APLIC) and a `_GSB` (global system interrupt base), with no `_DSD`, so the
/// kernel registers its irqchip and can map device interrupts.
pub const Device = struct {
    /// Four-character NameSeg, for example "D000".
    name: [4]u8,
    uid: u8,
    /// ACPI _HID. "PRP0001" is the device-tree bridge; a native HID (e.g.
    /// "RSCV0001") is used for a controller the kernel binds directly.
    hid: []const u8 = "PRP0001",
    /// _GSB (global system interrupt base) for an interrupt controller, else null.
    gsb: ?u32 = null,
    mem: []const MemRegion,
    irqs: []const u32,
    /// The node's properties, including "compatible". Emitted as `_DSD` when not
    /// empty. An interrupt controller has none (it uses the native HID + _GSB).
    props: []const Prop = &.{},
};

// The ACPI device-properties UUID (daffd814-6eba-4d8c-8a91-bc9bbf4aa301) as the
// 16 mixed-endian bytes ToUUID emits.
const props_uuid = [16]u8{
    0x14, 0xd8, 0xff, 0xda, 0xba, 0x6e, 0x8c, 0x4d,
    0x8a, 0x91, 0xbc, 0x9b, 0xbf, 0x4a, 0xa3, 0x01,
};

// A bounded byte appender over a caller buffer.
const W = struct {
    buf: []u8,
    len: usize = 0,
    fn byte(self: *W, b: u8) void {
        self.buf[self.len] = b;
        self.len += 1;
    }
    fn bytes(self: *W, bs: []const u8) void {
        @memcpy(self.buf[self.len..][0..bs.len], bs);
        self.len += bs.len;
    }
    fn u16le(self: *W, v: u16) void {
        std.mem.writeInt(u16, self.buf[self.len..][0..2], v, .little);
        self.len += 2;
    }
    fn u32le(self: *W, v: u32) void {
        std.mem.writeInt(u32, self.buf[self.len..][0..4], v, .little);
        self.len += 4;
    }
    fn u64le(self: *W, v: u64) void {
        std.mem.writeInt(u64, self.buf[self.len..][0..8], v, .little);
        self.len += 8;
    }
    fn slice(self: *W) []u8 {
        return self.buf[0..self.len];
    }
};

// The number of bytes a PkgLength field takes for `content` content bytes. The
// field's value counts the field itself, so it is self-referential.
fn pkgLenSize(content: usize) usize {
    if (content + 1 <= 0x3F) return 1;
    if (content + 2 <= 0xFFF) return 2;
    if (content + 3 <= 0xFFFFF) return 3;
    return 4;
}

fn emitPkgLength(w: *W, content: usize) void {
    const sz = pkgLenSize(content);
    const val = content + sz;
    switch (sz) {
        1 => w.byte(@intCast(val)),
        2 => {
            w.byte(0x40 | @as(u8, @intCast(val & 0x0F)));
            w.byte(@intCast((val >> 4) & 0xFF));
        },
        3 => {
            w.byte(0x80 | @as(u8, @intCast(val & 0x0F)));
            w.byte(@intCast((val >> 4) & 0xFF));
            w.byte(@intCast((val >> 12) & 0xFF));
        },
        else => {
            w.byte(0xC0 | @as(u8, @intCast(val & 0x0F)));
            w.byte(@intCast((val >> 4) & 0xFF));
            w.byte(@intCast((val >> 12) & 0xFF));
            w.byte(@intCast((val >> 20) & 0xFF));
        },
    }
}

// An integer constant, encoded as iasl does: the smallest form that holds it.
fn emitInteger(w: *W, v: u64) void {
    if (v == 0) {
        w.byte(0x00);
    } else if (v == 1) {
        w.byte(0x01);
    } else if (v <= 0xFF) {
        w.byte(0x0A);
        w.byte(@intCast(v));
    } else if (v <= 0xFFFF) {
        w.byte(0x0B);
        w.byte(@intCast(v & 0xFF));
        w.byte(@intCast((v >> 8) & 0xFF));
    } else if (v <= 0xFFFFFFFF) {
        w.byte(0x0C);
        w.u32le(@intCast(v));
    } else {
        w.byte(0x0E);
        std.mem.writeInt(u64, w.buf[w.len..][0..8], v, .little);
        w.len += 8;
    }
}

fn emitString(w: *W, s: []const u8) void {
    w.byte(0x0D);
    w.bytes(s);
    w.byte(0x00);
}

// PackageOp, PkgLength, NumElements, then the pre-built element bytes.
fn emitPackage(w: *W, num_elements: u8, elements: []const u8) void {
    w.byte(0x12);
    emitPkgLength(w, 1 + elements.len);
    w.byte(num_elements);
    w.bytes(elements);
}

// A buffer object: BufferOp, PkgLength, buffer-size term, then the raw data.
fn emitBuffer(w: *W, data: []const u8) void {
    w.byte(0x11);
    // size term: a byte constant (all Weir buffers are small).
    emitPkgLength(w, 2 + data.len);
    w.byte(0x0A);
    w.byte(@intCast(data.len));
    w.bytes(data);
}

fn emitValue(w: *W, v: Value) void {
    switch (v) {
        .int => |n| emitInteger(w, n),
        .str => |s| emitString(w, s),
        .strs => |list| {
            var tmp: [512]u8 = undefined;
            var tw = W{ .buf = &tmp };
            for (list) |s| emitString(&tw, s);
            emitPackage(w, @intCast(list.len), tw.slice());
        },
        .ref => |path| emitNamePath(w, path),
    }
}

// A NameString such as `\_SB_.MSI0`: the root prefix, the dual name prefix,
// then the two segments.
fn emitNamePath(w: *W, path: *const [10]u8) void {
    w.byte(0x5C);
    w.byte(0x2E);
    w.bytes(path[1..5]);
    w.bytes(path[6..10]);
}

// Name (_CRS, ResourceTemplate () { Memory32Fixed...; Interrupt... }).
fn emitCrs(w: *W, mem: []const MemRegion, irqs: []const u32) void {
    var res_buf: [512]u8 = undefined;
    var rw = W{ .buf = &res_buf };
    for (mem) |m| {
        // Memory32Fixed (large item 0x86, 9 data bytes), writeable.
        rw.byte(0x86);
        rw.byte(0x09);
        rw.byte(0x00);
        rw.byte(0x01);
        rw.u32le(m.base);
        rw.u32le(m.size);
    }
    for (irqs) |irq| {
        // Extended interrupt (large item 0x89): consumer, level, active-high,
        // one interrupt.
        rw.byte(0x89);
        rw.byte(0x06);
        rw.byte(0x00);
        rw.byte(0x01);
        rw.byte(0x01);
        rw.u32le(irq);
    }
    // End tag (small item 0x0F), checksum 0 (not checked).
    rw.byte(0x79);
    rw.byte(0x00);
    const res = rw.slice();

    w.byte(0x08); // NameOp
    w.bytes("_CRS");
    emitBuffer(w, res);
}

// Name (_DSD, Package () { ToUUID(...), Package () { {key, value}... } }).
fn emitDsd(w: *W, props: []const Prop) void {
    // The inner package of property packages.
    var inner_buf: [2048]u8 = undefined;
    var iw = W{ .buf = &inner_buf };
    for (props) |p| {
        var pair_buf: [1024]u8 = undefined;
        var pw = W{ .buf = &pair_buf };
        emitString(&pw, p.key);
        emitValue(&pw, p.value);
        emitPackage(&iw, 2, pw.slice());
    }
    var inner_pkg_buf: [2048]u8 = undefined;
    var ipw = W{ .buf = &inner_pkg_buf };
    emitPackage(&ipw, @intCast(props.len), iw.slice());

    // The outer package: ToUUID buffer, then the inner package.
    var outer_buf: [2200]u8 = undefined;
    var ow = W{ .buf = &outer_buf };
    emitBuffer(&ow, &props_uuid);
    ow.bytes(ipw.slice());

    w.byte(0x08); // NameOp
    w.bytes("_DSD");
    emitPackage(w, 2, ow.slice());
}

// One PRP0001 Device object.
fn emitDevice(w: *W, dev: Device) void {
    var body_buf: [3072]u8 = undefined;
    var bw = W{ .buf = &body_buf };
    // _HID: "PRP0001" (the PnP-over-ACPI bridge; the driver matches on the _DSD
    // "compatible") or a native id for a controller the kernel binds directly.
    bw.byte(0x08);
    bw.bytes("_HID");
    emitString(&bw, dev.hid);
    // _UID.
    bw.byte(0x08);
    bw.bytes("_UID");
    emitInteger(&bw, dev.uid);
    // _STA: present, enabled, functioning (0x0F).
    bw.byte(0x08);
    bw.bytes("_STA");
    emitInteger(&bw, 0x0F);
    // _GSB: an interrupt controller's global system interrupt base.
    if (dev.gsb) |g| {
        bw.byte(0x08);
        bw.bytes("_GSB");
        emitInteger(&bw, g);
    }
    emitCrs(&bw, dev.mem, dev.irqs);
    if (dev.props.len > 0) emitDsd(&bw, dev.props);
    emitDeviceOp(w, dev.name, bw.slice());
}

fn emitDeviceOp(w: *W, name: [4]u8, body: []const u8) void {
    w.byte(0x5B); // ExtOpPrefix
    w.byte(0x82); // DeviceOp
    emitPkgLength(w, name.len + body.len);
    w.bytes(&name);
    w.bytes(body);
}

// Method (_OSC, 4) from iasl. For the platform-wide UUID it keeps only the
// CPPC bits (0x4060) of the support DWORD. For any other UUID it sets the
// unrecognized UUID bit.
const osc_method = [_]u8{
    0x14, 0x49, 0x04, 0x5f, 0x4f, 0x53, 0x43, 0x04, 0x8a, 0x6b, 0x00, 0x43, 0x44, 0x57, 0x31, 0xa0,
    0x2b, 0x93, 0x68, 0x11, 0x13, 0x0a, 0x10, 0x6e, 0xb0, 0x11, 0x08, 0x27, 0x4a, 0xf9, 0x44, 0x8d,
    0x60, 0x3c, 0xbb, 0xc2, 0x2e, 0x7b, 0x48, 0x8a, 0x6b, 0x0a, 0x04, 0x43, 0x44, 0x57, 0x32, 0x7b,
    0x43, 0x44, 0x57, 0x32, 0x0b, 0x60, 0x40, 0x43, 0x44, 0x57, 0x32, 0xa1, 0x0c, 0x7d, 0x43, 0x44,
    0x57, 0x31, 0x0a, 0x04, 0x43, 0x44, 0x57, 0x31, 0xa4, 0x6b,
};

const cpc_entries = 23;
const cpc_revision = 3;
// The FFH register address: the type in bits 63:60, then the SBI CPPC
// register id or the CSR number.
const ffh_sbi: u64 = 1 << 60;
const ffh_csr: u64 = 2 << 60;
const csr_time: u64 = 0xc01;
const sbi_desired_perf: u64 = 0x05;
const sbi_delivered_counter: u64 = 0x0c;

// ResourceTemplate () { Register (FFixedHW, 64, 0, address, 4) }.
fn emitFfhRegister(w: *W, address: u64) void {
    var res_buf: [17]u8 = undefined;
    var rw = W{ .buf = &res_buf };
    rw.byte(0x82); // generic register (large item)
    rw.u16le(12);
    rw.byte(0x7f); // functional fixed hardware
    rw.byte(64); // bit width
    rw.byte(0); // bit offset
    rw.byte(4); // access size
    rw.u64le(address);
    rw.byte(0x79);
    rw.byte(0x00);
    emitBuffer(w, rw.slice());
}

// Name (_CPC, Package () { ... }) with fixed values.
fn emitCpc(w: *W, v: Cppc) void {
    var cpc_buf: [192]u8 = undefined;
    var cw = W{ .buf = &cpc_buf };
    emitInteger(&cw, cpc_entries);
    emitInteger(&cw, cpc_revision);
    for (0..4) |_| emitInteger(&cw, v.perf); // highest, nominal, lowest nonlinear, lowest
    emitInteger(&cw, 0); // guaranteed
    emitFfhRegister(&cw, ffh_sbi | sbi_desired_perf);
    for (0..5) |_| emitInteger(&cw, 0); // minimum, maximum, tolerance, time window, wraparound
    emitFfhRegister(&cw, ffh_csr | csr_time);
    emitFfhRegister(&cw, ffh_sbi | sbi_delivered_counter);
    for (0..5) |_| emitInteger(&cw, 0); // limited, enable, autonomous, activity window, preference
    emitInteger(&cw, v.reference_perf);
    emitInteger(&cw, v.freq_mhz); // lowest frequency
    emitInteger(&cw, v.freq_mhz); // nominal frequency
    w.byte(0x08);
    w.bytes("_CPC");
    emitPackage(w, cpc_entries, cw.slice());
}

fn cpuName(index: usize) [4]u8 {
    return .{
        'C',
        std.fmt.digitToChar(@intCast(index / 100 % 10), .lower),
        std.fmt.digitToChar(@intCast(index / 10 % 10), .lower),
        std.fmt.digitToChar(@intCast(index % 10), .lower),
    };
}

// An ACPI0007 processor device with a `_CPC` of fixed values.
fn emitProcessor(w: *W, index: usize, uid: u32, v: Cppc) void {
    var body_buf: [256]u8 = undefined;
    var bw = W{ .buf = &body_buf };
    bw.byte(0x08);
    bw.bytes("_HID");
    emitString(&bw, "ACPI0007");
    bw.byte(0x08);
    bw.bytes("_UID");
    emitInteger(&bw, uid);
    emitCpc(&bw, v);
    emitDeviceOp(w, cpuName(index), bw.slice());
}

// Scope (Cnnn) { Name (_CPC, ...) }, for a processor device of another table.
fn emitCpcScope(w: *W, index: usize, v: Cppc) void {
    var body_buf: [192]u8 = undefined;
    var bw = W{ .buf = &body_buf };
    emitCpc(&bw, v);
    w.byte(0x10); // ScopeOp
    emitPkgLength(w, 4 + bw.len);
    w.bytes(&cpuName(index));
    w.bytes(bw.slice());
}

// The general flags of a bridge address descriptor: a producer with a fixed
// minimum and maximum that decodes positively.
const addr_producer_fixed: u8 = 0x0C;
const mem_flags_rw: u8 = 0x01;
const mem_flags_rw_prefetch: u8 = 0x07;
const four_gib: u64 = 1 << 32;

// A DWordMemory descriptor when the bus range and the translation fit 32 bits,
// else a QWordMemory descriptor. Granularity is 0.
fn emitMemWindow(w: *W, win: Window, flags: u8) void {
    std.debug.assert(win.len > 0);
    const max = win.min + win.len - 1;
    if (max < four_gib and win.tra < four_gib) {
        w.bytes(&.{ 0x87, 0x17, 0x00, 0x00, addr_producer_fixed, flags });
        w.u32le(0);
        w.u32le(@intCast(win.min));
        w.u32le(@intCast(max));
        w.u32le(@intCast(win.tra));
        w.u32le(@intCast(win.len));
    } else {
        w.bytes(&.{ 0x8A, 0x2B, 0x00, 0x00, addr_producer_fixed, flags });
        w.u64le(0);
        w.u64le(win.min);
        w.u64le(max);
        w.u64le(win.tra);
        w.u64le(win.len);
    }
}

// Name (_CRS, ResourceTemplate () { WordBusNumber, then the memory windows }).
fn emitBridgeCrs(w: *W, bridge: HostBridge) void {
    var res_buf: [128]u8 = undefined;
    var rw = W{ .buf = &res_buf };
    rw.bytes(&.{ 0x88, 0x0D, 0x00, 0x02, addr_producer_fixed, 0x00 });
    rw.u16le(0);
    rw.u16le(0);
    rw.u16le(bridge.bus_end);
    rw.u16le(0);
    rw.u16le(@as(u16, bridge.bus_end) + 1);
    if (bridge.mem) |m| emitMemWindow(&rw, m, mem_flags_rw);
    if (bridge.pref) |p| emitMemWindow(&rw, p, mem_flags_rw_prefetch);
    rw.byte(0x79);
    rw.byte(0x00);

    w.byte(0x08); // NameOp
    w.bytes("_CRS");
    emitBuffer(w, rw.slice());
}

// The PNP0A08 host bridge device. Its _DSD names the MSI device, if there is one.
fn emitHostBridge(w: *W, bridge: HostBridge) void {
    var body_buf: [512]u8 = undefined;
    var bw = W{ .buf = &body_buf };
    bw.byte(0x08);
    bw.bytes("_HID");
    emitString(&bw, "PNP0A08");
    bw.byte(0x08);
    bw.bytes("_CID");
    emitString(&bw, "PNP0A03");
    for ([_]*const [4]u8{ "_UID", "_SEG", "_BBN" }) |name| {
        bw.byte(0x08);
        bw.bytes(name);
        emitInteger(&bw, 0);
    }
    // _CCA: the bridge is cache coherent.
    bw.byte(0x08);
    bw.bytes("_CCA");
    emitInteger(&bw, 1);
    emitBridgeCrs(&bw, bridge);
    if (bridge.msi) |msi| {
        const path = [_]u8{ '\\', '_', 'S', 'B', '_', '.' } ++ msi.name;
        emitDsd(&bw, &.{.{ .key = "msi-parent", .value = .{ .ref = &path } }});
    }
    emitDeviceOp(w, "PCI0".*, bw.slice());
}

// The scope body (all devices), built before the scope header can be written,
// since the scope PkgLength needs the total length. Module-level to keep it off
// the stack. buildScope and buildPciScope both use it, and ACPI setup is
// single-threaded.
var scope_scratch: [16384]u8 = undefined;

/// Build the DSDT AML body: a `Scope (\_SB)` holding one PRP0001 device per
/// entry. With `cpus`, it also holds `_OSC` and a processor device for each
/// hart. The result goes straight into a "DSDT" table body (the 36-byte header
/// is added by the table builder). Returns the used slice of `buf`.
pub fn buildScope(buf: []u8, devices: []const Device, cpus: ?Cpus) []u8 {
    var inner = W{ .buf = &scope_scratch };
    for (devices) |d| emitDevice(&inner, d);
    if (cpus) |c| {
        inner.bytes(&osc_method);
        for (c.uids, 0..) |uid, i| emitProcessor(&inner, i, uid, c.values);
    }
    const inner_slice = inner.slice();

    var w = W{ .buf = buf };
    w.byte(0x10); // ScopeOp
    emitPkgLength(&w, 4 + inner_slice.len); // "_SB_"(4) + inner
    w.bytes("_SB_");
    w.bytes(inner_slice);
    return w.slice();
}

/// Build an SSDT AML body for a DSDT that already has the processor devices
/// `\_SB.C000`, `\_SB.C001` and so on: `\_SB._OSC` and a `_CPC` in each
/// processor. Returns the used slice of `buf`.
pub fn buildCppcScope(buf: []u8, cpus: Cpus) []u8 {
    var inner = W{ .buf = &scope_scratch };
    inner.bytes(&osc_method);
    for (0..cpus.uids.len) |i| emitCpcScope(&inner, i, cpus.values);
    const inner_slice = inner.slice();

    var w = W{ .buf = buf };
    w.byte(0x10); // ScopeOp
    emitPkgLength(&w, 5 + inner_slice.len);
    w.bytes("\\_SB_");
    w.bytes(inner_slice);
    return w.slice();
}

/// Build an SSDT AML body: a `Scope (\_SB)` holding the MSI device, when the
/// bridge has one, and then the `PCI0` host bridge. Returns the used slice of
/// `buf`.
pub fn buildPciScope(buf: []u8, bridge: HostBridge) []u8 {
    var inner = W{ .buf = &scope_scratch };
    if (bridge.msi) |msi| emitDevice(&inner, msi);
    emitHostBridge(&inner, bridge);
    const inner_slice = inner.slice();

    var w = W{ .buf = buf };
    w.byte(0x10); // ScopeOp
    emitPkgLength(&w, 5 + inner_slice.len);
    w.bytes("\\_SB_");
    w.bytes(inner_slice);
    return w.slice();
}

test "buildScope matches iasl for a PRP0001 device with _CRS and _DSD" {
    // From iasl (ref3.asl): Scope(\_SB){ Device(D000){ _HID PRP0001, _UID 0,
    // _STA 0x0F, _CRS(Memory32Fixed(0x10000000,0x1000), Interrupt{10}),
    // _DSD{ compatible={"ns16550a"}, clock-frequency=0x016E3600 } } }.
    const expected = [_]u8{
        0x10, 0x4e, 0x09, 0x5f, 0x53, 0x42, 0x5f, 0x5b, 0x82, 0x46, 0x09, 0x44,
        0x30, 0x30, 0x30, 0x08, 0x5f, 0x48, 0x49, 0x44, 0x0d, 0x50, 0x52, 0x50,
        0x30, 0x30, 0x30, 0x31, 0x00, 0x08, 0x5f, 0x55, 0x49, 0x44, 0x00, 0x08,
        0x5f, 0x53, 0x54, 0x41, 0x0a, 0x0f, 0x08, 0x5f, 0x43, 0x52, 0x53, 0x11,
        0x1a, 0x0a, 0x17, 0x86, 0x09, 0x00, 0x01, 0x00, 0x00, 0x00, 0x10, 0x00,
        0x10, 0x00, 0x00, 0x89, 0x06, 0x00, 0x01, 0x01, 0x0a, 0x00, 0x00, 0x00,
        0x79, 0x00, 0x08, 0x5f, 0x44, 0x53, 0x44, 0x12, 0x4f, 0x04, 0x02, 0x11,
        0x13, 0x0a, 0x10, 0x14, 0xd8, 0xff, 0xda, 0xba, 0x6e, 0x8c, 0x4d, 0x8a,
        0x91, 0xbc, 0x9b, 0xbf, 0x4a, 0xa3, 0x01, 0x12, 0x37, 0x02, 0x12, 0x1b,
        0x02, 0x0d, 0x63, 0x6f, 0x6d, 0x70, 0x61, 0x74, 0x69, 0x62, 0x6c, 0x65,
        0x00, 0x12, 0x0c, 0x01, 0x0d, 0x6e, 0x73, 0x31, 0x36, 0x35, 0x35, 0x30,
        0x61, 0x00, 0x12, 0x18, 0x02, 0x0d, 0x63, 0x6c, 0x6f, 0x63, 0x6b, 0x2d,
        0x66, 0x72, 0x65, 0x71, 0x75, 0x65, 0x6e, 0x63, 0x79, 0x00, 0x0c, 0x00,
        0x36, 0x6e, 0x01,
    };
    const compat = [_][]const u8{"ns16550a"};
    var buf: [1024]u8 = undefined;
    const got = buildScope(&buf, &.{.{
        .name = .{ 'D', '0', '0', '0' },
        .uid = 0,
        .mem = &.{.{ .base = 0x10000000, .size = 0x1000 }},
        .irqs = &.{10},
        .props = &.{
            .{ .key = "compatible", .value = .{ .strs = &compat } },
            .{ .key = "clock-frequency", .value = .{ .int = 0x016E3600 } },
        },
    }}, null);
    try std.testing.expectEqualSlices(u8, &expected, got);
}

// From iasl: Scope (\_SB) { _OSC, Device (C000) { _HID ACPI0007, _UID 0, _CPC } }
// with 100 MHz and a 10 MHz timebase.
const iasl_osc_processor = [_]u8{
    0x10, 0x4f, 0x0d, 0x5f, 0x53, 0x42, 0x5f, 0x14, 0x49, 0x04, 0x5f, 0x4f, 0x53, 0x43, 0x04, 0x8a,
    0x6b, 0x00, 0x43, 0x44, 0x57, 0x31, 0xa0, 0x2b, 0x93, 0x68, 0x11, 0x13, 0x0a, 0x10, 0x6e, 0xb0,
    0x11, 0x08, 0x27, 0x4a, 0xf9, 0x44, 0x8d, 0x60, 0x3c, 0xbb, 0xc2, 0x2e, 0x7b, 0x48, 0x8a, 0x6b,
    0x0a, 0x04, 0x43, 0x44, 0x57, 0x32, 0x7b, 0x43, 0x44, 0x57, 0x32, 0x0b, 0x60, 0x40, 0x43, 0x44,
    0x57, 0x32, 0xa1, 0x0c, 0x7d, 0x43, 0x44, 0x57, 0x31, 0x0a, 0x04, 0x43, 0x44, 0x57, 0x31, 0xa4,
    0x6b, 0x5b, 0x82, 0x4d, 0x08, 0x43, 0x30, 0x30, 0x30, 0x08, 0x5f, 0x48, 0x49, 0x44, 0x0d, 0x41,
    0x43, 0x50, 0x49, 0x30, 0x30, 0x30, 0x37, 0x00, 0x08, 0x5f, 0x55, 0x49, 0x44, 0x00, 0x08, 0x5f,
    0x43, 0x50, 0x43, 0x12, 0x4c, 0x06, 0x17, 0x0a, 0x17, 0x0a, 0x03, 0x0c, 0xa0, 0x86, 0x01, 0x00,
    0x0c, 0xa0, 0x86, 0x01, 0x00, 0x0c, 0xa0, 0x86, 0x01, 0x00, 0x0c, 0xa0, 0x86, 0x01, 0x00, 0x00,
    0x11, 0x14, 0x0a, 0x11, 0x82, 0x0c, 0x00, 0x7f, 0x40, 0x00, 0x04, 0x05, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x10, 0x79, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x11, 0x14, 0x0a, 0x11, 0x82, 0x0c,
    0x00, 0x7f, 0x40, 0x00, 0x04, 0x01, 0x0c, 0x00, 0x00, 0x00, 0x00, 0x00, 0x20, 0x79, 0x00, 0x11,
    0x14, 0x0a, 0x11, 0x82, 0x0c, 0x00, 0x7f, 0x40, 0x00, 0x04, 0x0c, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x10, 0x79, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x0b, 0x10, 0x27, 0x0a, 0x64, 0x0a, 0x64,
};

test "buildScope matches iasl for _OSC and a processor with _CPC" {
    var buf: [1024]u8 = undefined;
    const got = buildScope(&buf, &.{}, .{
        .uids = &.{0},
        .values = .{ .perf = 100_000, .reference_perf = 10_000, .freq_mhz = 100 },
    });
    try std.testing.expectEqualSlices(u8, &iasl_osc_processor, got);
}

test "buildCppcScope puts _OSC and the iasl _CPC into a scope of C000" {
    const v = iasl_osc_processor;
    const osc = v[7..][0..osc_method.len];
    const cpc = comptime v[std.mem.indexOf(u8, &v, "_CPC").? - 1 ..];
    // Scope (C000) holds the 4 byte name and the _CPC, so its PkgLength is 2
    // bytes. Scope (\_SB) adds the 5 byte path, the _OSC and that scope.
    const expected = [_]u8{ 0x10, 0x4a, 0x0c } ++ "\\_SB_".* ++ osc.* ++
        [_]u8{ 0x10, 0x48, 0x07 } ++ "C000".* ++ cpc.*;
    var buf: [1024]u8 = undefined;
    const got = buildCppcScope(&buf, .{
        .uids = &.{0},
        .values = .{ .perf = 100_000, .reference_perf = 10_000, .freq_mhz = 100 },
    });
    try std.testing.expectEqualSlices(u8, &expected, got);

    const two = buildCppcScope(&buf, .{
        .uids = &.{ 0, 1 },
        .values = .{ .perf = 50_000, .reference_perf = 10_000, .freq_mhz = 50 },
    });
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, two, "_OSC"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, two, "_CPC"));
    try std.testing.expect(std.mem.indexOf(u8, two, "C001") != null);
    try std.testing.expect(std.mem.indexOf(u8, two, "ACPI0007") == null);
}

test "buildScope gives one processor for each hart and none with no cpus" {
    var buf: [2048]u8 = undefined;
    const two = buildScope(&buf, &.{}, .{
        .uids = &.{ 0, 1 },
        .values = .{ .perf = 50_000, .reference_perf = 10_000, .freq_mhz = 50 },
    });
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, two, "ACPI0007"));
    try std.testing.expect(std.mem.indexOf(u8, two, "C001") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, two, "_OSC"));

    var buf2: [256]u8 = undefined;
    const none = buildScope(&buf2, &.{}, null);
    try std.testing.expect(std.mem.indexOf(u8, none, "_OSC") == null);
    try std.testing.expect(std.mem.indexOf(u8, none, "ACPI0007") == null);
}

test "buildPciScope matches iasl for an MSI device and a host bridge with two windows" {
    // From iasl: Scope (\_SB) { Device (MSI0) { PRP0001, Memory32Fixed
    // 0x10050000 0x1000, Interrupt 40, compatible "harbor,msi" } Device (PCI0)
    // { buses 0 to 0, mem 0x40000000 0x10000000, pref 0x400000000 0x40000000,
    // msi-parent \_SB.MSI0 } }.
    const expected = [_]u8{
        0x10, 0x4f, 0x15, 0x5c, 0x5f, 0x53, 0x42, 0x5f, 0x5b, 0x82, 0x4e, 0x07,
        0x4d, 0x53, 0x49, 0x30, 0x08, 0x5f, 0x48, 0x49, 0x44, 0x0d, 0x50, 0x52,
        0x50, 0x30, 0x30, 0x30, 0x31, 0x00, 0x08, 0x5f, 0x55, 0x49, 0x44, 0x00,
        0x08, 0x5f, 0x53, 0x54, 0x41, 0x0a, 0x0f, 0x08, 0x5f, 0x43, 0x52, 0x53,
        0x11, 0x1a, 0x0a, 0x17, 0x86, 0x09, 0x00, 0x01, 0x00, 0x00, 0x05, 0x10,
        0x00, 0x10, 0x00, 0x00, 0x89, 0x06, 0x00, 0x01, 0x01, 0x28, 0x00, 0x00,
        0x00, 0x79, 0x00, 0x08, 0x5f, 0x44, 0x53, 0x44, 0x12, 0x37, 0x02, 0x11,
        0x13, 0x0a, 0x10, 0x14, 0xd8, 0xff, 0xda, 0xba, 0x6e, 0x8c, 0x4d, 0x8a,
        0x91, 0xbc, 0x9b, 0xbf, 0x4a, 0xa3, 0x01, 0x12, 0x20, 0x01, 0x12, 0x1d,
        0x02, 0x0d, 0x63, 0x6f, 0x6d, 0x70, 0x61, 0x74, 0x69, 0x62, 0x6c, 0x65,
        0x00, 0x12, 0x0e, 0x01, 0x0d, 0x68, 0x61, 0x72, 0x62, 0x6f, 0x72, 0x2c,
        0x6d, 0x73, 0x69, 0x00, 0x5b, 0x82, 0x46, 0x0d, 0x50, 0x43, 0x49, 0x30,
        0x08, 0x5f, 0x48, 0x49, 0x44, 0x0d, 0x50, 0x4e, 0x50, 0x30, 0x41, 0x30,
        0x38, 0x00, 0x08, 0x5f, 0x43, 0x49, 0x44, 0x0d, 0x50, 0x4e, 0x50, 0x30,
        0x41, 0x30, 0x33, 0x00, 0x08, 0x5f, 0x55, 0x49, 0x44, 0x00, 0x08, 0x5f,
        0x53, 0x45, 0x47, 0x00, 0x08, 0x5f, 0x42, 0x42, 0x4e, 0x00, 0x08, 0x5f,
        0x43, 0x43, 0x41, 0x01, 0x08, 0x5f, 0x43, 0x52, 0x53, 0x11, 0x4e, 0x05,
        0x0a, 0x5a, 0x88, 0x0d, 0x00, 0x02, 0x0c, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x87, 0x17, 0x00, 0x00, 0x0c, 0x01,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x40, 0xff, 0xff, 0xff, 0x4f,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x8a, 0x2b, 0x00, 0x00,
        0x0c, 0x07, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0xff, 0xff, 0xff, 0x3f, 0x04, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x40, 0x00, 0x00, 0x00, 0x00, 0x79, 0x00, 0x08, 0x5f, 0x44, 0x53,
        0x44, 0x12, 0x32, 0x02, 0x11, 0x13, 0x0a, 0x10, 0x14, 0xd8, 0xff, 0xda,
        0xba, 0x6e, 0x8c, 0x4d, 0x8a, 0x91, 0xbc, 0x9b, 0xbf, 0x4a, 0xa3, 0x01,
        0x12, 0x1b, 0x01, 0x12, 0x18, 0x02, 0x0d, 0x6d, 0x73, 0x69, 0x2d, 0x70,
        0x61, 0x72, 0x65, 0x6e, 0x74, 0x00, 0x5c, 0x2e, 0x5f, 0x53, 0x42, 0x5f,
        0x4d, 0x53, 0x49, 0x30,
    };
    const compat = [_][]const u8{"harbor,msi"};
    var buf: [1024]u8 = undefined;
    const got = buildPciScope(&buf, .{
        .bus_end = 0,
        .mem = .{ .min = 0x4000_0000, .len = 0x1000_0000 },
        .pref = .{ .min = 0x4_0000_0000, .len = 0x4000_0000 },
        .msi = .{
            .name = "MSI0".*,
            .uid = 0,
            .mem = &.{.{ .base = 0x1005_0000, .size = 0x1000 }},
            .irqs = &.{40},
            .props = &.{.{ .key = "compatible", .value = .{ .strs = &compat } }},
        },
    });
    try std.testing.expectEqualSlices(u8, &expected, got);
}

test "buildPciScope matches iasl for a host bridge with 256 buses, one window and no MSI device" {
    // From iasl: Scope (\_SB) { Device (PCI0) { buses 0 to 0xff, mem
    // 0x40000000 0x40000000 } }.
    const expected = [_]u8{
        0x10, 0x48, 0x07, 0x5c, 0x5f, 0x53, 0x42, 0x5f, 0x5b, 0x82, 0x4f, 0x06,
        0x50, 0x43, 0x49, 0x30, 0x08, 0x5f, 0x48, 0x49, 0x44, 0x0d, 0x50, 0x4e,
        0x50, 0x30, 0x41, 0x30, 0x38, 0x00, 0x08, 0x5f, 0x43, 0x49, 0x44, 0x0d,
        0x50, 0x4e, 0x50, 0x30, 0x41, 0x30, 0x33, 0x00, 0x08, 0x5f, 0x55, 0x49,
        0x44, 0x00, 0x08, 0x5f, 0x53, 0x45, 0x47, 0x00, 0x08, 0x5f, 0x42, 0x42,
        0x4e, 0x00, 0x08, 0x5f, 0x43, 0x43, 0x41, 0x01, 0x08, 0x5f, 0x43, 0x52,
        0x53, 0x11, 0x2f, 0x0a, 0x2c, 0x88, 0x0d, 0x00, 0x02, 0x0c, 0x00, 0x00,
        0x00, 0x00, 0x00, 0xff, 0x00, 0x00, 0x00, 0x00, 0x01, 0x87, 0x17, 0x00,
        0x00, 0x0c, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x40, 0xff,
        0xff, 0xff, 0x7f, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x40, 0x79,
        0x00,
    };
    var buf: [1024]u8 = undefined;
    const got = buildPciScope(&buf, .{
        .bus_end = 0xff,
        .mem = .{ .min = 0x4000_0000, .len = 0x4000_0000 },
        .pref = null,
        .msi = null,
    });
    try std.testing.expectEqualSlices(u8, &expected, got);
}

test "buildPciScope matches iasl for windows with a translation" {
    // From iasl: Scope (\_SB) { Device (PCI0) { buses 0 to 0, mem bus
    // 0x40000000 cpu 0x60000000 0x10000000, pref bus 0x80000000 cpu
    // 0x480000000 0x10000000 } }. The pref window is a QWordMemory, because
    // its translation does not fit 32 bits.
    const expected = [_]u8{
        0x10, 0x47, 0x0a, 0x5c, 0x5f, 0x53, 0x42, 0x5f, 0x5b, 0x82, 0x4e, 0x09,
        0x50, 0x43, 0x49, 0x30, 0x08, 0x5f, 0x48, 0x49, 0x44, 0x0d, 0x50, 0x4e,
        0x50, 0x30, 0x41, 0x30, 0x38, 0x00, 0x08, 0x5f, 0x43, 0x49, 0x44, 0x0d,
        0x50, 0x4e, 0x50, 0x30, 0x41, 0x30, 0x33, 0x00, 0x08, 0x5f, 0x55, 0x49,
        0x44, 0x00, 0x08, 0x5f, 0x53, 0x45, 0x47, 0x00, 0x08, 0x5f, 0x42, 0x42,
        0x4e, 0x00, 0x08, 0x5f, 0x43, 0x43, 0x41, 0x01, 0x08, 0x5f, 0x43, 0x52,
        0x53, 0x11, 0x4e, 0x05, 0x0a, 0x5a, 0x88, 0x0d, 0x00, 0x02, 0x0c, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x87, 0x17,
        0x00, 0x00, 0x0c, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x40,
        0xff, 0xff, 0xff, 0x4f, 0x00, 0x00, 0x00, 0x20, 0x00, 0x00, 0x00, 0x10,
        0x8a, 0x2b, 0x00, 0x00, 0x0c, 0x07, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x80, 0x00, 0x00, 0x00, 0x00, 0xff, 0xff,
        0xff, 0x8f, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x04, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00, 0x00, 0x00, 0x00, 0x79, 0x00,
    };
    var buf: [1024]u8 = undefined;
    const got = buildPciScope(&buf, .{
        .bus_end = 0,
        .mem = .{ .min = 0x4000_0000, .len = 0x1000_0000, .tra = 0x2000_0000 },
        .pref = .{ .min = 0x8000_0000, .len = 0x1000_0000, .tra = 0x4_0000_0000 },
        .msi = null,
    });
    try std.testing.expectEqualSlices(u8, &expected, got);
}
