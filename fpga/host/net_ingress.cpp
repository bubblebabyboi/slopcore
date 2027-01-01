#include "net_ingress.h"
#include <algorithm>
#include <cstring>

void slop_ingress_reset(slop_ingress *in) {
  if (!in) return;
  if (in->frame.length) ++in->aborted;
  in->frame.length = in->frame.done = 0;
  in->fault = 0;
}

slop_frame_result slop_ingress_poll(slop_ingress *in, int ready, size_t budget,
                                     slop_receive receive, slop_put_word put,
                                     slop_publish publish, void *ctx) {
  if (!in || !receive || !put || !publish) return SLOP_FRAME_INVALID;
  if (in->fault) return SLOP_FRAME_ERROR;
  if (!ready) return SLOP_FRAME_BUSY;
  if (!budget) return SLOP_FRAME_MORE;

  auto fault = [&]() {
    ++in->errors;
    in->fault = 1;
    return SLOP_FRAME_ERROR;
  };
  auto &f = in->frame;
  if (!f.length) {
    // One byte beyond the device limit distinguishes an oversized packet
    // truncated by read(2) from an exact maximum-length frame.
    uint8_t packet[SLOP_FRAME_MAX + 1];
    size_t n = 0;
    const auto result = receive(ctx, packet, sizeof packet, &n);
    if (result == SLOP_WORD_BUSY) return SLOP_FRAME_BUSY;
    if (result != SLOP_WORD_OK) return fault();
    if (n < 14 || n > SLOP_FRAME_MAX) {
      ++in->malformed;
      return SLOP_FRAME_INVALID;
    }
    f.length = std::max<size_t>(n, SLOP_FRAME_MIN);
    std::memcpy(f.data, packet, n);
    std::memset(f.data + n, 0, f.length - n);
  }
  const size_t remaining = (f.length - f.done + 3) / 4;
  const auto result = slop_frame_write(&f, budget, put, ctx);
  if (result == SLOP_FRAME_ERROR || result == SLOP_FRAME_INVALID) return fault();
  if (result != SLOP_FRAME_DONE) return result;
  if (remaining == budget) return SLOP_FRAME_MORE;
  const auto sent = publish(ctx, f.length);
  if (sent == SLOP_WORD_BUSY) return SLOP_FRAME_BUSY;
  if (sent != SLOP_WORD_OK) return fault();
  ++in->published;
  f.length = f.done = 0;
  return SLOP_FRAME_DONE;
}
