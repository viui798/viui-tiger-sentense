#include <chrono>
#include <dlfcn.h>
#include <iostream>
#include <rime_api.h>
#include <string>
#include <sys/resource.h>
using namespace std;
int main(int argc, char **argv) {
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
  api->setup(&t);
  api->initialize(&t);
  auto id = api->create_session();
  if (!id || !api->select_schema(id, "tiger_sentence"))
    return 3;
  api->set_option(id, "ascii_mode", False);
  api->set_option(id, "yin", True);
  api->set_option(id, "yin_qp", True);
  string mode = argv[5];
  for (string line; getline(cin, line);) {
    api->clear_composition(id);
    if (line.empty())
      continue;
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
                      mode == "early" || mode == "early_lua");
      api->set_option(id, "tiger_sentence_characters_full", mode == "full");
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
      raw += ch == '\b' ? "<BS>" : ch == '\t' ? "<Tab>" : string(1, ch);
      if (timer && ++keys > 111)
        timer(1);
      auto start = chrono::steady_clock::now();
      api->process_key(id, ch == '\b' ? 0xff08 : ch == '\t' ? 0xff09 : ch, 0);
      RIME_STRUCT(RimeContext, ctx);
      if (!api->get_context(id, &ctx))
        return 4;
      double ms =
          chrono::duration<double, milli>(chrono::steady_clock::now() - start)
              .count();
      if (timer)
        timer(0);
      char marker[4096] = {};
      api->get_property(id, "_tiger_native_raw", marker, sizeof(marker));
      cout << raw << '\t' << ms << '\t' << (marker[0] ? "native" : "lua")
           << '\t' << (ctx.composition.preedit ? ctx.composition.preedit : "");
      for (int j = 0; j < ctx.menu.num_candidates; ++j) {
        cout << '\t' << ctx.menu.candidates[j].text;
        if (strength != "off" && ctx.menu.candidates[j].comment)
          cout << ctx.menu.candidates[j].comment;
      }
      api->free_context(&ctx);
      RIME_STRUCT(RimeCommit, commit);
      if (api->get_commit(id, &commit)) {
        cout << "\t=" << commit.text;
        api->free_commit(&commit);
      }
      cout << '\n';
    }
  }
  if (timer)
    timer(2);
  struct rusage usage{};
  getrusage(RUSAGE_SELF, &usage);
  cerr << "maxrss " << usage.ru_maxrss << '\n';
  api->destroy_session(id);
  api->finalize();
}
