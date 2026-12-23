#pragma once
#include "LexiconImport.h"
#include "SentenceLearning.h"
#include "Text.h"
#include <sstream>
namespace tiger {
// Only active on the synchronous decode stack. Never retain a view into Lua.
struct Personal {
  std::vector<ImportedLexiconEntry> words;
  std::map<std::u16string, std::set<std::u16string, std::less<>>, std::less<>>
      promoted;
  std::shared_ptr<const SentenceLearningSnapshot> learning;
  std::u16string mode;
  double reward = 0;
  explicit Personal(const std::string &data = {}) {
    if (data.empty())
      return;
    std::istringstream input(data);
    std::vector<SentenceLearningEvent> events;
    std::string line;
    if (!getline(input, line))
      throw std::runtime_error("missing mode");
    mode = utf16(line);
    if (!getline(input, line))
      throw std::runtime_error("missing reward");
    reward = std::stod(line);
    while (getline(input, line)) {
      std::istringstream row(line);
      auto field = [&]() {
        std::string value;
        if (!getline(row, value, '\t'))
          throw std::runtime_error("invalid personal row");
        return utf16(value);
      };
      auto type = field(), code = field(), word = field();
      if (type == u"W" || type == u"D") {
        words.push_back({code, {word}});
        if (type == u"W")
          promoted[code].insert(word);
      } else {
        SentenceLearningEvent e;
        e.mode = mode;
        e.text = word;
        e.code = code;
        e.levels = std::stoi(utf8(type));
        e.context = field();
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
