# Testing

Weir runs on two very different targets: QEMU and real hardware. They catch
different bugs, so use both. QEMU is fast and proves the firmware logic. Hardware
proves the timing, the analog margins, and the SoC quirks that QEMU does not
model.

## Host tests

Conduit, the driver library, has host unit tests for the pure driver logic. Run
them from the conduit tree:

```
zig build test
```

These run on the build machine. They cover the driver protocol logic, such as
the SD-SPI identification sequence and the console writer, without any hardware.

## QEMU

```
zig build qemu
```

This boots `weir-firmware.bin` under `qemu-system-riscv64 -machine virt`. QEMU
tests the firmware end to end: the SBI calls, the UEFI services, the ACPI and
SMBIOS tables, and the boot path.

QEMU does not model the River SoC. It provides a generic 16550 UART, a goldfish
RTC, and virtio-blk storage. Build with `-Ddtb` to embed a board's device tree,
but the machine QEMU runs is still `virt`.

### Variable store on QEMU

The QEMU `virt` machine has a CFI flash that holds the variable store. Build with
a device tree that has the `cfi-flash` node, and turn on the self-test:

```
zig build -Ddtb=riscv-virt.dtb -Dvar-selftest=true
```

QEMU writes `riscv-virt.dtb` with
`qemu-system-riscv64 -machine virt,dumpdtb=riscv-virt.dtb`.

Make a pflash file of 32 MiB of 0xFF bytes. Then boot with it as the second
pflash unit:

```
tr '\000' '\377' < /dev/zero | head -c 33554432 > vars.img
qemu-system-riscv64 -machine virt -nographic \
  -bios zig-out/bin/weir-firmware.bin \
  -drive if=pflash,unit=1,format=raw,file=vars.img
```

The first boot prints these lines:

```
[flash] cfi NOR @ 22000000, 32 MiB, 256 KiB blocks
[var] cfi flash store @ 22000000, 0 variable(s)
[var] self-test: boot 1, set and get ok
```

The self-test counts its boots in a non-volatile variable. On the second boot,
with the same file, the store holds that variable:

```
[var] cfi flash store @ 22000000, 1 variable(s)
[var] self-test: boot 2, set and get ok
```

A line `[var] self-test: failed at` with a step name means a variable call failed.
A line `[var] recovered after an incomplete write` means the last boot ended in the
middle of a write. Weir kept the data before it.

A pflash file that an older Weir wrote (the `WVS1` format) counts as empty. The
first write overwrites it.

The SPI backend needs hardware, because QEMU does not model the Harbor flash
write port.

### Runtime variable access on QEMU

The runtime self-test calls the variable services after `ExitBootServices`, the
way an OS does. It runs as an EFI application in S-mode and uses page tables that
map only the runtime region and the test. Build it with the same device tree as
above:

```
zig build -Ddtb=riscv-virt.dtb -Drt-selftest=true
```

Boot with the same pflash file as for the variable store test. The test shuts the
machine down at the end, and QEMU exits with status 0. A first boot prints these
lines:

```
[var] cfi flash store @ 22000000, 0 variable(s)
[rt] self-test: starting in S-mode
[rt] self-test: map 800b8000-800b9000 rx
[rt] self-test: map 800b9000-800c2000 rw
[rt] self-test: map 800c2000-800c6000 rx
[rt] self-test: map 800c6000-800cb000 rw
[rt] self-test: pass, boot 1
```

The addresses of the `map` lines depend on the build. The test keeps its boot
count in a non-volatile variable that it writes after `ExitBootServices`. It also
writes a variable with no runtime access. Both stay in the store, so the second
boot with the same file prints:

```
[var] cfi flash store @ 22000000, 2 variable(s)
[rt] self-test: pass, boot 2
```

A line `[rt] self-test: fail at` with a step name and a status means a variable call
gave a wrong result. A line `[rt] self-test: fault` with the trap values and a
step name means the runtime code used memory outside the region. A build with no
device tree prints `[rt] self-test: no variable store` and boots as usual.

### Variables from Linux

A Linux kernel with `CONFIG_EFI` and `CONFIG_EFIVAR_FS` finds the runtime
services through the EFI system table. Weir expects the kernel to map the two
runtime region entries at their physical addresses and to call the variable
services from there. To check this, mount `efivarfs` and list the variables:

```
mount -t efivarfs efivarfs /sys/firmware/efi/efivars
ls /sys/firmware/efi/efivars
efibootmgr
```

