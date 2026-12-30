# Building

Weir builds with Zig 0.16 and needs no other build tools. The `qemu` target also
needs qemu-system-riscv64. The repository is a Nix flake, so `nix develop` gives
you a shell with both.

```
nix develop          # optional: a shell with Zig and QEMU
zig build            # build the firmware and the FSBL
zig build qemu       # boot under qemu-system-riscv64 -machine virt
```

`zig build` installs to `zig-out/bin`:

- `weir-firmware.elf` - the linked firmware, for debugging.
- `weir-firmware.bin` - the flat image for QEMU `-bios`.
- `weir-firmware-packed.bin` - the flat image with the header the FSBL reads.
- `weir-fsbl.bin` - the first-stage boot loader. The build makes it only when
  the tree has a `river-fsbl` partition.

To run these on QEMU or write them to a board, see [flashing.md](flashing.md).

## Build options

Pass a board's device tree with `-Ddtb` to build for real hardware:

```
zig build -Ddtb=board.dtb
```

| Option | Meaning |
| --- | --- |
| `-Ddtb=PATH` | Device tree. Weir reads its SoC addresses from it at compile time. For a Tenstorrent Blackhole X280 tile, see [blackhole.md](blackhole.md). |
| `-Daml=PATH` | ACPI DSDT AML blob to embed. |
| `-Dpayload=PATH` | An S-mode ELF payload to embed and jump to. |
| `-Dpe-app=PATH` | A PE32+ EFI application to embed and load. |
| `-Ddisk-boot` | Read the boot PE off a disk, not an embedded blob. |
| `-Dboot-manager` | Boot through the ESP boot manager (GPT, FAT, BootOrder). |
| `-Dvar-selftest` | Test the EFI variable store at each boot. See [testing.md](testing.md). |
| `-Drt-selftest` | Test the variable services after `ExitBootServices`, then stop. See [testing.md](testing.md). |
| `-Dserial-update` | Offer the serial update mode before the boot manager. See [serial-update.md](serial-update.md). |
| `-Dnetboot-first` | Do the netboot before the block devices. Used only with a modem node in the device tree. See [netboot.md](netboot.md). |
| `-Drcp` | Run the RCP server when the host asks for it over JTAG. See [rcp.md](rcp.md). |
| `-Dapps=NAME` | Build the in-tree app `apps/NAME` into the apps volume. Give it again for each app. The default is `shell` and `bootmgr`. See [apps.md](apps.md). |
| `-Dapp-files=PATH` | Add a prebuilt EFI file to `\EFI\apps` of the apps volume. See [apps.md](apps.md). |
| `-Dstartup-nsh=PATH` | Add a file as `\startup.nsh` of the apps volume. See [apps.md](apps.md). |
| `-Dboot-splash=PATH` | BMP image drawn at the center of each display at boot. Default `assets/boot-splash.bmp`. See [device-tree.md](device-tree.md#displays). |
| `-Dinitrd=PATH` | An initramfs to serve the kernel through LoadFile2. |
| `-Dboard-info=PATH` | Board identity (zon) for the SMBIOS tables. See [smbios.md](smbios.md). |
| `-Dbios-date=DATE` | SMBIOS BIOS release date, as MM/DD/YYYY. Default is the date in the version, else the build day in UTC. |

`-Drt-selftest` ends the boot after the test. It writes two variables that stay
in the store.

The build runs `tools/rtcheck.zig` on the linked ELF. It fails when the runtime
stubs reach outside the runtime region.
