# Blackhole X280 tile

Weir can run on one L2CPU tile of a Tenstorrent Blackhole card. The tile has
four SiFive X280 harts and no UART. A monitor program on the host operates the
devices and the console of the tile. Weir and the monitor share a mailbox in
the card memory. The `tenstorrent-mailbox` module of tenstorrent.zig gives the
layout of the mailbox.

## Build

Compile the tile tree with `dtc` and give the dtb to `-Ddtb`, as for other
boards. In the tenstorrent.zig tree:

    dtc -I dts -O dtb -o tile.dtb dts/blackhole-x280.dts

Then in the Weir tree:

    zig build -Ddtb=/path/to/tile.dtb -Doptimize=ReleaseSmall

The Weir build does not run `dtc`. The `tenstorrent` dependency gives only the
`tenstorrent-mailbox` module.

The monitor loads `zig-out/bin/weir-firmware.bin` at 0x4000_3000_0000 and
starts the four harts at that address.

The tile tree has no `river-fsbl` partition. The build makes no FSBL, so
there is no `weir-fsbl.bin` and no `weir.img`.

## The tile tree

The tree is `dts/blackhole-x280.dts` in tenstorrent.zig. Weir reads these
nodes:

- The mailbox node, with the compatible `tenstorrent,blackhole-mailbox`. Its
  `reg` must be the `address` of the module, and its `tenstorrent,loader` must
  be the `loader` of the module. If they are different, the build stops.
- `/reserved-memory`. See [Reserved memory](#reserved-memory).
- The `virtio,mmio` nodes.
- The CLINT and the `timebase-frequency`, as on other boards.

The tree also sets the number of conduit resources. The tile tree gives 10.
The other trees give 8.

## Hart states

Each hart writes its state in the mailbox:

| Event | State |
| --- | --- |
| The hart starts | `running` |
| The host sets `stop` | `stopped` |
| An SBI shutdown, for example `reset -s` in the Weir Shell | `shutdown` |
| An SBI reboot | `reboot` |
| A fatal trap | `failed` |
| A panic | `failed` |

A hart that is parked, in a mailbox wait or in a remote-fence wait sees the
host `stop`. It then goes to the loader with `stopped`.

For a fatal trap, Weir also writes `fault_cause` (mcause), `fault_pc` (mepc)
and `fault_value` (mtval).

For a panic, Weir writes `fault_cause` 0, `fault_pc` (the return address of
the panic) and `fault_value` 0.

Weir writes the trap line or the panic line on the output ring only when the
whole line fits. A full ring does not change the state.

After each state other than `running`, the hart jumps to the loader in M-mode
with mie 0 and satp 0. Weir does not lock PMP entries. The loader reads no
register on entry and sets its own mie, mtvec and mstatus. The values of
medeleg, mideleg, PMP and mtimecmp stay as Weir left them.

At start, each hart reads the magic and the version of the mailbox. If they
are wrong, the hart jumps to the loader before it writes any output.

## Console

The console writes to the output ring and reads the input ring. When the output
ring is full, the console waits for the host. When the host sets `stop` during
a wait, the hart stops.

The tree has no UART node, so the ACPI tables have no SPCR.

## Devices

Weir sends each register access of its virtio devices to the host, in the
request of hart 0. The host gives the value in the reply. A reply with a fault
reads as all ones. Weir then does not use the device, and the boot manager
tries the next device.

Weir writes no PLIC register.

## Reserved memory

Weir reads each child of `/reserved-memory` at compile time:

- A child with no `reg` is skipped without a message. A child with more than
  one `reg` entry stops the build.
- Weir skips a range of size 0.
- A range that starts below RAM starts at the RAM base instead. The link check
  ignores a range that is fully outside RAM.
- The build stops when the tree has more than 64 ranges.
- The build stops when a range overlaps the firmware, the first image, the ACPI
  pool or a staging buffer of the Weir memory layout.
- The firmware image and its stacks must end below the first range in RAM.
- The page pool does not give memory in a range. When two ranges share a page,
  Weir reserves both ranges.
- The EFI memory map shows each range as `EfiReservedMemoryType`.
- The device tree that Weir gives the OS keeps `/reserved-memory`.

A display framebuffer that a `memory-region` names is not in this list. The
display code places it.

Weir must not touch the 2 MiB at `loader` or its alias at 0x3F00_0000. The
loader code is there.

## Limits

- PMP does not block S-mode and U-mode from the device windows and the mailbox.
- Weir does not forward the device accesses of S-mode and U-mode, and it does
  not set the supervisor external interrupt from the reply.
- Linux SMP on the tile is not tested.

## Card runs

A card run uses the Mirage `tt-bh-x280` machine on the card host. The card
host is shared, so each run needs approval from the owner of the card host.

Weir has no card test step now. A card test step can use
`tt_bh_x280.Runner` of the Mirage `mirage-machine` module later.
