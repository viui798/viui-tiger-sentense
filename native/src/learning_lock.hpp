#pragma once

#ifdef __APPLE__
#include <cerrno>
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <lua.hpp>
#include <rime_api.h>
#include <sys/stat.h>
#include <unistd.h>

#ifdef F_OFD_SETLK
namespace tiger {
namespace learning_lock {

constexpr char guardType[] = "tiger.learning.lock";

inline int release(lua_State *L) {
  auto *fd = static_cast<int *>(luaL_checkudata(L, 1, guardType));
  if (*fd >= 0) {
    close(*fd);
    *fd = -1;
  }
  return 0;
}

// LevelDB takes a whole-file POSIX write lock on this exact inode. An OFD
// lock conflicts with it but survives closing a second, unrelated descriptor.
// No database records are stored here. The journal stays in Lua's text store.
inline int acquire(lua_State *L) {
  size_t len = 0;
  const char *name = luaL_checklstring(L, 1, &len);
  luaL_argcheck(L, len && name[0] != '.' && std::strcspn(name, "/\\:") == len,
                1, "invalid journal name");
  char root[4096] = {}, path[4096];
  rime_get_api()->get_user_data_dir_s(root, sizeof root);
  int n = std::snprintf(path, sizeof path, "%s/自学习锁-%s.userdb", root, name);
  if (!root[0] || n < 0 || size_t(n) >= sizeof path)
    return luaL_error(L, "invalid learning lock path");

  // Allocate the Lua owner before acquiring any OS resources.
  auto *owner = static_cast<int *>(lua_newuserdata(L, sizeof(int)));
  *owner = -1;
  if (luaL_newmetatable(L, guardType)) {
    lua_pushcfunction(L, release);
    lua_setfield(L, -2, "__gc");
    lua_newtable(L);
    lua_pushcfunction(L, release);
    lua_setfield(L, -2, "close");
    lua_setfield(L, -2, "__index");
    lua_pushboolean(L, 0);
    lua_setfield(L, -2, "__metatable");
  }
  lua_setmetatable(L, -2);
  if (mkdir(path, 0700) && errno != EEXIST)
    return luaL_error(L, "cannot create learning lock directory");
  int dir = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
  if (dir < 0)
    return luaL_error(L, "cannot open learning lock directory");
  int fd = openat(dir, "LOCK", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0600);
  close(dir);
  struct stat info{};
  if (fd < 0 || fstat(fd, &info) || !S_ISREG(info.st_mode)) {
    if (fd >= 0)
      close(fd);
    return luaL_error(L, "cannot open learning lock file");
  }
  struct flock lock{};
  lock.l_type = F_WRLCK;
  lock.l_whence = SEEK_SET;
  if (fcntl(fd, F_OFD_SETLK, &lock) == 0) {
    *owner = fd;
    return 1;
  }
  const int error = errno;
  close(fd);
  if (error == EINVAL || error == ENOTSUP || error == ENOSYS)
    return 0; // Unsupported filesystem or kernel. Use the original LevelDB.
  if (error != EAGAIN && error != EACCES)
    return luaL_error(L, "cannot acquire learning lock (errno %d)", error);
  lua_pushboolean(L, 0); // Contention must never retry through another backend.
  return 1;
}

} // namespace learning_lock
} // namespace tiger
#endif
#endif
