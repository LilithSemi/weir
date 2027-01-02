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
include the server. The option is off by default.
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
| BLK_STREAM | TCP only. The data follows the frame with no CRC. See below. |
| BLK_ZERO | Empty, after Weir writes `count` zero blocks. |
| HWTEST_RESULT | The hwtest record (see [hwtest.md](hwtest.md)), or empty when no app published one. |
| NET_UP | The network address, the port and the token. JTAG only. See below. |
| HELLO | Empty. TCP only. It must be the first request. |
| REBOOT | Empty, then a reset. With the `shell` mode, the Weir Shell starts with no reset (see [apps.md](apps.md)). The mode request stays set only with `stay_rcp`. |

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

Weir drops a frame that stops for 1 s on JTAG, so the host can send it again.

## RCP over Ethernet

When the tree has a `harbor,ethernet-1` node (see [device-tree.md](device-tree.md)),
the server also serves RCP over TCP. The JTAG chain stays the control path. It
starts the network, and the host then opens a TCP connection to the board.
Without the node, the image has no network code and NET_UP gives `no_link`.
INFO shows the TCP transport in bit 1 of `transports`.

1. The host makes a 16 byte token and sends NET_UP over JTAG. The token must
   not be all zero. The board has no random source, so the host makes the
   token. The firmware never prints or stores it, and it is gone after a reset.
2. Weir waits up to 5 s for the Ethernet link. With mode `dhcp` it asks for a
   lease and waits up to 10 s. With mode `static` it uses the address in the
   request, and `ip` must not be 0.
3. Weir replies with the address that it uses, the port 7700 and the token.
4. The host connects to that port and sends HELLO with the token as its first
   frame.

### NET_UP

The request has 26 bytes. All numbers are little-endian.

| Bytes | Field |
|---|---|
| 0 | Mode: 0 is `dhcp`, 1 is `static`. |
| 1..5 | `ip`. Zero with `dhcp`. |
| 5 | `prefix`, 0 to 32. |
| 6..10 | `gw`. |
| 10..26 | The token. |

An address is a u32 with the first dotted byte in the most significant bits,
sent little-endian. For 192.168.1.50 the bytes are `32 01 a8 c0`.

The OK reply has 27 bytes: `ip` (4), `prefix` (1), `gw` (4), `port` (2) and the
token (16). The two lines below are two separate codec test vectors. The
request is the vector `net_up_static`, with mode `static`, the address
192.168.1.50/24 and the gateway 192.168.1.1. The reply is the vector
`net_up_reply`, with the address 192.168.1.192:

```
request payload  01 3201a8c0 18 0101a8c0 1032547698badcfe0123456789abcdef
reply payload    c001a8c0 18 0101a8c0 141e 1032547698badcfe0123456789abcdef
```

In the reply, `c001a8c0` is the address 192.168.1.192 and `141e` is the port 7700.
A real reply to a `static` request holds the requested address. With `dhcp`, the
reply holds the leased address.

A second NET_UP while the network is up replaces the session. JTAG is trusted,
so Weir does not compare the new token with the old one. Weir sends an RST to
the TCP client, takes the new token and replies OK with it. The client must
connect again and send HELLO with the new token. If the mode and, for `static`,
the address are the same, Weir keeps the address and does not ask for a new
lease. Else it runs the address step again. An all-zero token or a wrong size
gives `bad_request`. A NET_UP that arrives on TCP gives `bad_request`. A bind that
fails is final until the next reset. A missing link or a missing lease can be
tried again with a new NET_UP.

### HELLO and the token

Each request on TCP, except HELLO, gives `not_open` until a HELLO has the right
token. A HELLO with a wrong token gives `bad_token`, and Weir then sends an RST
and closes the connection. A HELLO on JTAG gives `bad_request`.

The TCP stack serves one client with these limits:

| Item | Value |
|---|---|
| Segment size (MSS) | 1460 bytes. |
| Receive window | 64 KiB of buffer. Weir advertises at most 14 segments (20440 bytes), so a burst fits in the 16 receive frames of the MAC. |
| Retransmit | After 200 ms, 8 tries, then an RST. |
| HELLO deadline | 5 s after the handshake. |
| Lock after a missed deadline | 5 s for the address of that peer. |
| A send that makes no progress | 5 s, then an RST. |
| One reply | 30 s, then an RST. |

A client that sends no right HELLO in 5 s gets an RST, and its address cannot
connect again for 5 s. A client that sent the token keeps its connection. When
a new peer sends a SYN, Weir sends a keepalive probe to the old peer. A peer
that does not answer in 1 s is dead, and a SYN in the next second takes its
place.

### BLK_STREAM

The payload is `dev`, `lba` and `count`, as for BLK_HASH. The block data
follows the frame as raw bytes, after 0 to 3 zero pad bytes. The pad puts the
first data byte at a multiple of 4 from the first byte of the connection, and
the HELLO frame counts. The data has no frame CRC, because TCP and the
Ethernet FCS cover it.

Weir writes the data in parts of 64 KiB as it comes in. After the last block
it replies with 16 bytes, `a` then `b` as u64 little endian, over the data as
64-bit little-endian words:

```
a = 0, b = 0
for each word w: a = a + w, b = b + a    (both mod 2^64)
```

The host computes the same sum and compares it. The sum shows what Weir got
and gave to the card. Only a BLK_HASH that reads the blocks back shows what
the card holds.

After a range, device or write error, Weir still reads the rest of the data,
then replies with the error, so the next frame decodes. A write error gives the
first block that failed. A count of 0 gives code 2. On JTAG the request gives
code 1.

### Errors

| Code | Cause |
|---|---|
| 8 | `no_link`: no Ethernet device, no link in 5 s, or no network code in the image. |
| 9 | `no_lease`: DHCP gave no lease in 10 s. |
| 10 | `bad_token`: the HELLO token is wrong. |
| 11 | `not_open`: no HELLO yet. BLK_STREAM also gives this code in this version. |

### Security

The token comes from the host over JTAG. The network is not encrypted, so a
LAN host that watches the traffic sees the token and the data. Use the network
on a trusted LAN only. A LAN host can still keep the one client slot busy and
deny service, for example with SYN packets, but it cannot send a request
without the token. The JTAG chain gives the same access with no token, so the
JTAG cable is the trust anchor.

### MAC address

Weir uses the first of `local-mac-address` and `mac-address` of the node that
is not all zero. Without one, it makes a locally administered address from the
model name and the unit ID. With no unit ID, the time at the start goes in, so
the address changes at each boot.
