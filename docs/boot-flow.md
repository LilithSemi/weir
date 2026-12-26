# Boot flow

This is the path from reset to a running operating system. Each stage has its own
doc for the detail. This one shows how they fit together.

```mermaid
flowchart TD
    reset([Reset])
    fsbl["First-stage boot loader<br/>train the DDR, load the firmware into DRAM"]
    main["Main firmware (M-mode)<br/>discover, console, ACPI, variables,<br/>time, measured boot, storage"]
    osboot["Boot the OS (S-mode)<br/>build the UEFI environment,<br/>pick a boot source, enter it in S-mode"]
    os["Operating system (S-mode)<br/>Weir stays resident in M-mode as the SBI provider"]

    reset -->|SoC needs DDR training| fsbl --> main
    reset -->|DDR calibrated in hardware, or QEMU| main
    main --> osboot --> os
```

## Stage 1: first-stage boot loader

When the SoC needs the CPU to train its DDR, the first-stage boot loader (FSBL)
runs first. It trains the DDR, copies the main firmware from flash into DRAM,
measures it, and jumps to it. A SoC that calibrates its DDR in hardware, and
QEMU, skip this stage and start the main firmware directly. See
[fsbl.md](fsbl.md).

## Stage 2: main firmware bring-up

The main firmware starts in M-mode at its reset vector, which clears `.bss` and
calls the bring-up. Only the boot hart runs it. The other harts wait for the SBI
to start them. The bring-up runs in this order:

1. **Discover the platform.** Read the device tree and find the peripheral
   addresses. This happens before the console, so the console uses the UART the
   tree reports.
2. **Console.** Bring up the UART and print the banner. Then, on a tree with an
   AIA root APLIC, Weir gives each delegated source to the child domain and sets
   the MSI addresses of the machine and supervisor IMSIC files.
3. **ACPI.** Build the ACPI tables, or read the tables QEMU prepared. See
   [acpi.md](acpi.md).
4. **Variables.** Bring up the UEFI variable store, backed by flash when present.
5. **Time.** Bind an RTC, or start a software clock at the UNIX epoch.
6. **Measured boot.** Start the TPM and measure the firmware into PCR 0. If the
   FSBL already measured it, record that digest instead. See
   [measured-boot.md](measured-boot.md).
7. **Storage.** Discover the block devices: virtio-blk, an SD host, or an SD card
   on each SPI master.

## Stage 3: boot the operating system

The firmware builds the UEFI environment: the System Table, the Boot and Runtime
Services, and the configuration table with the ACPI, SMBIOS, and device-tree
pointers. See [uefi.md](uefi.md).

