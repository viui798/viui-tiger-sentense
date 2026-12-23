// Entry point for the user-directory loading path.
//
// The plugin is a plain file under the Rime user data directory, loaded by
// librime-lua through package.loadlib(). Nothing is installed into the
// frontend bundle, so the host application keeps its signature and the user
// needs no admin rights.
//
// librime symbols are resolved from the host process (-undefined
// dynamic_lookup). If the host does not export them, loadlib() fails and the
// Lua side keeps using the existing pure-Lua engine.
#include "display.hpp"
#include "stream.hpp"
#include "engine.hpp"
#include "learning_lock.hpp"
#include "lua_cache.hpp"
#include "pinyin.hpp"
#include "reverse.hpp"
#include "register.hpp"

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <lua.hpp>
#include <rime_api.h>
#include <string>

namespace {

void field(lua_State *L, const char *key, const char *value) {
  lua_pushstring(L, value);
  lua_setfield(L, -2, key);
}

// The plugin is compiled against one librime's headers and binds to the
// host's librime at load time. A frontend upgrade can change the ABI under it,
// so refuse a major/minor mismatch instead of crashing on a vtable change.
bool compatible(const char *host) {
  if (!host)
    return false;
  int major = 0, minor = 0;
  if (std::sscanf(host, "%d.%d", &major, &minor) != 2)
    return false;
  return major == TIGER_RIME_MAJOR && minor == TIGER_RIME_MINOR;
}

#ifdef TIGER_ENGINE_CLAW
// Keep the learning journal's rule ID byte-for-byte identical to
// tiger_sentence_learning.hash, including the NUL separators between files.
int learningHash(lua_State *L) {
  size_t length = 0;
  const char *data = luaL_checklstring(L, 1, &length);
  std::uint32_t a = 2166136261u, b = 5381u;
  for (size_t i = 0; i < length; ++i) {
    const auto byte = static_cast<unsigned char>(data[i]);
    a = a * 65599u + byte;
    b = b * 33u + byte;
  }
  char id[17];
  std::snprintf(id, sizeof id, "%08x%08x", unsigned(a), unsigned(b));
  lua_pushstring(L, id);
  return 1;
}
#endif

// Import the generated key maps once per user directory and thread.
thread_local std::unique_ptr<tiger::Pinyin> pinyin;
thread_local std::string pinyinRoot;
struct Session {
  std::string path;
  bool full = false;
  std::unique_ptr<tiger::Engine> engine;
};
thread_local Session sessions[2];

// Both segmentation and decoding can own the same PCOD files. Release both
// on a reload or failed query so a repaired index can be opened next time.
void resetQueries() {
  pinyin.reset();
  for (auto &s : sessions)
    s.engine.reset();
}

tiger::Pinyin &keymaps(lua_State *L, const std::string &root) {
  if (!pinyin || pinyinRoot != root) {
    auto next = std::make_unique<tiger::Pinyin>(root);
    if (!lua_istable(L, 5))
      throw std::runtime_error("missing keymaps");
    lua_pushnil(L);
    while (lua_next(L, 5)) {
      std::string name = luaL_checkstring(L, -2);
      lua_getfield(L, -1, "units");
      if (lua_istable(L, -1)) {
        lua_pushnil(L);
        while (lua_next(L, -2)) {
          next->add(name, luaL_checkstring(L, -2), luaL_checkstring(L, -1));
          lua_pop(L, 1);
        }
      }
      lua_pop(L, 2);
    }
    pinyinRoot = root;
    pinyin = std::move(next);
  }
  return *pinyin;
}

// Keep one frequency table shared with Lua so toggling the native option
// never discards selections made by another schema.
int frequency(lua_State *L) {
  const std::string op = luaL_checkstring(L, 1);
  luaL_checktype(L, 2, LUA_TTABLE);
  auto code = luaL_checkstring(L, 3);
  lua_getfield(L, 2, code);
  if (lua_isnil(L, -1)) {
    lua_pop(L, 1);
    lua_newtable(L);
    if (op == "record") {
      lua_pushvalue(L, -1);
      lua_setfield(L, 2, code);
    }
  }
  int counts = lua_gettop(L);
  if (op == "record") {
    auto text = luaL_checkstring(L, 4);
    lua_getfield(L, counts, text);
    auto n = lua_tointeger(L, -1);
    lua_pushinteger(L, std::min<lua_Integer>(n + 1, luaL_checkinteger(L, 5)));
    lua_setfield(L, counts, text);
    lua_pushboolean(L, 1);
    return 1;
  }
  luaL_checktype(L, 4, LUA_TTABLE);
  std::vector<std::pair<int, int>> order;
  lua_newtable(L);
  int texts = lua_gettop(L);
  for (int i = 1, n = lua_rawlen(L, 4); i <= n; ++i) {
    lua_rawgeti(L, 4, i);
    lua_getfield(L, -1, "text");
    auto text = luaL_checkstring(L, -1);
    lua_pushboolean(L, 1);
    lua_setfield(L, texts, text);
    lua_getfield(L, counts, text);
    order.emplace_back(-int(lua_tointeger(L, -1)), i);
    lua_pop(L, 3);
  }
  std::sort(order.begin(), order.end());
  lua_createtable(L, order.size(), 0);
  int n = 0;
  for (auto &entry : order) {
    lua_rawgeti(L, 4, entry.second);
    lua_rawseti(L, -2, ++n);
  }
  return 2;
}

int query(lua_State *L) {
  const std::string mode = luaL_checkstring(L, 1);
  std::string raw = luaL_checkstring(L, 2);
  bool full = lua_toboolean(L, 3);
  bool mixed = mode != "pinyin";
  try {
    char root[4096] = {};
    rime_get_api()->get_user_data_dir_s(root, sizeof root);
    if (mode == "convert") {
      auto code = keymaps(L, root).convert(raw, luaL_checkstring(L, 4));
      lua_pushlstring(L, code.data(), code.size());
      return 1;
    }
    auto &s = sessions[mixed];
    // An incomplete reverse prefix can miss before any Tiger lookup.
    bool ready = false;
    auto getEngine = [&]() -> tiger::Engine & {
      if (ready)
        return *s.engine;
      if (!s.engine || s.path != root || s.full != full) {
        s.engine = std::make_unique<tiger::Engine>(
            root, mixed ? tiger::Scheme::Tiger : tiger::Scheme::Pinyin, full);
        s.path = root;
        s.full = full;
      }
#ifdef TIGER_ENGINE_CLAW
      if (mixed) {
        size_t size = 0;
        const char *data = luaL_optlstring(L, 6, "", &size);
        s.engine->setPersonal({data, size});
      }
#endif
      ready = true;
      return *s.engine;
    };
    if (mode == "probe") {
      lua_pushboolean(L, getEngine().contains(raw));
      return 1;
    }
    tiger::Query q;
    if (mode == "forward" || mode == "reverse") {
      raw = keymaps(L, root).segment(raw, luaL_checkstring(L, 4),
                                     mode == "reverse", getEngine, q);
      if (raw.empty()) {
        lua_newtable(L);
        return 1;
      }
    } else if (!mixed) {
      q.strict = lua_toboolean(L, 4);
      q.duplicates = lua_toboolean(L, 5);
      q.width = lua_tointeger(L, 6);
      q.fullLength = lua_tointeger(L, 7);
      q.narrow = lua_tointeger(L, 8);
    } else {
      if (lua_istable(L, 4)) {
        lua_pushnil(L);
        while (lua_next(L, 4)) {
          auto &list = q.overlay[luaL_checkstring(L, -2)];
          for (size_t i = 1; i <= lua_rawlen(L, -1); ++i) {
            lua_rawgeti(L, -1, i);
            lua_getfield(L, -1, "t");
            list.emplace_back(luaL_checkstring(L, -1));
            lua_pop(L, 2);
          }
          lua_pop(L, 1);
        }
      }
      if (lua_istable(L, 5)) {
        lua_pushnil(L);
        while (lua_next(L, 5)) {
          q.shortPositions.insert(lua_tointeger(L, -2));
          lua_pop(L, 1);
        }
      }
    }
    // Lua renders the original keys, not the decoder's segmented preedit.
    auto items = getEngine().decode(raw, q, false);
    lua_createtable(L, items.size(), 0);
    int i = 0;
    for (auto &item : items) {
      lua_createtable(L, 0, 1);
      lua_pushlstring(L, item.text.data(), item.text.size());
      lua_setfield(L, -2, "text");
      lua_rawseti(L, -2, ++i);
    }
    return 1;
  } catch (const std::exception &) {
    resetQueries();
    return 0;
  }
}
} // namespace

