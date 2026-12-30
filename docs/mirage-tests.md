# Mirage tests

`zig build mirage-test` boots Weir in the build process on the River machine of
Mirage. The tests are Zig `test` blocks. They read the console of the machine and
type into its UART. The FSBL and the firmware run as on the board, from a flash
image on the machine. No QEMU starts.

```
zig build mirage-test
```

Mirage is a normal dependency. Until the pinned Mirage carries the
`mirage-machine` module, point the build at a Mirage checkout with `--fork`. A
plain `zig build` needs the same flag when `dtc` is in the shell.

```
zig build mirage-test --fork=<path to the Mirage checkout>
```

The step needs `dtc` to compile the trees. Without `dtc` the step does nothing.
Nix builds have no `dtc`, so they skip it.

## Budget

A wait fails after 1e9 instructions. The harness runs the machine in slices of
1e6 instructions and reads the console after each slice. The budget counts
instructions, so a slow host does not fail a test. It only makes the run longer.
A full run can take over an hour.

## Trees

The trees are in `test/mirage`. Each one has one hart, the Harbor mask ROM and
SRAM, a CLINT, a PLIC, a 16550 UART and a SPI flash with the `river-fsbl` and
`river-firmware` partitions.

| tree | adds | tests |
|---|---|---|
| `minimal.dts` | nothing | `minimal.zig` |
| `reset.dts` | a `syscon-reboot` reset controller | `reset.zig` |
| `storage.dts` | the SD card, the flash port with the `river-vars` partition, the reset controller | `storage.zig` |

`build.zig` builds one firmware image for each pair of tree and firmware variant
with `mirageImage`.

| image | tree | firmware |
|---|---|---|
| `minimal` | minimal | the default build and its apps volume |
| `minimal_return` | minimal | the return test firmware |
| `minimal_apps` | minimal | the apps test firmware |
| `reset` | reset | the default build and its apps volume |
| `storage` | storage | the default build and its apps volume |
| `storage_vars` | storage | the variable test firmware |

The storage images and tests need mtools and sfdisk for the card images. Without
them `build.zig` leaves the storage tests out.

## Add a test

1. Write one `test` block in the file of the tree. Call `harness.boot` with the
   image name and the card name, or `null` for no card. Call `defer s.deinit()`.
2. Use the `Session` functions: `expect`, `send`, `bytes`, `sendUntil`,
   `absent`, `exited` and `restart`.
3. For a new firmware variant, add one `mirageImage` call in `build.zig`. For a
   new card, add one `mirageDisk` call. For a new tree, add a `.dts` file, a
   `dtc` step and a `mirageTests` call.

The table shows how a line of a QEMU script becomes Zig.

| script line | Zig |
|---|---|
| `expect X` | `try s.expect("X");` |
| `send X` | `try s.send("X");` |
| `byte HH` | `try s.bytes("HH");` |
| `sendUntil HEX X` | `try s.sendUntil("HEX", "X");` |
| `absent X` | `s.absent("X");` |
| `exited` | `try s.exited();` |
| `timeout N` | nothing |

Write `\` as `\\` and `"` as `\"` in the Zig string.

## Skipped tests

A skipped test prints nothing. These tests skip on Mirage and run on QEMU:

- The `sys` test needs the QEMU test device.
- The fault and cppc tests load a kernel from a card. No Mirage image with a
  card has these kernels yet.
- The capsule tests skip. On SPI the capsule region is the running firmware
  partition.

The Image test ends on `image: done`, because the tree has no power device.

## Scripts that stay on QEMU

These scripts need a feature that the River machine does not have, so they run
only under `zig build qemu-test`:

- `smp`: the machine has one hart.
- `gpu`, `fwsetup_gpu` and `pcigpu`: the machine has no virtio-gpu.
- `pci`, `pci_guard`, `pcidisk` and `pcimixed`: the machine has no PCI.
- `aia`: the machine has no AIA.

The `fwsetup` and `zurl` scripts are not ported yet. `zurl` also needs a
`zurl.efi` from the `ZURL_EFI` path.
