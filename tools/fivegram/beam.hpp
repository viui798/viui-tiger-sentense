#pragma once
#include "core.hpp"
#include <lua.hpp>
namespace beam {
inline double number(lua_State *L, const char *key) {
  lua_getfield(L, -1, key);
  double x = lua_tonumber(L, -1);
  lua_pop(L, 1);
  return x;
}
inline string str(lua_State *L, const char *key) {
  lua_getfield(L, -1, key);
  string s = lua_tostring(L, -1);
  lua_pop(L, 1);
  return s;
}
#include "state.hpp"
inline void exportPath(lua_State *L, const Path &p) {
  lua_createtable(L, 0, 30);
  auto set = [&](const char *k, double v) {
    lua_pushnumber(L, v);
    lua_setfield(L, -2, k);
  };
  set("score", p.score);
  set("mass_score", p.mass);
  set("max_rank", p.rank);
  set("source_mask", p.mask);
  set("direct_rank", p.direct);
  set("edge_count", p.depth);
  set("supplement_state", p.state);
  set("supplement_score", p.supplement);
  set("lm_count", p.n);
  set("lm1", p.h[0]);
  set("lm2", p.h[1]);
  set("lm3", p.h[2]);
  set("lm4", p.h[3]);
  lua_pushlstring(L, p.text.data(), p.text.size());
  lua_setfield(L, -2, "text");
}
inline int exportItem(lua_State *L, const Batch &b, size_t i) {
  if (!b.frozen || !i || i > b.paths.size())
    return luaL_error(L, "invalid path");
  const auto &p = b.paths[i - 1];
  const auto &c = b.groups[p.group - 1].edges[p.edge - 1];
  exportPath(L, p);
  auto set = [&](const char *k, double v) {
    lua_pushnumber(L, v);
    lua_setfield(L, -2, k);
  };
  set("code_score", p.code);
  set("text_char_count", p.chars);
  set("text_length", p.text.size());
  set("learning_score", 0);
  set("learning_potential", 0);
  set("learning_early_commit_bonus", 0);
  if (c.length)
    set("edge_code_length", c.length);
  lua_pushboolean(L, c.primary);
  lua_setfield(L, -2, "edge_primary_single");
  lua_pushboolean(L, 1);
  lua_setfield(L, -2, "native_path");
  lua_createtable(L, c.chars.size(), 0);
  int k = 0;
  for (auto &ch : c.chars) {
    lua_pushlstring(L, ch.data(), ch.size());
    lua_rawseti(L, -2, ++k);
  }
  lua_setfield(L, -2, "edge_chars");
  lua_pushstring(L, c.chars.back().c_str());
  lua_setfield(L, -2, "prev1");
  if (k >= 2) {
    lua_pushstring(L, c.chars[k - 2].c_str());
    lua_setfield(L, -2, "prev2");
  }
  lua_pushinteger(L, p.group);
  lua_pushinteger(L, p.parent);
  return 3;
}
inline int materialize(lua_State *L) {
  auto &b = *batch(L, 1);
  size_t i = luaL_checkinteger(L, 2);
  return exportItem(L, b, i);
}
inline vector<Node> transitions(lua_State *L, int at = 4) {
  vector<Node> nodes(lua_rawlen(L, at) + 1);
  for (size_t i = 1; i < nodes.size(); ++i) {
    lua_rawgeti(L, at, i);
    auto &node = nodes[i];
    node.failure = number(L, "failure");
    node.reward = number(L, "reward");
    lua_getfield(L, -1, "transitions");
    lua_pushnil(L);
    while (lua_next(L, -2)) {
      node.next[lua_tostring(L, -2)] = lua_tointeger(L, -1);
      lua_pop(L, 1);
    }
    lua_pop(L, 2);
  }
  return nodes;
}
// Input groups are in lattice traversal order. Only survivors need Lua path
// tables.
inline int search(lua_State *L, tiger::Reader &model) {
  MARK(-1);
  size_t limit = luaL_checkinteger(L, 2);
  bool scoreFirst = lua_toboolean(L, 3);
  double reward = luaL_checknumber(L, 5);
  auto nodes = transitions(L);
  vector<Path> paths;
  unordered_map<string, size_t> index;
  Batch *out = lua_isuserdata(L, 1) ? batch(L, 1) : nullptr;
  if (out && out->frozen)
    return luaL_error(L, "already frozen");
  size_t count = out ? out->groups.size() : lua_rawlen(L, 1);
  for (size_t g = 1; g <= count; ++g) {
    bool direct;
    vector<Candidate> tmp;
    auto &edges = out ? out->groups[g - 1].edges : tmp;
    if (out) {
      direct = out->groups[g - 1].direct;
      lua_rawgeti(L, 6, g);
    } else {
      lua_rawgeti(L, 1, g);
      direct = number(L, "direct") != 0;
      lua_getfield(L, -1, "edges");
      for (size_t k = 1; k <= lua_rawlen(L, -1); ++k) {
        lua_rawgeti(L, -1, k);
        Candidate c{str(L, "text"),
                    {},
                    int(number(L, "rank")),
                    number(L, "penalty"),
                    number(L, "bonus")};
        lua_getfield(L, -1, "chars");
        for (size_t i = 1; i <= lua_rawlen(L, -1); ++i) {
          lua_rawgeti(L, -1, i);
          c.chars.emplace_back(lua_tostring(L, -1));
          lua_pop(L, 1);
        }
        edges.push_back(std::move(c));
        lua_pop(L, 2);
      }
      lua_pop(L, 1);
      lua_getfield(L, -1, "current");
      lua_remove(L, -2);
    }
    lua_getfield(L, -1, "_batch");
    const Batch *prev = lua_isuserdata(L, -1) ? batch(L, -1) : nullptr;
    lua_pop(L, 1);
    size_t parents = prev ? prev->paths.size() : lua_rawlen(L, -1);
    for (size_t j = 1; j <= parents; ++j) {
      Path base{};
      if (prev) {
        base = prev->paths[j - 1];
        base.depth++;

      } else {
        lua_rawgeti(L, -1, j);
        if (out) {
          base.chars = number(L, "text_char_count");
          base.supplement = number(L, "supplement_score");
          base.code = number(L, "code_score");
        }
        base.text = str(L, "text");
        base.score = number(L, "score");
        base.mass = number(L, "mass_score");
        base.rank = number(L, "max_rank");
        base.depth = number(L, "edge_count") + 1;
        base.state = number(L, "supplement_state");
        base.n = number(L, "lm_count");
        int i = 0;
        for (auto key : {"lm1", "lm2", "lm3", "lm4"})
          base.h[i++] = number(L, key);
        lua_pop(L, 1);
      }
      base.group = g;
      base.parent = j;
      MARK(0);
      expand(model, base, direct, edges, reward, nodes, paths, index);
      MARK(1);
    }
    lua_pop(L, 1);
  }
  size_t kept = selectPaths(paths, limit, scoreFirst);
  MARK(1);
  if (out) {
    bool truncated = kept < paths.size();
    out->paths.assign(make_move_iterator(paths.begin()),
                      make_move_iterator(paths.begin() + kept));
    out->frozen = true;
    lua_pushinteger(L, kept);
    lua_pushboolean(L, truncated);
    MARK(2);
    return 2;
  }
  lua_createtable(L, kept, 0);
  for (size_t i = 0; i < kept; ++i) {
    auto &p = paths[i];
    exportPath(L, p);
    lua_rawgeti(L, 1, p.group);
    lua_getfield(L, -1, "current");
    lua_rawgeti(L, -1, p.parent);
    lua_setfield(L, -4, "previous");
    lua_pop(L, 1);
    lua_getfield(L, -1, "edges");
    lua_rawgeti(L, -1, p.edge);
    lua_setfield(L, -4, "edge");
    lua_pop(L, 2);
    lua_rawseti(L, -2, i + 1);
  }
  lua_pushboolean(L, kept < paths.size());
  MARK(2);
  return 2;
}
} // namespace beam

namespace beam {
// The Lua lexical layer supplies the two distinct isolation penalties.
inline int evaluate(lua_State *L, tiger::Reader &model) {
  auto pathPenalty = luaL_checknumber(L, 2),
       textPenalty = luaL_checknumber(L, 3);
  auto cap = luaL_checknumber(L, 4), scale = luaL_checknumber(L, 5),
       personalCap = luaL_checknumber(L, 6);
  lua_settop(L, 1);
  tiger::Reader::History h{};
  int i = 0;
  for (auto key : {"lm1", "lm2", "lm3", "lm4"})
    h[i++] = number(L, key);
  double eos = model.step(h, number(L, "lm_count"), "\3").score;
  double score =
      number(L, "score") + (eos - pathPenalty + number(L, "code_score"));
  double confidence = number(L, "mass_score") + (eos - textPenalty);
  double bonus = min(cap, max(0., number(L, "supplement_score")) * scale);
  if (!(int(number(L, "source_mask")) & 1))
    bonus += number(L, "learning_early_commit_bonus");
  lua_pushnumber(L, score);
  lua_pushnumber(L, confidence);
  lua_pushnumber(L, confidence + min(personalCap, bonus));
  return 3;
}
} // namespace beam
