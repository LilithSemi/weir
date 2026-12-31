# Measured boot

Weir measures the boot chain. Each stage hashes the next stage before it runs
it, and it records the hash in an event log. The operating system reads the
registers and the log, so it can attest to what ran before it. The code is in
`src/measure/`.

## Two backends

A board with a TPM 2.0 extends Platform Configuration Registers (PCRs). The TPM
code is in `src/tpm/`.

A board with an Albion enclave extends reports 0 and 1 of the enclave through the
M-mode gate in `src/sbi/reports.zig`. Only M-mode can use channel 0 of the Albion
mailbox, so all hashes come to the gate. Main Weir gives the SBI extend call as
function 6 of the Weir extension. Register a0 holds the report number. Registers
a1 to a4 hold the 32 byte hash as four little-endian words.

A tree with no `lilithsemi,albion-mailbox` node builds the TPM backend. That
firmware has none of the report code. The build checks this with
`tools/lacks.zig`.

## PCR layout

| PCR | Contents |
| --- | --- |
| 0 | the firmware, and the FSBL stage |
| 1 | the device tree, the ACPI tables, and on Albion the FSBL handoff record |
| 2 | drivers that LoadImage loads |
| 4 | the boot loader, its image, and the initramfs |
| 5 | the boot configuration, such as the boot path |
| 12 | the load options of an image at StartImage, and of the first image |
| 16 | a resettable debug PCR, used by the self-test |

## The chain

1. **Firmware into PCR 0.** If the FSBL already measured the main firmware, it
   passes the digest forward, and Weir records that digest in the log. If not,
   Weir hashes itself into PCR 0.
2. **The handoff record.** On an Albion board, main Weir copies the FSBL handoff
   record and extends the hash of the copy into report 1. The event data is the
   48 bytes of the record, so a verifier checks the digest from the log alone.
   Weir uses the record for the RAM size before the extend. The two steps read
   the same copy, so the digest is of the record that Weir uses.
3. **Separators.** Before the first boot manager event, Weir logs the
   separators one time. A TPM board gets one separator for each of PCR 0 and
   PCR 2 to 7. An Albion board gets one for report 0. The register of PCR 1
   gets its separator in step 7, after the tree and the ACPI tables.
4. **Boot manager points.** The boot manager hashes the boot path into PCR 5. It
   hashes the loaded kernel image and the initramfs into PCR 4. An extlinux
   kernel gets the Authenticode hash. The kernel of the `\EFI\BOOT\Image` path
   gets a plain SHA-256.
5. **LoadImage.** Weir hashes each image that LoadImage reads, before it
   relocates the image. A driver goes to PCR 2 and an application goes to PCR 4.
   A boot services driver has the event type `EV_EFI_BOOT_SERVICES_DRIVER`. A
   runtime driver has `EV_EFI_RUNTIME_SERVICES_DRIVER`. An application has
   `EV_EFI_BOOT_SERVICES_APPLICATION`.
6. **StartImage.** The load options of the image go to PCR 12 as an `EV_IPL`
   event. The event data is the option bytes, as GRUB logs them. The first
   image does not go through StartImage, so the boot manager logs the options
   of its `Boot####` entry in the same way, after the boot loader event.
7. **Before the first program.** Before the first program that Weir starts,
   Weir measures the device tree and each ACPI table into PCR 1, and then logs
   the separator of PCR 1. The tables are the XSDT, each table that it lists,
   and the DSDT that the FADT points at. Weir hashes the tree and the tables
   one time only. When an EFI program or the shell runs first and a Linux Image
   starts later, Weir does not hash the tree again. Weir does not hash a later
   change. A program that changes the tree or a table must measure the change
   itself.
8. **The loaded program continues the chain.** It measures what it loads next
   through the UEFI TCG2 protocol or the CC measurement protocol, which Weir
   provides. With the `PE_COFF_IMAGE` flag, both protocols hash the buffer with
   the Authenticode hash.

The hash of a PE image is the Authenticode hash that `pesign --hash` gives. A
signature does not change it. The Authenticode hash changed the PCR 4 values of
earlier Weir versions. Earlier versions also logged no separators on TPM boards.

Each measurement extends its register and then appends an event to the log. An
extend folds the new hash into the register, so the value depends on every
measurement in order. A change anywhere in the chain changes the final value.

## The report map

An Albion report holds `new = SHA-256(old, hash)`. Each report starts as zeros.
The CC measurement protocol gives each report a register index, and Weir maps
the PCR of an event to a register.

| MR | Report | PCRs |
| --- | --- | --- |
| 0 | none, read only | the enclave hash of main Weir |
| 1 | 1 | 0, 1, 7 |
| 2 | 0 | 2 to 6 and 8 to 15 |

No other PCR has a register. An event for PCR 16 or higher fails on an Albion
board.

## Locks and failures

Reports 0 and 1 lock at ExitBootServices. They also lock before a Linux Image
or an ELF payload starts, because those programs run with no boot services.
After a lock the gate refuses every extend.

The Albion backend prints these lines and no others:

- `[measure] extend failed, reports not usable`
- `[measure] lock failed, reports not usable`
- `[measure] handoff -> report 1`
- `[measure] N events, locked`

A failed extend counts as a failure, also a timeout. After a failed extend the
gate sends one lock, then it refuses every call. The gate does not retry. The
reports are not usable after a failure, and the boot goes on.

## Read the log on Linux

Linux gives the CC event log in `/sys/firmware/acpi/tables/data/CCEL`. It is a
TCG crypto agile log in the SHA-256 bank. Each event has a register index. To
check report 1, fold the events of MR 1. To check report 0, fold the events of
MR 2.

The log has a 64 KiB cap on the size of one event. The protocols refuse a larger
event with `EFI_INVALID_PARAMETER`. Events from Weir carry a short description
and are far below the cap.

## Verifiers

A verifier must require the lock bit. It is bit 0 of byte 52 of the evidence.
Without the lock bit, a program could still extend the reports.

## The TPM interface

Weir talks to the TPM 2.0 over the TIS (TPM Interface Specification) MMIO
interface (`src/tpm/tis.zig`), through a small TPM 2.0 command layer
(`src/tpm/tpm2.zig`). The device tree gives the TIS base address with a
`tcg,tpm-tis-mmio` node.

## The event log

The log is a TCG event log in the SHA-256 bank. A Spec ID Event opens it, then
each measurement adds a `TCG_PCR_EVENT2` entry. The operating system finds the
log through the ACPI TPM2 table on a TPM board, and through the CCEL table on an
Albion board. A change of address needs no OS change.

QEMU's RISC-V ACPI omits the TPM2 table, so Weir synthesizes one when a TPM is
present.

## No backend

When the platform has no TPM and no Albion enclave, Weir disables measured boot
and reports it on the console. The boot continues without a measurement chain.
Weir does no hashing in that case.

## Known limits

- A boot loader that loads a kernel with no LoadImage and no protocol call is not
  measured.
- The ROM self hash of the enclave finds corruption only. It does not stop an
  attacker.
- A debugger with JTAG unlocked can change the machine state.
- The Linux EFI stub defines only a SHA-384 algorithm for its CC log. This log is
  SHA-256, so the stub can refuse it for its own copy. The CCEL table still has
  the log.
- The CC protocol reports CC type 0.
- A full ACPI pool drops the CCEL table. The log stays in its static buffer.
- Any S-mode program can make the ExitBootServices SBI call early. That call
  locks the reports, so they do not get the later events, as after a failed
  extend.
- LoadImage with a source buffer hashes the buffer of the caller, not a copy in
  Weir memory.
