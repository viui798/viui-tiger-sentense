#pragma once
#include "LexiconImport.h"
#include "SentenceLearning.h"
#include "Text.h"
#include <charconv>
#include <map>
#include <set>
#include <stdexcept>
#include <string_view>
#include <string>
#include <vector>

namespace tiger {
// 仅在同步解码栈上有效，不保留任何指向 Lua 内存的视图。
struct Personal {
  std::vector<ImportedLexiconEntry> words;
  std::map<std::u16string, std::set<std::u16string, std::less<>>, std::less<>>
      promoted;
  std::shared_ptr<const SentenceLearningSnapshot> learning;
  std::u16string mode;
  double reward = 0;
  bool sameWords(const Personal &other) const {
    if (words.size() != other.words.size())
      return false;
    for (size_t i = 0; i < words.size(); ++i)
      if (words[i].code != other.words[i].code ||
          words[i].candidates != other.words[i].candidates)
        return false;
    return true;
  }
  explicit Personal(std::string_view data = {}) {
    if (data.empty())
      return;
    // Views are local to this call. Only the converted fields survive it.
    auto take = [](std::string_view &input, char delimiter) {
      if (input.empty())
        throw std::runtime_error("missing personal field");
      auto end = input.find(delimiter);
      auto value = input.substr(0, end);
      input.remove_prefix(end == std::string_view::npos ? input.size() : end + 1);
      return value;
    };
    mode = utf16(take(data, '\n'));
    reward = std::stod(std::string(take(data, '\n')));
    std::vector<SentenceLearningEvent> events;
    while (!data.empty()) {
      auto row = take(data, '\n');
      auto type = take(row, '\t');
      auto code = utf16(take(row, '\t'));
      auto word = utf16(take(row, '\t'));
      if (type == "W" || type == "D") {
        if (type == "W")
          promoted[code].insert(word);
        words.push_back({std::move(code), {std::move(word)}});
      } else {
        SentenceLearningEvent e;
        auto end = type.data() + type.size();
        auto parsed = std::from_chars(type.data(), end, e.levels);
        if (parsed.ec != std::errc{} || parsed.ptr != end)
          throw std::runtime_error("invalid learning level");
        e.mode = mode;
        e.text = std::move(word);
        e.code = std::move(code);
        e.context = utf16(take(row, '\t'));
        events.push_back(std::move(e));
      }
    }
    if (!events.empty())
      learning = SentenceLearningSnapshot::build(events);
  }
};
inline thread_local const Personal *activePersonal = nullptr;
struct PersonalScope {
  const Personal *previous = activePersonal;
  explicit PersonalScope(const Personal &data) { activePersonal = &data; }
  ~PersonalScope() { activePersonal = previous; }
};
inline double manualReward(std::u16string_view code, std::u16string_view word) {
  if (!activePersonal)
    return 0;
  auto &entries = activePersonal->promoted;
  auto i = entries.find(code);
  return i != entries.end() && i->second.count(word) ? activePersonal->reward
                                                     : 0;
}
} // namespace tiger
