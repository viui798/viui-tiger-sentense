#pragma once
#include <memory>
#include <string>
#include <string_view>
#include <vector>
namespace tiger {
enum class Scheme { Tiger, Pinyin };
struct Candidate {
  std::string text;
  double score, confidence, early_confidence;
  std::string preedit;
};
// One incremental session per thread. Returned candidates own their data.
class Engine {
public:
  explicit Engine(const std::string &root, Scheme scheme = Scheme::Tiger);
  ~Engine();
  std::vector<Candidate> decode(std::string_view raw);
  void reset();

private:
  struct Impl;
  std::unique_ptr<Impl> impl;
};
} // namespace tiger
