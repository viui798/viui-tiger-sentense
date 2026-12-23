#include "reader.hpp"
#include <ctime>
#include <fstream>
#include <iostream>
#include <string>

struct Query {
  tiger::Reader::History h;
  unsigned n;
  std::string token;
  double expected;
  unsigned id;
};
int main(int argc, char **argv) try {
  if (argc != 3)
    throw std::runtime_error("usage: bench MODEL TRACE");
  std::ifstream in(argv[2]);
  std::vector<Query> queries;
  Query q{};
  while (in >> q.h[0]) {
    if (!(in >> q.h[1] >> q.h[2] >> q.h[3] >> q.n >> q.token >> q.expected >>
          q.id))
      throw std::runtime_error("bad trace");
    queries.push_back(q);
  }
  if (!in.eof() || queries.empty())
    throw std::runtime_error("missing or invalid trace");
  std::vector<tiger::Reader::Result> results(queries.size());
  auto start = std::clock();
  auto elapsed = [&] {
    return 1000. * (std::clock() - start) / CLOCKS_PER_SEC;
  };
  tiger::Reader model(argv[1]);
  std::cout << "C++ " << queries.size() << " load_ms " << elapsed() << "\n";
  double error = 0;
  for (int pass = 1; pass <= 8; pass++) {
    start = std::clock();
    size_t i = 0;
    for (auto &x : queries)
      results[i++] = model.step(x.h, x.n, x.token);
    std::cout << pass << " " << elapsed() << "\n";
    for (i = 0; i < queries.size(); ++i) {
      auto diff = std::abs(results[i].score - queries[i].expected);
      if (!(diff <= 1e-12) || results[i].id != queries[i].id)
        throw std::runtime_error("mismatch at query " + std::to_string(i + 1));
      error = std::max(error, diff);
    }
  }
  std::cout << "max_abs_error " << error << "\n";
} catch (const std::exception &e) {
  std::cerr << e.what() << "\n";
  return 1;
}
