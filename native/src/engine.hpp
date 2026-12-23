#pragma once
#include "index_file.hpp"
#include <map>
#include <memory>
#include <set>
#include <string>
#include <string_view>
#include <vector>
namespace tiger {
struct CodeIndex {
  struct Word {
    std::string text;
    unsigned flags;
  };
  explicit CodeIndex(const std::string &prefix);
  std::vector<Word> lookup(std::string_view key) const;

private:
  IndexFile keys, records, texts;
  size_t indexBase, keyCount;
};
std::shared_ptr<const CodeIndex> openIndex(const std::string &prefix);
enum class Scheme { Tiger, Pinyin };
struct Candidate {
  std::string text;
  double score, confidence, early_confidence;
  std::string preedit;
};
// One incremental session per thread. Returned candidates own their data.
struct Query {
  std::map<std::string, std::vector<std::string>> overlay;
  std::set<size_t> shortPositions;
  bool strict = false, duplicates = true;
  size_t fullLength = 24, width = 200, narrow = 48;
};
class Engine {
public:
  explicit Engine(const std::string &root, Scheme scheme = Scheme::Tiger,
                  bool full = false);
  ~Engine();
  std::vector<Candidate> decode(std::string_view raw, const Query &query = {},
                                bool includePreedit = true);
  bool contains(std::string_view code);
#ifdef TIGER_ENGINE_CLAW
  void setPersonal(std::string_view snapshot);
#endif
  void reset();

private:
  struct Impl;
  std::unique_ptr<Impl> impl;
};
} // namespace tiger
