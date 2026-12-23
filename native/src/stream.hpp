#pragma once
#include <cstring>
#include <lua.hpp>

namespace tiger {
// No RAII objects across lua_callk: librime-lua suspends the coroutine for
// each candidate. The continuation resumes just after the last visible row.
inline int resumeRows(lua_State *L, int, lua_KContext next) {
  auto n = lua_rawlen(L, 2);
  for (size_t i = next; i <= n; ++i) {
    lua_getglobal(L, "yield");
    lua_getglobal(L, "tiger_native_display");
    lua_pushvalue(L, 1);
    lua_rawgeti(L, 2, i);
    for (int j = 3; j <= 6; ++j)
      lua_pushvalue(L, j);
    if (lua_pcall(L, 6, 1, 0) != 0 || lua_isnil(L, -1)) {
      // Let the legacy loop retry this row, never replay the emitted prefix.
      lua_pushinteger(L, i);
      return 1;
    }
    lua_callk(L, 1, 0, i + 1, resumeRows);
  }
  lua_pushinteger(L, n + 1);
  return 1;
}
inline int streamRows(lua_State *L) {
  lua_settop(L, 6);
  return resumeRows(L, 0, 1);
}

// Upvalues: pending table, schema key, Lua commit handler. Clear the slot
// before asking Rime for text, since that can cause another notification.
inline int onCommit(lua_State *L) {
  lua_pushvalue(L, lua_upvalueindex(2));
  lua_rawget(L, lua_upvalueindex(1));
  if (lua_isnil(L, -1))
    return 0;
  int pending = lua_gettop(L);
  lua_getfield(L, pending, "native");
  if (!lua_toboolean(L, -1)) {
    lua_pushvalue(L, lua_upvalueindex(4));
    lua_pushvalue(L, 1);
    lua_call(L, 1, 0);
    return 0;
  }
  lua_pop(L, 1);
  lua_pushvalue(L, lua_upvalueindex(2));
  lua_pushnil(L);
  lua_rawset(L, lua_upvalueindex(1));
  lua_pushvalue(L, lua_upvalueindex(3));
  lua_pushvalue(L, pending);
  lua_getfield(L, 1, "input");
  if (!lua_isstring(L, -1))
    return 0;
  lua_getfield(L, 1, "get_commit_text");
  lua_pushvalue(L, 1);
  if (lua_pcall(L, 1, 1, 0) != 0 || !lua_isstring(L, -1))
    return 0;
  lua_call(L, 3, 0);
  return 0;
}
inline int commitCallback(lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  luaL_checktype(L, 2, LUA_TSTRING);
  luaL_checktype(L, 3, LUA_TFUNCTION);
  luaL_checktype(L, 4, LUA_TFUNCTION);
  lua_settop(L, 4);
  lua_pushcclosure(L, onCommit, 4);
  return 1;
}

// The pending entry holds the shared frequency table loaded at ranking time.
// Upvalues: legacy handler, save-only fallback, count limit.
inline int dispatchCommit(lua_State *L) {
  auto legacy = [&]() {
    lua_pushvalue(L, lua_upvalueindex(1));
    for (int i = 1; i <= 3; ++i)
      lua_pushvalue(L, i);
    lua_call(L, 3, 0);
    return 0;
  };
  lua_getfield(L, 1, "counts");
  if (!lua_istable(L, 4))
    return legacy();
  lua_getglobal(L, "tiger_native_reverse");
  lua_pushliteral(L, "accept");
  for (int i = 1; i <= 3; ++i)
    lua_pushvalue(L, i);
  if (lua_pcall(L, 4, 1, 0) != 0 || lua_isnil(L, -1))
    return legacy();
  if (!lua_toboolean(L, -1))
    return 0;
  lua_pop(L, 1);
  lua_getglobal(L, "tiger_native_frequency");
  lua_pushliteral(L, "record");
  lua_pushvalue(L, 4);
  lua_getfield(L, 1, "code");
  lua_pushvalue(L, 3);
  lua_pushvalue(L, lua_upvalueindex(3));
  if (lua_pcall(L, 5, 1, 0) != 0 || !lua_toboolean(L, -1))
    return legacy();
  // From here on the count has changed. Never replay the commit on I/O failure.
  lua_getglobal(L, "tiger_native_reverse");
  lua_pushliteral(L, "save");
  lua_pushvalue(L, 4);
  if (lua_pcall(L, 2, 1, 0) != 0 || !lua_toboolean(L, -1)) {
    lua_pushvalue(L, lua_upvalueindex(2));
    lua_call(L, 0, 0);
  }
  return 0;
}

// Called only by the processor's init/fini, never from the translator.
inline int listener(lua_State *L) {
  auto op = luaL_checkstring(L, 1);
  if (!std::strcmp(op, "disconnect")) {
    lua_getfield(L, 2, "disconnect");
    lua_pushvalue(L, 2);
    lua_call(L, 1, 0);
    lua_pushboolean(L, 1);
    return 1;
  }
  if (std::strcmp(op, "connect"))
    return 0;
  // notifier, pending table, schema key, legacy handler, fallback, save, cap
  lua_getfield(L, 2, "connect");
  lua_pushvalue(L, 2);
  lua_pushvalue(L, 3);
  lua_pushvalue(L, 4);
  lua_pushvalue(L, 5);
  lua_pushvalue(L, 7);
  lua_pushvalue(L, 8);
  lua_pushcclosure(L, dispatchCommit, 3);
  lua_pushvalue(L, 6);
  lua_pushcclosure(L, onCommit, 4);
  lua_call(L, 2, 1);
  return 1;
}
} // namespace tiger
