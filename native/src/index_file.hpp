#pragma once

#include <cerrno>
#include <cstdlib>
#include <fcntl.h>
#include <stdexcept>
#include <string>
#include <string_view>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

namespace tiger {
// A PCOD file may be replaced while a frontend keeps its session alive.
// Keep the original inode, and never map mutable user files without protection
// against a concurrent truncation (plain MAP_PRIVATE can still raise SIGBUS).
class IndexFile {
  int fd = -1;
  struct stat initial{};
  std::string_view mapping;
  std::string copy;

public:
  explicit IndexFile(const std::string &path) {
    struct File {
      int fd;
      ~File() {
        if (fd >= 0)
          close(fd);
      }
    } file{open(path.c_str(), O_RDONLY | O_CLOEXEC | O_NONBLOCK)};
    if (file.fd < 0 || fstat(file.fd, &initial) || !S_ISREG(initial.st_mode) ||
        initial.st_size <= 0)
      throw std::runtime_error("invalid PCOD file: " + path);
    const size_t size = initial.st_size;
#if defined(__APPLE__) && defined(MAP_RESILIENT_MEDIA)
    if (!std::getenv("TIGER_DISABLE_INDEX_MMAP")) {
      void *p = mmap(nullptr, size, PROT_READ, MAP_PRIVATE | MAP_RESILIENT_MEDIA,
                     file.fd, 0);
      if (p != MAP_FAILED) {
        mapping = {static_cast<const char *>(p), size};
        fd = file.fd;
        file.fd = -1;
        char state = 0;
        if (mincore(p, 1, &state) == 0 && !(state & MINCORE_INCORE)) {
          // Overlap cold reads with opening the other files and the model.
          constexpr size_t budget = 4 * 1024 * 1024;
          struct radvisory hint{0, int(size < budget ? size : budget)};
          fcntl(fd, F_RDADVISE, &hint);
        }
        return;
      }
    }
#endif
    // Keep the ordinary read path for unsupported hosts and failed mappings.
    copy.resize(size);
    for (size_t done = 0; done < size;) {
      auto n = read(file.fd, copy.data() + done, size - done);
      if (n < 0 && errno == EINTR)
        continue;
      if (n <= 0)
        throw std::runtime_error("cannot read PCOD file: " + path);
      done += n;
    }
  }
  IndexFile(const IndexFile &) = delete;
  IndexFile &operator=(const IndexFile &) = delete;
  ~IndexFile() {
    if (fd >= 0) {
      munmap(const_cast<char *>(mapping.data()), mapping.size());
      close(fd);
    }
  }
  std::string_view view() const {
    return fd >= 0 ? mapping : std::string_view(copy);
  }
  void check() const {
#if defined(__APPLE__) && defined(MAP_RESILIENT_MEDIA)
    // Resilient mappings can return zeros or cached bytes after a truncate.
    struct stat now{};
    if (fd >= 0 && (fstat(fd, &now) || now.st_size != initial.st_size ||
                    now.st_mtimespec.tv_sec != initial.st_mtimespec.tv_sec ||
                    now.st_mtimespec.tv_nsec != initial.st_mtimespec.tv_nsec))
      throw std::runtime_error("PCOD file changed in place");
#endif
  }
};
} // namespace tiger
