#include <chrono>
#include <cstdlib>
#include <dlfcn.h>
#include <iostream>
#include <rime_api.h>
#include <string>
#include <sys/resource.h>
using namespace std;
int main(int argc, char **argv) {
  using Clock = chrono::steady_clock;
  const auto startHost = Clock::now();
  bool startup = std::getenv("TIGER_TEST_STARTUP") != nullptr;
  if (argc != 6)
    return 2;
  bool discover = string(argv[4]) == "auto";
  bool plugin = string(argv[4]) != "-";
  for (int i = 3; !discover && i <= (plugin ? 4 : 3); ++i)
    if (!dlopen(argv[i], RTLD_NOW | RTLD_GLOBAL)) {
      cerr << dlerror() << '\n';
      return 2;
    }
  auto timer =
      std::getenv("TIGER_TIMING")
          ? reinterpret_cast<void (*)(int)>(dlsym(RTLD_DEFAULT, "tiger_timer"))
          : nullptr;
  int keys = 0;
  auto api = rime_get_api();
  const char *modules[] = {"default", "lua", plugin ? "tiger_native" : nullptr,
                           nullptr};
  RIME_STRUCT(RimeTraits, t);
  t.user_data_dir = argv[1];
  t.shared_data_dir = argv[2];
  t.log_dir = argv[1];
  t.app_name = "rime.tiger.host";
  t.modules = discover ? nullptr : modules;
  t.min_log_level = 3;
  const auto loaded = Clock::now();
  api->setup(&t);
  api->initialize(&t);
  const auto initialized = Clock::now();
  auto id = api->create_session();
  const auto created = Clock::now();
  if (!id || !api->select_schema(id, "tiger_sentence"))
    return 3;
  const auto selected = Clock::now();
  if (std::getenv("TIGER_TEST_SWITCH")) {
    if (!api->select_schema(id, "tiger") ||
        !api->select_schema(id, "tiger_sentence"))
      return 5;
  }
  auto configure = [&]() {
    api->set_option(id, "ascii_mode", False);
    api->set_option(id, "yin", True);
    auto scheme = std::getenv("TIGER_TEST_YIN");
    if (scheme) {
      for (auto key : {"yin_qp", "yin_flypy", "yin_zrm", "yin_mspy", "yin_sogou"})
        api->set_option(id, key, string(key) == scheme);
    } else {
      api->set_option(id, "yin_qp", True);
    }
  };
  configure();
  RimeSessionId peer = 0;
  string mode = argv[5];
  const bool show_comments = std::getenv("TIGER_TEST_COMMENTS") != nullptr;
  for (string line; getline(cin, line);) {
    api->clear_composition(id);
    if (line.empty())
      continue;
    // Recreate the session in this process, or alternate between two live
    // sessions. Keep schema selection outside process_key timings.
    if (line == "@new_session" || line == "@peer") {
      if (line == "@peer")
        swap(id, peer);
      else {
        if (!api->destroy_session(id))
          return 6;
        id = 0;
      }
      if (!id) {
        id = api->create_session();
        if (!id || !api->select_schema(id, "tiger_sentence"))
          return 3;
        configure();
      }
      continue;
    }
    if (line[0] == '@') {
      mode = line.substr(1);
      continue;
    }
    auto strength = mode.substr(0, mode.find('_'));
    if (strength == "correction")
      strength = "medium";
    if (strength != "weak" && strength != "medium" && strength != "strong")
      strength = "off";
    if (mode != "auto") {
      api->set_option(id, "tiger_sentence_early_commit",
                      mode.find("early") != string::npos);
      api->set_option(id, "tiger_sentence_characters_full",
                      mode.find("full") != string::npos);
      api->set_option(id, "tiger_sentence_characters_common",
                      mode.find("full") == string::npos);
      if (auto unit = std::getenv("TIGER_TEST_BACKSPACE"))
        api->set_option(
            id, (string("tiger_sentence_backspace_") + unit).c_str(), true);
      for (auto level : {"off", "weak", "medium", "strong"})
        api->set_option(id,
                        (string("tiger_sentence_correction_") + level).c_str(),
                        strength == level);
      api->set_option(id, "tiger_native", mode.find("lua") == string::npos);
    }
    string raw;
    for (unsigned char ch : line) {
      // Test-only control byte toggles early commit inside a composition.
      if (ch == 0x1d) {
        const char *key = "tiger_sentence_early_commit";
        api->set_option(id, key, !api->get_option(id, key));
        continue;
      }
      raw += ch == 0x1e   ? "<Select2>"
             : ch == '\b' ? "<BS>"
             : ch == '\t' ? "<Tab>"
                          : string(1, ch);
      if (timer && ++keys > 111)
        timer(1);
      api->set_property(id, "_native_query", "");
      auto start = chrono::steady_clock::now();
      if (ch == 0x1e)
        api->select_candidate(id, 1);
      else
        api->process_key(id, ch == '\b' ? 0xff08 : ch == '\t' ? 0xff09 : ch, 0);
      RIME_STRUCT(RimeContext, ctx);
      if (!api->get_context(id, &ctx))
        return 4;
      const auto end = Clock::now();
      double ms = chrono::duration<double, milli>(end - start).count();
      if (timer)
        timer(0);
      char marker[4096] = {};
      api->get_property(id, "_tiger_native_raw", marker, sizeof(marker));
      // Lua can navigate an existing native menu without re-translating it.
      // Its previous raw marker alone cannot identify who handled this key.
      char delegated[16] = {};
      if (marker[0])
        api->get_property(id, "_tiger_delegate", delegated, sizeof(delegated));
      char query[32] = {};
      api->get_property(id, "_native_query", query, sizeof(query));
      cout << raw << '\t' << ms << '\t'
           << (query[0] ? query : marker[0] && !delegated[0] ? "native" : "lua")
           << '\t' << (ctx.composition.preedit ? ctx.composition.preedit : "");
      for (int j = 0; j < ctx.menu.num_candidates; ++j) {
        cout << '\t' << ctx.menu.candidates[j].text;
        auto comment = ctx.menu.candidates[j].comment;
        if (comment && *comment && (show_comments || strength != "off")) {
          if (show_comments)
            cout << '\x1f';
          cout << comment;
        }
      }
      api->free_context(&ctx);
      RIME_STRUCT(RimeCommit, commit);
      if (api->get_commit(id, &commit)) {
        cout << "\t=" << commit.text;
        api->free_commit(&commit);
      }
      cout << '\n';
      if (startup) {
        // Stop before printing. The caller supplies the replay up front.
        auto elapsed = [](auto a, auto b) {
          return chrono::duration<double, milli>(b - a).count();
        };
        cout.flush();
        cerr << "startup " << elapsed(startHost, loaded) << ' '
             << elapsed(loaded, initialized) << ' ' << elapsed(initialized, created)
             << ' ' << elapsed(created, selected) << ' ' << elapsed(selected, start)
             << ' ' << elapsed(startHost, end) << '\n';
        startup = false;
      }
    }
  }
  if (timer)
    timer(2);
  struct rusage usage{};
  getrusage(RUSAGE_SELF, &usage);
  cerr << "maxrss " << usage.ru_maxrss << '\n';
  api->destroy_session(id);
  if (peer)
    api->destroy_session(peer);
  api->finalize();
}
