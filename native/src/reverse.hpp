#pragma once
#include <algorithm>
#include <cstdio>
#include <fstream>
#include <lua.hpp>
#include <rime_api.h>
#include <string>
#ifndef _WIN32
#include <unistd.h>
#endif

namespace tiger {
inline bool saveReverse(lua_State *L, const std::string &path) {
#ifdef _WIN32
  // Use the existing Lua writer when POSIX temporary files are unavailable.
  return false;
#else
  std::string tmp = path + ".XXXXXX";
  int fd = mkstemp(tmp.data());
  if (fd < 0)
    return false;
  auto f = fdopen(fd, "wb");
  if (!f) {
    close(fd);
    unlink(tmp.c_str());
    return false;
  }
  lua_pushnil(L);
  while (lua_next(L, 2)) {
    auto code = lua_tostring(L, -2);
    lua_pushnil(L);
    while (lua_next(L, -2)) {
      fprintf(f, "%s\t%s\t%d\n", code, lua_tostring(L, -2),
              int(lua_tointeger(L, -1)));
      lua_pop(L, 1);
    }
    lua_pop(L, 1);
  }
  bool ok = !ferror(f);
  if (fclose(f) == 0 && ok && rename(tmp.c_str(), path.c_str()) == 0)
    return true;
  unlink(tmp.c_str());
  return false;
#endif
}

inline int reverseAction(lua_State *L) {
  std::string op = luaL_checkstring(L, 1);
  if (op == "split") {
    std::string raw = luaL_checkstring(L, 2), scheme = luaL_checkstring(L, 3);
    auto n = raw.find_last_not_of(scheme == "mspy" || scheme == "sogou"
                                      ? "0123456789"
                                      : "0123456789;") +
             1;
    lua_pushlstring(L, raw.data(), n);
    lua_pushstring(L, raw.c_str() + n);
    return 2;
  }
  if (op == "filter") {
    auto limit = luaL_checkinteger(L, 3);
    lua_newtable(L);
    int pos = 0;
    for (int i = 1, n = lua_rawlen(L, 2); i <= n; ++i) {
      lua_rawgeti(L, 2, i);
      lua_getfield(L, -1, "text");
      size_t len;
      auto s = luaL_checklstring(L, -1, &len);
      auto count = std::count_if(
          s, s + len, [](unsigned char c) { return (c & 192) != 128; });
      lua_pop(L, 1);
      if (count <= limit)
        lua_rawseti(L, -2, ++pos);
      else
        lua_pop(L, 1);
    }
    return 1;
  }
  if (op == "accept") {
    std::string input = luaL_checkstring(L, 3), text = luaL_checkstring(L, 4);
    lua_getfield(L, 2, "first");
    bool first = lua_rawequal(L, -1, 4);
    lua_getfield(L, 2, "texts");
    lua_getfield(L, -1, text.c_str());
    lua_pushboolean(L, !first && input.find('`') != std::string::npos &&
                           lua_toboolean(L, -1));
    return 1;
  }
  char root[4096] = {};
  rime_get_api()->get_user_data_dir_s(root, sizeof root);
  if (!root[0])
    return 0;
  std::string path = std::string(root) + "/reverse_freq.txt";
  if (op == "save") {
    lua_pushboolean(L, saveReverse(L, path));
    return 1;
  }
  if (op != "load")
    return 0;
  int cap = luaL_checkinteger(L, 2);
  std::ifstream in(path);
  if (!in && errno != ENOENT)
    return 0;
  lua_newtable(L);
  std::string line;
  while (std::getline(in, line)) {
    if (!line.empty() && line.back() == '\r')
      line.pop_back();
    auto a = line.find('\t'), b = line.rfind('\t');
    if (!a || a == b || b == a + 1 || b + 1 >= line.size() ||
        line.find('\t', a + 1) != b ||
        line.find_first_not_of("0123456789", b + 1) != std::string::npos)
      continue;
    int count = 0;
    for (auto i = b + 1; i < line.size(); ++i)
      count = std::min(cap, count * 10 + line[i] - '0');
    if (!count)
      continue;
    auto code = line.substr(0, a);
    lua_getfield(L, -1, code.c_str());
    if (lua_isnil(L, -1)) {
      lua_pop(L, 1);
      lua_newtable(L);
    }
    lua_pushinteger(L, count);
    lua_setfield(L, -2, line.substr(a + 1, b - a - 1).c_str());
    lua_setfield(L, -2, code.c_str());
  }
  return in.bad() ? 0 : 1;
}
} // namespace tiger
