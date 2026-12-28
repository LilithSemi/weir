# SMBIOS

Weir publishes SMBIOS (DMI) tables so the OS can report the board identity. The
code lives in `src/smbios/`.

Weir builds a small SMBIOS 3.6 structure table behind a 64-bit (SMBIOS 3)
entry point. The OS finds the entry point through the SMBIOS3 GUID in the UEFI configuration table.
Linux's DMI scanner reads it and fills `/sys/class/dmi/id`, so `dmidecode` and
the kernel see real board information.

## Structures

Weir builds the structures the DMI core needs:

- BIOS information (type 0). The version is the Weir version as
  major.minor.patch, for example `0.1.0`. fwupd can use it when it cannot read
  the version from the flash.
- System information (type 1).
- Baseboard.
- Chassis.
- Processor.
- Cache information (type 7), one for each L1 cache that the cpu nodes of the
  device tree give with `i-cache-size` or `d-cache-size`, the line size and the
  `i-cache-sets` or `d-cache-sets` property. A cache with no sets property is
  not shown, in the PPTT or in a type 7. The PPTT carries the same caches. The
  processor names the data cache. A cache under 1 KiB gets no type 7.
- Memory.
- Onboard devices extended information (type 41), for the Ethernet, WiFi and
  SD devices that the device tree gives.
- Processor additional information (type 44), with the RISC-V hart ID, one for
  each hart.
- OEM strings (type 11), when the board file names an FPGA part or the device
  tree has a `harbor,spi-flash-port` node with partitions.

## Flash partitions for Linux

Under ACPI, Linux does not read the flash partitions from the device tree. Weir
puts the partitions of the `harbor,spi-flash-port` node in two OEM strings as a
`mtdparts=` argument:

```
io.systemd.boot.kernel-cmdline-extra=mtdparts=harbor-spi-flash:11M(fpga-bitstream),1M(river-fsbl),2M(river-firmware),256k(river-vars)
io.systemd.stub.kernel-cmdline-extra=mtdparts=harbor-spi-flash:11M(fpga-bitstream),1M(river-fsbl),2M(river-firmware),256k(river-vars)
```

systemd-boot adds the first one to the command line of each type 1 entry. The
systemd stub adds the second one for a unified kernel image. The mtd id is the
`label` of the port node, or `harbor-spi-flash`, the name that the Harbor
Linux driver gives the flash. A partition with `read-only` gets `ro`. A tree
with no port node gets no string, because Linux has no driver for the flash then.
The kernel needs `CONFIG_MTD_CMDLINE_PARTS`.

## Board identity

Weir assembles the structure table at compile time. The board identity comes
from a zon file. Harbor writes this file next to the device tree, and you pass
it with `-Dboard-info`:

```
zig build -Ddtb=board.dtb -Dboard-info=board.board.zon
```

Every field is optional. Without the file, or without `soc` and `board.name`,
the type 1 product is the `model` of the device tree root.

| Field | SMBIOS use |
| --- | --- |
| `vendor` | Manufacturer in types 1, 2, 3, and in 17 when the SoC reads no SPD. Types 0 and 4 always name Lilith Semiconductor, the maker of the firmware and the core. |
| `product` | Product name in type 1, and in type 2 when `board` is not set. Without it, the product is `<soc.family> <soc.variant> (<board.name>)`, for example `Estuary V1 (KC705)`. fwupd puts the product in the instance ID of the flash partition, so keep it the same for a board. |
| `family`, `version`, `sku` | Type 1. |
| `chassis_type` | Type 3, for example `.desktop` or `.embedded_pc`. |
| `soc` | `family` and `variant` of the SoC, for the type 1 product. |
| `cpu` | Type 4: `model`, `isa`, `harts`, `clock_hz`. An empty `model` uses the `model` of the device tree CPU node. |
| `memory` | One type 17 for each entry: `type`, `form_factor`, `width_bits`, and `size_bytes` or `max_size_bytes`. |
| `board` | `preset` is the type 2 product. `name` goes in the type 1 product. `fpga_part` goes in a type 11 OEM string. |

A soldered memory gives `size_bytes`. A socketed memory gives `max_size_bytes`,
and Weir reports the RAM size it finds at boot as the module size. Only one
memory can take its size from boot.

When the device tree gives `harbor,spd-info-base`, Weir reads the module
identity from the SPD at boot. Type 17 then gets the maker (a JEDEC name, or
`JEDEC 0xBBCC` for a code that Weir does not know), the part number, the
serial number as 8 hexadecimal digits and the rank count. When the SPD read
fails, the maker and the part number are `Unknown`. The board file must then
give one memory or none, soldered or socketed.

On a good SPD read, the type 17 size is the module size from the SPD, also
when the board file gives `size_bytes`. When the controller cannot decode the
SPD, the rank count is 0 and the size stays as the rules above give. When the
SPD gives the module type (SPD byte 3), it sets the form factor: DIMM for
RDIMM, UDIMM and LRDIMM, SODIMM for the SO-DIMM types and Other for the
others. A type of 0, as from a controller that does not give it, keeps the
form factor of the board file.

The serial number and the UUID are different for each unit, so they are not in
the file. When the device tree has a `harbor,unit-id` node and the block has a
valid ID, the type 1 serial number is the ID as 16 hexadecimal digits. The UUID
is then `72696557-HHHH-8000-8000-LLLLLLLLLLLL`, where `HHHH` is the high 16
bits of the ID and `LLLLLLLLLLLL` is the low 48 bits. Without an ID, the serial
number is 16 zeros and the UUID is a fixed value.

## RISC-V note

SMBIOS is architecture-neutral, so the DMI core works on RISC-V today without the
RISC-V additions the spec is still ratifying. Weir tags the processor with the
proposed RV64 family code. Recent `dmidecode` reads it, and older tools ignore
it.
