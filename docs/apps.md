# Weir apps

Weir embeds a read-only volume of EFI apps in the firmware image. The first app
is the Weir Shell, a small UEFI shell. It starts when no other boot entry
boots, and it can start the other apps.

## The apps volume

The build packs the volume with `tools/appfs_pack.zig`. The format is in
`src/apps/format.zig`: a 16 byte header with the magic `WAPP`, a table of
80 byte entries sorted by path, and the file data. A path has at most 63 bytes.
The pack tool stores a file as raw deflate when that makes it smaller. The
firmware unpacks the file into memory when an app opens or loads it.

The firmware shows the volume to apps as `fs0` with the Simple File System
protocol. The volume label is `WEIR`. The apps are in `\EFI\apps`:

```
\EFI\apps\shell.efi
\EFI\apps\<name>.efi
\startup.nsh
```

These build options fill the volume:

| Option | Meaning |
| --- | --- |
| `-Dapps=NAME` | Build `apps/NAME/main.zig` and add it as `\EFI\apps\NAME.efi`. Give the option again for each app. The default is `shell` and `bootmgr`. `-Dapps=` gives no in-tree app. |
| `-Dapp-files=PATH` | Add a prebuilt EFI file as `\EFI\apps\<file name>`. Give the option again for each file. |
| `-Dstartup-nsh=PATH` | Add a file as `\startup.nsh`. The Weir Shell runs it at start. |

`zig-out/apps/hwtest.efi` always builds, and `-Dapps=hwtest` also adds the
hwtest protocol to Weir (see [hwtest.md](hwtest.md)).

The apps build for the `-Dcpu` features. With no `f` and `d`, as in
`-Dcpu=baseline-f-d`, they use soft float. The firmware itself never uses the FPU.

When the volume is empty, the image has no apps volume and no Weir Shell. The
build also installs each in-tree app to `zig-out/apps`.

## The boot order

The Weir Shell is the last boot entry. See [boot-flow.md](boot-flow.md). It
starts first in these cases:

- ESC waits on the console when Weir reads the keys at boot. F12 starts the
  boot manager app in the same way. See [boot-flow.md](boot-flow.md).
- The host sent an RCP REBOOT request with the `shell` mode. Weir then does
  not reset the board. See [rcp.md](rcp.md).

When the shell runs first and exits, Weir tries the other entries, and the
shell does not run again at the end. Console input is on while the shell and
the apps that it starts run.

When the shell starts, Weir gives it the volumes in this order:

1. `fs0`, the apps volume.
2. The FAT volume of each block device: the ESP, else the first GPT partition,
   else the whole disk. These are `fs1`, `fs2` and on.
3. The other block devices with no FAT volume, as `blk0`, `blk1` and on. A
   disk with a GPT also shows as a `blkN` map.

When Weir finds a block device, it writes `[boot] Weir Shell: N block devices,
M FAT volumes` as it gives the disks to the shell.

## The app options

When the apps volume has `\EFI\apps\bootmgr.efi` or `\EFI\apps\fwsetup.efi`,
Weir writes a `Boot####` option for it, as EDK2 does for its boot manager and
setup apps. The option is active, hidden and in the app category (attributes
`0x109`), and its descriptions are `Weir Boot Manager` and `Weir Setup`. Weir
takes the lowest free number, and it writes the option only when it is missing
or different, so the flash is not written at each boot. Weir does not add the
options to `BootOrder`. They start from a key, from `BootNext` or from firmware
setup, and they get console input.

## The Weir Boot Manager

`bootmgr.efi` lists the active `Boot####` options in `BootOrder` that are not
hidden, by their description. Then it lists each file system that has
`\EFI\BOOT\BOOTRISCV64.EFI`, and the Weir Shell. The up and down keys select an
entry, Enter boots it and ESC goes back to the firmware, which goes on with its
boot order. F12 at boot starts it.

Before the boot manager boots an option, it sets `BootCurrent`, signals the
`EFI_EVENT_GROUP_READY_TO_BOOT` event group, and gives the option data as the
load options. It boots the entry in place with LoadImage and StartImage. For a
short Hard Drive path, as `efibootmgr` writes it, it uses the volume that has
the partition. When the entry returns, the list shows again. An OS loader that
the boot manager starts gets console input.

## Weir Setup

`fwsetup.efi` is not in the default build. Add it with `-Dapps=fwsetup`. F2 at
boot and `systemctl reboot --firmware-setup` start it.