Weir expects the list to show the variables that have runtime access. A variable
that the boot loader sets without runtime access must not appear. Weir expects
`efibootmgr` to read and write the `Boot####` and `BootOrder` variables. Nobody
has run these two commands against Weir yet. Weir keeps a variable with the
non-volatile attribute across a reset, so the next boot shows it again. See
[uefi.md](uefi.md#runtime-access) for the rules.

## fwupd

`zig build test` checks the bytes of the uSWID blob. To check that fwupd reads
it, cut the slot out of the packed image and parse it with `fwupdtool`. This
needs nix, so it is not part of `zig build test`:

```
od -A x -t x1 -j 0x108 -N 16 zig-out/bin/weir-firmware-packed.bin
dd if=zig-out/bin/weir-firmware-packed.bin of=uswid.bin bs=1 skip=$((0x108)) count=$((0x200))
LANG=C nix shell nixpkgs#fwupd -c fwupdtool firmware-parse uswid.bin uswid
```

`od` shows the uSWID magic `53 42 4f 4d d6 ba 2e ac a3 e6 7a 52 aa ee 3b af`
at 0x108. The output of `fwupdtool` has the version of the build, for example:

```
    <version>0.1.0</version>
```

See [fwupd.md](fwupd.md) for the fields.

### UEFI capsule

`test/qemu/capsule.script` runs with a `-Ddtb` build of the QEMU `virt` tree.
Its firmware writes capsules to a test region of the CFI flash, from 16 MiB to
20 MiB, after the variable store. The `capsuletest` app holds the capsule of the
main firmware of the same build. The script gives UpdateCapsule a capsule with a
changed last byte and then the real capsule:

```
fs0:\> capsuletest bad
[capsule] invalid_format version 0
update invalid_parameter
fs0:\> capsuletest esrt
esrt version 100 last 0 status 4
fs0:\> capsuletest good
[capsule] success version 100
update success
```

After a reset the ESRT shows the last attempt from `WeirCapsuleResult`. The main
firmware on QEMU has no capsule region, so it has no ESRT.

On a board with a `river-firmware` partition, boot Linux and read the ESRT
entry that the kernel shows:

```
cat /sys/firmware/efi/esrt/entries/entry0/*
```

`fw_class` is the `tag-id` of the uSWID blob, `fw_type` is 1 and `fw_version`
is the version of the firmware. Nobody has run this on hardware yet.

## Hardware

The reference hardware is a River Creek V1 or Delta V1 SoC on a Digilent Arty
S7-50 FPGA board. An SD card sits in a Digilent Pmod SD on the JA connector,
wired to the SoC's SPI master. The FSBL brings up DDR, then loads and runs the
main firmware. See [devices.md](devices.md) for the tested devices and their
status.

Flash `weir-fsbl.bin` at the boot address and `weir-firmware-packed.bin` at the
`river-firmware` partition. Read the console over the UART.

## What only hardware catches

QEMU is more forgiving than silicon, so it hides a class of bugs. Test these on
hardware before you trust them.

| Class | On QEMU | On hardware |
| --- | --- | --- |
| Misaligned access | Emulated | Traps (mcause 4 or 6) |
| DDR write margin | Every write sticks | A marginal word can drop |
| Flash access width | Any width reads | The controller may need a fixed width |
| UART register quirks | Accepts the full init | River stalls on FCR/MCR writes |
| SPI and SD timing | Not modeled | Real clock and turnaround |

A change that passes QEMU can still fault or hang on the SoC. Two real cases: the
console writer walked off an empty vector as a misaligned load, and the flash
copy path hit the marginal DDR write. Both passed QEMU and showed only on River.
See [debugging.md](debugging.md) for how to chase such a failure on hardware.

## Before you trust a change

- `zig build test` in conduit is green.
- `zig build qemu` boots the firmware.
- A change to the FSBL, the DDR path, the flash copy, the console, or any MMIO
  access gets a boot on the reference hardware.

## hwtest

`hwtest.script` boots `hwtest.efi` as the removable path of a GPT disk. The
disk has a `\hwtest.zon` with the production profile and the hash of blocks 1
to 33. The firmware has no RCP, so the script ends at `[hwtest] no rcp, the
board halts`. The Mirage test `hwtest runs the raw sd reads and then waits for
the host on rcp` runs the same app on a River machine with a Harbor SD. It
expects `sd_dma pass`. Neither run can show the DMA race. See
[hwtest.md](hwtest.md).

## AIA scripts

`aia.script` and `acpi_aia.script` run only with a tree that has an APLIC, and
the other scripts do not run with that tree. Make the tree with QEMU and give
it with `-Ddtb`:

```sh
qemu-system-riscv64 -machine virt,aia=aplic-imsic,dumpdtb=aia.dtb \
  -cpu rv64,smaia=true,ssaia=true,smstateen=true -smp 2 -m 2G
zig build qemu-test -Ddtb=aia.dtb
```
