#include "engine.hpp"
#include <chrono>
#include <iomanip>
#include <iostream>
using namespace std;
int main(int argc, char **argv) try {
  string root = ".", scheme = "tiger";
  int i = 1;
  bool timing = false;
  for (; i < argc; i++) {
    string arg = argv[i];
    if (arg == "--root" && i + 1 < argc)
      root = argv[++i];
    else if (arg == "--scheme" && i + 1 < argc)
      scheme = argv[++i];
    else if (arg == "--time")
      timing = true;
    else if (arg == "--help") {
      cout << "tiger-decode [--root DIR] [--scheme tiger|pinyin] [--time] "
              "[CODE ...]\n";
      return 0;
    } else if (arg[0] == '-')
      throw invalid_argument("invalid option " + arg);
    else
      break;
  }
  if (scheme != "tiger" && scheme != "pinyin")
    throw invalid_argument("unknown scheme " + scheme);
  tiger::Engine engine(root, scheme == "tiger" ? tiger::Scheme::Tiger
                                               : tiger::Scheme::Pinyin);
  cout << setprecision(17);
  auto run = [&](string raw) {
    if (!raw.empty() && raw.back() == '\r')
      raw.pop_back();
    auto start = chrono::steady_clock::now();
    auto result = engine.decode(raw);
    if (timing && !raw.empty())
      cerr << chrono::duration<double, milli>(chrono::steady_clock::now() -
                                              start)
                  .count()
           << '\n';
    cout << raw;
    for (auto &c : result)
      cout << '\t' << quoted(c.text) << ' ' << c.score << ' ' << c.confidence
           << ' ' << c.early_confidence;
    cout << '\n';
  };
  if (i == argc) {
    string line;
    while (getline(cin, line))
      run(line);
  } else
    for (; i < argc; i++)
      run(argv[i]);
  return 0;
} catch (const exception &e) {
  cerr << e.what() << '\n';
  return 1;
}
