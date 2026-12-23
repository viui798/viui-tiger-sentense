#pragma once

#include <cstdint>
#include <fcntl.h>
#include <sys/mman.h>
#include <unistd.h>

namespace tiger {

// Called only after checking all index extents in this section. The shipped
// model has 256 sparse ranges per order, totaling at most 1.8 MB per order.
// Hints never replace validation or touch the much larger compressed blocks.
template <class Buckets>
void prefetchIndexes(int fd, const unsigned char *data, const Buckets &buckets,
                     std::uint64_t entrySize) {
  constexpr std::uint64_t budget = 2 * 1024 * 1024;
  std::uint64_t requested = 0;
  for (const auto &bucket : buckets) {
    if (!bucket.indexes)
      continue;
    if (!requested) {
      // A new process often finds the previous session's pages in the cache.
      const auto page = getpagesize();
      char state = 0;
      if (mincore(data + (bucket.index / page) * page, 1, &state) == 0 &&
          (state & MINCORE_INCORE))
        return;
    }
    const auto bytes = entrySize * bucket.indexes;
    if (bytes > budget - requested)
      return;
    struct radvisory hint{static_cast<off_t>(bucket.index),
                           static_cast<int>(bytes)};
    if (fcntl(fd, F_RDADVISE, &hint) < 0)
      return;
    requested += bytes;
  }
}

} // namespace tiger
