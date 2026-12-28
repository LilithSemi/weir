# fwupd

fwupd on Linux can write a new Weir to the `river-firmware` flash partition
with its MTD plugin. Weir gives fwupd an instance ID from the SMBIOS tables and
the installed version in a uSWID blob in the image.

## Instance ID

fwupd makes the instance ID from the type 1 manufacturer, the type 1 product
and the name of the MTD partition. fwupd changes each run of space and
`_&/\-(),` to one `-`. For the KC705 board file the ID is:

```
MTD\VENDOR_Lilith-Semiconductor&PRODUCT_Estuary-V1-KC705&NAME_river-firmware
```

The product is `<soc.family> <soc.variant> (<board.name>)` from the board file,
for example `Estuary V1 (KC705)`. fwupd makes one `-` of the ` (` and drops the
`)` at the end, so the ID has `Estuary-V1-KC705`.
See [smbios.md](smbios.md#board-identity). A build with no board file uses the
device tree `model` as the product, so that ID can change. fwupd also makes
`MTD\VENDOR_Lilith-Semiconductor&NAME_river-firmware`, which has no product.

`zig build test` checks the ID of each board file in `test/boards`.
When you add a board file there, give it a named import for table.zig in
`build.zig` and add its ID to `board_files` in `src/smbios/table.zig`.

## Version

At build time Weir makes a uSWID blob from the build version (`-Dversion`, the
default is the version in `build.zig.zon`). It has a uSWID header of version 3
and one coSWID tag in CBOR:

- `software-version` is major.minor.patch, with the semver version scheme.
- `summary` is the full build version, with its prerelease and build parts.
- `tag-id` is a UUID made from the type 1 product. It does not change with the
  version.
- `entity` is Lilith Semiconductor (`lilithsemi.com`), the tag creator and the
  software creator.

The linker puts the blob at offset 0x100 of `weir-firmware.bin`, after the reset
entry and before all other code and data. The slot is 0x200 bytes. The packed image starts with an
8-byte header, so the blob is at offset 0x108 of the partition. The build fails
when the blob is not at 0x100 or is larger than the slot.

The type 0 BIOS version is the same major.minor.patch. With
`smbios-version-fallback`, fwupd uses it when it cannot read the blob.

## Quirk file

River puts the quirk file in the OS image. These are the values for the KC705:

```
[MTD\VENDOR_Lilith-Semiconductor&PRODUCT_Estuary-V1-KC705&NAME_river-firmware]
Plugin = mtd
FirmwareGType = FuUswidFirmware
MtdMetadataOffset = 0x108
MtdMetadataSize = 0x200
Flags = smbios-version-fallback
```

The update payload is `weir-firmware-packed.bin`. fwupd writes it from offset 0
of the partition.

To check the blob of a build, see [testing.md](testing.md#fwupd).

## UEFI capsule

`zig build capsule` gives `bin/weir-firmware.cap`, and `zig build` installs it
too. It is a UEFI firmware management capsule that holds the packed image. The
capsule has the image type ID of the board, which is the uSWID `tag-id`, and a
small header with the version, the length and a CRC-32 of the image.

The ESRT entry of Weir has these values:

- `FwClass` is the `tag-id` of the blob.
- `FwType` is 1, system firmware.
- `FwVersion` is `major << 16 | minor << 8 | patch`. Version 0.1.0 is
  `0x00000100`. The build fails when the minor or patch number is more than 255.

fwupd sees two devices for the firmware: the MTD device and the UEFI device.
River's quirk file selects the one that does the update. Capsules are not
signed yet. A capsule does not write the flash while a FlashLock variable
locks the partition.

UpdateCapsule writes the image before it returns, and works only before
ExitBootServices. fwupd-efi (riscv64) calls it from its EFI app before the OS
starts. After ExitBootServices, UpdateCapsule and QueryCapsuleCapabilities give
`EFI_UNSUPPORTED`. QueryCapsuleCapabilities gives a maximum size of the region
size plus 4 KiB and a cold reset. The ESRT has one entry. Its last attempt
version and status come from the `WeirCapsuleResult` variable, which M-mode
writes after each capsule. With no variable, both are 0.

### Capsule on disk

When Weir has a firmware region, OsIndicationsSupported has bit 2,
`EFI_OS_INDICATIONS_FILE_CAPSULE_DELIVERY_SUPPORTED`. The OS puts a capsule in
`\EFI\UpdateCapsule` on the ESP and sets bit 2 in OsIndications. At the next
boot, Weir clears the bit, then applies the capsules from the ESP of each disk.
On each ESP, Weir takes at most 8 files in directory order, then sorts them by
name and applies them in that order. The other files wait until the OS sets
bit 2 again. Weir deletes each file after it tries it, also when the capsule
fails, and keeps the result in `WeirCapsuleResult`. A file that is not a Weir
capsule gets `invalid_format`. After one or more files, Weir does a cold reset.
A file that is larger than the staging buffer stays and Weir does not try it.
The ESP must be on a disk that Weir can write.
