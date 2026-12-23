// Selector for mature prefix evidence supplied by the Lua processor.
// Keep only trivial objects alive across Lua API calls (errors use longjmp).
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <lua.hpp>
#include <string_view>
namespace {
using View = std::string_view;
View text(lua_State *L, int index) {
  size_t n;
  auto s = luaL_checklstring(L, index, &n);
  return {s, n};
}
int chars(View s) {
  return std::count_if(s.begin(), s.end(),
                       [](unsigned char c) { return (c & 192) != 128; });
}
double field(lua_State *L, const char *key) {
  lua_getfield(L, -1, key);
  auto n = luaL_checknumber(L, -1);
  lua_pop(L, 1);
  return n;
}
// Keep the furthest spelling emitting the same number of characters. The
// configured maximum composition length is 128 bytes.
int boundary(lua_State *L, View raw, int start, int end, int target,
             int maxCode) {
  if (target < 1)
    return end;
  // Lua owns scratch space so errors cannot leak a C++ allocation.
  size_t stride = target + 1;
  auto reachable = static_cast<unsigned char *>(
      lua_newuserdatauv(L, (raw.size() + 1) * stride, 0));
  std::fill_n(reachable, (raw.size() + 1) * stride, 0);
  reachable[start * stride] = 1;
  for (int pos = start; pos < int(raw.size()); ++pos) {
    auto counts = reachable + pos * stride;
    if (std::find(counts, counts + target, 1) == counts + target)
      continue;
    for (int finish = pos + 1;
         finish <= int(raw.size()) && finish - pos <= maxCode; ++finish) {
      lua_pushlstring(L, raw.data() + pos, finish - pos);
      lua_gettable(L, 8);
      if (lua_istable(L, -1)) {
        int n = lua_rawlen(L, -1);
        for (int i = 1; i <= n; i++) {
          lua_rawgeti(L, -1, i);
          lua_getfield(L, -1, "t");
          int len = chars(text(L, -1));
          lua_pop(L, 2);
          for (int k = 0; k + len <= target; ++k)
            if (counts[k]) {
              if (k + len == target)
                end = std::max(end, finish);
              else
                reachable[finish * stride + k + len] = 1;
            }
        }
      }
      lua_pop(L, 1);
    }
  }
  lua_pop(L, 1);
  return end;
}
int selectPrefix(lua_State *L) {
  auto raw = text(L, 2), prefix = text(L, 4);
  int start = luaL_checkinteger(L, 3), retain = luaL_checkinteger(L, 6),
      last = luaL_checkinteger(L, 7), maxCode = luaL_checkinteger(L, 9);
  luaL_argcheck(L,
                lua_gettop(L) == 9 && start >= 0 &&
                    size_t(start) <= raw.size() && retain >= 0 && last >= 0,
                3, "invalid prefix state");
  bool visible = !lua_isnil(L, 5);
  View top = visible ? text(L, 5) : View{};
  lua_pushnil(L); // best tracker, slot 10
  if (int(raw.size()) - last < 3)
    return 1;
  int bestChars = 0, bestEnd = 0;
  double bestShare = 0;
  lua_pushnil(L);
  while (lua_next(L, 1)) {
    int end = field(L, "raw_length");
    if ((field(L, "evidence_count") >= 3 || field(L, "strong_count") >= 2) &&
        end > start && end <= int(raw.size()) - retain) {
      lua_getfield(L, -1, "text");
      auto word = text(L, -1);
      lua_pop(L, 1);
      int n = chars(word);
      double share = field(L, "last_share");
      if (word.size() > prefix.size() &&
          word.substr(0, prefix.size()) == prefix &&
          (!visible || top.substr(0, word.size()) == word) &&
          (n > bestChars ||
           (n == bestChars &&
            (share > bestShare || (share == bestShare && end < bestEnd)))) &&
          int(raw.size()) -
                  boundary(L, raw, start, end, n - chars(prefix), maxCode) >=
              retain) {
        lua_pushvalue(L, -1);
        lua_replace(L, 10);
        bestChars = n;
        bestShare = share;
        bestEnd = end;
      }
    }
    lua_pop(L, 1);
  }
  if (bestChars && std::getenv("TIGER_TIMING"))
    std::fprintf(stderr, "early selected\n");
  return 1;
}
#include "session.hpp"
} // namespace
extern "C" int luaopen_tiger_native(lua_State *);
extern "C" int luaopen_tiger_early(lua_State *L) {
  luaL_checkversion(L);
  lua_newtable(L);
  luaopen_tiger_native(L);
  lua_setfield(L, -2, "open");
  lua_pushcfunction(L, selectPrefix);
  lua_setfield(L, -2, "select");
  lua_pushcfunction(L, evidence);
  lua_setfield(L, -2, "evidence");
  lua_pushcfunction(L, advance);
  lua_setfield(L, -2, "advance");
  lua_pushcfunction(L, reward);
  lua_setfield(L, -2, "reward");
  lua_pushcfunction(L, merge);
  lua_setfield(L, -2, "merge");
  return 1;
}