It has three pages. Tab goes to the next page.

- Info: the firmware, the system, the CPU, each DIMM, the disks and the
  network. Most facts come from the SMBIOS table. The ISA, MMU, timebase,
  MACs and WiFi come from the device tree. SMBIOS type 41 also gives
  Ethernet ports and WiFi. Up and Down scroll the page. A section with no
  data shows "None found".
- Boot: the boot options in `BootOrder` that are not hidden, and `Timeout`.
  Enter turns an option on or off, `+` and `-` move it, and N makes it
  `BootNext`. The digit keys and Backspace change `Timeout`.
- Exit: Save and reset, Discard changes, and Exit.

Save writes only the variables that changed, then resets the board. Exit and
ESC go back to the firmware. With changes not saved, they ask first.

The app always shows its menu as text on the console.

With a GOP, the app also draws the menu on the screen with Phantom. The two
views show the same menu, and the keys from the console drive both.

## The shell

At start, the shell runs `\startup.nsh` of the apps volume. Then it runs
`\startup.nsh` of the first other file system that has one. ESC in 1 s skips
that second script. A shell that another shell started runs no script.

A line has at most 256 characters and 32 words. Quotes keep spaces in a word.
`%name%` gives the value of a shell variable, and `%lasterror%` gives the
status of the last command in hex. The arrow keys move in the line and in the
last 16 lines. Ctrl-C stops `ls`, `cat`, `dh` and `dmpstore`.

A word that is not a command names an app. The shell looks for the path, with
`.efi` added when the name has no extension. Then it looks in `\EFI\apps` of
the shell volume. The app gets the line as its load options and the words
through the Shell Parameters protocol. Its exit status becomes `%lasterror%`.

| Command | Meaning |
| --- | --- |
| `map` | List the volumes, fsN and blkN. |
| `fsN:` | Go to volume N. |
| `cd [path]` | Change the directory, or show it. |
| `ls [path]` | List a directory. |
| `cat file...` | Print files. A file can be UTF-8, or UTF-16 with a BOM. |
| `echo words...` | Print the words. |
| `set [name value]`, `set -d name` | List, set or remove variables. |
| `memmap` | List the memory map: the type, the start, the pages and the attributes. |
| `dh` | List the handles and the protocols on each. A protocol that the shell does not know shows as its GUID. |
| `mm addr [value] [-w 1\|2\|4\|8]` | Read memory, or write `value`. The width is in bytes, and the default is 4. The address must be aligned to the width. A number is decimal, or hex after `0x`. |
| `dmpstore` | List the EFI variables: the name, the GUID, the attributes, the size and a hex dump. The dump stops after 256 bytes. |
| `reset [-c\|-w\|-s]` | Do a cold reset (the default), a warm reset, or a shutdown, through `ResetSystem`. |
| `help` | List the commands. |
| `exit` | Leave the shell with the last status. |

`mm` writes the address and the value before a write. A write to a device can
stop the board, so this line shows the last write.

## Limits

- The shell and its apps run one at a time on the boot hart. An app that never
  returns stops the boot, and only a reset stops it.
- `mm` reads and writes with no check of the address. A read or a write of an
  address with no device can stop the board.
- The volumes are read-only.
- `map` shows a label only for the apps volume.
- Weir finds one virtio-blk disk.

## Test on QEMU

`zig build mirage-test` runs part of these tests on Mirage. See
[mirage-tests.md](mirage-tests.md).

`zig build qemu-test` runs the scripts in `test/qemu`. `sys.script` tests the
system commands. `disk.script`, `gpt.script` and `reset.script` need the QEMU
`virt` device tree, and the disk scripts also need mtools and sfdisk:

```
qemu-system-riscv64 -machine virt,dumpdtb=riscv-virt.dtb -smp 1 -m 2G
zig build qemu-test -Ddtb=riscv-virt.dtb
```

Without the tree, these scripts do not run.

`gpu.script` also needs the tree. It boots with `-device virtio-gpu-device` and
runs the test app `goptest`. The script commands `screendump` and `pixel` save
the QEMU screen and check the color of one pixel.

The variable scripts, such as `vartest.script`, run on a test firmware with
the Weir Shell and the test app `vartest`. Each run gets a new 32 MiB flash
file of 0xff bytes for the variable store, and the GPT test disk read only.
They need the QEMU `virt` tree, mtools and sfdisk.
