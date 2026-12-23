#pragma once
#include "engine.hpp"
#include <algorithm>
#include <filesystem>
#include <stdexcept>
#include <unordered_map>
#include <unordered_set>

namespace tiger {
class Pinyin {
  using Keys = std::unordered_map<std::string, std::string>;
  std::map<std::string, Keys> maps;
  std::unordered_set<std::string> syllables{"a", "e", "o"};
  std::map<std::string, std::shared_ptr<const CodeIndex>> indexes;
  std::string prefix;
  const CodeIndex *index(const std::string &name) {
    auto i = indexes.find(name);
    if (i != indexes.end())
      return i->second.get();
    auto file = prefix + name;
    auto ptr =
        std::filesystem::exists(file + ".idx") ? openIndex(file) : nullptr;
    return indexes.emplace(name, ptr).first->second.get();
  }
  static bool letter(char c) { return c >= 'a' && c <= 'z'; }
  static bool separator(char c) { return c == ' ' || c == '\'' || c == '`'; }
  struct Block {
    size_t consumed = 0, count = 0;
    std::vector<std::string> words;
  };
  Block parse(const std::string &chunk, const std::string &scheme) {
    auto dict = index("codes");
    if (!dict)
      throw std::runtime_error("missing pinyin index");
    Block best;
    std::string code;
    size_t pos = 0, count = 0;
    while (pos < chunk.size()) {
      if (scheme == "qp") {
        size_t n = std::min<size_t>(8, chunk.size() - pos);
        while (n && !syllables.count(chunk.substr(pos, n)))
          --n;
        if (!n)
          break;
        code += chunk.substr(pos, n);
        pos += n;
      } else {
        auto &units = maps.at(scheme);
        auto i = units.find(chunk.substr(pos, 2));
        if (i == units.end())
          break;
        code += i->second;
        pos += 2;
      }
      if (code.size() > 24)
        break;
      ++count;
      std::vector<std::string> words;
      for (auto &entry : dict->lookup(code)) {
        if (scheme != "qp" && (entry.flags & 4))
          continue;
        if (count > 1 &&
            std::count_if(entry.text.begin(), entry.text.end(),
                          [](unsigned char c) { return (c & 192) != 128; }) < 2)
          continue;
        words.push_back(std::move(entry.text));
      }
      if (!words.empty())
        best = {pos, count, std::move(words)};
    }
    return best;
  }
  static std::string allocate(Engine &engine, const Query &q) {
    auto free = [&](const std::string &code) {
      return !q.overlay.count(code) && !engine.contains(code);
    };
    for (auto key :
         {"qba", "qcn", "qcw", "qcz", "qfx", "qfz", "qgf", "qgs", "qgz", "qif",
          "qiq", "qjh", "qac", "qai", "qaj", "qam", "qap", "qar"})
      if (free(key))
        return key;
    for (char b = 'a'; b <= 'z'; ++b)
      for (char c = 'a'; c <= 'z'; ++c) {
        std::string key{'q', b, c};
        if (free(key))
          return key;
      }
    throw std::runtime_error("no mixed code available");
  }

public:
  explicit Pinyin(const std::string &root) : prefix(root + "/models/pinyin.") {}
  void add(const std::string &scheme, const std::string &keys,
           const std::string &value) {
    maps[scheme][keys] = value;
    syllables.insert(value);
  }
  std::string convert(std::string raw, const std::string &scheme) {
    auto lower = [&] {
      for (char &c : raw)
        if (c >= 'A' && c <= 'Z')
          c += 'a' - 'A';
    };
    if (scheme != "qp") {
      auto &units = maps.at(scheme);
      if (auto dict = index(scheme)) {
        auto entries = dict->lookup(raw);
        return entries.empty() ? std::string{} : entries.front().text;
      }
      lower();
      std::string code;
      for (size_t i = 0; i < raw.size();) {
        if (separator(raw[i])) {
          ++i;
          continue;
        }
        auto found = units.find(raw.substr(i, 2));
        if (found == units.end())
          return {};
        code += found->second;
        i += 2;
      }
      return code;
    }
    lower();
    raw.erase(std::remove_if(raw.begin(), raw.end(),
                             [](char c) {
                               return separator(c) || (c >= '\t' && c <= '\r');
                             }),
              raw.end());
    return raw;
  }

  // Reverse input arrives without its initial affix. An unrecognized first
  // block must not turn a failed pinyin lookup into unrelated Tiger text.
  template <class GetEngine>
  std::string segment(const std::string &input, const std::string &scheme,
                      bool reverse, GetEngine getEngine, Query &q) {
    std::string raw;
    bool expect = reverse, literal = false;
    for (size_t i = 0; i < input.size();) {
      if (input[i] == '`') {
        if (expect && !reverse)
          literal = false;
        expect = true;
        ++i;
        continue;
      }
      if (!expect || !letter(input[i])) {
        raw += input[i++];
        literal = true;
        expect = false;
        continue;
      }
      size_t start = i;
      while (i < input.size() && letter(input[i]))
        ++i;
      auto chunk = input.substr(start, i - start);
      auto block = parse(chunk, scheme);
      if (!block.consumed ||
          (reverse && block.consumed != chunk.size() && block.count < 2)) {
        if (reverse && (q.overlay.empty() || chunk.size() > 5))
          return {};
        raw += chunk;
        literal = true;
      } else {
        auto key = allocate(getEngine(), q);
        if (!reverse && literal && !raw.empty() && letter(raw.back()))
          q.shortPositions.insert(raw.size() - 1);
        q.overlay.emplace(key, std::move(block.words));
        raw += key;
        raw += chunk.substr(block.consumed);
        literal = chunk.size() > block.consumed;
      }
      expect = false;
    }
    if (reverse && q.overlay.empty())
      return {};
    return raw;
  }
};
} // namespace tiger
