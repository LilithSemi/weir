# hwtest

hwtest is the board test for River. It is an EFI app in `apps/hwtest` and a
Weir protocol in `src/uefi/hwtest.zig`. It tests the DRAM per byte lane and the
SD card, including the DMA race of the Harbor SD controller. It keeps a result
record that `riverctl` can read.

## Build

`zig-out/apps/hwtest.efi` always builds. `-Dapps=hwtest` also puts the app in
the apps volume and puts the hwtest protocol in Weir. See
[apps.md](apps.md). A firmware with no `hwtest` in `-Dapps` has no protocol,
and the app stops:

```
[hwtest] this firmware has no hwtest protocol
```

## Start

- From the Weir Shell: `hwtest -p bringup -n 0`.
- From the boot menu, when a `Boot####` option points to `hwtest.efi` or the
  card has it as `\EFI\BOOT\BOOTRISCV64.EFI`. The menu does not list the apps
  volume.
- Over RCP, the `shell` mode of `REBOOT` gives the Weir Shell. Start hwtest
  there. RCP does not start apps.
- As the default boot. The production card has `hwtest.efi` as
  `\EFI\BOOT\BOOTRISCV64.EFI` and `\hwtest.zon` on the same ESP. The default
  boot path then runs it.

## Profiles

| | bringup | production |
| --- | --- | --- |
| Tests, in order | memtest, sd_dma, sd_scratch, sd_hash | sd_dma, sd_scratch, memtest |
| Depth | full | short |
| Fail fast | no | yes |
| Loops | 1 | 1 |
| Seed | 0x1234 | 0x1234 |
| End of run | returns to Weir | waits for the host |

When a test uses the card (every test except memtest), the app first reads the
device information and prints it. This is the identify step.

## Settings

The order of priority is the profile, then `\hwtest.zon`, then the flags. A
later source changes the earlier one. The profile itself comes from the flag
`-p`, else from the file, else it is bringup.

The app reads `\hwtest.zon` from the volume that it started from. The file
can be 16 KiB at most. With no file, the profile and the flags give all the
settings. A file that does not parse stops the run and prints its line:

```
[hwtest] config fail (\hwtest.zon line 3: <message>)
```

### The file

All fields are optional.

| Field | Type | Default | Meaning |
| --- | --- | --- | --- |
| `.profile` | `.bringup` or `.production` | `.bringup` | The profile that gives the other defaults. |
| `.tests` | list of `.memtest`, `.sd_dma`, `.sd_scratch`, `.sd_hash` | from the profile | The tests and their order. The list has 1 to 16 names. |
| `.loops` | integer | 1 | The number of runs of the list. 0 runs until a key. |
| `.seed` | integer | 0x1234 | The seed of the data. |
| `.fail_fast` | bool | from the profile | Stop after the first failed test. |
| `.memtest_mib` | integer | 0 | The most MiB that memtest covers. 0 covers all that it can get. |
| `.sd.device` | integer | 0 | The index of the storage device. |
| `.sd.scratch_from_end` | integer | 1073741824 | The bytes from the card end to the start of the scratch range. |
| `.sd.scratch_len` | integer | 67108864 | The bytes of the scratch range. |
| `.sd.hash` | `.lba`, `.count`, `.sha256` | none | The range and the SHA-256 (64 hex digits) for sd_hash. |
| `.net.target`, `.net.port` | text, integer | none | The app reads them. With `.net.target` set, it prints `[hwtest] net: skipped (part 2)`. The network check is not done yet. |
| `.limits.sd_read_min_kib_s` | integer | 0 | sd_scratch fails when its read speed is lower. 0 turns the check off. |
| `.limits.memtest_max_errors` | integer | 0 | The error count that memtest accepts. |

ZON has no `<<`, so write sizes as plain integers. An example:

