#include "engine.hpp"
#include "core.hpp"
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
  ifstream f(path, ios::binary);
  if (!f)
    throw runtime_error("cannot open " + path.string());
  ostringstream out;
  out << f.rdbuf();
  return out.str();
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
  bool primary, eligible;
};
using List = vector<Entry>;
} // namespace
namespace tiger {
struct Engine::Impl {
  Reader model;
  Lexical lexical;
  decoder::Cache cache;
  vector<beam::Node> nodes;
  unordered_map<string, int> ranks;
  unordered_set<string> common;
  unordered_map<string, List> dict;
  string idx, data, pool;
  size_t maxCode = 1;
  bool tiger;
  Impl(const filesystem::path &root, Scheme scheme)
      : model((root / "models/sentence-fivegram-mobile.bin").c_str()),
        lexical(root / "models/tiger_sentence.lexical.bin"),
        tiger(scheme == Scheme::Tiger) {
    for (auto &ch :
         split(readFile(root / "tiger_sentence.common_characters.txt")))
      common.insert(ch);
    if (tiger) {
      loadTiger(root);
      supplements(root);
    } else {
      idx = readFile(root / "models/pinyin.codes.idx");
      data = readFile(root / "models/pinyin.codes.dat");
      pool = readFile(root / "models/pinyin.codes.pool");
      if (idx.size() < 20 || idx.compare(0, 8, "PCOD0001") ||
          20 + u16(idx, 18) + size_t(u32(idx, 8)) * 32 != idx.size() ||
          size_t(u32(idx, 12)) * 8 != data.size())
        throw runtime_error("invalid PCOD index");
      maxCode = 24;
    }
  }
  bool visible(const string &word) const {
    for (auto &ch : split(word))
      if (han(ch) && !common.count(ch))
        return false;
    return true;
  }
  int rank(const string &ch) const {
    auto it = ranks.find(ch);
    return it == ranks.end() ? 20001 : it->second;
  }
  void loadTiger(const filesystem::path &root) {
    unordered_set<string> white;
    lines(root / "tiger_sentence.char_ranks.txt",
          [&](auto &ch) { ranks.emplace(ch, ranks.size() + 1); });
    lines(root / "tiger_sentence.full_code_whitelist.txt", [&](auto &line) {
      for (auto &ch : split(line))
        white.insert(ch);
    });
    unordered_map<string, vector<string>> exact;
    unordered_map<string, string> optimal, first, any;
    lines(root / "tiger_sentence.codes.txt", [&](auto &line) {
      istringstream in(line);
      string word, code;
      if (!(in >> word >> code))
        throw runtime_error("invalid tiger entry");
      auto &words = exact[code];
      if (find(words.begin(), words.end(), word) != words.end())
        return;
      words.push_back(word);
      if (split(word).size() != 1)
        return;
      auto update = [&](string &old) {
        if (old.empty() || old.size() > code.size())
          old = code;
      };
      update(optimal[word]);
      if (code.size() >= 2) {
        update(any[word]);
        if (words.size() == 1)
          update(first[word]);
      }
    });
    for (auto &[code, words] : exact) {
      int r = 0;
      maxCode = max(maxCode, code.size());
      for (auto &word : words)
        if (visible(word)) {
          ++r;
          bool restricted = rank(word) <= 1500 && !white.count(word);
          bool primary =
              (first.count(word) ? first.at(word) : any[word]) == code;
          if (!restricted || code.size() == 1 || primary)
            dict[code].push_back(
                {word, r, primary, !restricted || optimal[word] == code});
        }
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
    if (tiger)
      return nullptr;
    size_t base = 20 + u16(idx, 18), n = u32(idx, 8), lo = 0, hi = n;
    auto code = [&](size_t i) {
      auto v = string_view(idx).substr(base + i * 32, 24);
      return v.substr(0, v.find('\0'));
    };
    while (lo < hi) {
      auto m = (lo + hi) / 2;
      if (code(m) < key)
        lo = m + 1;
      else
        hi = m;
    }
    if (lo == n || code(lo) != key)
      return nullptr;
    size_t rec = base + lo * 32, off = u32(idx, rec + 24),
           count = u16(idx, rec + 28);
    if (off + count > data.size() / 8)
      throw runtime_error("invalid PCOD record");
    List list;
    for (size_t i = off; i < off + count; ++i) {
      size_t p = i * 8, a = u32(data, p), len = u16(data, p + 4);
      unsigned flags = static_cast<unsigned char>(data[p + 6]);
      if (!len || a + len > pool.size())
        throw runtime_error("invalid PCOD text");
      auto word = pool.substr(a, len);
      if (visible(word))
        list.push_back({word, int(list.size() + 1), bool(flags & 2), true});
    }
    return &dict.emplace(key, std::move(list)).first->second;
  }
  void visit(string_view raw, size_t pos, size_t keep,
             vector<decoder::Level> &levels) {
    for (size_t len = 1; len <= maxCode && pos + len <= raw.size(); ++len) {
      size_t end = pos + len;
      int selected = codes::selector(raw, end);
      if (end <= keep || (raw.size() > 1 && end - pos < 2))
        continue;
      auto list = lookup(raw.substr(pos, len));
      if (!list)
        continue;
      bool whole = !pos && end == raw.size();
      beam::Group group{whole, {}, pos};
      for (auto &e : *list) {
        // Full pinyin permits abbreviation edges at internal positions.
        if (selected ? selected != e.rank : (!whole && e.rank != 1 && len < 3))
          continue;
        auto chars = split(e.text);
        bool single = chars.size() == 1;
        if (!selected && !whole && e.rank != 1 && !single)
          continue;
        group.edges.push_back(
            {e.text, std::move(chars), e.rank, selected ? 0 : .03 * log(e.rank),
             whole && !selected && single && e.eligible ? 5. : 0., 0, int(len),
             single && (e.primary || selected)});
      }
      if (!group.edges.empty())
        levels[end].groups.push_back(std::move(group));
    }
  }
  vector<Candidate> decode(string_view raw) {
    decoder::update(cache, raw, model, nodes, true, maxCode, 24, 200, 48, 2.,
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
      scoreFirst |= paths[i].depth > 1;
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
        cache.scores[j].final += .1 * lexical.score(paths[j].text);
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
    size_t d = 0, c = 0;
    while (out.size() < order.size()) {
      bool takeDirect = c == composed.size() ||
                        (d < direct.size() && direct[d] < composed[c]);
      size_t j = order[takeDirect ? direct[d++] : composed[c++]];
      auto s = cache.scores[j];
      string preedit(raw);
      const auto *item = &paths[j];
      for (size_t pos = raw.size(); pos;) {
        pos = cache.levels[pos].groups[item->group - 1].from;
        if (pos)
          preedit.insert(pos, " ");
        item = &cache.levels[pos].paths[item->parent - 1];
      }
      out.push_back(
          {paths[j].text, s.final, s.confidence, s.early, std::move(preedit)});
    }
    return out;
  }
};
Engine::Engine(const string &root, Scheme scheme)
    : impl(make_unique<Impl>(root, scheme)) {}
Engine::~Engine() = default;
void Engine::reset() { impl->cache = {}; }
vector<Candidate> Engine::decode(string_view raw) {
  if (raw.empty()) {
    reset();
    return {};
  }
  if (raw.find_first_not_of("abcdefghijklmnopqrstuvwxyz;'0123456789") !=
      string_view::npos)
    throw invalid_argument("invalid code");
  return impl->decode(raw);
}
} // namespace tiger
