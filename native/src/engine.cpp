#include "engine.hpp"
#include "core.hpp"
#include "file_stamp.hpp"
#include <filesystem>
#include <fstream>
#include <queue>
#include <sstream>
#include <unordered_set>
using namespace std;
using codes::u16;
using codes::u32;
namespace {
string readFile(const filesystem::path &path) {
  ifstream f(path, ios::binary | ios::ate);
  if (!f)
    throw runtime_error("cannot open " + path.string());
  auto size = f.tellg();
  if (size < 0)
    throw runtime_error("cannot size " + path.string());
  string out(static_cast<size_t>(size), '\0');
  if (!f.seekg(0).read(out.data(), size))
    throw runtime_error("cannot read " + path.string());
  return out;
}
template <class F> void lines(const filesystem::path &path, F visit) {
  istringstream input(readFile(path));
  for (string line; getline(input, line);) {
    if (!line.empty() && line.back() == '\r')
      line.pop_back();
    if (!line.empty() && line[0] != '#')
      visit(line);
  }
}
vector<string> split(string_view text) {
  vector<string> chars;
  for (size_t i = 0, j; i < text.size(); i = j) {
    j = i + 1;
    while (j < text.size() && (text[j] & 192) == 128)
      ++j;
    chars.emplace_back(text.substr(i, j - i));
  }
  return chars;
}
bool han(const string &ch) {
  unsigned c = (unsigned char)ch[0];
  if (ch.size() > 4)
    throw runtime_error("invalid UTF-8");
  if (ch.size() > 1)
    c &= 127 >> ch.size();
  for (size_t i = 1; i < ch.size(); ++i)
    c = c * 64 + (ch[i] & 63);
  return c == 0x3007 || (c >= 0x3400 && c <= 0x4dbf) ||
         (c >= 0x4e00 && c <= 0x9fff) || (c >= 0xf900 && c <= 0xfaff) ||
         (c >= 0x20000 && c <= 0x2ee5f) || (c >= 0x2f800 && c <= 0x2fa1f) ||
         (c >= 0x30000 && c <= 0x3347f);
}
struct Lexical {
  string data;
  unsigned bits, hashes, low, high;
  explicit Lexical(const filesystem::path &path) : data(readFile(path)) {
    if (data.size() < 32 || data.compare(0, 8, "TCSLEX01") ||
        u32(data, 8) != 1 || !u32(data, 12))
      throw runtime_error("invalid lexical header");
    bits = u32(data, 16);
    hashes = u32(data, 20);
    low = u32(data, 24);
    high = u32(data, 28);
    if (!bits || bits % 8 || data.size() != 32 + bits / 8 || !hashes ||
        hashes > 32 || low < 2 || high < low || high > 16)
      throw runtime_error("invalid lexical dimensions");
  }
  bool contains(string_view word) const {
    uint64_t a = 2166136261, b = 16777619;
    for (unsigned char c : word) {
      a = (a * 131 + c + 17) % 4294967291ULL;
      b = (b * 137 + c + 53) % 4294967291ULL;
    }
    if (!b)
      b = 1;
    for (unsigned i = 0; i < hashes; i++) {
      auto k = (a + i * b + i * i * 97) % bits;
      if (!(data[32 + k / 8] & (1 << (k % 8))))
        return false;
    }
    return true;
  }
  double score(string_view text) const {
    vector<size_t> offsets{0};
    for (size_t i = 1; i <= text.size(); ++i)
      if (i == text.size() || (text[i] & 192) != 128)
        offsets.push_back(i);
    vector<double> best(offsets.size());
    for (size_t i = 1; i < offsets.size(); ++i) {
      best[i] = best[i - 1];
      for (unsigned n = low; n <= high && n <= i; n++)
        if (contains(text.substr(offsets[i - n], offsets[i] - offsets[i - n])))
          best[i] = max(best[i], best[i - n] + (1. + .2 * (n - 2)));
    }
    return best.back();
  }
};
struct Entry {
  string text;
  int rank;
  bool primary, eligible, abbrev = false, user = false;
  double reward = 0;
};
using List = vector<Entry>;
} // namespace
namespace tiger {
shared_ptr<const CodeIndex> openIndex(const string &prefix) {
  using Key = tuple<string, FileStamp, FileStamp, FileStamp>;
  static thread_local map<Key, weak_ptr<const CodeIndex>> cache;
  for (auto it = cache.begin(); it != cache.end();)
    it = it->second.expired() ? cache.erase(it) : next(it);
  Key key{prefix, fileStamp(prefix + ".idx"), fileStamp(prefix + ".dat"),
          fileStamp(prefix + ".pool")};
  auto &slot = cache[key];
  auto index = slot.lock();
  if (!index)
    slot = index = make_shared<CodeIndex>(prefix);
  return index;
}
CodeIndex::CodeIndex(const string &prefix)
    : keys(prefix + ".idx"), records(prefix + ".dat"), texts(prefix + ".pool") {
  auto idx = keys.view();
  if (idx.size() < 20 || idx.compare(0, 8, "PCOD0001"))
    throw runtime_error("invalid PCOD header");
  // Never re-read mapped dimensions after validating them.
  indexBase = 20 + u16(idx, 18);
  keyCount = u32(idx, 8);
  const auto longest = u16(idx, 16);
  if (!longest || longest > 24 || indexBase <= 20 || indexBase > 20 + longest ||
      !keyCount || indexBase + keyCount * 32 != idx.size() ||
      size_t(u32(idx, 12)) * 8 != records.view().size())
    throw runtime_error("invalid PCOD index");
}
vector<CodeIndex::Word> CodeIndex::lookup(string_view key) const {
  auto idx = keys.view(), data = records.view(), pool = texts.view();
  size_t lo = 0, hi = keyCount;
  auto code = [&](size_t i) {
    auto v = idx.substr(indexBase + i * 32, 24);
    if (!v.front())
      throw runtime_error("invalid PCOD key");
    return v.substr(0, v.find('\0'));
  };
  while (lo < hi) {
    auto m = (lo + hi) / 2;
    if (code(m) < key)
      lo = m + 1;
    else
      hi = m;
  }
  if (lo == keyCount || code(lo) != key) {
    keys.check();
    return {};
  }
  size_t rec = indexBase + lo * 32, off = u32(idx, rec + 24),
         count = u16(idx, rec + 28);
  if (!count || off + count > data.size() / 8)
    throw runtime_error("invalid PCOD record");
  vector<Word> list;
  list.reserve(count);
  for (size_t i = off; i < off + count; ++i) {
    size_t p = i * 8, a = u32(data, p), len = u16(data, p + 4);
    unsigned flags = static_cast<unsigned char>(data[p + 6]);
    if (!len || a + len > pool.size())
      throw runtime_error("invalid PCOD text");
    string word(pool.substr(a, len));
    if (word.find('\0') != string::npos)
      throw runtime_error("invalid PCOD text");
    list.push_back({std::move(word), flags});
  }
  keys.check();
  records.check();
  texts.check();
  return list;
}
namespace {
// The two engines may be constructed in either order. Retain nothing after
// both are released (plugin reload, failed query or a directory switch).
struct EngineInputs {
  ReaderData model;
  Lexical lexical;
  unordered_set<string> common;