```
.{
    .profile = .production,
    .tests = .{ .sd_dma, .sd_scratch, .sd_hash, .memtest },
    .seed = 0x1234,
    .memtest_mib = 64,
    .sd = .{
        .device = 0,
        .scratch_from_end = 1073741824,
        .scratch_len = 67108864,
        .hash = .{ .lba = 1, .count = 33, .sha256 = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff" },
    },
    .limits = .{ .sd_read_min_kib_s = 2000 },
}
```

### The flags

| Flag | Meaning |
| --- | --- |
| `-p NAME` | The profile, `bringup` or `production`. |
| `-t LIST` | The tests, separated by commas, for example `memtest,sd_hash`. At most 8. |
| `-n N` | The loops. 0 runs until a key. |
| `-s N` | The seed. A number that starts with `0x` is hex. |
| `-f` | Fail fast. |
| `--sd-scratch-end N` | The bytes from the card end to the scratch start. |
| `--sd-scratch-len N` | The bytes of the scratch range. |

A bad flag stops the run with `[hwtest] config fail (bad flag)`.

The Weir Shell gives the flags as arguments. When the firmware starts the app
as a boot entry, the flags come from the load options. The app reads the load
options from the first word that starts with `-`. Weir gives the first image a
Linux command line, and that line has no flag.

## Tests

### memtest

memtest takes the conventional memory of the UEFI memory map in pieces of
2 MiB. It asks AllocatePages for each piece at its own address. A piece that
is not free is left out. memtest covers conventional memory only, and it
prints how many MiB it covered and how many it left out. With `memtest_mib`
set, it stops after the piece that reaches the cap.

Each pattern writes the piece, flushes it out of the D-cache and checks it.
The flush reads an evict buffer of 64 KiB, which is twice the 32 KiB
direct-mapped D-cache of River. It reads one word for each 32 byte line. The
order of the patterns is:

1. Address lines, in two passes (the address, then the inverted address).
2. Walking bits, in two passes (normal, then inverted).
3. Moving inversions with 0, all ones, 0x5555... and 0xaaaa... (full only).
4. One random pass (xorshift64, the seed xor the piece address).
5. The inverse of the random pass (full only).
6. A block move: a pattern in the low half, a copy to the high half and a
   check of both halves (full only).

The short form runs steps 1, 2 and 4. An error counts on its byte lane. The
DRAM is x16, so a byte at an even address is lane 0 and a byte at an odd
address is lane 1. The mask has the failing bits of lane 0 in the low byte and
of lane 1 in the high byte. memtest keeps the first 16 bad addresses and
prints them. It fails when it covered no memory or when the errors are more
than `memtest_max_errors`.

### sd_dma

sd_dma finds wrong data from the DMA engine of the Harbor SD controller. It
runs only on a Harbor SD device, and it needs a firmware with raw reads. It
skips with `no harbor sd` or `no raw reads in this firmware` when it cannot
run.

For each region and each start block, the test first reads 64 blocks with
mode `none` two times. Both reads must be the same. If they differ, the
reference is unstable and the test counts a fault. Then the test reads the
same blocks in each size, offset and mode into buffers in the region, and
compares them with the reference.

| Item | Values |
| --- | --- |
| Sizes, in blocks | 1, 8, 16, 17, 64 |
| Buffer offsets, in bytes from a 32 B line edge | 0, 32, 8 |
| Modes | `none`, `read_same`, `read_near` |
| Regions, each a buffer in the conventional memory below 4 GiB at place k/n | bringup 8, production 2 |
| Start blocks, spread over the card | bringup 32, production 4 |

Weir reads the blocks in chunks of 16 blocks, one transfer for each chunk.
While a chunk is in flight, the CPU does the work of the mode on that chunk:

- `none`: the CPU reads nothing.
- `read_same`: the CPU reads each 32 B line of the chunk in turn.
- `read_near`: the CPU reads the 128 bytes before and after the chunk. They
  start at the line edges of the chunk, so the line that holds an unaligned
  start or end is read too. The bytes before the first chunk and after the
  last chunk are outside the buffer, but never more than 128 bytes from it.
  All other near bytes are in the buffer.

