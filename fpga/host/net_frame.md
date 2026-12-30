# F2 packet payloads

`make -C fpga/host test-net` runs the offline C++17 checks for the
payload part of #92. The host test target also runs them. The helper
has a C interface for `slop_host.c`. It opens no device or network interface.

## Transfer contract

Use one `slop_frame` per in-flight payload. The producer sets `length`
and starts with `done = 0`. A frame contains 60 to 1514 bytes, excluding
the Ethernet frame check sequence (#90). A future TAP adapter must
detect oversize input before copying it and zero-pad short, valid
Ethernet frames. Padding and any device-side frame check sequence are
outside this helper.

- `slop_frame_write` sends host bytes toward the board. Byte zero goes
  in bits 7–0 of the first word. Unused bytes of the final word are zero.
- `slop_frame_read` receives bytes from the board. Only the declared
  payload reaches the host buffer, even for an incomplete last word.
- Each call attempts at most `budget` word transfers. Return to the
  console loop on `MORE` or `BUSY` and resume with the same frame. A
  blocked callback must leave the word unconsumed. Abort on error.
- Only publish or acknowledge after `DONE`. Buffer ownership, reset,
  backpressure before reading TAP and accounting for drops still need
  the mailbox and host loop.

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
