#pragma once
// Included inside namespace beam after Path and Candidate.
// Lua owns the batch and holds its parent buckets. No Lua pointer escapes a
// call.
inline Batch *batch(lua_State *L, int i) {
  return static_cast<Batch *>(luaL_checkudata(L, i, "tiger.batch"));
}
inline int create(lua_State *L) {
  new (lua_newuserdata(L, sizeof(Batch))) Batch;
  if (luaL_newmetatable(L, "tiger.batch")) {
    lua_pushcfunction(L, [](lua_State *s) -> int {
      batch(s, 1)->~Batch();
      return 0;
    });
    lua_setfield(L, -2, "__gc");
  }
  lua_setmetatable(L, -2);
  return 1;
}
inline bool flag(lua_State *L, const char *name) {
  lua_getfield(L, -1, name);
  bool b = lua_toboolean(L, -1);
  lua_pop(L, 1);
  return b;
}
inline void addGroup(lua_State *L, Batch &b, int list, bool direct,
                     bool selected, int length, double penalty, double bonus,
                     double reward, bool protect) {

  b.groups.push_back({direct, {}});
  auto &edges = b.groups.back().edges;
  edges.reserve(lua_rawlen(L, list));
  for (size_t i = 1; i <= lua_rawlen(L, list); ++i) {
    lua_rawgeti(L, list, i);
    if (flag(L, "user"))
      throw runtime_error("user dictionary not enabled in benchmark");
    edges.emplace_back();
    auto &c = edges.back();
    lua_getfield(L, -1, "t");
    size_t size;
    const char *text = luaL_checklstring(L, -1, &size);
    if (!size)
      throw runtime_error("empty candidate");
    c.text.assign(text, size);
    lua_pop(L, 1);
    c.rank = number(L, "r");
    for (size_t start = 0, end; start < c.text.size(); start = end) {
      end = start + 1;
      while (end < c.text.size() && (c.text[end] & 0xc0) == 0x80)
        ++end;
      c.chars.emplace_back(c.text, start, end - start);
    }
    bool single = c.chars.size() == 1,
         primary = single && flag(L, "primary_single");
    c.penalty = selected ? 0 : penalty * log(c.rank);
    c.bonus =
        direct && !selected && single && flag(L, "whole_single_reward_eligible")
            ? bonus
            : 0;
    c.code = !selected && primary ? reward * length : 0;
    c.primary = protect && single && (primary || selected);
    c.length = protect ? length : 0;
    lua_pop(L, 1);
  }
}
inline int enqueue(lua_State *L) {
  auto &b = *batch(L, 1);
  if (b.frozen)
    return luaL_error(L, "frozen batch");
  bool direct = lua_toboolean(L, 3), selected = luaL_checkinteger(L, 4) != 0;
  int length = luaL_checkinteger(L, 5);
  double penalty = luaL_checknumber(L, 6), bonus = luaL_checknumber(L, 7),
         reward = luaL_checknumber(L, 8);
  bool protect = lua_toboolean(L, 9);
  try {
    addGroup(L, b, 2, direct, selected, length, penalty, bonus, reward,
             protect);
    return 0;
  } catch (const exception &e) {
    lua_pushstring(L, e.what());
  }
  return lua_error(L);
}
