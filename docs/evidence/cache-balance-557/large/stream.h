// Use unmarked QEMU windows larger than system RAM. Keep the existing
// cycle loop, predictor and all cache state live across input blocks.
#pragma once
#include <array>
#include <atomic>
#include <chrono>
#include <thread>
#include "config.h"

constexpr size_t kBlock = 65536, kBuffer = 16 * kBlock;
struct Stream {
  struct Lines { uint64_t first, last, data; };
  bool physical;
  std::vector<Lines> lines;
  std::vector<Inst> decoded = std::vector<Inst>(kBuffer);
  std::atomic<size_t> ready{0};
  std::array<std::atomic<size_t>, 8> consumed{};
  size_t n, readers;
  Stream(size_t size, size_t consumers, bool mapped) : physical(mapped), lines(mapped ? kBuffer : 0), n(size), readers(consumers) {
    for (auto& done : consumed) done.store(0);
  }
  void Produce(const std::string& path);
};
struct Cursor {
  Stream& input;
  size_t id;
  mutable size_t end = 0;
  uint64_t DataLine(const Inst& x, uint64_t asid) const {
    if (!input.physical) return Tagged(x.aux, asid) >> kLineShift;
    return input.lines[&x-input.decoded.data()].data;
  }
  uint64_t CodeLine(size_t i, uint64_t pc, uint64_t asid, bool high) const {
    if (!input.physical) return Tagged(pc, asid) >> kLineShift;
    const Stream::Lines& l = input.lines[i % kBuffer];
    return high ? l.last : l.first;
  }
  size_t size() const { return input.n; }
  const Inst& operator[](size_t i) const {
    if (i >= end) {
      if (i != end || i >= size()) std::abort();
      input.consumed[id].store(i);
      while (input.ready.load() <= i)
        std::this_thread::sleep_for(std::chrono::microseconds(100));
      end = std::min(i + kBlock, size());
    }
    // At most one previous block may still be referenced by the OOO core.
    if (i + 2 * kBlock < end) std::abort();
    return input.decoded[i % kBuffer];
  }
};
Result StreamOoo(const Trace& t, const OooConfig& cfg, const Cursor& in);
