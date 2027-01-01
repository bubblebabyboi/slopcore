# F2 packet payloads

`make -C fpga/host test-net` runs the offline C++17 checks for the
payload part of #92. The host test target also runs them. The helper
has a C interface for `slop_host.c`. It opens no device or network interface.

## Transfer contract

Use one `slop_frame` per in-flight payload. The producer sets `length`
and starts with `done = 0`. A frame contains 60 to 1514 bytes, excluding
the Ethernet frame check sequence (#90). The ingress adapter below handles
padding and oversize input before calling the word transfer functions.

- `slop_frame_write` sends host bytes toward the board. Byte zero goes
  in bits 7–0 of the first word. Unused bytes of the final word are zero.
- `slop_frame_read` receives bytes from the board. Only the declared
  payload reaches the host buffer, even for an incomplete last word.
- Each call attempts at most `budget` word transfers. Return to the
  console loop on `MORE` or `BUSY` and resume with the same frame. A
  blocked callback must leave the word unconsumed. Abort on error.
- Only publish or acknowledge after `DONE`.

## Host-to-board ingress

`slop_ingress_poll` in `net_ingress.h` owns one pending frame. Initialize a
`struct slop_ingress` to zero. Supply nonblocking receive, write and publish
callbacks. The eventual mailbox driver must reserve a slot for the entire
transfer. When both board buffers are full, pass zero for `ready`. The
poll then leaves packets at the source. A zero budget also prevents reads.

Each poll receives at most one packet. The word budget includes the final
publish operation. Resume on `MORE` or `BUSY`. Publication can stall even
after every word has been written. Only a successful publish increments
`published`. Input must start with the Ethernet header and omit both the TAP
packet-info header and FCS. Read up to 1515 bytes to catch truncation. Frames
of 14 to 59 bytes get zero padding. Shorter or oversized packets increment
`malformed` and return `INVALID`.

An I/O failure increments `errors` once and blocks further callbacks. A
publish failure can have an unknown outcome. Quiesce the mailbox before
`slop_ingress_reset`, which counts pending transfers as `aborted` and keeps
the other counters. No live TAP device, filtering, routing or register access
is enabled by this code.

## Hardware boundary

The four 2 KiB ping-pong buffers in #90 fit the proposed 8 KiB **SoC**
window. The SoC device bus supports 64-bit stores with byte enables.
The F2 **OCL** register block accepts 32-bit accesses and decodes only
address bits 11–2 (`rtl/fpga/slop_ocl_regs.sv`). An 8 KiB linear mapping
there would alias the live control registers. The callback receives a
byte offset within a payload. It must never be used directly as a BAR
address. The mailbox register layout and capability check remain open.
The existing OCL clock converter already crosses from the Shell to the
core clock. See [the F2 register map](../../docs/FPGA_F2.md#ocl-register-map-apppf-bar0-32-bit-accesses).
