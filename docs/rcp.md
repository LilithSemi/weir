# River Control Protocol

RCP lets `riverctl` on the host write, read and check the block devices of a
board over the JTAG cable. The board needs the `river,ctrl-proto` device,
which a River bitstream built with `debug-jtag:rcp=true` has.

## Build

```
zig build -Drcp -Ddtb=board.dtb
```

The frame codec is `src/rcp/proto.zig`. It is a copy of the River codec in
`packages/riverctl`, and `src/rcp/proto_vectors.zig` holds the frames that both
copies must encode and decode the same way. Without the option, Weir does not
include the server.
Do not use the option for a secure boot build, because the server writes any
block that the host asks for.

## Status page

When the tree has the device, the FSBL writes the stage `fsbl` and the RAM size
that it found. Main Weir writes the stage `past_fsbl` before it starts the
storage. These writes do not need `-Drcp`.

## Mode

The host sets the mode request over JTAG and resets the board. After the
storage starts, Weir reads the request. If it is set, Weir runs the RCP server
in place of the boot manager:

```
[rcp] the host asked for rcp, serving 1 block devices on the jtag chain
```

A build without `-Drcp` prints that it has no RCP server and boots as usual.

## Requests

| Request | Reply |
|---|---|
| INFO | The status page and the build constants of the device. |
| BLK_WRITE | Empty. The data must be a multiple of 512 bytes. |
| BLK_READ | The block data, up to 64 KiB. |
| BLK_HASH | The SHA-256 of `count` blocks. |
| REBOOT | Empty, then a reset. The mode request stays set only with `stay_rcp`. |

`dev` is the index in the list of block devices that the storage report shows.
An error reply has one of these codes:

| Code | Cause |
|---|---|
| 1 | The payload does not decode. |
| 2 | The write data is empty or not a multiple of 512 bytes. |
| 3 | There is no such device, or its blocks are not 512 bytes. |
| 4 | The device failed. The LBA is the first block that failed. |
| 5 | A read of more than 64 KiB. |
| 6 | The range goes past the end of the device. |
| 7 | The frame is a reply, not a request. |

Weir drops a frame that stops for 1 s, so the host can send it again.
