#include "../net_ingress.h"
#include <algorithm>
#include <cstdio>
#include <cstdlib>

#define CHECK(e) do { if (!(e)) { std::fprintf(stderr, "line %d: %s\n", __LINE__, #e); std::exit(1); } } while (0)

namespace {
struct Bus {
  size_t length, reads, writes, sends, bytes;
  slop_word_result rx, tx, commit;
  unsigned char pattern;
};

slop_word_result receive(void *ctx, uint8_t *packet, size_t size, size_t *length) {
  Bus &b = *static_cast<Bus *>(ctx);
  ++b.reads;
  CHECK(size == 1515);
  if (b.rx == SLOP_WORD_OK) {
    *length = b.length;
    std::fill_n(packet, std::min(size, b.length), b.pattern);
  }
  return b.rx;
}

slop_word_result put(void *ctx, size_t offset, uint32_t word) {
  Bus &b = *static_cast<Bus *>(ctx);
  ++b.writes;
  CHECK(offset == b.bytes);
  for (unsigned i = 0; i < 4; ++i)
    CHECK(uint8_t(word >> (8*i)) == (offset + i < b.length ? b.pattern : 0));
  if (b.tx == SLOP_WORD_OK) b.bytes += 4;
  return b.tx;
}

slop_word_result publish(void *ctx, size_t length) {
  Bus &b = *static_cast<Bus *>(ctx);
  ++b.sends;
  CHECK(length == std::max<size_t>(60, b.length));
  CHECK(b.bytes == ((length + 3) & ~size_t(3)));
  return b.commit;
}

slop_frame_result poll(slop_ingress &in, Bus &b, size_t budget, bool ready = true) {
  const auto r = b.reads, w = b.writes + b.sends;
  const auto result = slop_ingress_poll(&in, ready, budget, receive, put, publish, &b);
  CHECK(b.reads - r <= 1 && b.writes + b.sends - w <= budget);
  if (!ready || !budget) CHECK(r == b.reads && w == b.writes + b.sends);
  return result;
}
}  // namespace

int main() {
  slop_ingress in{};
  CHECK(slop_ingress_poll(nullptr, 1, 1, receive, put, publish, nullptr) == SLOP_FRAME_INVALID);
  CHECK(slop_ingress_poll(&in, 1, 1, nullptr, put, publish, nullptr) == SLOP_FRAME_INVALID);
  CHECK(slop_ingress_poll(&in, 1, 1, receive, nullptr, publish, nullptr) == SLOP_FRAME_INVALID);
  CHECK(slop_ingress_poll(&in, 1, 1, receive, put, nullptr, nullptr) == SLOP_FRAME_INVALID);
  for (size_t size = 1514; size >= 14; --size) {
    Bus b{};
    b.length = size;
    b.pattern = uint8_t(1 + size % 255);
    CHECK(poll(in, b, 10, false) == SLOP_FRAME_BUSY);
    CHECK(poll(in, b, 0) == SLOP_FRAME_MORE);
    b.rx = SLOP_WORD_BUSY;
    CHECK(poll(in, b, 4) == SLOP_FRAME_BUSY && !b.writes);
    b.rx = SLOP_WORD_OK;
    CHECK(poll(in, b, 1) == SLOP_FRAME_MORE);
    CHECK(poll(in, b, 7, false) == SLOP_FRAME_BUSY);
    b.tx = SLOP_WORD_BUSY;
    CHECK(poll(in, b, 7) == SLOP_FRAME_BUSY && b.bytes == 4);
    b.tx = SLOP_WORD_OK;
    CHECK(poll(in, b, (std::max<size_t>(60, size)+3)/4-1) == SLOP_FRAME_MORE);
    CHECK(!b.sends);
    b.commit = SLOP_WORD_BUSY;
    CHECK(poll(in, b, 1) == SLOP_FRAME_BUSY);
    b.commit = SLOP_WORD_OK;
    CHECK(poll(in, b, 1) == SLOP_FRAME_DONE);
    CHECK(b.reads == 2 && b.sends == 2 && !in.frame.length);
    CHECK(in.published == 1515 - size);
  }
  for (size_t size : {size_t(0),size_t(13),size_t(1515),SIZE_MAX}) {
    Bus b{};
    b.length = size;
    CHECK(poll(in, b, 1) == SLOP_FRAME_INVALID && !b.writes && !b.sends);
  }
  CHECK(in.malformed == 4);
  for (int stage = 0; stage < 3; ++stage) {
    Bus b{};
    b.length = 60;
    if (stage == 0) b.rx = SLOP_WORD_ERROR;
    if (stage == 1) b.tx = SLOP_WORD_ERROR;
    if (stage == 2) b.commit = SLOP_WORD_ERROR;
    CHECK(poll(in, b, 16) == SLOP_FRAME_ERROR);
    CHECK(poll(in, b, 16) == SLOP_FRAME_ERROR);
    CHECK(b.reads == 1 && b.sends == size_t(stage == 2));
    slop_ingress_reset(&in);
  }
  CHECK(in.errors == 3 && in.aborted == 2);
  Bus b{};
  b.length = 100;
  CHECK(poll(in, b, 3) == SLOP_FRAME_MORE);
  slop_ingress_reset(&in);
  b = Bus{};
  b.length = 14;
  CHECK(poll(in, b, 16) == SLOP_FRAME_DONE);
  CHECK(in.aborted == 3 && in.published == 1502);
  std::puts("NET INGRESS PASS");
}