  explicit EngineInputs(const filesystem::path &root)
      : model((root / "models/sentence-fivegram-mobile.bin").c_str()),
        lexical(root / "models/tiger_sentence.lexical.bin") {
    auto chars = split(readFile(root / "tiger_sentence.common_characters.txt"));
    common.reserve(chars.size());
    for (auto &ch : chars)
      common.insert(std::move(ch));
  }
};

shared_ptr<const EngineInputs> inputsFor(const filesystem::path &root) {
  auto key = make_tuple(root, fileStamp(root / "models/sentence-fivegram-mobile.bin"),
                        fileStamp(root / "models/tiger_sentence.lexical.bin"),
                        fileStamp(root / "tiger_sentence.common_characters.txt"));
  static thread_local decltype(key) last;
  static thread_local weak_ptr<const EngineInputs> slot;
  if (key == last)
    if (auto inputs = slot.lock())
      return inputs;
  auto inputs = make_shared<EngineInputs>(root);
  last = std::move(key);
  slot = inputs;
  return inputs;
}

// Scan the source in file order. All views refer to the owned source string.
// Grouping by code before selecting primaries could change equal-length ties.
struct TigerCodes {
  struct Choice {
    string_view optimal, first, any;
  };
  const string source;
  unordered_map<string_view, vector<string_view>> words;
  unordered_map<string_view, Choice> choices;
  size_t longest = 1;