If `OsIndications` asks for firmware setup, the setup entry starts first. See
[uefi.md](uefi.md#firmware-setup).

Then Weir reads the keys at boot. With `Timeout` at 0 or not set, Weir does not
wait. It reads the bytes that wait on the console now. With `Timeout` set, it
prints one line and waits that many seconds for a key. A value of `0xFFFF`
waits with no end. Any other byte ends the wait, and the boot goes on in the
normal order. These keys change the order:

- ESC starts the Weir Shell first. A build with no apps volume has no shell, so
  ESC only prints a line.
- F12 (`ESC [ 2 4 ~`) starts the boot manager entry first.
- F2 (`ESC O Q` or `ESC [ 1 2 ~`) starts the setup entry first. Until a setup
  app exists, it is the Weir Shell.
- A key that a `Key####` variable names starts its `Boot####` option first.
  ESC always starts the Weir Shell.

After an ESC, Weir waits 50 ms for more bytes, so a lone ESC is different from
a key sequence. Weir drops the other bytes, and the bytes that come in the 50 ms
after the key. An RCP REBOOT request with the `shell` mode also starts the
shell first. See [apps.md](apps.md).

It then tries the boot sources in priority order:

1. The boot manager. It boots the `Boot####` options, then on each device an
   extlinux file or the removable-media fallback. See
   [The boot options](#the-boot-options).
   A build with the netboot adds a disk image from a server to the block
   devices when no other device has a bootable image. See
   [netboot.md](netboot.md).
2. A PE image at sector 0 of a disk.
3. An embedded PE application.
4. An embedded S-mode ELF payload.
5. The Weir Shell, `\EFI\apps\shell.efi` on the embedded apps volume, when it
   did not run first. Weir turns console input on before it starts the shell.

The firmware loads the chosen image and enters it in S-mode, with the boot hart
ID and the device-tree pointer. An EFI image that returns from its entry or
calls Exit, before ExitBootServices, comes back to Weir. Weir then clears the
UEFI state and goes on with the next entry. This is also true for a PE image
from sector 0 and the embedded PE application.
On a device, a returned image goes on to the next choice on the same device
(see [The boot options](#the-boot-options)). After ExitBootServices, a return
causes a shutdown. A return of an ELF payload also causes a shutdown. If no
entry is left, Weir halts.

## Boot a kernel from an extlinux file

The boot manager can start a Linux kernel directly from an extlinux
configuration file, with no boot loader between Weir and the kernel. On a board
with little RAM, this saves the memory and the time of a boot loader.

### The boot options

The boot manager tries the entries in this order:

1. The `Boot####` option that `BootNext` names. Weir deletes `BootNext` before
   it boots the option, so the option boots once.
2. Each option in `BootOrder`. Weir skips an option that is not active, and an
   option that is not in the boot category. An app option starts only from a
   key, from `BootNext` or from firmware setup.
3. On each device, `\extlinux\extlinux.conf`, then
   `\boot\extlinux\extlinux.conf`, then the removable-media fallback
   `\EFI\BOOT\BOOTRISCV64.EFI`. When the ESP has no
   `\EFI\BOOT\BOOTRISCV64.EFI`, Weir boots `\EFI\BOOT\Image` if it is there.
   See [Boot a Linux Image](#boot-a-linux-image).

Before Weir starts a `Boot####` option, it sets `BootCurrent` to the option
number. The option data becomes the load options of the image. An option with
no option data gives the image no load options. Thus an `efibootmgr` option
that starts a Linux image must hold the kernel command line, for example
`efibootmgr -u 'console=ttyS0 root=...'`. If not, Linux starts with no
console arguments. When the image returns, Weir deletes `BootCurrent`. Weir
prints a `[boot]` line with the reason for each option that it skips.

The device path of an option can name:

- A GPT partition, by the unique partition GUID in a Hard Drive node.
  `efibootmgr` writes this form.
- A disk, by the device path that Weir gives the disk.
- The apps volume.
- Only a file. Weir then uses the first device whose ESP has the file.

When the extlinux entry cannot be used, Weir prints one `[boot] extlinux:` line
that gives the reason and tries the fallback. When there is no extlinux file,
Weir prints nothing for it.

### The keys Weir reads

- `default <label>` selects the entry. With no `default`, or with a `default`
  that names no label, Weir uses the first `label`.
- `label <name>` starts an entry.
- `kernel <path>` or `linux <path>` gives the kernel.
- `initrd <path>` gives the initrd. Weir uses only the first initrd.
- `append <args>` gives the kernel command line.

Keywords are not case sensitive. A path that starts with `/` starts at the root
of the ESP. Other paths start at the directory of the configuration file. A
`..` that goes above the root is an error. The file can be at most 16 KiB, and
a line at most 1024 bytes.

Weir ignores the menu keys, such as `timeout`, `prompt`, `menu`, `ui` and
`ontimeout`. It also ignores `fdt`, `fdtdir`, `devicetree` and `fdtoverlays`,
because Weir gives the kernel its own device tree. It does not support
`include`.

### The kernel

The kernel must have the EFI stub, because Weir loads it as a PE image. When the
image does not fit in the first image window, the large memory layout loads it
in RAM above the file staging buffer. Weir reads the initrd into the page pool,
at the first 2 MiB boundary after the kernel, and gives it to the stub through
`LoadFile2`. In the large memory layout, a kernel in the first image window
ends below the page pool, and the initrd then starts at the start of the page
pool. If the initrd does not fit in RAM, the kernel boots without it.
The `append` text becomes the load options of the kernel image. With no
`append`, the kernel gets no load options.

Weir measures the configuration file and the command line into PCR 5, and the
kernel and the initrd into PCR 4.

### Example

```
default nixos
timeout 30

label nixos
  linux ../nixos/kernel.efi
  initrd ../nixos/initrd
  append console=ttyS0 earlycon=sbi root=/dev/vda2
```

Weir prints these lines when it boots this entry:

```
[boot] extlinux: \extlinux\extlinux.conf, label nixos
[boot] extlinux: kernel \nixos\kernel.efi, 43551232 bytes
[boot] ESP published via Simple File System
[boot] extlinux: append console=ttyS0 earlycon=sbi root=/dev/vda2
[boot] extlinux: initrd \nixos\initrd, 25839441 bytes
```

## Boot a Linux Image

A Linux format riscv64 Image boots with no EFI tables. Weir checks its 64
byte header: the `RSC\x05` magic at 0x38, and an image size that is not less
than the file size. An image size of 0 means the file size. Weir loads the
Image at a 2 MiB aligned address plus `text_offset` and starts it in S-mode.
a0 is the boot hart and a1 is a device tree. satp is 0 and sstatus.SIE is 0.
The SBI stays: the debug console, the timer, IPI, HSM and system reset. The
other harts wait in HSM until the kernel starts them.

Two more files on the ESP are optional:

- `\EFI\BOOT\initrd` goes into a block of free RAM of its size. The tree
  gets `linux,initrd-start` and `linux,initrd-end` in `/chosen`. When the
  file does not fit in free RAM, or the tree has no room beside it, the Image
  boots with no initrd.
- `\EFI\BOOT\cmdline` holds one line of at most 1024 bytes. It becomes
  `/chosen/bootargs`. An empty file gives an empty `bootargs`. With no file,
  the tree keeps its `bootargs`.

The tree gets a `/reserved-memory` child with `reg` for the firmware window,
the Image, the initrd and the tree. Each framebuffer in RAM gets a
`framebuffer` child, because the display keeps its scanout after the hand-off.
A framebuffer that the SoC tree reserves with `memory-region` gets no second
child. The firmware window and the framebuffers have `no-map`, so the kernel
can read the others through its linear map. After the tree edit, Weir measures
the Image and the initrd into PCR 4, and the path and the command line into
PCR 5.

Before the kernel starts, Weir stops the boot devices as ExitBootServices
does.

## After hand-off

The operating system runs in S-mode. Weir stays resident in M-mode as the SBI
provider. When the OS makes an `ecall`, the trap handler routes it to the SBI,
which services it and returns to S-mode. See [sbi.md](sbi.md).

The tree that the OS gets has the machine-level IMSIC and APLIC nodes disabled.
On a hart with Smstateen, Weir sets the IMSIC, AIA and CSRIND bits of
`mstateen0`, so the OS can use its IMSIC file.
