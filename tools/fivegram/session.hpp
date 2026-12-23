// Lua owns transient tables, so a fallback can continue the same composition.
double num(lua_State *L, int i, const char *key) {
  lua_getfield(L, i, key);
  double v = lua_tonumber(L, -1);
  lua_pop(L, 1);
  return v;
}
void put(lua_State *L, const char *k, double v) {
  lua_pushnumber(L, v);
  lua_setfield(L, -2, k);
}
View wordAt(lua_State *L, int i, const char *key) {
  lua_getfield(L, i, key);
  View v = lua_type(L, -1) == LUA_TSTRING ? text(L, -1) : View{};
  lua_pop(L, 1);
  return v;
}
bool flagAt(lua_State *L, int i, const char *key) {
  lua_getfield(L, i, key);
  bool b = lua_toboolean(L, -1);
  lua_pop(L, 1);
  return b;
}
bool begins(View s, View prefix) {
  return s.substr(0, prefix.size()) == prefix;
}
// trackers, prefixes, committed raw length, committed text, visible top,
// truncated, merged, neutral, membership predicate, decoded
int advance(lua_State *L) {
  lua_settop(L, 10);
  auto committed = text(L, 4);
  int start = luaL_checkinteger(L, 3);
  lua_newtable(L); // 11 qualifying by (text, boundary)
  int count = 0;
  for (size_t i = 1; i <= lua_rawlen(L, 2); ++i) {
    lua_rawgeti(L, 2, i);
    auto w = wordAt(L, 12, "text");
    int end = num(L, 12, "raw_length");
    double share = num(L, 12, "share");
    lua_getfield(L, 12, "base_share");
    double base = lua_isnil(L, -1) ? share : lua_tonumber(L, -1);
    lua_pop(L, 1);
    if (w.size() > committed.size() && begins(w, committed) && end > start &&
        flagAt(L, 12, "boundary_closed") && share >= .99 &&
        (!lua_toboolean(L, 6) || base >= .999) &&
        (lua_isnil(L, 5) || begins(text(L, 5), w))) {
      bool visible = lua_toboolean(L, 7);
      if (!visible) {
        lua_pushvalue(L, 9);
        lua_pushvalue(L, 12);
        lua_pushvalue(L, 10);
        lua_call(L, 2, 1);
        visible = lua_toboolean(L, -1);
        lua_pop(L, 1);
      }
      if (visible) {
        lua_pushlstring(L, w.data(), w.size());
        lua_pushfstring(L, "\037%d", end);
        lua_concat(L, 2);
        lua_pushvalue(L, 12);
        lua_rawset(L, 11);
        ++count;
      }
    }
    lua_pop(L, 1);
  }
  lua_newtable(L); // 12 next trackers
  bool gap = !count && (lua_toboolean(L, 7) || lua_toboolean(L, 8));
  lua_pushnil(L);
  while (lua_next(L, gap ? 1 : 11)) {
    auto w = wordAt(L, 14, "text");
    int end = num(L, 14, "raw_length");
    double share = num(L, 14, "share");
    if (gap) {
      bool found = false;
      double competing = -1;
      for (size_t i = 1; i <= lua_rawlen(L, 2); ++i) {
        lua_rawgeti(L, 2, i);
        auto other = wordAt(L, 15, "text");
        if (!found && other == w && num(L, 15, "raw_length") == end) {
          share = num(L, 15, "share");
          found = true;
        } else if (!begins(w, other) && !begins(other, w)) {
          size_t n = 1;
          while (n < w.size() && (w[n] & 192) == 128)
            ++n;
          if (begins(other, w.substr(0, n)))
            competing = std::max(competing, num(L, 15, "share"));
        }
        lua_pop(L, 1);
      }
      int gaps = num(L, 14, "gap_count") + 1;
      if (!found || competing > share || gaps > 3) {
        lua_pop(L, 1);
        continue;
      }
      put(L, "gap_count", gaps);
      if (lua_toboolean(L, 8)) {
        put(L, "strong_count", 0);
        put(L, "evidence_count", 0);
      }
    } else {
      lua_getfield(L, 14, "base_share");
      double base = lua_isnil(L, -1) ? share : lua_tonumber(L, -1);
      lua_pop(L, 1);
      lua_pushvalue(L, 13);
      lua_rawget(L, 1);
      if (lua_isnil(L, -1)) {
        lua_pop(L, 1);
        lua_newtable(L);
        lua_pushlstring(L, w.data(), w.size());
        lua_setfield(L, -2, "text");
        put(L, "text_char_count", chars(w));
        put(L, "raw_length", end);
      }
      put(L, "evidence_count", std::min(3., num(L, 15, "evidence_count") + 1));
      put(L, "strong_count",
          base >= .999 ? std::min(2., num(L, 15, "strong_count") + 1) : 0);
      put(L, "gap_count", 0);
      lua_replace(L, 14);
    }
    put(L, "last_share", share);
    lua_pushvalue(L, 13);
    lua_pushvalue(L, 14);
    lua_rawset(L, 12);
    lua_pop(L, 1);
  }
  if (std::getenv("TIGER_TIMING"))
    std::fprintf(stderr, "advance evidence\n");
  return 1;
}
// Query the existing immutable learning index through its three accessors.
int reward(lua_State *L) {
  // index, mode, raw, text, finish, previous, M, path_context
  lua_settop(L, 8);
  auto raw = text(L, 3), sentence = text(L, 4);
  size_t finish = std::min(raw.size(), size_t(luaL_checkinteger(L, 5)));
  double best = num(L, 6, "learning_score"), potential = 0,
         bonus = num(L, 6, "learning_early_commit_bonus");
  lua_pushvalue(L, 6);
  for (;;) {
    bool has = lua_istable(L, 9);
    size_t t = has ? num(L, 9, "text_length") : 0,
           r = has ? num(L, 9, "raw_length") : 0;
    if (t > sentence.size() || r > finish)
      return luaL_error(L, "invalid learning path");
    auto fragment = sentence.substr(t);
    if (chars(fragment) > 16)
      break;
    lua_pushvalue(L, 8);
    lua_pushvalue(L, 9);
    lua_pushvalue(L, 4);
    lua_pushinteger(L, t);
    lua_call(L, 3, 1);
    auto query = [&](const char *key) {
      lua_getfield(L, 7, key);
      lua_pushvalue(L, 1);
      lua_pushvalue(L, 2);
      lua_pushlstring(L, raw.data() + r, finish - r);
      lua_pushlstring(L, fragment.data(), fragment.size());
      lua_pushvalue(L, 10);
      lua_call(L, 5, 1);
      double v = luaL_checknumber(L, -1);
      lua_pop(L, 1);
      return v;
    };
    double score = query("score");
    best = std::max(best, (has ? num(L, 9, "learning_score") : 0) + score);
    if (score > 0) {
      double c = query("confidence_score");
      bonus = std::max(
          bonus, std::min(.75, c * std::clamp((c - 9) / 4, 0., 1.) * .075));
    }
    potential = std::max(potential, query("prefix_score"));
    lua_pop(L, 1);
    if (!r)
      break;
    lua_getfield(L, 9, "previous");
    lua_replace(L, 9);
  }
  lua_pushnumber(L, best);
  lua_pushnumber(L, potential);
  lua_pushnumber(L, bonus);
  if (best > 0 && std::getenv("TIGER_TIMING"))
    std::fprintf(stderr, "learning positive\n");
  return 3;
}
// Merge a versioned user snapshot ahead of the base table without renumbering
// it.
int merge(lua_State *L) {
  lua_settop(L, 3);
  lua_newtable(L);
  lua_newtable(L);
  int n = 0;
  for (int source = 1; source <= 2; source++) {
    for (size_t i = 1; i <= lua_rawlen(L, source); ++i) {
      lua_rawgeti(L, source, i);
      auto w = wordAt(L, 6, "word"), code = wordAt(L, 6, "code");
      if (!w.empty() && !code.empty() &&
          (source == 1 || code.find_first_not_of(
                              "abcdefghijklmnopqrstuvwxyz") == View::npos)) {
        lua_pushlstring(L, w.data(), w.size());
        lua_pushliteral(L, "\0");
        lua_pushlstring(L, code.data(), code.size());
        lua_concat(L, 3);
        lua_pushvalue(L, 7);
        lua_rawget(L, 4);
        bool seen = lua_toboolean(L, -1);
        lua_pop(L, 1);
        lua_pushboolean(L, 1);
        lua_rawset(L, 4);
        if (source == 2 && !seen) {
          lua_newtable(L);
          for (auto k : {"word", "code"}) {
            lua_getfield(L, 6, k);
            lua_setfield(L, -2, k);
          }
          lua_pushboolean(L, 1);
          lua_setfield(L, -2, "user");
          lua_rawseti(L, 5, ++n);
          if (chars(w) == 1) {
            lua_pushlstring(L, w.data(), w.size());
            lua_pushboolean(L, 1);
            lua_rawset(L, 3);
          }
        }
      }
      lua_pop(L, 1);
    }
  }
  for (size_t i = 1; i <= lua_rawlen(L, 1); ++i) {
    lua_rawgeti(L, 1, i);
    lua_rawseti(L, 5, n + i);
  }
  lua_pushinteger(L, n);
  if (n && std::getenv("TIGER_TIMING"))
    std::fprintf(stderr, "user merged %d\n", n);
  return 2;
}
// Keep independent model and personalized mass. Crossing paths can change
// boundary closure only via the model distribution.
int evidence(lua_State *L) {
  lua_settop(L, 1);
  lua_newtable(L); // 2 ordered results
  size_t n = lua_rawlen(L, 1);
  if (!n)
    return 1;
  lua_newtable(L); // 3 by boundary
  lua_newtable(L); // 4 boundary totals
  double baseMax = -HUGE_VAL, earlyMax = -HUGE_VAL, baseTotal = 0,
         earlyTotal = 0;
  auto score = [&](const char *key, double fallback) {
    lua_getfield(L, 5, key);
    double v = lua_isnumber(L, -1) ? lua_tonumber(L, -1) : fallback;
    lua_pop(L, 1);
    return v;
  };
  int count = 0;
  for (int pass = 0; pass < 2; pass++)
    for (size_t i = 1; i <= n; i++) {
      lua_rawgeti(L, 1, i);
      double base = score("confidence_score", num(L, 5, "score"));
      double early = score("early_commit_confidence_score", base);
      if (!pass) {
        baseMax = std::max(base, baseMax);
        earlyMax = std::max(early, earlyMax);
        lua_pop(L, 1);
        continue;
      }
      base = std::exp(base - baseMax);
      early = std::exp(early - earlyMax);
      baseTotal += base;
      earlyTotal += early;
      auto full = wordAt(L, 5, "text");
      lua_getfield(L, 5, "path");
      while (lua_istable(L, 6)) {
        lua_getfield(L, 6, "text");
        auto prefix = lua_isnil(L, 7)
                          ? full.substr(0, size_t(num(L, 6, "text_length")))
                          : text(L, 7);
        lua_pop(L, 1);
        if (!prefix.empty() && prefix.size() <= full.size()) {
          int end = num(L, 6, "raw_length");
          lua_rawgeti(L, 3, end);
          if (lua_isnil(L, 7)) {
            lua_pop(L, 1);
            lua_newtable(L);
            lua_pushvalue(L, 7);
            lua_rawseti(L, 3, end);
          }
          lua_pushlstring(L, prefix.data(), prefix.size());
          lua_rawget(L, 7);
          if (lua_isnil(L, 8)) {
            lua_pop(L, 1);
            lua_createtable(L, 0, 7);
            lua_pushlstring(L, prefix.data(), prefix.size());
            lua_setfield(L, 8, "text");
            lua_pushinteger(L, end);
            lua_setfield(L, 8, "raw_length");
            put(L, "text_char_count", chars(prefix));
            lua_pushlstring(L, prefix.data(), prefix.size());
            lua_pushvalue(L, 8);
            lua_rawset(L, 7);
            lua_pushvalue(L, 8);
            lua_rawseti(L, 2, ++count);
          }
          put(L, "base_share", num(L, 8, "base_share") + base);
          put(L, "share", num(L, 8, "share") + early);
          lua_rawgeti(L, 4, end);
          double total = lua_tonumber(L, -1);
          lua_pop(L, 3);
          lua_pushnumber(L, total + base);
          lua_rawseti(L, 4, end);
        }
        lua_getfield(L, 6, "previous");
        lua_replace(L, 6);
      }
      lua_pop(L, 2);
    }
  for (int i = 1; i <= count; i++) {
    lua_rawgeti(L, 2, i);
    lua_rawgeti(L, 4, num(L, 5, "raw_length"));
    double share = lua_tonumber(L, -1) / baseTotal;
    lua_pop(L, 1);
    put(L, "base_share", num(L, 5, "base_share") / baseTotal);
    put(L, "share", num(L, 5, "share") / earlyTotal);
    put(L, "boundary_share", share);
    lua_pushboolean(L, share >= .99999);
    lua_setfield(L, 5, "boundary_closed");
    lua_pop(L, 1);
  }
  lua_pop(L, 1);
  lua_setfield(L, 2, "_by_boundary");
  return 1;
}
