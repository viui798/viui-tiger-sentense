// TCSKNM03 v2 (Q8), POSIX, one reader per thread.
#pragma once
#include <array>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <fcntl.h>
#include <stdexcept>
#include <string_view>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <unordered_map>
#include <vector>

namespace tiger {
class Mapping {
  const uint8_t *data;

public:
  size_t size;
  explicit Mapping(const char *path) {
    int fd = open(path, O_RDONLY);
    if (fd < 0)
      throw std::runtime_error("cannot open model");
    struct stat st{};
    if (fstat(fd, &st) || st.st_size < 256 || !S_ISREG(st.st_mode)) {
      close(fd);
      throw std::runtime_error("invalid model file");
    }
    size = st.st_size;
    void *ptr = mmap(nullptr, size, PROT_READ, MAP_PRIVATE, fd, 0);
    close(fd);
    if (ptr == MAP_FAILED)
      throw std::runtime_error("mmap failed");
    data = static_cast<const uint8_t *>(ptr);
  }
  Mapping(const Mapping &) = delete;
  ~Mapping() { munmap(const_cast<uint8_t *>(data), size); }
  const uint8_t *at(uint64_t p, uint64_t bytes) const {
    if (p > size || bytes > size - p)
      throw std::runtime_error("invalid model offset");
    return data + p;
  }
};

class ReaderData {
  friend class Reader;
public:
  using History = std::array<uint16_t, 4>; // newest first
  struct Result {
    double score;
    uint16_t id;
  };

private:
  Mapping file;
  struct Quant {
    double min, step, bmin, bstep;
    double prob(int q) const { return min + step * q; }
    double bow(int q) const { return q ? bmin + bstep * (q - 1) : 0; }
  };
  Quant quant[5];
  const uint8_t *dirs[4];
  std::unordered_map<std::string_view, uint16_t> vocab;
  std::vector<double> unigram;
  uint16_t unknown, bos, eos;
  static uint16_t u16(const uint8_t *p) { return p[0] | p[1] << 8; }
  static uint32_t u32(const uint8_t *p) {
    return u16(p) | (uint32_t(u16(p + 2)) << 16);
  }
  static uint64_t u64(const uint8_t *p) {
    return u32(p) | (uint64_t(u32(p + 4)) << 32);
  }
  static void check(bool valid) {
    if (!valid)
      throw std::runtime_error("invalid TCSKNM03 Q8 model");
  }