extern "C" int luaopen_tiger_native_plugin(lua_State *L) {
  auto api = rime_get_api();
  const char *host = api && api->get_version() ? api->get_version() : nullptr;
  lua_newtable(L);
  field(L, "name", "tiger-native");
  field(L, "version", "1");
#ifdef TIGER_ENGINE_CLAW
  field(L, "engine", "claw");
#else
  field(L, "engine", "standalone");
#endif
  field(L, "librime", host ? host : "");
  if (!compatible(host)) {
    // Leave the registry untouched: the schema's tiger_native_* entries then
    // resolve to nothing and the Lua engine handles every key.
    field(L, "reason", "librime version mismatch");
    lua_pushboolean(L, 0);
    lua_setfield(L, -2, "active");
    return 1;
  }
  tiger_native::register_components();
  resetQueries();
#if defined(__APPLE__) && LUA_VERSION_NUM == 504
  lua_pushcfunction(L, tiger::lua_cache::openCache);
  lua_setfield(L, -2, "lua_cache");
#endif
#if defined(__APPLE__) && defined(F_OFD_SETLK)
  lua_pushcfunction(L, tiger::learning_lock::acquire);
  lua_setglobal(L, "tiger_native_learning_lock");
#endif
#ifdef TIGER_ENGINE_CLAW
  lua_pushboolean(L, 1);
  lua_setglobal(L, "tiger_native_personal");
  lua_pushcfunction(L, learningHash);
  lua_setglobal(L, "tiger_native_learning_hash");
  lua_pushcfunction(L, tiger::streamRows);
  lua_setglobal(L, "tiger_native_stream");
  lua_pushcfunction(L, tiger::listener);
  lua_setglobal(L, "tiger_native_listener");
  lua_pushcfunction(L, tiger::commitCallback);
  lua_setglobal(L, "tiger_native_commit_callback");
  lua_pushcfunction(L, tiger::display);
  lua_setglobal(L, "tiger_native_display");
  lua_pushcfunction(L, tiger::reverseAction);
  lua_setglobal(L, "tiger_native_reverse");
  lua_pushcfunction(L, frequency);
  lua_setglobal(L, "tiger_native_frequency");
  lua_pushboolean(L, 1);
  lua_setglobal(L, "tiger_native_segments");
#endif
  lua_pushcfunction(L, query);
  lua_setglobal(L, "tiger_native_query");
  lua_pushboolean(L, 1);
  lua_setfield(L, -2, "active");
  return 1;
}
