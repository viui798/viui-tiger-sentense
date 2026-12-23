#pragma once
#include "reader.hpp"
#include <algorithm>
#include <limits>

#include <string>
#include <tuple>

#ifdef EXPANSION
#include <chrono>
#include <cstdio>
namespace beam {
struct Expansion {
  using Clock = std::chrono::steady_clock;
  Clock::time_point start;
  double ms[5]{};
  size_t paths = 0, steps = 0;
  void mark(int i) {
    auto now = Clock::now();
    if (i >= 0)
      ms[i] += std::chrono::duration<double, std::milli>(now - start).count();
    if (i == 0)
      ++paths;
    if (i == 1)
      ++steps;
    start = now;
  }
  ~Expansion() {
    std::fprintf(stderr,
                 "paths %zu steps %zu wall ms copy+text %.2f model %.2f "
                 "scoring %.2f dedup+store %.2f sort %.2f\n",
                 paths, steps, ms[0], ms[1], ms[2], ms[3], ms[4]);
  }
};
inline Expansion timing;
} // namespace beam
#define EXPAND(i) timing.mark(i)
#else
#define EXPAND(i) ((void)0)
#endif

#ifdef BOUNDARY
#include <chrono>
#include <cstdio>
namespace beam {
struct Profile {
  using Clock = std::chrono::steady_clock;
  Clock::time_point start;
  double ms[3]{};
  void mark(int i) {
    auto now = Clock::now();
    if (i >= 0)
      ms[i] += std::chrono::duration<double, std::milli>(now - start).count();
    start = now;
  }
  ~Profile() {
    std::fprintf(stderr,
                 "beam wall ms import %.2f expand/sort %.2f export %.2f\n",
                 ms[0], ms[1], ms[2]);
  }
};
inline Profile profile;
} // namespace beam
#define MARK(i) profile.mark(i)
#else
#define MARK(i) ((void)0)
#endif
#ifdef TIGER_ENGINE_CLAW
#include "claw_personal.hpp"
#endif
namespace beam {
using namespace std;
struct Node {
  unordered_map<string, int> next;
  int failure;
  double reward;
};
struct Candidate {
  string text;
  vector<string> chars;
  int rank;
  double penalty, bonus;
  double code = 0;
  int length = 0;
  bool primary = false, user = false;
  double manual = 0;
};
struct Path {
  string text;
  tiger::Reader::History h;
  unsigned n;
  int group, parent, edge, depth, rank, state, mask;
  double score, mass, supplement, direct, code;
  size_t chars;
  double learned = 0, potential = 0;
};
struct Group {
  bool direct;
  vector<Candidate> edges;
  size_t from = 0;
};
struct Batch {
  vector<Group> groups;
  vector<Path> paths;
  bool frozen = false;
};
inline void merge(Path &a, const Path &b) {
  double m = max(a.mass, b.mass);
  double mass = m + log(exp(a.mass - m) + exp(b.mass - m));
  int mask = a.mask | b.mask;
  double direct = min(a.direct, b.direct);
  if (make_tuple(b.rank, -b.score, b.depth) <
      make_tuple(a.rank, -a.score, a.depth))
    a = b;
  a.mass = mass;
  a.mask = mask;
  a.direct = direct;
}
template<class Learn> inline void expand(tiger::Reader &model, const Path &base, bool direct,
                   const vector<Candidate> &edges, double reward,
                   const vector<Node> &nodes, vector<Path> &paths,
                   unordered_map<string, size_t> &index, Learn learn) {
  int k = 0;
  for (auto &c : edges) {
    EXPAND(-1);
    Path p = base;
    p.supplement = 0;
    p.edge = ++k;
    p.text += c.text;
    EXPAND(0);
    p.mask = direct && !c.user ? 1 : 2;
    p.direct = direct && !c.user ? c.rank : numeric_limits<double>::infinity();
    p.rank = max(base.rank, c.rank);
    for (auto &ch : c.chars) {
      EXPAND(2);
      auto r = model.step(p.h, p.n, ch);
      EXPAND(1);
      p.h = {r.id, p.h[0], p.h[1], p.h[2]};
      p.n = min(4u, p.n + 1);
      p.score += r.score;
      p.score += reward;
      if (nodes.size() > 1) {
        while (p.state != 1 && !nodes.at(p.state).next.count(ch))
          p.state = nodes.at(p.state).failure;
        auto &next = nodes.at(p.state).next;
        auto it = next.find(ch);
        p.state = it == next.end() ? 1 : it->second;
        double extra = nodes.at(p.state).reward;
        p.score += extra;
        p.supplement += extra;
      }
    }
    p.score -= c.penalty;
    p.score += c.bonus;
    p.score += c.manual;
    p.supplement += c.manual;
    learn(p);
    p.mass = base.mass + p.score - base.score - p.supplement - c.bonus;
    // Mass excludes only this edge's supplement. Carry cumulative
    // metadata forward after computing it.
    p.supplement += base.supplement;
    p.code += c.code;
    p.chars += c.chars.size();
    EXPAND(2);
    auto pos = index.emplace(p.text, paths.size());
    if (pos.second)
      paths.push_back(std::move(p));
    else
      merge(paths[pos.first->second], p);
    EXPAND(3);
  }
}
inline size_t selectPaths(vector<Path> &paths, size_t limit, bool scoreFirst) {
  size_t kept = min(limit, paths.size());
  EXPAND(-1);
  partial_sort(paths.begin(), paths.begin() + kept, paths.end(),
               [=](const Path &a, const Path &b) {
                 if (!scoreFirst && a.rank != b.rank)
                   return a.rank < b.rank;
                 if (a.score + a.potential != b.score + b.potential)
                   return a.score + a.potential > b.score + b.potential;
                 return a.rank != b.rank ? a.rank < b.rank : a.text < b.text;
               });
  EXPAND(4);
  return kept;
}
} // namespace beam
namespace codes {
using View = std::string_view;
inline unsigned u16(View v, size_t pos) {
  return (unsigned char)v[pos] | unsigned((unsigned char)v[pos + 1]) << 8;
}
inline unsigned u32(View v, size_t pos) {
  return u16(v, pos) | (u16(v, pos + 2) << 16);
}

inline int selector(View raw, size_t &end) {
  if (end == raw.size())
    return 0;
  if (raw[end] == ';' || raw[end] == '\'')
    return raw[end++] == ';' ? 2 : 3;
  size_t start = end;
  int rank = 0;
  while (end < raw.size() && raw[end] >= '0' && raw[end] <= '9') {
    // Larger than any available rank: consume all digits without overflow.
    rank = std::min(10000000, rank * 10 + raw[end++] - '0');
  }
  return end == start + 1 && rank == 0 ? 10 : rank;
}
} // namespace codes
namespace decoder {
using namespace beam;
struct Level : Batch {
  bool truncated = false;
};
struct Score {
  double final, confidence, early;
};
struct Cache {
  string raw;
  bool duplicate = false;
  vector<Level> levels;
  vector<Score> scores;
  int64_t generation = 0;
};
inline void finish(string_view raw, Level &out, const vector<Level> &levels,
                   tiger::Reader &model, size_t width, bool duplicate,
                   double reward, const vector<Node> &nodes) {
  vector<Path> paths;
  unordered_map<string, size_t> index;
  for (size_t g = 0; g < out.groups.size(); ++g) {
    auto &group = out.groups[g];
    auto &prev = levels[group.from];
    out.truncated |= prev.truncated;
    size_t j = 0;
    for (auto &parent : prev.paths) {
      Path base = parent;
      base.depth++;
      base.group = g + 1;
      base.parent = ++j;
      expand(model, base, group.direct, group.edges, reward, nodes, paths,
             index, [&](Path &path) {
#ifdef TIGER_ENGINE_CLAW
        const auto *data = tiger::activePersonal;
        if (!data || !data->learning) return;
        // Only join complete edges. Overlapping learned spans compete.
        const size_t end = &out - levels.data();
        size_t pos = group.from;
        const Path *start = &parent;
        path.potential = 0;
        for (;;) {
          auto fragment = tiger::utf16(path.text.substr(start->text.size()));
          if (tiger::learningCharacters(fragment)>16) break;
          auto context = tiger::learningContext(tiger::utf16(start->text));
          auto code = tiger::utf16(string(raw.substr(pos,end-pos)));
          auto bonus = data->learning->score(data->mode,code,fragment,context);
          path.learned = max(path.learned,start->learned+bonus);
          path.potential = max(path.potential,data->learning->prefixScore(data->mode,code,fragment,context));
          if (!pos) break;
          pos = levels[pos].groups[start->group-1].from;
          start = &levels[pos].paths[start->parent-1];
        }
        path.score += path.learned-parent.learned;
#endif
      });
    }
  }
  auto kept = selectPaths(paths, width, duplicate);
  out.truncated |= kept < paths.size();
  out.paths.assign(make_move_iterator(paths.begin()),
                   make_move_iterator(paths.begin() + kept));
  out.frozen = true;
}
inline size_t stable(const Cache &cache, string_view raw, bool duplicate,
                     size_t maxCode) {
  auto &old = cache.raw;
  if (old.empty() || duplicate != cache.duplicate)
    return 0;
  if (old == raw)
    return raw.size();
  if (raw.find_first_of(";'0123456789") != string_view::npos ||
      old.find_first_of(";'0123456789") != string::npos) {
    // Keep internal selectors only when the changed suffix is all letters.
    auto shorter = raw.size() < old.size() ? raw : string_view(old);
    auto longer = raw.size() < old.size() ? string_view(old) : raw;
    if (shorter.size() <= maxCode ||
        longer.substr(0, shorter.size()) != shorter || shorter.back() < 'a' ||
        shorter.back() > 'z' ||
        longer.substr(shorter.size())
                .find_first_not_of("abcdefghijklmnopqrstuvwxyz") !=
            string_view::npos)
      return 0;
    return shorter.size();
  }
  size_t k = 0;
  while (k < raw.size() && k < old.size() && raw[k] == old[k])
    ++k;
  // A terminal level can have whole-input-only edges, even on backspace.
  if (k && k <= maxCode && (k == raw.size() || k == old.size()))
    --k;
  return k;
}
template <class Rare>
void evaluate(Cache &cache, tiger::Reader &model, bool isolation, double lambda,
              double factor, double minLength, double cap, double scale,
              double personal, Rare isRare) {
  cache.scores.clear();
  vector<const Candidate *> chain;
  for (const auto &p : cache.levels.back().paths) {
    double pathPenalty = 0, textPenalty = 0;
    if (isolation) {
      chain.clear();
      auto item = &p;
      for (size_t pos = cache.raw.size(); pos;) {
        auto &g = cache.levels[pos].groups[item->group - 1];
        chain.push_back(&g.edges[item->edge - 1]);
        pos = g.from;
        item = &cache.levels[pos].paths[item->parent - 1];
      }
      const string *last = nullptr;
      double weight = 0;
      bool isolated = false;
      for (auto it = chain.rbegin(); it != chain.rend(); ++it) {
        auto &c = **it;
        for (auto &ch : c.chars) {
          bool rare = isRare(ch);
          bool hit = last && (rare || isolated) && model.observed(*last, ch);
          if (isolated && !hit)
            textPenalty += lambda;
          isolated = rare && !hit;
          if (weight > 0 && hit)
            pathPenalty -= lambda * weight;
          weight = isolated ? (c.primary && c.length >= minLength ? factor : 1.)
                            : 0.;
          if (weight > 0)
            pathPenalty += lambda * weight;
          last = &ch;
        }
      }
      if (isolated)
        textPenalty += lambda;
    }
    auto eos = model.step(p.h, p.n, "\3").score;
    auto conf = p.mass + (eos - textPenalty);
    cache.scores.push_back(
        {p.score + (eos - pathPenalty + p.code), conf,
         conf + min(personal, min(cap, max(0., p.supplement) * scale))});
  }
}
template <class Visit>
size_t update(Cache &cache, string_view raw, tiger::Reader &model,
              const vector<Node> &nodes, bool dup, size_t maxCode, size_t full,
              size_t width, size_t narrow, double reward, Visit visit) {
  size_t keep = stable(cache, raw, dup, maxCode);
  ++cache.generation;
  cache.raw.clear();
  cache.duplicate = dup;
  auto &levels = cache.levels;
  levels.resize(keep ? keep + 1 : 0);
  levels.resize(raw.size() + 1);
  if (!keep) {
    Path seed{};
    seed.h[0] = model.bos_id();
    seed.n = 1;
    seed.state = 1;
    seed.rank = 1;
    levels[0].paths.push_back(seed);
  }
  size_t start = keep + 1 > maxCode ? keep + 1 - maxCode : 0;
  for (size_t pos = start; pos <= raw.size(); ++pos) {
    if (pos > keep)
      finish(raw, levels[pos], levels, model, pos > full ? narrow : width, dup,
             reward, nodes);
    if (pos == raw.size() || levels[pos].paths.empty())
      continue;
    visit(pos, keep, levels);
  }
  cache.raw.assign(raw);
  return keep;
}
} // namespace decoder
