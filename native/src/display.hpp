#pragma once
#include <cstring>
#include <lua.hpp>

namespace tiger {
// Keep yield in the Lua coroutine. Construct only the requested candidate.
inline int display(lua_State *L) {
  auto op = luaL_checkstring(L, 1);
  if (std::strcmp(op, "groups") == 0) {
    size_t n;
    auto raw = luaL_checklstring(L, 2, &n);
    luaL_checktype(L, 3, LUA_TTABLE);
    int groups = 0;
    for (size_t i = 0; i < n;) {
      char c = raw[i++];
      if (c == ' ' || c == '\'' || c == '`')
        continue;
      ++groups;
      if (i < n) {
        lua_pushlstring(L, raw + i - 1, 2);
        lua_rawget(L, 3);
        if (lua_toboolean(L, -1))
          ++i;
        lua_pop(L, 1);
      }
    }
    lua_pushinteger(L, groups);
    return 1;
  }
  // Arguments: operation, item, start, end, input, optional environment.
  luaL_checktype(L, 2, LUA_TTABLE);
  bool reverse = std::strcmp(op, "reverse_candidate") == 0;
  if (!reverse && std::strcmp(op, "mixed_candidate") != 0)
    return 0;
  lua_getglobal(L, "Candidate");
  lua_pushliteral(L, "sentence");
  lua_pushvalue(L, 3);
  lua_pushvalue(L, 4);
  lua_getfield(L, 2, "text");
  int text = lua_gettop(L);
  lua_pushliteral(L, "");
  if (reverse) {
    lua_getfield(L, 2, "correction_count");
    bool corrected = lua_tointeger(L, -1) > 0;
    lua_pop(L, 1);
    if (corrected) {
      lua_pop(L, 1);
      lua_pushliteral(L, "✨");
      lua_getglobal(L, "correction_mark_state");
      if (lua_istable(L, -1)) {
        lua_getfield(L, -1, "get");
        lua_pushvalue(L, 6);
        if (lua_pcall(L, 1, 1, 0) == 0 && lua_isstring(L, -1))
          lua_replace(L, text + 1);
        else
          lua_pop(L, 1);
      }
      lua_pop(L, 1);
    }
    lua_getglobal(L, "zaoci_bridge");
    if (lua_istable(L, -1)) {
      lua_getfield(L, -1, "is_user_word");
      lua_pushvalue(L, text);
      bool personal = lua_pcall(L, 1, 1, 0) == 0 && lua_toboolean(L, -1);
      lua_pop(L, 2);
      if (personal) {
        lua_pushliteral(L, "〔自造词〕");
        lua_concat(L, 2);
      }
    } else
      lua_pop(L, 1);
  }
  lua_call(L, 5, 1);
  if (reverse)
    lua_pushliteral(L, "`");
  lua_pushvalue(L, 5);
  if (reverse)
    lua_concat(L, 2);
  lua_setfield(L, -2, "preedit");
  return 1;
}
} // namespace tiger
