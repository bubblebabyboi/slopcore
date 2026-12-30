// F2 packet payloads (#90, #92). Host-local state, never mapped onto a BAR.
#ifndef SLOP_NET_FRAME_H
#define SLOP_NET_FRAME_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// The Ethernet device's frame lengths exclude the FCS. A TAP adapter must
// pad short frames to 60 bytes and detect truncation before handing one in.
enum { SLOP_FRAME_MIN = 60, SLOP_FRAME_MAX = 1514 };
struct slop_frame {
  size_t length;  // exact byte count from the producer, before any narrowing
  size_t done;    // set to zero at the start of a frame
  uint8_t data[SLOP_FRAME_MAX];
};

// A callback handles one 32-bit word. Its offset counts bytes from the
// start of this payload, independent of the eventual OCL register layout.
// BUSY guarantees no transfer, so the same word can be retried.
enum slop_word_result { SLOP_WORD_OK, SLOP_WORD_BUSY, SLOP_WORD_ERROR };
typedef enum slop_word_result (*slop_put_word)(void *ctx, size_t offset, uint32_t word);
typedef enum slop_word_result (*slop_get_word)(void *ctx, size_t offset, uint32_t *word);

enum slop_frame_result {
  SLOP_FRAME_DONE,     // all payload bytes moved
  SLOP_FRAME_MORE,     // word budget exhausted
  SLOP_FRAME_BUSY,     // stopped at the first blocked word
  SLOP_FRAME_INVALID,  // invalid size, cursor or callback, no I/O
  SLOP_FRAME_ERROR     // failed I/O, abort the frame
};

// Keep exclusive ownership and the same length and direction across calls.
// Resume MORE or BUSY on a later poll. Only DONE permits publication or
// acknowledgement. The caller owns error recovery, drop counts and reset.
enum slop_frame_result slop_frame_write(struct slop_frame *frame, size_t budget,
                                         slop_put_word put, void *ctx);
enum slop_frame_result slop_frame_read(struct slop_frame *frame, size_t budget,
                                        slop_get_word get, void *ctx);

#ifdef __cplusplus
}
#endif
#endif
