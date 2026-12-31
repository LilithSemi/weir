//! The TPM device. Brings up the TIS interface and extends PCRs.

const tis = @import("tis.zig");
const tpm2 = @import("tpm2.zig");
const console = @import("../console/console.zig");
const platform = @import("../platform.zig");

var available = false;

pub fn isAvailable() bool {
    return available;
}

/// Brings up the TPM. Gives false when the platform has none or it does not
/// answer, and the boot goes on with no TPM.
pub fn init() bool {
    // Only touch the TPM if the platform advertises one: probing an unmapped bus
    // faults.
    if (!platform.tpmPresent()) {
        console.out.writeAll("[tpm] no TPM in platform description. Measured boot disabled\n") catch {};
        return false;
    }
    tis.setBase(platform.tpmBase());
    if (!tis.present()) {
        console.err.writeAll("[tpm] TPM advertised but not responding. Measured boot disabled\n") catch {};
        return false;
    }
    if (!tpm2.startup()) {
        console.err.writeAll("[tpm] startup failed. Measured boot disabled\n") catch {};
        return false;
    }
    available = true;
    console.out.writeAll("[tpm] TPM 2.0 ready. Measured boot active\n") catch {};
    return true;
}

pub fn extend(pcr: u32, digest: *const [tpm2.SHA256_LEN]u8) bool {
    return available and tpm2.pcrExtend(pcr, digest);
}

pub fn printHex(d: []const u8) void {
    for (d) |b| console.out.print("{x:0>2}", .{b}) catch {};
}

/// Reads `pcr` back and prints the start of it.
pub fn printPcr(pcr: u32) void {
    var value: [tpm2.SHA256_LEN]u8 = undefined;
    if (!tpm2.pcrRead(pcr, &value)) {
        console.err.writeAll("[tpm] PCR read failed\n") catch {};
        return;
    }
    console.out.print("[tpm] PCR{d} readback sha256:", .{pcr}) catch {};
    printHex(value[0..8]);
    console.out.writeAll("...\n") catch {};
}