  explicit TigerCodes(const filesystem::path &path) : source(readFile(path)) {
    string_view input(source);
    auto count = std::count(input.begin(), input.end(), '\n') + 1;
    words.reserve(count);
    choices.reserve(count);
    while (!input.empty()) {
      auto end = input.find('\n');
      auto line = input.substr(0, end);
      input.remove_prefix(end == string_view::npos ? input.size() : end + 1);
      if (line.empty() || line == "\r" || line.front() == '#')
        continue;
      auto field = [&]() {
        constexpr auto space = " \t\r\v\f";
        auto begin = line.find_first_not_of(space);
        if (begin == string_view::npos)
          throw runtime_error("invalid tiger entry");
        line.remove_prefix(begin);
        auto value = line.substr(0, line.find_first_of(space));
        line.remove_prefix(value.size());
        return value;
      };
      auto word = field(), code = field();
      longest = max(longest, code.size());
      auto &list = words[code];
      if (find(list.begin(), list.end(), word) != list.end())
        continue;
      list.push_back(word);
      if (any_of(word.begin() + 1, word.end(),
                 [](unsigned char c) { return (c & 192) != 128; }))
        continue;
      auto &choice = choices[word];
      auto update = [&](string_view &old) {
        if (old.empty() || old.size() > code.size())
          old = code;
      };
      update(choice.optimal);
      if (code.size() >= 2) {
        update(choice.any);
        if (list.size() == 1)
          update(choice.first);
      }
    }
  }
  TigerCodes(const TigerCodes &) = delete;
};
} // namespace
struct Engine::Impl {
  shared_ptr<const CodeIndex> index;
  shared_ptr<const EngineInputs> inputs;
  Reader model;
  decoder::Cache cache;
  vector<beam::Node> nodes;
  unordered_map<string, int> ranks;
  unordered_set<string> white;
  unique_ptr<const TigerCodes> codes;
  unordered_map<string, List> dict;
  size_t maxCode = 1;
  bool tiger, full;
  Query query;
#ifdef TIGER_ENGINE_CLAW
  Personal personal;
  string snapshot;
  unordered_map<string, List> additions;
#endif
  unordered_map<string, List> overlay;
  Impl(const filesystem::path &root, Scheme scheme, bool full)
      : index(scheme == Scheme::Pinyin
                  ? openIndex((root / "models/pinyin.codes").string())
                  : nullptr),
        inputs(inputsFor(root)), model(inputs->model),
        tiger(scheme == Scheme::Tiger), full(full) {
    if (tiger) {
      codes = make_unique<TigerCodes>(root / "tiger_sentence.codes.txt");
      maxCode = codes->longest;
      // Only the top 1500 / 3000 membership tests use these ranks.
      ranks.reserve(3000);
      lines(root / "tiger_sentence.char_ranks.txt", [&](auto &ch) {
        if (ranks.size() < 3000)
          ranks.emplace(ch, ranks.size() + 1);
      });
      lines(root / "tiger_sentence.full_code_whitelist.txt", [&](auto &line) {
        for (auto &ch : split(line))
          white.insert(ch);
      });
      supplements(root);
    }
    if (!tiger)
      maxCode = 24;
    else if (full)
      index = openIndex((root / "models/tiger_rare").string());
  }
  bool visible(const string &word) const {
    if (full)
      return true;
    for (auto &ch : split(word))
      if (han(ch) && !inputs->common.count(ch))
        return false;
    return true;
  }
  int rank(const string &ch) const {
    auto it = ranks.find(ch);
    return it == ranks.end() ? 20001 : it->second;
  }
  void tigerEntries(string_view code, List &list) const {
    auto it = codes->words.find(code);
    if (it == codes->words.end())
      return;
    int r = 0;
    for (auto value : it->second) {
      string word(value);
      if (!visible(word))
        continue;
      ++r;
      auto choice = codes->choices.find(value);
      bool restricted = rank(word) <= 1500 && !white.count(word);
      bool primary = false, optimal = false;
      if (choice != codes->choices.end()) {
        auto &c = choice->second;
        primary = (c.first.empty() ? c.any : c.first) == code;
        optimal = c.optimal == code;
      }
      if (!restricted || code.size() == 1 || primary)
        list.push_back({std::move(word), r, primary, !restricted || optimal});
    }
  }
  void supplements(const filesystem::path &root) {
    nodes.resize(2);
    lines(root / "tiger_sentence.supplement.txt", [&](auto &line) {
      istringstream in(line);
      string word;
      double w = 1000;
      in >> word;
      if (!(in >> w))
        w = 1000;
      int s = 1;
      for (auto &ch : split(word)) {
        auto [it, added] = nodes[s].next.emplace(ch, nodes.size());
        s = it->second;
        if (added)
          nodes.push_back({{}, 1, 0});
      }
      nodes[s].reward =
          max(nodes[s].reward, min(16., 9 + 2 * log(clamp(w, 1., 1e9) / 1000)));
    });
    queue<int> q;
    for (auto &edge : nodes[1].next)
      q.push(edge.second);
    while (!q.empty()) {
      int parent = q.front();
      q.pop();
      for (auto &[ch, child] : nodes[parent].next) {
        int f = nodes[parent].failure;
        while (f != 1 && !nodes[f].next.count(ch))
          f = nodes[f].failure;
        if (nodes[f].next.count(ch))
          f = nodes[f].next.at(ch);
        nodes[child].failure = f;
        nodes[child].reward = max(nodes[child].reward, nodes[f].reward);
        q.push(child);
      }
    }
  }
  const List *lookup(string_view key) {
    auto it = dict.find(string(key));
    if (it != dict.end())
      return &it->second;
    List list;
    if (tiger)
      tigerEntries(key, list);
    if (index) {
      for (auto &[word, flags] : index->lookup(key)) {
        if (visible(word))
          list.push_back({std::move(word), int(list.size() + 1),
                          bool(flags & 2), true, bool(flags & 4)});
      }
    }
    if (list.empty())
      return nullptr;
    return &dict.emplace(string(key), std::move(list)).first->second;
  }
  const List *combined(string_view key) {
#ifdef TIGER_ENGINE_CLAW
    auto i = additions.find(string(key));
    if (i != additions.end())
      return &i->second;
#endif
    return lookup(key);
  }
  void visit(string_view raw, size_t pos, size_t keep,
             vector<decoder::Level> &levels) {
    for (size_t len = 1; len <= maxCode && pos + len <= raw.size(); ++len) {
      size_t end = pos + len;
      int selected = codes::selector(raw, end);
      if (end <= keep ||
          (raw.size() > 1 && end - pos < 2 && !query.shortPositions.count(pos)))
        continue;
      auto key = raw.substr(pos, len);
      auto extra = overlay.find(string(key));
      auto list = extra == overlay.end() ? combined(key) : &extra->second;
      if (!list)
        continue;
      bool whole = !pos && end == raw.size();
      beam::Group group{whole, {}, pos};
      for (auto &e : *list) {
        if (query.strict && e.abbrev)
          continue;
        if (selected ? selected != e.rank
                     : (!whole && e.rank != 1 &&
                        (!query.duplicates || (tiger && len < 3))))
          continue;
        auto chars = split(e.text);
        bool single = chars.size() == 1;
        if (!selected && !whole && e.rank != 1 && !single)
          continue;
        group.edges.push_back(
            {e.text, std::move(chars), e.rank, selected ? 0 : .03 * log(e.rank),
             whole && !selected && single && e.eligible ? 5. : 0., 0, int(len),
             single && (e.primary || selected), e.user,
             selected ? 0. : e.reward});
      }
      if (!group.edges.empty())
        levels[end].groups.push_back(std::move(group));
    }
  }
  vector<Candidate> decode(string_view raw, bool includePreedit) {
    decoder::update(cache, raw, model, nodes, query.duplicates, maxCode,
                    query.fullLength, query.width, query.narrow, 2.,
                    [&](auto pos, auto keep, auto &levels) {
                      visit(raw, pos, keep, levels);
                    });
    decoder::evaluate(cache, model, tiger, 2., 0., 4., .75, .05, .8,
                      [&](auto &ch) { return rank(ch) > 3000; });
    const auto &paths = cache.levels.back().paths;
    bool scoreFirst = false;
    vector<size_t> order;
    for (size_t i = 0; i < paths.size(); ++i) {
      order.push_back(i);
      scoreFirst |= query.duplicates && paths[i].depth > 1;
    }
    auto better = [&](size_t a, size_t b) {
      auto &x = paths[a], &y = paths[b];
      auto sa = cache.scores[a].final, sb = cache.scores[b].final;
      if (!scoreFirst && x.rank != y.rank)
        return x.rank < y.rank;
      if (sa != sb)
        return sa > sb;
      if (x.rank != y.rank)
        return x.rank < y.rank;
      return x.text < y.text;
    };
    sort(order.begin(), order.end(), better);
    if (order.size() > 20)
      order.resize(20);
    if (order.size() > 1) {
      for (size_t i = 0; i < min<size_t>(5, order.size()); i++) {
        auto j = order[i];
        cache.scores[j].final += .1 * inputs->lexical.score(paths[j].text);
      }
      sort(order.begin(), order.end(), better);
    }
    // Preserve dictionary order within direct matches, then merge by menu
    // position.
    vector<size_t> direct, composed;
    for (size_t i = 0; i < order.size(); ++i)
      ((paths[order[i]].mask & 1) ? direct : composed).push_back(i);
    stable_sort(direct.begin(), direct.end(), [&](auto i, auto j) {
      return paths[order[i]].direct < paths[order[j]].direct;
    });
    vector<Candidate> out;
    out.reserve(order.size());
    size_t d = 0, c = 0;
    while (out.size() < order.size()) {
      bool takeDirect = c == composed.size() ||
                        (d < direct.size() && direct[d] < composed[c]);
      size_t j = order[takeDirect ? direct[d++] : composed[c++]];
      auto s = cache.scores[j];
      string preedit;
      if (includePreedit) {
        preedit.assign(raw);
        const auto *item = &paths[j];
        for (size_t pos = raw.size(); pos;) {
          pos = cache.levels[pos].groups[item->group - 1].from;
          if (pos)
            preedit.insert(pos, " ");
          item = &cache.levels[pos].paths[item->parent - 1];
        }
      }
      out.push_back(
          {paths[j].text, s.final, s.confidence, s.early, std::move(preedit)});
    }
    return out;
  }
};
Engine::Engine(const string &root, Scheme scheme, bool full)
    : impl(make_unique<Impl>(root, scheme, full)) {}
Engine::~Engine() = default;
void Engine::reset() { impl->cache = {}; }
#ifdef TIGER_ENGINE_CLAW
void Engine::setPersonal(string_view snapshot) {
  if (snapshot == impl->snapshot)
    return;
  Personal next(snapshot);
  PersonalScope scope(next);
  unordered_map<string, List> additions;
  size_t longest = impl->codes ? impl->codes->longest : 24;
  for (auto &row : next.words) {
    auto code = utf8(row.code);
    auto [it, fresh] = additions.try_emplace(code);
    auto &list = it->second;
    if (fresh)
      if (auto base = impl->lookup(code))
        list = *base;
    for (auto &word : row.candidates) {
      auto text = utf8(word);
      if (!impl->visible(text))
        continue;
      auto match = find_if(list.begin(), list.end(),
                           [&](auto &e) { return e.text == text; });
      double reward = manualReward(row.code, word);
      if (match == list.end())
        list.push_back({text, 1, false, false, false, true, reward});
      else
        match->reward = reward;
    }
    if (list.empty())
      additions.erase(it);
    longest = max(longest, code.size());
  }
  reset();
  impl->maxCode = longest;
  impl->snapshot = snapshot;
  impl->personal = std::move(next);
  impl->additions = std::move(additions);
}
#endif
bool Engine::contains(string_view code) {
  return impl->combined(code) != nullptr;
}
vector<Candidate> Engine::decode(string_view raw, const Query &q,
                                 bool includePreedit) {
  if (raw.empty()) {
    reset();
    return {};
  }
  if (raw.find_first_not_of("abcdefghijklmnopqrstuvwxyz;'0123456789") !=
      string_view::npos)
    throw invalid_argument("invalid code");
  // At most three letters cannot form two legal edges. Direct matches
  // retain dictionary order, so avoid scoring hundreds of homophones.
  if (!impl->tiger && !q.duplicates && raw.size() <= 3 &&
      raw.find_first_not_of("abcdefghijklmnopqrstuvwxyz") ==
          string_view::npos) {
    vector<Candidate> out;
    if (auto entries = impl->lookup(raw)) {
      for (auto &entry : *entries) {
        if (q.strict && entry.abbrev)
          continue;
        out.push_back({entry.text, 0, 0, 0, includePreedit ? string(raw) : string{}});
        if (out.size() >= min<size_t>(20, q.width))
          break;
      }
    }
    return out;
  }
  auto &old = impl->query;
  if (q.overlay != old.overlay || q.shortPositions != old.shortPositions ||
      q.strict != old.strict || q.duplicates != old.duplicates ||
      q.width != old.width || q.fullLength != old.fullLength ||
      q.narrow != old.narrow) {
    reset();
    impl->overlay.clear();
    for (auto &[key, words] : q.overlay)
      for (auto &word : words)
        impl->overlay[key].push_back({word, 1, false, false});
    old = q;
  }
#ifdef TIGER_ENGINE_CLAW
  PersonalScope scope(impl->personal);
#endif
  return impl->decode(raw, includePreedit);
}
} // namespace tiger
