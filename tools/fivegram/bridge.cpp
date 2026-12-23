#include "beam.hpp"
#include "codes.hpp"
#include "decoder.hpp"
// Benchmark-only Lua module. Each closure retains its reader userdata.
#include "reader.hpp"
#include <lua.hpp>
using tiger::Reader;
static Reader *&slot(lua_State *L, int index) {
  return *static_cast<Reader **>(luaL_checkudata(L, index, "tiger.reader"));
}
static int close_reader(lua_State *L) {
  auto &p = slot(L, lua_isuserdata(L, 1) ? 1 : lua_upvalueindex(1));
  delete p;
  p = nullptr;
  return 0;
}
static std::string_view token(lua_State *L, int i) {
  size_t len;
  auto s = luaL_checklstring(L, i, &len);
  return {s, len};
}
template <int op> static int invoke(lua_State *L) {
  try {
    if constexpr (op == 0) {
      const char *path = luaL_checkstring(L, 1);
      auto p = static_cast<Reader **>(lua_newuserdata(L, sizeof(Reader *)));
      *p = nullptr;
      if (luaL_newmetatable(L, "tiger.reader")) {
        lua_pushcfunction(L, close_reader);
        lua_setfield(L, -2, "__gc");
      }
      lua_setmetatable(L, -2);
      *p = new Reader(path);
      lua_createtable(L, 0, 4);
      lua_pushinteger(L, (*p)->bos_id());
      lua_setfield(L, -2, "bos_id");
      auto bind = [&](lua_CFunction f, const char *name) {
        lua_pushvalue(L, -2);
        lua_pushcclosure(L, f, 1);
        lua_setfield(L, -2, name);
      };
      bind(invoke<1>, "step");
      bind(invoke<2>, "has_observed_bigram");
      bind(invoke<3>, "beam");
      bind(invoke<4>, "evaluate");
      bind(invoke<5>, "decode");
      bind(decoder::create, "new_cache");
      bind(decoder::path, "cached_path");
      bind(close_reader, "close");
      return 1;
    } else {
      auto p = slot(L, lua_upvalueindex(1));
      if (!p)
        return luaL_error(L, "closed model");
      if constexpr (op == 5)
        return decoder::decode(L, *p);
      if constexpr (op == 4)
        return beam::evaluate(L, *p);
      if constexpr (op == 3)
        return beam::search(L, *p);
      if constexpr (op == 2) {
        lua_pushboolean(L, p->observed(token(L, 1), token(L, 2)));
        return 1;
      } else {
        Reader::History h{};
        for (int i = 0; i < 4; i++)
          h[i] = luaL_checkinteger(L, i + 1);
        auto n = luaL_checkinteger(L, 5);
        auto r = p->step(h, n, token(L, 6));
        lua_pushnumber(L, r.score);
        lua_pushinteger(L, r.id);
        for (int i = 1; i <= 3; i++)
          lua_pushvalue(L, i);
        lua_pushinteger(L, n < 4 ? n + 1 : 4);
        return 6;
      }
    }
  } catch (const std::exception &e) {
    lua_pushstring(L, e.what());
  }
  return lua_error(L);
}
extern "C" int luaopen_tiger_native(lua_State *L) {
  lua_pushcfunction(L, invoke<0>);
  return 1;
}
