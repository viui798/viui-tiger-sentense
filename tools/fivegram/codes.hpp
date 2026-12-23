#pragma once
#include "beam.hpp"
#include <algorithm>
#include <cstdint>
#include <lua.hpp>
#include <new>
#include <string_view>

namespace codes {
using View = std::string_view;
inline View bytes(lua_State *L, int i) {
  size_t n;
  const char *s = luaL_checklstring(L, i, &n);
  return {s, n};
}
// PCOD0001. Keep the existing Lua strings alive as closure upvalues.
template <bool prefix> int lookup(lua_State *L) {
  auto key = bytes(L, 1), idx = bytes(L, lua_upvalueindex(1));
  auto data = bytes(L, lua_upvalueindex(2)),
       pool = bytes(L, lua_upvalueindex(3));
  size_t base = 20 + u16(idx, 18), size = u32(idx, 8);
  auto record = [&](size_t i) { return idx.substr(base + i * 32, 32); };
  auto code = [&](size_t i) {
    auto s = record(i).substr(0, 24);
    return s.substr(0, s.find('\0'));
  };
  size_t lo = 0, hi = size;
  while (lo < hi) {
    auto mid = (lo + hi) / 2;
    if (code(mid) < key)
      lo = mid + 1;
    else
      hi = mid;
  }
  if constexpr (prefix) {
    lua_pushboolean(L, !key.empty() && lo < size &&
                           code(lo).substr(0, key.size()) == key);
    return 1;
  }
  if (lo == size || code(lo) != key)
    return 0;
  auto r = record(lo);
  size_t off = u32(r, 24), count = u16(r, 28);
  if (off + count > data.size() / 8)
    return luaL_error(L, "invalid PCOD record");
  lua_createtable(L, count, 0);
  for (size_t j = 0; j < count; ++j) {
    size_t p = (off + j) * 8, start = u32(data, p), len = u16(data, p + 4);
    if (start + len > pool.size())
      return luaL_error(L, "invalid PCOD text");
    unsigned flags = (unsigned char)data[p + 6];
    lua_createtable(L, 0, 4);
    lua_pushlstring(L, pool.data() + start, len);
    lua_setfield(L, -2, "t");
    auto flag = [&](const char *k, bool v) {
      lua_pushboolean(L, v);
      lua_setfield(L, -2, k);
    };
    flag("optimal", flags & 1);
    flag("primary", flags & 2);
    flag("abbrev", flags >= 4);
    lua_rawseti(L, -2, j + 1);
  }
  return 1;
}
inline int open(lua_State *L) {
  auto idx = bytes(L, 1);
  if (idx.size() < 20 || idx.substr(0, 8) != "PCOD0001" ||
      20 + u16(idx, 18) + size_t(u32(idx, 8)) * 32 != idx.size() ||
      size_t(u32(idx, 12)) * 8 != bytes(L, 2).size())
    return luaL_error(L, "invalid PCOD index");
  bytes(L, 3);
  for (auto f : {lookup<false>, lookup<true>}) {
    for (int i = 1; i <= 3; i++)
      lua_pushvalue(L, i);
    lua_pushcclosure(L, f, 3);
  }
  return 2;
}
inline bool flag(lua_State *L, int index, const char *key) {
  lua_getfield(L, index, key);
  bool v = lua_toboolean(L, -1);
  lua_pop(L, 1);
  return v;
}
inline int integer(lua_State *L, int index, const char *key) {
  lua_getfield(L, index, key);
  int v = lua_tointeger(L, -1);
  lua_pop(L, 1);
  return v;
}
inline bool single(View text) {
  if (text.empty())
    return false;
  unsigned b = (unsigned char)text[0];
  return text.size() == (b < 128 ? 1u : b < 224 ? 2u : b < 240 ? 3u : 4u);
}
// Immutable short-code snapshot. Keys are ASCII without embedded zeroes.
// The second return value anchors the existing Lua candidate lists.
struct Slot {
  uint64_t key;
  unsigned id;
};
inline uint64_t packed(View key) {
  if (key.empty() || key.size() > 8)
    return 0;
  uint64_t value = 0;
  for (unsigned char ch : key) {
    if (!ch)
      return 0;
    value = (value << 8) | ch;
  }
  return value;
}
inline Slot &find(Slot *slots, size_t count, uint64_t key) {
  auto pos = (key * 11400714819323198485ull >> 32) & (count - 1);
  while (slots[pos].key && slots[pos].key != key)
    pos = (pos + 1) & (count - 1);
  return slots[pos];
}
inline int build(lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  size_t count = 0, capacity = 2;
  lua_pushnil(L);
  while (lua_next(L, 1)) {
    if (lua_type(L, -2) != LUA_TSTRING || !packed(bytes(L, -2)))
      return 0;
    ++count;
    lua_pop(L, 1);
  }
  while (capacity < 2 * count)
    capacity *= 2;
  auto slots = static_cast<Slot *>(lua_newuserdata(L, capacity * sizeof(Slot)));
  for (size_t i = 0; i < capacity; ++i)
    new (slots + i) Slot{};
  luaL_newmetatable(L, "tiger.codes");
  lua_setmetatable(L, -2);
  lua_createtable(L, count, 0);
  unsigned id = 0;
  lua_pushnil(L);
  while (lua_next(L, 1)) {
    auto key = packed(bytes(L, -2));
    find(slots, capacity, key) = {key, ++id};
    lua_rawseti(L, -3, id);
  }
  return 2;
}
inline unsigned idFor(lua_State *L, int index, View key) {
  auto slots = static_cast<Slot *>(luaL_checkudata(L, index, "tiger.codes"));
  return find(slots, lua_rawlen(L, index) / sizeof(Slot), packed(key)).id;
}
inline int indexOf(lua_State *L) {
  lua_pushinteger(L, idFor(L, 1, bytes(L, 2)));
  return 1;
}
// scan(lexicon,raw,position,minimum_end,duplicate) -> ordered edge lists
template <class Sink>
inline void visit(lua_State *L, View raw, size_t pos, lua_Integer minimum,
                  bool duplicate, Sink accept) {
  if (pos > raw.size())
    luaL_error(L, "invalid position");
  int threshold = integer(L, 1, "auto_select_min_code_length");
  bool strict = flag(L, 1, "strict_abbreviation"),
       abbrev = flag(L, 1, "allow_abbreviation_edges");
  lua_getfield(L, 1, "allow_short_positions");
  bool allowShort = false;
  if (lua_istable(L, -1)) {
    lua_rawgeti(L, -1, pos);
    allowShort = lua_toboolean(L, -1);
    lua_pop(L, 1);
  }
  lua_pop(L, 1);
  lua_getfield(L, 1, "lengths");
  int lengths = lua_gettop(L);
  lua_getfield(L, 1, "codes");
  int dict = lua_gettop(L);
  lua_getfield(L, 1, "native_index");
  int snapshot = lua_gettop(L);
  lua_getfield(L, 1, "native_lists");
  int lists = lua_gettop(L);
  int top = lua_gettop(L) - 4;
  for (size_t i = 1; i <= lua_rawlen(L, lengths); ++i) {
    lua_rawgeti(L, lengths, i);
    size_t len = lua_tointeger(L, -1);
    lua_pop(L, 1);
    if (!len || len > raw.size() - pos)
      continue;
    size_t end = pos + len;
    int rank = selector(raw, end);
    if (lua_Integer(end) <= minimum ||
        (raw.size() > 1 && end - pos < 2 && !allowShort))
      continue;
    if (lua_isuserdata(L, snapshot)) {
      auto id = idFor(L, snapshot, raw.substr(pos, len));
      if (!id)
        continue;
      lua_rawgeti(L, lists, id);
    } else {
      lua_pushlstring(L, raw.data() + pos, len);
      lua_gettable(L, dict);
    } // honor paged lookup and charset overlays
    if (!lua_istable(L, -1)) {
      lua_pop(L, 1);
      continue;
    }
    int list = lua_gettop(L);
    bool whole = !pos && end == raw.size(),
         dup = duplicate && int(len) >= threshold;
    lua_newtable(L);
    int selected = lua_gettop(L), n = 0;
    for (size_t j = 1; j <= lua_rawlen(L, list); ++j) {
      lua_rawgeti(L, list, j);
      int r = integer(L, -1, "r");
      bool keep = rank ? r == rank : (whole || r == 1);
      if (!rank && !keep && dup) {
        lua_getfield(L, -1, "t");
        keep = single(bytes(L, -1));
        lua_pop(L, 1);
      }
      if (keep && !abbrev && (!whole || strict) && flag(L, -1, "abbrev"))
        keep = false;
      if (keep)
        lua_rawseti(L, selected, ++n);
      else
        lua_pop(L, 1);
    }
    if (n) {
      accept(selected, len, end, rank);
      lua_pop(L, 1);
    } else
      lua_pop(L, 1);
    lua_pop(L, 1);
  }
  lua_settop(L, top);
}
inline int scan(lua_State *L) {
  auto raw = bytes(L, 2);
  size_t pos = luaL_checkinteger(L, 3);
  auto minimum = luaL_checkinteger(L, 4);
  lua_newtable(L);
  int result = lua_gettop(L), groups = 0;
  visit(L, raw, pos, minimum, lua_toboolean(L, 5),
        [&](int selected, size_t len, size_t end, int rank) {
          lua_pushinteger(L, len);
          lua_setfield(L, selected, "length");
          lua_pushinteger(L, end);
          lua_setfield(L, selected, "boundary");
          lua_pushinteger(L, rank);
          lua_setfield(L, selected, "rank");
          lua_pushvalue(L, selected);
          lua_rawseti(L, result, ++groups);
        });
  return 1;
}
} // namespace codes
extern "C" int luaopen_tiger_codes(lua_State *L) {
  lua_newtable(L);
#ifdef BOUNDARY
  lua_pushcfunction(L, [](lua_State *) -> int { return 0; });
  lua_setfield(L, -2, "noop");
#endif
  lua_pushcfunction(L, beam::create);
  lua_setfield(L, -2, "batch");
  lua_pushcfunction(L, beam::enqueue);
  lua_setfield(L, -2, "enqueue");
  lua_pushcfunction(L, beam::materialize);
  lua_setfield(L, -2, "path");
  lua_pushcfunction(L, codes::build);
  lua_setfield(L, -2, "build");
  lua_pushcfunction(L, codes::indexOf);
  lua_setfield(L, -2, "indexOf");
  lua_pushcfunction(L, codes::open);
  lua_setfield(L, -2, "open");
  lua_pushcfunction(L, codes::scan);
  lua_setfield(L, -2, "scan");
  return 1;
}
