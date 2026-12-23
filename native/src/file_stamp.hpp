#pragma once

#include <filesystem>
#include <stdexcept>
#include <tuple>
#if defined(__APPLE__)
#include <sys/stat.h>
#endif

namespace tiger {
// Only sampled when opening a resource, never in candidate lookup. Atomic
// replacements may preserve both length and modification time.
inline auto fileStamp(const std::filesystem::path &path) {
#if defined(__APPLE__)
  struct stat st{};
  if (::stat(path.c_str(), &st) || !S_ISREG(st.st_mode))
    throw std::runtime_error("invalid file: " + path.string());
  return std::make_tuple(st.st_dev, st.st_ino, st.st_size, st.st_mtimespec.tv_sec,
                         st.st_mtimespec.tv_nsec, st.st_ctimespec.tv_sec,
                         st.st_ctimespec.tv_nsec);
#else
  return std::make_tuple(std::filesystem::file_size(path),
                         std::filesystem::last_write_time(path));
#endif
}
using FileStamp = decltype(fileStamp(std::filesystem::path{}));
} // namespace tiger
