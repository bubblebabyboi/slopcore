// Move one frame over OCL in bounded steps so the host can service the UART.
#include "net_frame.h"
#include <algorithm>

namespace {
template <class Transfer>
slop_frame_result step(slop_frame *frame, size_t budget, Transfer transfer) {
  if (!frame || frame->length < SLOP_FRAME_MIN || frame->length > SLOP_FRAME_MAX ||
      frame->done > frame->length || (frame->done != frame->length && frame->done % 4))
    return SLOP_FRAME_INVALID;

  while (frame->done < frame->length) {
    if (!budget) return SLOP_FRAME_MORE;
    --budget;
    const size_t n = std::min<size_t>(4, frame->length - frame->done);
    const auto result = transfer(frame->done, n);
    if (result == SLOP_WORD_BUSY) return SLOP_FRAME_BUSY;
    if (result != SLOP_WORD_OK) return SLOP_FRAME_ERROR;
    frame->done += n;
  }
  return SLOP_FRAME_DONE;
}
}  // namespace

slop_frame_result slop_frame_write(slop_frame *frame, size_t budget, slop_put_word put, void *ctx) {
  if (!put) return SLOP_FRAME_INVALID;
  return step(frame, budget, [&](size_t offset, size_t n) {
    // OCL writes are always whole words. Clear unused high bytes to
    // avoid sending bytes left over from a previous, longer frame.
    uint32_t word = 0;
    for (size_t i = 0; i < n; ++i) word |= uint32_t(frame->data[offset + i]) << (8 * i);
    return put(ctx, offset, word);
  });
}

slop_frame_result slop_frame_read(slop_frame *frame, size_t budget, slop_get_word get, void *ctx) {
  if (!get) return SLOP_FRAME_INVALID;
  return step(frame, budget, [&](size_t offset, size_t n) {
    uint32_t word = 0;
    const auto result = get(ctx, offset, &word);
    if (result == SLOP_WORD_OK)
      for (size_t i = 0; i < n; ++i) frame->data[offset + i] = uint8_t(word >> (8 * i));
    return result;
  });
}
