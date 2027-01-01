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
7. The enclave resets the harts. The limit for the hart reset is 10 s. On a
   good check the boot ROM starts main Weir. On a failed check the boot ROM
   starts the FSBL again. The FSBL finds the enclave firmware running, prints
   the result and halts.

## Main Weir

Main Weir does these steps early in the boot:

- It prints one result line in this format:
  `[weir] albion: verified (0x3A), status 0x<status>`. When bit 24 of the
  security port is set, the line ends with `, integrity error`. Weir reads the
  boot status port each time it prints.
- It checks a copy of the FSBL handoff record. The record in the DRAM is not
  read again.
- It uses the dma region of the memory layout (`src/layout.zig`) for the
  Ethernet, SD, disk and GPU device structs and buffers. These devices write
  only inside that region.
- It closes mailbox channel 0 with PMP, so the OS cannot reach the 8 KiB window.
- A build with `-Drt-selftest` does not log the separators, the tree or the
  ACPI tables. The reports lock only when the self-test calls ExitBootServices.

## Result values

| Value | Meaning |
| ----- | ------- |
| `0x3A` | The signature is verified. |
| `0x5C` | Not verified. The board is a dev board. |
| `0x69` | The check failed. |
| `0x00` | No check ran. |

The boot status port has the result at offset 0x0, the entry address at 0x4,
the status at 0x8 and the security bits at 0xC. Status bits: 0 DRAM on, 1 harts
held, 2 regions settled, 3 guard open, 4 strict. Security bit 24 is the
integrity error. The enclave sets it until the hashes of the ROM and the FSBL
are good. The boot continues when it is set.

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
- DMA protection for the page pool and the ACPI pool. The virtio disks write
  into buffers of the caller, which can be in these pools.
- Driver control data in the dma region is in DMA reach. This is the `mmio`
  and `now_us` fields of the conduit `HarborSdio` and the `now_us` field of the
  virtio drivers. A DMA master can change them, and M-mode Weir then calls
  through them. A fix needs a change in conduit.
