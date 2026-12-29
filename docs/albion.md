# Albion enclave boot

Albion is a security enclave on the SoC. It checks the signature of the main
Weir firmware before the main harts run it. Weir uses Albion only when the
device tree has a `lilithsemi,albion-mailbox` node. A tree without that node
boots as described in [fsbl.md](fsbl.md), and nothing here applies.

The `river-albion` partition holds the enclave firmware. See
[device-tree.md](device-tree.md) for the partition labels.

## FSBL steps

1. The FSBL sends a hello on mailbox channel 0 to find out what answers. The
   limit is 1 s.
2. If the boot ROM answers, the FSBL loads the enclave firmware from the
   `river-albion` partition. Each request has a limit of 1 s.
3. The FSBL waits until the enclave turns the DRAM on. The limit is 2 s.
4. The FSBL trains the DRAM.
5. The FSBL places the signed main Weir and its manifest in the DRAM.
6. The FSBL asks the enclave to check main Weir. The limit is 1 s.
7. The enclave resets the harts. The FSBL starts a second time and finds the
   enclave firmware running. It then reads the result and halts when the check
   did not pass. The limit for the hart reset is 10 s.

## Main Weir

Main Weir does these steps early in the boot:

- It prints one result line, for example `albion: verified (0x3A), status 0x1F`.
  Weir reads the boot status port each time and keeps no copy.
- It checks a copy of the FSBL handoff record, not the record in the DRAM.
- It uses the `dma` region of the tree for SD card blocks, so the card does not
  write to memory outside that region.
- It closes mailbox channel 0 with PMP, so the OS cannot reach the 8 KiB window.

## Result values

| Value | Meaning |
| ----- | ------- |
| `0x3A` | The signature is verified. |
| `0x5C` | Not verified. The board is a dev board. |
| `0x69` | The check failed. |
| `0x00` | No check ran. |

The boot status port has the result at offset 0x0, the entry address at 0x4 and
the status at 0x8. Status bits: 0 DRAM on, 1 harts held, 2 regions settled, 3
guard open, 4 strict.

## Sign and pack

The build makes no signed image. No key goes in the build or in the Nix store.
On an Albion tree, `weir.img` from the build holds only the FSBL. Sign the
firmware by hand and pack the flash image with `mkflash`:

```
albion-sign sign-host <key file or --dev> <security version> zig-out/bin/weir-firmware.elf weir-signed.img
zig-out/bin/mkflash <dtb> zig-out/bin/weir-fsbl.bin weir-signed.img albion-fw.img weir.img
```

`mkflash` writes the signed image at the `river-firmware` partition and
`albion-fw.img` at the `river-albion` partition. It stops with an error when:

- `NotSigned`: the firmware does not start with `AHF1`.
- `NotEnclaveImage`: the enclave image does not start with `ABF1`.
- `EnclaveExceedsPartition`: the enclave image is larger than its partition.

With four arguments and a tree without the mailbox node, `mkflash` works as
before. Five arguments with such a tree give `Usage`.

## Not done

- Fuse commands.
- Updates of the firmware on Albion boards.
- DMA protection for the payload stacks, the page pool and the ACPI pool.