Guard bytes of 64 bytes on each side of the buffer must stay as the test wrote them.
A changed guard byte, or a data byte that is not the reference, is a fault.
When the first bad block is a copy of another block of the reference, the
fault counts as a repeat. A blank block is not a proof of a copy.

### sd_scratch

sd_scratch writes to the card and reads it back. The range starts
`scratch_from_end` bytes before the card end and has `scratch_len` bytes. Both
values must be multiples of 512. The test asks Weir to claim the range.
Weir refuses the claim when the card has no GPT, when the range is outside
the usable area of the GPT or when it overlaps a partition. The test then
fails with `no gpt` or `range overlaps a partition` and writes nothing. The
message `range overlaps a partition` is also for a range outside the usable
area.

The test writes seeded data in writes of 1, 8 and 64 blocks in turn. The data
of each block is one xorshift stream from the seed and the block number. Then
it reads the range back through the driver path. On a Harbor SD device it
reads the range again with a raw read. It compares the CRC32 of each chunk of
up to 64 blocks with the CRC32 of the expected data. A chunk that differs is
an error. The test prints the write and read speed in KiB/s. It fails when the
read speed is lower than `sd_read_min_kib_s`.

### sd_hash

sd_hash reads `count` blocks from `lba` and compares their SHA-256 with the
hash in the file. It is the same check as `riverctl flash-blk --verify`. With
no `.sd.hash` in the file, it skips.

## Lines

The app prints one line for each result. With more than one loop, the text
`loop N/M` follows the test name. With loops set to 0, the text is `loop N`.

```
[hwtest] profile production, seed 0x1234, part 0x5a17
[hwtest] sd device 0, harbor sd, 15523840 blocks of 512 B, cid <hex>, csd <hex>
[hwtest] sd device 0 not found
[hwtest] sd_dma pass 360 reads
[hwtest] sd_dma fail 3 errors, first lba 81920 mode read_same off 0x1e00, repeats 3
[hwtest] sd_dma fail 2 errors, first lba 0 mode none off 0x0, repeats 0, unstable 2
[hwtest] sd_dma skipped (no harbor sd)
[hwtest] sd_scratch pass 512 KiB, write 900 KiB/s, read 2100 KiB/s
[hwtest] sd_scratch fail (range overlaps a partition)
[hwtest] sd_hash pass lba 1 count 33
[hwtest] sd_hash fail lba 1 count 33, hash differs
[hwtest] memtest covers 480 MiB, 32 MiB left out
[hwtest] memtest pass 480 MiB, lanes 0/0, masks 0x0000
[hwtest] memtest fail 2 errors, 480 MiB, lanes 2/0, masks 0x0020
[hwtest] memtest bad 0x80100000 0x80100008
[hwtest] net: skipped (part 2)
[hwtest] config fail (bad flag)
[hwtest] result pass 0/4
```

The device kind in the `sd device` line is `virtio`, `harbor sd`,
`sd on spi`, `ram` or `virtio pci`. The `, unstable N` at the end of an
sd_dma fail line is the count of reference reads that did not read the same
two times. The line is without it when that count is 0.

The last line of a run is the result line. Its two numbers are the failed
tests and all tests. The line `[hwtest] weir did not take the record` comes
before the result line when the publish call failed.

## Record

The app gives a record of 568 bytes to Weir. All numbers are little endian.
River can copy `src/hwtest/record.zig` to read it.

