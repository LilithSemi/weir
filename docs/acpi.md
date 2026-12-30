# ACPI

Weir gives the OS ACPI tables so it can enumerate the platform without a device
tree. The OS finds the tables through the ACPI RSDP in the UEFI configuration
table. The code lives in `src/acpi/`, and it builds the tables with `almanac`,
conduit's ACPI table builder.

Weir uses the hardware-reduced ACPI model, which fits a RISC-V platform.

## Two sources

Weir builds ACPI tables one of two ways, depending on the platform.

**On QEMU**, Weir reads the tables QEMU already prepared. It runs QEMU's fw_cfg
table-loader (`src/acpi/qemu.zig`), which lays QEMU's DSDT, FADT, MADT, and RHCT
into memory and links them. These match the emulated machine exactly.

**On real hardware**, Weir builds the tables itself (`src/acpi/acpi.zig`). It
lays a minimum set into a static buffer and stamps every checksum:

- RSDP, which points at the XSDT.
- XSDT, which lists the FADT, the MADT, the RHCT, the PPTT, the SPCR, the MCFG,
  the SSDT and the BGRT.
- FADT, hardware-reduced, whose `X_DSDT` points at the DSDT. It claims ACPI 6.6,
  the first revision that defines the RISC-V MADT structures below.
- MADT, one RINTC per hart plus the PLIC structure, or the IMSIC and APLIC
  structures on a tree with an AIA (see AIA below).
- RHCT, the hart timebase, ISA string and MMU type.
- PPTT, one package with a node for each hart. Each hart node names its own L1
  instruction and data caches when the cpu nodes of the device tree give them.
- SPCR, the 16550 console.
- MCFG and SSDT, only when the device tree has a `pci-host-ecam-generic` node.
  The MCFG gives the ECAM region of segment 0. The SSDT has the `PCI0` host
  bridge with its bus range and memory windows. When the bridge has a
  `harbor,msi` `msi-parent`, the SSDT also has the `MSI0` device, and the
  `PCI0` `_DSD` names it as `msi-parent`.
- BGRT, the boot splash and its place on the first display that shows it.
  Only when a splash is on a screen. The BMP is copied into the ACPI pool. The
  pool of a board with less than 128 MiB of RAM is too small for it, and then
  there is no BGRT.

When the board file gives `.cpu.clock_hz`, the DSDT also has `\_SB._OSC` and
one `ACPI0007` processor device for each hart, with the RINTC uid as `_UID`.
`_OSC` accepts only the CPPC bits. Each processor has a `_CPC` (revision 3)
with the fixed values of the SBI CPPC extension (see [sbi.md](sbi.md)). The
desired perf and the delivered counter are SBI registers, and the reference
counter is the `time` CSR. Linux then binds `cppc_cpufreq` and shows the
clock.

With `-Daml`, the provided DSDT must have the processor devices, named
`\_SB.C000`, `\_SB.C001` and so on in hart order, and no `\_SB._OSC`. Weir
then adds an SSDT with `\_SB._OSC` and a `_CPC` in each processor.

## Interrupts

On the ACPI path the OS gets the PLIC's GSI base, source count, register window
and context map from the MADT, not from the DSDT. So the MADT must agree with
the hardware. Weir reads the values from the device tree (`src/soc.zig`): the
PLIC node's `reg` and `riscv,ndev`, and its `interrupts-extended`, which lists
the PLIC contexts in context order.

Each hart gets exactly one RINTC. Its external interrupt controller ID names the
PLIC context that drives that hart's **supervisor** external interrupt, because
the OS runs in S-mode. Weir keeps the machine context of the same hart for
itself. A second RINTC for one hart would make the OS see a CPU that does not
exist.

The PLIC's GSI base in the MADT must equal the `_GSB` of the PLIC device in the
DSDT. The OS matches the two to attach the MADT record to the DSDT device. A
DSDT whose PLIC device has no `_GSB` breaks that link, and then the OS never
probes the PLIC.

The CLINT has no ACPI interrupt binding on purpose. Weir owns it in M-mode and
gives the OS its timer through SBI.

The DSDT is the raw AML blob the board supplies with `-Daml`. Weir references it
in place. It does not generate AML.

## TPM

When the platform has a TPM and the ACPI table set has no TPM2 table, Weir
synthesizes one and points it at the TCG event log. So the OS finds the log and
can extend the measured-boot chain Weir started.

## Identity

Weir stamps the tables with the OEM ID `MIDSTL` and the OEM table ID `WEIR`.

## AIA

When the device tree has a supervisor-level IMSIC, the MADT describes the AIA
and has no PLIC structure:

- Each RINTC gives the address and size of the supervisor interrupt file of its
  hart. The external interrupt controller ID is 0.
- One IMSIC structure gives the interrupt identities and the hart and guest
  index bits.
- One APLIC structure gives the supervisor-level APLIC domain, with GSI base 0.

The DSDT has a RSCV0002 device with `_GSB` 0 for the supervisor-level APLIC.
The IMSIC nodes and the machine-level AIA nodes get no device. A device
interrupt is its APLIC source number, so its GSI is that number.

The build stops with an error when the tree has more than one
supervisor-level APLIC, when that APLIC does not send its MSIs to the
supervisor-level IMSIC, when an IMSIC has no `riscv,num-ids`, or when a hart
is not in the `interrupts-extended` of the supervisor-level IMSIC.
