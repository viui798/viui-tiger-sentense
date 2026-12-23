#pragma once
#include "codes.hpp"

namespace decoder {
using namespace beam;
inline Cache &get(lua_State *L, int slot) {
  return *static_cast<Cache *>(luaL_checkudata(L, slot, "tiger.decode"));
}
inline int create(lua_State *L) {
  new (lua_newuserdata(L, sizeof(Cache))) Cache;
  if (luaL_newmetatable(L, "tiger.decode")) {
    lua_pushcfunction(L, [](lua_State *s) -> int {
      get(s, 1).~Cache();
      return 0;
    });
    lua_setfield(L, -2, "__gc");
  }
  lua_setmetatable(L, -2);
  return 1;
}
// The Lua adapter only materializes paths used by the menu and partial
// evidence.
inline int path(lua_State *L) {
  auto &cache = get(L, 1);
  size_t pos = luaL_checkinteger(L, 2), i = luaL_checkinteger(L, 3);
  if (cache.generation != luaL_checkinteger(L, 4) || !pos ||
      pos >= cache.levels.size())
    return luaL_error(L, "stale decode state");
  auto &level = cache.levels[pos];
  exportItem(L, level, i);
  auto &p = level.paths[i - 1];
  lua_pushinteger(L, level.groups[p.group - 1].from);
  lua_replace(L, -3);
  if (pos + 1 == cache.levels.size()) {
    auto s = cache.scores[i - 1];
    lua_pushnumber(L, s.final);
    lua_setfield(L, -4, "final_score");
    lua_pushnumber(L, s.confidence);
    lua_setfield(L, -4, "confidence");
    lua_pushnumber(L, s.early);
    lua_setfield(L, -4, "early");
  }
  return 3;
}
// Preserve two distinct priors. Canonical relief only applies to the ranking
// score. Confidence counts isolated rare characters without code relief.
inline void evaluateAll(lua_State *L, Cache &cache, tiger::Reader &model) {
  auto cfg = [&](const char *name) { return number(L, name); };
  double threshold = cfg("threshold"), lambda = cfg("lambda"),
         factor = cfg("factor"), minLength = cfg("min_length"),
         cap = cfg("cap"), scale = cfg("scale"), personal = cfg("personal");
  bool isolation = codes::flag(L, 1, "isolation_enabled");
  int unknown = codes::integer(L, 1, "unknown_character_rank");
  lua_getfield(L, 1, "character_ranks");
  evaluate(cache, model, isolation, lambda, factor, minLength, cap, scale,
           personal, [&](const string &ch) {
             lua_pushlstring(L, ch.data(), ch.size());
             lua_gettable(L, -2);
             bool rare =
                 (lua_isnil(L, -1) ? unknown : lua_tonumber(L, -1)) > threshold;
             lua_pop(L, 1);
             return rare;
           });
  lua_pop(L, 1);
}
// decode(lexicon, raw, cache, supplement nodes, config)
inline int decode(lua_State *L, tiger::Reader &model) {
  auto raw = codes::bytes(L, 2);
  auto &cache = get(L, 3);
  luaL_checktype(L, 5, LUA_TTABLE);
  lua_settop(L, 5);
  if (raw.empty())
    return luaL_error(L, "empty input");
  auto nodes = transitions(L);
  bool dup = flag(L, "duplicate");
  size_t maxCode = codes::integer(L, 1, "max_code_len");
  auto penalty = number(L, "penalty"), bonus = number(L, "bonus"),
       code = number(L, "code"), reward = number(L, "reward");
  bool protect = number(L, "factor") < 1;
  size_t full = number(L, "full"), width = number(L, "width"),
         narrow = number(L, "narrow");
  size_t keep = update(
      cache, raw, model, nodes, dup, maxCode, full, width, narrow, reward,
      [&](size_t pos, size_t keep, auto &levels) {
        codes::visit(L, raw, pos, keep, dup,
                     [&](int list, size_t len, size_t end, int rank) {
                       auto &to = levels[end];
                       addGroup(L, to, list, !pos && end == raw.size(),
                                rank != 0, len, penalty, bonus, code, protect);
                       to.groups.back().from = pos;
                     });
      });
  auto &levels = cache.levels;
  evaluateAll(L, cache, model);
  lua_createtable(L, raw.size(), 0);
  for (size_t i = 1; i < levels.size(); ++i) {
    lua_Integer n = levels[i].paths.size();
    lua_pushinteger(L, levels[i].truncated ? -n - 1 : n);
    lua_rawseti(L, -2, i);
  }
  lua_pushinteger(L, cache.generation);
  lua_pushinteger(L, keep);
  return 3;
}
} // namespace decoder
