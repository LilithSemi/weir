# SBI

Weir provides the RISC-V Supervisor Binary Interface (SBI) to the supervisor. It
runs in M-mode and answers the `ecall`s that S-mode makes. The trap handler in
`src/arch/riscv/trap.zig` routes each `ecall` to `src/sbi/sbi.zig`.

Weir reports SBI specification version 2.0. Its implementation ID is `MWRI`
("Lilith Semiconductor Weir").

## Extensions

| Extension | EID | Functions |
| --- | --- | --- |
| Base | `0x10` | spec version, impl ID, impl version, probe, mvendorid, marchid, mimpid |
| Timer (TIME) | `0x54494D45` | `set_timer` |
| IPI | `0x735049` | `send_ipi` |
| RFENCE | `0x52464E43` | `remote_fence_i`, `remote_sfence_vma`, `remote_sfence_vma_asid` |
| HSM | `0x48534D` | `hart_start`, `hart_stop`, `hart_get_status`, `hart_suspend` |
| Debug console (DBCN) | `0x4442434E` | `console_write`, `console_read`, `console_write_byte` |
| System reset (SRST) | `0x53525354` | `system_reset` |
| CPPC | `0x43505043` | `probe`, `read`, `read_hi`, `write`, only when the board file gives `.cpu.clock_hz` |
| Weir firmware | `0x0A575249` | variable `call`, image returned |
| Legacy | `0x01`, `0x02`, `0x08` | `console_putchar`, `console_getchar`, `shutdown` |

The Base extension reads `mvendorid`, `marchid`, and `mimpid` from the machine
CSRs, so it reports the real part identity.

## Timer

`set_timer` uses the Sstc extension when the core has it: it writes `stimecmp`
to arm the supervisor timer directly. On a minimal core without Sstc (such as
River's creek), it programs the machine timer through the CLINT and re-arms the
machine timer interrupt. The M-mode timer handler then relays the event to
S-mode as a supervisor timer interrupt.

## Console

The debug console and the legacy console share the platform UART through
`src/console/console.zig`. `console_read` and `console_getchar` are
non-blocking: they return the bytes the UART holds now, or none. This gives a
booted OS an interactive console.

## Inter-hart operations

`send_ipi` and the RFENCE functions target a set of harts through a CLINT
software-interrupt mailbox (`src/sbi/ipi.zig`). A hart fences itself directly
and never sends itself an IPI. HSM parks secondary harts in M-mode until a
`hart_start` wakes one at the entry point the caller gave. `hart_suspend` takes
the default retentive type 0 and the default non-retentive type `0x80000000`.
Both wait with `wfi` until an interrupt comes.

## CPPC

The CPPC extension gives fixed values from `.cpu.clock_hz` of the board file.
The highest, nominal, lowest nonlinear, lowest and desired perf are the clock
in kHz. The reference perf is the timebase in kHz. The lowest and nominal
frequency are the clock in MHz. The reference counter is `time` and the
delivered counter is `mcycle`, both of the calling hart. A write to the
desired perf has no effect. Without a clock in the board file, the probe
gives 0.

## Variables

The Weir firmware extension (EID `0x0A575249`) has two functions. This section
is about the variable call, `call` (FID 0). For FID 1, see
[Image returned](#image-returned). The variable call runs an EFI variable
request on the variable store in M-mode. The UEFI runtime stubs make this call.
See [uefi.md](uefi.md#runtime-access).

The one argument is the address of the request block. M-mode accepts only the
address of Weir's own request block, which lies in the EFI runtime data region.
The call returns one of these SBI values:

| Value | Meaning |
| --- | --- |
| Success | M-mode ran the request. The `status` field holds the result |
| `SBI_ERR_INVALID_ADDRESS` | The address is not the request block |
| `SBI_ERR_NOT_SUPPORTED` | The board has no variable store |
| `SBI_ERR_DENIED` | Another call is running |

`probe_extension` reports the extension only when the board has a store.

The request block is the `Request` struct in `src/var/rt_abi.zig`. S-mode and
M-mode share this layout.

| Offset | Field | Meaning |
| --- | --- | --- |
| 0 | `op` | 1 get, 2 set, 3 next, 4 query, 5 seal |
| 4 | `status` | The result. 0 success, 1 not found, 2 buffer too small, 3 invalid, 4 out of resources, 5 device error |
| 8 | `attributes` | The variable attributes |
| 16 | `data_size` | The size of `data` in bytes |
| 24 | `name_size` | The size of `name` in bytes, with the terminator |
| 32 | `max_storage` | The query result: the total storage |
| 40 | `remaining` | The query result: the free storage |
| 48 | `max_var` | The query result: the largest variable |
| 56 | `guid` | The vendor GUID, 16 bytes |
| 72 | `name` | The name, 256 UTF-16 units at most |
| 584 | `data` | The variable data, 32 KiB at most |

The `seal` operation applies the store rules for the time after
`ExitBootServices`. `ExitBootServices` makes this request.

## Image returned

The image returned function (EID `0x0A575249`, FID 1) gives the status of the
first EFI image back to the boot manager in M-mode. The first image is the image
that Weir starts in S-mode itself. The argument in a0 is the status of the
image. When the image returns from its entry or calls Exit, the S-mode function
`runFirst` makes this call. M-mode then goes on with the next boot entry. See
[boot-flow.md](boot-flow.md#stage-3-boot-the-operating-system).

M-mode accepts the call only when all of these are true:

- The call comes from S-mode.
- The call comes from the hart that started the first image.
- The `ecall` is the one at `weir_image_returned_ecall` in
  `src/uefi/uefi.zig`. M-mode compares `mepc` with that address.
- The first image did not call ExitBootServices.

When it accepts the call, the call does not return. Else the call returns
`SBI_ERR_DENIED` and M-mode changes nothing. After a denied call from
`runFirst`, Weir asks for a shutdown.

`probe_extension` gives `vars.supported()` for this EID, so it reports the
extension only when the board has a variable store. FID 1 works also when the
probe reports 0. Only Weir's own S-mode code makes the call, and it does not
probe first.

## System reset

`system_reset` accepts the types shutdown (0), cold reboot (1) and warm reboot
(2). Another type gives `SBI_ERR_INVALID_PARAM`. The legacy `shutdown` call does a shutdown. The EFI
`ResetSystem` service makes this call.

Weir prints the type and the reason of each call, for example
`[weir] srst: type=cold reason=0`, and sends the line before the reset.

Weir uses the reset devices of the device tree. A cold reboot on a power
controller with no cold reboot level is a warm reboot, and Weir prints a line
about it. The two reboot types are the same on the other devices. See
[device-tree.md](device-tree.md#reset-and-power).

For a reboot on a board with no reset device, Weir starts each hart again at the
start of the boot ROM, with interrupts off and `satp` clear. The boot ROM then
loads the firmware again. This does not reset the devices, so the boot code
must set up each device that it uses. A tree with no boot ROM node gives no
reboot: Weir prints a line and stops the harts.

For a shutdown on a board with no power device, Weir prints a line and stops
the harts. The board stays on.

## Not yet implemented

Weir does not yet provide PMU, SUSP, STA, CPPC, or the SBI v3 extensions (SSE,
FWFT, MPXY). The RFENCE hypervisor fences (`hfence.gvma`, `hfence.vvma`) are also
absent. `probe_extension` reports these as unsupported.