  // Locate the last sparse index key <= history, then scan its variable-width
  // blocks.
  bool lookup(const History &h, unsigned n, uint16_t id, double &total) const {
    auto meta = dirs[n - 1] + 40 * (h[n - 1] % 256);
    size_t count = u32(meta + 24);
    if (!count)
      return false;
    auto index = file.at(u64(meta + 16), count * 16);
    auto compare = [&](const uint8_t *p) {
      for (unsigned i = 0; i < n; ++i) {
        int diff = int(u16(p + i * 2)) - h[n - 1 - i];
        if (diff)
          return diff;
      }
      return 0;
    };
    size_t lo = 0, hi = count;
    while (lo < hi) {
      auto mid = (lo + hi) / 2;
      if (compare(index + 16 * mid) <= 0)
        lo = mid + 1;
      else
        hi = mid;
    }
    if (!lo)
      return false;
    auto start = u64(index + 16 * (lo - 1) + 8);
    auto end = lo < count ? u64(index + 16 * lo + 8) : u64(meta + 16);
    check(start < end && start >= u64(meta) && end <= u64(meta + 16));
    auto p = file.at(start, end - start);
    size_t remaining = end - start, header = n * 2 + 3;
    while (remaining) {
      check(remaining >= header);
      size_t size = u16(p + n * 2 + 1), bytes = header + size * 3;
      check(bytes <= remaining);
      int cmp = compare(p);
      if (cmp > 0)
        return false;
      if (cmp == 0) {
        auto successors = p + header;
        lo = 0;
        hi = size;
        while (lo < hi) {
          auto mid = (lo + hi) / 2;
          if (u16(successors + 3 * mid) < id)
            lo = mid + 1;
          else
            hi = mid;
        }
        if (lo < size && u16(successors + 3 * lo) == id) {
          total += quant[n].prob(successors[3 * lo + 2]);
          return true;
        }
        total += quant[n - 1].bow(p[n * 2]);
        return false;
      }
      p += bytes;
      remaining -= bytes;
    }
    return false;
  }

public:
  explicit ReaderData(const char *path) : file(path) {
    auto h = file.at(0, 256);
    check(!memcmp(h, "TCSKNM03", 8) && u32(h + 8) == 2 && u32(h + 12) == 256 &&
          u64(h + 16) == file.size && u32(h + 24) == 5 && u32(h + 32) == 256);
    auto count = u32(h + 28);
    unknown = u16(h + 56);
    bos = u16(h + 58);
    eos = u16(h + 60);
    check(count <= 65536 && unknown < count && bos < count && eos < count);
    for (int i = 0; i < 4; i++)
      dirs[i] = file.at(u64(h + 64 + i * 24), 256 * 40);
    for (int i = 0; i < 5; i++) {
      auto q = h + 160 + 16 * i;
      quant[i] = {int32_t(u32(q)) / 1e7, u32(q + 4) / 1e9,
                  int32_t(u32(q + 8)) / 1e7, u32(q + 12) / 1e9};
    }
    auto left = u64(h + 48);
    auto p = file.at(u64(h + 40), left);
    vocab.reserve(count);
    for (unsigned i = 0; i < count; i++) {
      check(left >= 4);
      size_t len = u16(p);
      check(left >= len + 4);
      vocab[{reinterpret_cast<const char *>(p + 2), len}] = i;
      unigram.push_back(quant[0].prob(p[len + 2]));
      p += len + 4;
      left -= len + 4;
    }
    check(!left);
  }
  uint16_t bos_id() const { return bos; }
  int token_id(std::string_view token) const {
    if (token == "\2")
      return bos;
    if (token == "\3")
      return eos;
    auto it = vocab.find(token);
    return it == vocab.end() ? -1 : int(it->second);
  }
  bool observed(std::string_view previous, std::string_view target) const {
    int a = token_id(previous), b = token_id(target);
    double ignored = 0;
    return a >= 0 && b >= 0 && lookup({uint16_t(a)}, 1, b, ignored);
  }
};

// ReaderData belongs to the engine's shared, immutable inputs. Each query
// engine owns its score cache, even when both use the same model mapping.
class Reader {
public:
  using History = ReaderData::History;
  using Result = ReaderData::Result;

private:
  const ReaderData &data;
  struct Entry {
    History h{};
    uint16_t id = 0;
    unsigned n = 0;
    double score = 0;
  };
  // Keep 32768 scores like Lua, with 16 ways per set to reduce collisions.
  struct Set {
    std::array<Entry, 16> entries{};
    unsigned next = 0;
  };
  std::vector<Set> cache{2048};

public:
  explicit Reader(const ReaderData &data) : data(data) {}
  uint16_t bos_id() const { return data.bos_id(); }
  bool observed(std::string_view previous, std::string_view target) const {
    return data.observed(previous, target);
  }
  Result step(const History &h, unsigned n, std::string_view token) {
    ReaderData::check(n >= 1 && n <= 4);
    int found = data.token_id(token);
    uint16_t id = found < 0 ? data.unknown : found;
    unsigned hash = id;
    for (unsigned i = 0; i < n; i++)
      hash = hash * 16777619u ^ h[i];
    auto &set = cache[(hash ^ (hash >> 16)) % cache.size()];
    for (const auto &e : set.entries) {
      if (e.n == n && e.id == id && e.h == h)
        return {e.score, id};
      if (!e.n)
        break;
    }
    auto &e = set.entries[set.next++ % set.entries.size()];
    double total = 0;
    unsigned k = n;
    while (k && !data.lookup(h, k, id, total))
      --k;
    if (!k)
      total += data.unigram[id];
    e = {h, id, n, total * std::log(10.0)};
    return {e.score, id};
  }
};
} // namespace tiger
