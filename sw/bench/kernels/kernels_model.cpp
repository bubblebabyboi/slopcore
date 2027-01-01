// Host model of the kernels benchmark: writes kernels_kat.h.
//
// An independent re-implementation of main.c's input generator (splitmix64
// streams per kernel and array) and of every kernel's reference output, in
// exact arithmetic. For the integer kernels these are integers. Every
// floating-point input is k/16 (1 <= |k| <= 127), so every product is a multiple
// of 1/256, and so is 3/8 of an input: the model adds up whole numbers of 1/256
// in 64 bits. Nothing is rounded, and put_sum() shows that turning the sum into
// the target format, the last step, does not round either.
//
// The KAT of each kernel is the FNV-1a 64 hash of the reference output's
// memory image (little-endian), as main.c computes it.
//
//   kernels_model <kernels_kat.h>            write the file
//   kernels_model --check <kernels_kat.h>    exit 1 unless it is up to date
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iostream>
#include <iterator>
#include <sstream>
#include <string>
#include <vector>

namespace {

// Sizes: kernels.h
constexpr int kI8 = 4096, kI16 = 2048, k32 = 1024, k64 = 512, kMem = 4096;
constexpr int kGemm = 32, kFir = 1024, kTaps = 16;

using Image = std::vector<uint8_t>;  // a kernel's output in memory
using Terms = std::vector<int64_t>;  // in units of 1/256

[[noreturn]] void fail(const std::string& what) {
  std::cerr << "kernels_model: " << what << '\n';
  std::exit(1);
}

// splitmix64, one stream per (kernel, array): main.c rng_seed().
struct Rng {
  uint64_t x;
};
Rng stream(uint64_t kernel, uint64_t array) { return {0x5349474C4B524E00 ^ kernel << 8 ^ array}; }
uint64_t next(Rng& rng) {
  uint64_t z = rng.x += 0x9E3779B97F4A7C15;
  z = (z ^ z >> 30) * 0xBF58476D1CE4E5B9;
  z = (z ^ z >> 27) * 0x94D049BB133111EB;
  return z ^ z >> 31;
}

// n signed integers: the upper `bits` bits of the random numbers.
std::vector<int64_t> integers(uint64_t kernel, uint64_t array, int n, int bits) {
  Rng rng = stream(kernel, array);
  std::vector<int64_t> v;
  while (n-- > 0) v.push_back(static_cast<int64_t>(next(rng)) >> (64 - bits));
  return v;
}

// n floating-point inputs in units of 1/16: 1 <= |k| <= 127 (main.c fp_k).
std::vector<int64_t> sixteenths(uint64_t kernel, uint64_t array, int n) {
  Rng rng = stream(kernel, array);
  std::vector<int64_t> v;
  while (n-- > 0) {
    const int64_t k = static_cast<int64_t>((next(rng) >> 33) % 254) - 127;
    v.push_back(k >= 0 ? k + 1 : k);
  }
  return v;
}

void put(Image& image, uint64_t value, int bytes) {
  for (int i = 0; i < bytes; ++i) image.push_back(static_cast<uint8_t>(value >> 8 * i));
}

// The sum of the terms as binary32 (4 bytes) or binary64 (8 bytes).
//
// Those formats hold every integer below 2^24 or 2^53, and dividing by 256 only
// changes the exponent. The absolute values of the terms add up to less than
// that, checked here, so the sum converts without rounding. So does every partial
// sum in any order, with or without fusion: the C and RVV kernels may add in any
// order and must still match the reference bit for bit.
void put_sum(Image& image, const Terms& terms, int bytes) {
  int64_t sum = 0, absolute = 0;
  for (const int64_t term : terms) {
    sum += term;
    absolute += std::abs(term);
  }
  if (absolute >= int64_t{1} << (bytes == 4 ? 24 : 53)) fail("a sum depends on the order");
  if (bytes == 4) {
    const float value = static_cast<float>(sum) / 256;
    uint32_t bits;
    std::memcpy(&bits, &value, sizeof bits);
    put(image, bits, 4);
  } else {
    const double value = static_cast<double>(sum) / 256;
    uint64_t bits;
    std::memcpy(&bits, &value, sizeof bits);
    put(image, bits, 8);
  }
}

// c[i] = a[i] + b[i], inputs one bit smaller than the format: no overflow
Image vadd(int kernel, int n, int bytes) {
  const auto a = integers(kernel, 0, n, 8 * bytes - 1), b = integers(kernel, 1, n, 8 * bytes - 1);
  Image image;
  for (int i = 0; i < n; ++i) put(image, a[i] + b[i], bytes);
  return image;
}

// y[i] + a x[i], one application, a = KN_AXPY_A = 3/8
Image axpy(int kernel, int n, int bytes) {
  const auto x = sixteenths(kernel, 0, n), y = sixteenths(kernel, 1, n);
  Image image;
  for (int i = 0; i < n; ++i) put_sum(image, {16 * y[i], 6 * x[i]}, bytes);  // 1/16 = 16/256
  return image;
}

Image ddot() {
  const auto x = sixteenths(5, 0, k64), y = sixteenths(5, 1, k64);
  Terms terms;
  for (int i = 0; i < k64; ++i) terms.push_back(x[i] * y[i]);
  Image image;
  put_sum(image, terms, 8);
  return image;
}

// Sum of products of full-range integers, modulo 2^64 or 2^32.
Image integer_dot(int kernel, int n, int bits, int bytes) {
  const auto x = integers(kernel, 0, n, bits), y = integers(kernel, 1, n, bits);
  uint64_t sum = 0;
  for (int i = 0; i < n; ++i) sum += static_cast<uint64_t>(x[i] * y[i]);
  Image image;
  put(image, sum, bytes);
  return image;
}

Image copied() {
  Image image;
  for (const int64_t byte : integers(7, 0, kMem, 8)) put(image, byte, 1);
  return image;
}

Image gemm(int kernel, int bytes) {
  const auto a = sixteenths(kernel, 0, kGemm * kGemm), b = sixteenths(kernel, 1, kGemm * kGemm);
  Image image;
  for (int i = 0; i < kGemm; ++i)
    for (int j = 0; j < kGemm; ++j) {
      Terms terms;
      for (int k = 0; k < kGemm; ++k) terms.push_back(a[i * kGemm + k] * b[k * kGemm + j]);
      put_sum(image, terms, bytes);
    }
  return image;
}

Image gemm_i8() {
  const auto a = integers(14, 0, kGemm * kGemm, 8), b = integers(14, 1, kGemm * kGemm, 8);
  Image image;
  for (int i = 0; i < kGemm; ++i)
    for (int j = 0; j < kGemm; ++j) {
      int64_t sum = 0;
      for (int k = 0; k < kGemm; ++k) sum += a[i * kGemm + k] * b[k * kGemm + j];
      put(image, sum, 4);
    }
  return image;
}

Image fir() {
  const auto h = sixteenths(11, 0, kTaps), x = sixteenths(11, 1, kFir + kTaps - 1);
  Image image;
  for (int i = 0; i < kFir; ++i) {
    Terms terms;
    for (int t = 0; t < kTaps; ++t) terms.push_back(h[t] * x[i + t]);
    put_sum(image, terms, 4);
  }
  return image;
}

uint64_t fnv1a64(const Image& image) {
  uint64_t h = 0xCBF29CE484222325;
  for (const uint8_t byte : image) h = (h ^ byte) * 0x100000001B3;
  return h;
}

std::string header() {
  const struct {
    const char* name;
    Image image;
  } kKernels[] = {
      {"VADD_I32", vadd(1, k32, 4)},
      {"VADD_I64", vadd(2, k64, 8)},
      {"DAXPY", axpy(3, k64, 8)},
      {"SAXPY", axpy(4, k32, 4)},
      {"DDOT", ddot()},
      {"IDOT_I32", integer_dot(6, k32, 32, 8)},
      {"MEMCPY", copied()},
      {"MEMSET", Image(kMem, 0x3C)},
      {"DGEMM", gemm(9, 8)},
      {"SGEMM", gemm(10, 4)},
      {"FIR_F32", fir()},
      {"MAC_I8", integer_dot(12, kI8, 8, 4)},
      {"MAC_I16", integer_dot(13, kI16, 16, 4)},
      {"GEMM_I8", gemm_i8()},
  };
  std::ostringstream text;
  text << R"(/* Generated by kernels_model.cpp: do not edit. FNV-1a 64 of each
 * kernel's reference output (memory image, little-endian), computed
 * on the host in exact arithmetic from main.c's inputs. */
#ifndef KERNELS_KAT_H
#define KERNELS_KAT_H
)";
  text << std::hex;
  text.fill('0');
  for (const auto& kernel : kKernels) {
    text << "#define KAT_" << kernel.name << " 0x";
    text.width(16);
    text << fnv1a64(kernel.image) << "ull\n";
  }
  text << "#endif\n";
  return text.str();
}

}  // namespace

int main(int argc, char** argv) {
  const bool check = argc == 3 && std::string(argv[1]) == "--check";
  if ((argc != 2 && !check) || argv[argc - 1][0] == '-') fail("usage: kernels_model [--check] <kernels_kat.h>");
  const std::string path = argv[argc - 1], text = header();
  if (check) {
    std::ifstream file(path);
    if (std::string(std::istreambuf_iterator<char>(file), {}) != text)
      fail(path + " is out of date: write it again without --check");
    std::cout << path << ": up to date\n";
  } else if (!(std::ofstream(path) << text).flush()) {
    fail("cannot write " + path);
  }
}