| Offset | Size | Field | Meaning |
| --- | --- | --- | --- |
| 0 | 4 | magic | The bytes `HWT1`. |
| 4 | 2 | version | 1. |
| 6 | 1 | profile | 0 bringup, 1 production. |
| 7 | 1 | result | 0 pass, 1 fail. |
| 8 | 8 | seed | The seed of the run. |
| 16 | 8 | part_id | The serial of the device tree as a number, or 0. |
| 24 | 16 | serial | The serial text of the device tree, padded with zero. |
| 40 | 1 | test_count | The number of tests in the list. |
| 41 | 1 | failed | The number of tests that failed. |
| 42 | 6 | reserved0 | Zero. |
| 48 | 512 | slots | 16 slots of 32 bytes. |
| 560 | 4 | reserved1 | Zero. |
| 564 | 4 | crc | CRC32 over bytes 0 to 563. |

The CRC is the zlib CRC32 (`std.hash.Crc32`). The result is pass when `failed`
is 0. A run that stops at the settings has `test_count` 1, `failed` 1 and
slot 0 with id 0 and result fail.

A slot follows the order of the test list:

| Offset | Size | Field | Meaning |
| --- | --- | --- | --- |
| 0 | 1 | id | 1 memtest, 2 sd_dma, 3 sd_scratch, 4 sd_hash. |
| 1 | 1 | result | 0 pass, 1 fail, 2 skip. A fail in any loop stays. |
| 2 | 2 | mask | The failing bits of lane 0 (low byte) and lane 1 (high byte). |
| 4 | 4 | loops | The loops that ran. |
| 8 | 4 | errors | The errors of all loops. |
| 12 | 4 | lane0 | See the table below. |
| 16 | 4 | lane1 | See the table below. |
| 20 | 4 | data | See the table below. |
| 24 | 8 | first | See the table below. |

The counters stop at the largest value and do not wrap. The last four fields
depend on the test:

| Test | lane0 | lane1 | data | first |
| --- | --- | --- | --- | --- |
| memtest | Errors on lane 0. | Errors on lane 1. | MiB covered. | The first bad address. |
| sd_dma | The byte offset of the first bad byte in the buffer of the first bad read. The buffer length when only a guard changed. 0 when a call failed. | The mode of the first bad read (0 none, 1 read_same, 2 read_near). | The count of repeats. | The start block of the first bad read. |
| sd_scratch | 0 | 0 | The read speed in KiB/s. | The first bad block. |
| sd_hash | 0 | 0 | 0 | The block that failed to read, or the start of the range when the hash differs. |

## End of a run

The bringup profile returns to Weir, and the boot goes on.

The production profile publishes with wait. A run that stops at a settings
fail publishes with wait when the profile is production, or when the profile
is not known because the file did not parse and there is no `-p` flag.

Weir does the wait when the hwtest image returns. When hwtest is the first
boot image (the default boot path), Weir waits before it tries the next boot
entry. When hwtest starts from the Weir Shell or the boot menu, Weir does the
wait only when the shell or the menu returns to Weir. After a wait, Weir prints

```
[hwtest] waiting for the host on rcp
```

and serves RCP. The `HWTEST_RESULT` request gives the record, or an empty
reply when no app published one (see [rcp.md](rcp.md)). A firmware with no RCP,
or with RCP but no RCP device, prints

```
[hwtest] no rcp, the board halts
```

then the result line again, and halts.

## Protocol safety

The protocol gives the app raw access to the card, so it has two rules.

- `sd_dma` refuses a buffer unless the buffer and 128 bytes on each side of it
  are AllocatePages memory of the caller. A DMA write can reach M-mode memory,
  because PMP does not stop DMA. The buffer must also be 4 byte aligned and end
  below 4 GiB. A device that is not a Harbor SD controller gives `unsupported`.
- `write` works only in the range of the last `claim_scratch`. That range must
  be in the usable area of the GPT and outside every partition. A new claim
  replaces the old one, and a failed claim leaves none.

## Limits

- Mirage cannot show the DMA race. Its test checks only that the reads and
  the lines work.
- The cache line in the tests is 32 bytes (the value from nvcd, River).
- The network check, and the tests of atomics, timers, UART, scanout and chip
  ID, are not done yet.
- A run of the bringup profile on the Nexys Video board needs the approval of
  Ross.
