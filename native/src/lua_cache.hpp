#pragma once

#include <lua.hpp>

#if defined(__APPLE__) && LUA_VERSION_NUM == 504
#include <CommonCrypto/CommonHMAC.h>
#include <array>
#include <cerrno>
#include <climits>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <dlfcn.h>
#include <fcntl.h>
#include <mach-o/loader.h>
#include <new>
#include <string>
#include <sys/stat.h>
#include <unistd.h>

namespace tiger::lua_cache {

// Never feed unauthenticated bytes from a Rime profile to Lua's undumper.
// The OS can purge the per-user key at any time. This just causes misses.
using Digest = std::array<unsigned char, 32>;
constexpr size_t limit = 2 * 1024 * 1024;
constexpr int readFlags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK;

struct File {
  int fd;
  ~File() {
    if (fd >= 0)
      close(fd);
  }
};

inline bool owned(const struct stat &s) {
  return s.st_uid == geteuid() && !(s.st_mode & 0077);
}

inline bool localKey(Digest &key) {
  char path[PATH_MAX];
  auto n = confstr(_CS_DARWIN_USER_CACHE_DIR, path, sizeof path);
  if (!n || n > sizeof path)
    return false;
  File dir{open(path, readFlags | O_DIRECTORY)};
  struct stat s{};
  if (fstat(dir.fd, &s) || !owned(s))
    return false;
  constexpr char name[] = "tiger-native-lua-v1.key";
  File file{openat(dir.fd, name, readFlags)};
  if (file.fd < 0 && errno == ENOENT) {
    File create{
        openat(dir.fd, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600)};
    if (create.fd >= 0) {
      arc4random_buf(key.data(), key.size());
      if (write(create.fd, key.data(), key.size()) == ssize_t(key.size()))
        return true;
      unlinkat(dir.fd, name, 0);
      return false;
    }
    file.fd = openat(dir.fd, name, readFlags);
  }
  return !fstat(file.fd, &s) && S_ISREG(s.st_mode) && owned(s) &&
         s.st_nlink == 1 && s.st_size == off_t(key.size()) &&
         read(file.fd, key.data(), key.size()) == ssize_t(key.size());
}

// Bind the cache to the actual Lua image (including architecture), even for
// two different builds of the same Lua release.
inline const unsigned char *runtimeId() {
  Dl_info info{};
  if (!dladdr(reinterpret_cast<const void *>(&lua_dump), &info))
    return nullptr;
  auto *header = static_cast<const mach_header_64 *>(info.dli_fbase);
  if (!header || header->magic != MH_MAGIC_64)
    return nullptr;
  auto *p = reinterpret_cast<const char *>(header + 1);
  for (uint32_t i = 0; i < header->ncmds; ++i) {
    auto *cmd = reinterpret_cast<const load_command *>(p);
    if (cmd->cmd == LC_UUID)
      return reinterpret_cast<const uuid_command *>(p)->uuid;
    p += cmd->cmdsize;
  }
  return nullptr;
}

struct Cache {
  int dir;
  Digest key;
  const unsigned char *runtime;
};

inline bool readAll(int fd, char *buf, size_t n) {
  size_t done = 0;
  while (done < n) {
    ssize_t r = read(fd, buf + done, n - done);
    if (r > 0)
      done += size_t(r);
    else if (r < 0 && errno == EINTR)
      continue;
    else
      return false;
  }
  return true;
}

inline bool writeAll(int fd, const char *buf, size_t n) {
  size_t done = 0;
  while (done < n) {
    ssize_t w = write(fd, buf + done, n - done);
    if (w > 0)
      done += size_t(w);
    else if (w < 0 && errno == EINTR)
      continue;
    else
      return false;
  }
  return true;
}

inline bool readFile(int dir, const char *name, std::string &data, bool cache) {
  const int flags = cache ? readFlags : (O_RDONLY | O_CLOEXEC);
  File file{openat(dir, name, flags)};
  struct stat s{};
  if (fstat(file.fd, &s) || !S_ISREG(s.st_mode) || s.st_size <= 0 ||
      s.st_size > off_t(limit) || (cache && (!owned(s) || s.st_nlink != 1)))
    return false;
  data.resize(s.st_size);
  return readAll(file.fd, data.data(), data.size());
}

inline Digest sign(const Cache &cache, const std::string &path,
                   const std::string &source, const std::string &record) {
  CCHmacContext mac;
  CCHmacInit(&mac, kCCHmacAlgSHA256, cache.key.data(), cache.key.size());
  CCHmacUpdate(&mac, cache.runtime, 16);
  CCHmacUpdate(&mac, path.c_str(), path.size() + 1);
  auto n = source.size();
  CCHmacUpdate(&mac, &n, sizeof n);
  CCHmacUpdate(&mac, source.data(), n);
  Digest tag;
  CCHmacUpdate(&mac, record.data() + tag.size(), record.size() - tag.size());
  CCHmacFinal(&mac, tag.data());
  return tag;
}

inline int append(lua_State *, const void *p, size_t n, void *arg) noexcept {
  auto &out = *static_cast<std::string *>(arg);
  if (!n)
    return 0;
  if (n > limit - out.size())
    return 1;
  try {
    out.append(static_cast<const char *>(p), n);
    return 0;
  } catch (...) {
    return 1;
  }
}

inline void publish(int dir, const char *name, const std::string &data) {
  char tmp[48];
  std::snprintf(tmp, sizeof tmp, ".tmp-%08x-%08x", arc4random(), arc4random());
  int fd = openat(dir, tmp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
  if (fd < 0)
    return;
  bool ok = writeAll(fd, data.data(), data.size());
  if (close(fd) || !ok || renameat(dir, tmp, dir, name))
    unlinkat(dir, tmp, 0);
}

// Called only for project modules on the normal user-directory search path.
// Returning nothing lets require's regular source searcher take over.
inline int load(lua_State *L) try {
  auto &cache = *static_cast<Cache *>(
      luaL_checkudata(L, lua_upvalueindex(1), "tiger.lua.cache"));
  size_t len = 0;
  const char *name = luaL_checklstring(L, 1, &len);
  if (!len || std::strspn(name, "abcdefghijklmnopqrstuvwxyz_0123456789") != len)
    return 0;
  const std::string file = std::string(name) + ".luac";
  const std::string path =
      std::string(luaL_checkstring(L, lua_upvalueindex(2))) + "/lua/" + name +
      ".lua";
  std::string source, record;
  if (!readFile(AT_FDCWD, path.c_str(), source, false))
    return 0;
  const auto chunk = "@" + path;
  const auto offset = cache.key.size();
  if (readFile(cache.dir, file.c_str(), record, true) &&
      record.size() > offset &&
      !timingsafe_bcmp(sign(cache, path, source, record).data(), record.data(),
                       offset)) {
    if (luaL_loadbufferx(L, record.data() + offset, record.size() - offset,
                         chunk.c_str(), "b") == LUA_OK) {
      lua_pushstring(L, path.c_str());
      return 2;
    }
    lua_pop(L, 1);
  }

  // Preserve source locations, the UTF-8 BOM rules and the normal chunk
  // environment. Leave shebangs and precompiled source files to loadfile.
  size_t skip = source.compare(0, 3, "\xef\xbb\xbf") == 0 ? 3 : 0;
  if (source[skip] == '#' ||
      luaL_loadbufferx(L, source.data() + skip, source.size() - skip,
                       chunk.c_str(), "t") != LUA_OK)
    return 0;
  record.assign(offset, '\0');
  if (lua_dump(L, append, &record, 0) == 0) {
    auto tag = sign(cache, path, source, record);
    std::memcpy(record.data(), tag.data(), tag.size());
    publish(cache.dir, file.c_str(), record);
  }
  lua_pushstring(L, path.c_str());
  return 2;
} catch (...) {
  return 0;
}

inline int release(lua_State *L) {
  auto *cache = static_cast<Cache *>(luaL_checkudata(L, 1, "tiger.lua.cache"));
  if (cache->dir >= 0) {
    close(cache->dir);
    cache->dir = -1;
  }
  return 0;
}

inline int openCache(lua_State *L) {
  if (std::getenv("TIGER_DISABLE_LUA_CACHE"))
    return 0;
  const char *root = luaL_checkstring(L, 1);
  auto *cache = new (lua_newuserdata(L, sizeof(Cache))) Cache{};
  cache->dir = -1;
  cache->runtime = runtimeId();
  if (!cache->runtime || !localKey(cache->key))
    return 0;
  if (luaL_newmetatable(L, "tiger.lua.cache")) {
    lua_pushcfunction(L, release);
    lua_setfield(L, -2, "__gc");
    lua_pushboolean(L, 0);
    lua_setfield(L, -2, "__metatable");
  }
  lua_setmetatable(L, -2);
  {
    // 允许用户目录本身为符号链接（常见于 dotfiles / 云同步），
    // 仅对 build/.tiger-native-lua 缓存目录和 .luac 文件保留 O_NOFOLLOW 与属主校验。
    File user{open(root, O_RDONLY | O_CLOEXEC | O_DIRECTORY)};
    File build{openat(user.fd, "build", readFlags | O_DIRECTORY)};
    constexpr char folder[] = ".tiger-native-lua";
    if (mkdirat(build.fd, folder, 0700) && errno != EEXIST)
      return 0;
    cache->dir = openat(build.fd, folder, readFlags | O_DIRECTORY);
    struct stat s{};
    if (fstat(cache->dir, &s) || !owned(s))
      return 0;
  }
  lua_pushvalue(L, 1);
  lua_pushcclosure(L, load, 2);
  return 1;
}

} // namespace tiger::lua_cache
#endif
