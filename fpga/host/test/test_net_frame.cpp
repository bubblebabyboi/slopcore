// Offline payload checks. The callbacks access only the local word array.
#include "../net_frame.h"
#include <algorithm>
#include <array>
#include <cstdio>
#include <cstdlib>
#include <cstring>

#define CHECK(c) do { if (!(c)) { std::fprintf(stderr, "line %d: %s\n", __LINE__, #c); std::abort(); } } while (0)

namespace {
struct Words {
  std::array<uint32_t, (SLOP_FRAME_MAX + 3) / 4> data{};
  size_t calls = 0;
  size_t next = 0;
  size_t stop = SIZE_MAX;
  slop_word_result blocked = SLOP_WORD_BUSY;

  slop_word_result access(size_t offset) {
    CHECK(offset == next && offset % 4 == 0 && offset / 4 < data.size());
    ++calls;
    if (offset == stop) return blocked;
    next += 4;
    return SLOP_WORD_OK;
  }
};

slop_word_result put(void *ctx, size_t offset, uint32_t word) {
  auto& w = *static_cast<Words *>(ctx);
  const auto result = w.access(offset);
  if (result == SLOP_WORD_OK) w.data[offset / 4] = word;
  return result;
}

slop_word_result get(void *ctx, size_t offset, uint32_t *word) {
  auto& w = *static_cast<Words *>(ctx);
  const auto result = w.access(offset);
  *word = result == SLOP_WORD_OK ? w.data[offset / 4] : 0xdeadbeef;
  return result;
}

void copy(slop_frame& frame, Words& words, bool reading) {
  auto step = [&](size_t budget) {
    return reading ? slop_frame_read(&frame, budget, get, &words)
                   : slop_frame_write(&frame, budget, put, &words);
  };
  const size_t n = (frame.length + 3) / 4;
  words.calls = words.next = 0;
  CHECK(step(0) == SLOP_FRAME_MORE && !words.calls);
  // Hold the first, middle and last word. The budget must bound the
  // number of callbacks per poll even when the last one reports BUSY.
  for (size_t stop : {size_t(0), n / 2, n - 1}) {
    words.stop = stop * 4;
    while (frame.done < words.stop) {
      const size_t budget = std::min<size_t>(7, (words.stop - frame.done) / 4);
      const size_t calls = words.calls;
      CHECK(step(budget) == SLOP_FRAME_MORE && words.calls == calls + budget);
    }
    const size_t calls = words.calls;
    CHECK(step(SIZE_MAX) == SLOP_FRAME_BUSY && words.calls == calls + 1);
    CHECK(frame.done == words.stop);
    if (reading) CHECK(frame.data[frame.done] == 0xa5);
  }
  words.stop = SIZE_MAX;
  CHECK(step(1) == SLOP_FRAME_DONE && frame.done == frame.length);
  CHECK(step(SIZE_MAX) == SLOP_FRAME_DONE && words.calls == n + 3);
}

void round_trip(size_t length) {
  slop_frame src{}, dst{};
  src.length = dst.length = length;
  std::memset(src.data, 0xff, sizeof src.data);
  std::memset(dst.data, 0xa5, sizeof dst.data);
  for (size_t i = 4; i < length; ++i) src.data[i] = uint8_t(i);
  Words words;
  copy(src, words, false);
  // All ones is valid payload. Word 1 independently fixes the byte order.
  CHECK(words.data[0] == UINT32_MAX && words.data[1] == 0x07060504);
  if (length % 4) {
    const uint32_t unused = UINT32_MAX << (8 * (length % 4));
    auto& tail = words.data[length / 4];
    CHECK(!(tail & unused));
    tail |= unused;  // high bytes from the mailbox must not reach the host
  }
  copy(dst, words, true);
  CHECK(std::memcmp(dst.data, src.data, length) == 0);
  for (size_t i = length; i < sizeof dst.data; ++i) CHECK(dst.data[i] == 0xa5);
}

void invalid(size_t length, size_t done) {
  Words words;
  slop_frame frame{};
  frame.length = length;
  frame.done = done;
  CHECK(slop_frame_read(&frame, SIZE_MAX, get, &words) == SLOP_FRAME_INVALID);
  CHECK(slop_frame_write(&frame, SIZE_MAX, put, &words) == SLOP_FRAME_INVALID);
  CHECK(!words.calls && frame.done == done);
}
}  // namespace

int main() {
  for (size_t n = 0; n < 60; ++n) invalid(n, 0);
  for (size_t n = 60; n <= 1514; ++n) round_trip(n);
  for (size_t n = 1515; n <= 2048; ++n) invalid(n, 0);
  invalid(SIZE_MAX, 0);
  invalid(61, 1);
  invalid(61, 64);
  invalid(61, SIZE_MAX);

  Words words;
  slop_frame frame{};
  frame.length = 61;
  CHECK(slop_frame_read(nullptr, 1, get, &words) == SLOP_FRAME_INVALID);
  CHECK(slop_frame_write(nullptr, 1, put, &words) == SLOP_FRAME_INVALID);
  CHECK(slop_frame_read(&frame, 1, nullptr, &words) == SLOP_FRAME_INVALID);
  CHECK(slop_frame_write(&frame, 1, nullptr, &words) == SLOP_FRAME_INVALID);
  CHECK(!words.calls);
  words.stop = 8;
  words.blocked = SLOP_WORD_ERROR;
  CHECK(slop_frame_read(&frame, 99, get, &words) == SLOP_FRAME_ERROR);
  CHECK(words.calls == 3 && frame.done == 8 && frame.data[8] == 0);
  words.next = frame.done = 0;
  CHECK(slop_frame_write(&frame, 99, put, &words) == SLOP_FRAME_ERROR);
  CHECK(words.calls == 6 && frame.done == 8);
  std::puts("OCL payloads PASS (60 to 1514 bytes, both directions)");
}
