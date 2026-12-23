#pragma once
#include <chrono>
#include <cstdio>
#include <rime/filter.h>
#include <rime/processor.h>
#include <rime/segmentor.h>
#include <rime/translation.h>
#include <rime/translator.h>

// Diagnostic build path only. Subtract nested spans, including recomposition
// synchronously triggered by a processor calling PushInput.
namespace timing {
using namespace rime;
using Clock = std::chrono::steady_clock;
struct Metric {
  double ms = 0;
  int calls = 0;
};
inline thread_local map<string, Metric> totals;
inline thread_local bool active = false;
struct Span {
  inline static thread_local Span *current = nullptr;
  Span *parent = current;
  string name;
  double children = 0;
  Clock::time_point start = Clock::now();
  explicit Span(string key) : name(std::move(key)) { current = this; }
  ~Span() {
    current = parent;
    if (!active)
      return;
    double ms =
        std::chrono::duration<double, std::milli>(Clock::now() - start).count();
    if (parent)
      parent->children += ms;
    auto &v = totals[name];
    v.ms += ms - children;
    v.calls++;
  }
};
template <class T> the<T> make(Ticket t) {
  t.klass.erase(0, 6);
  auto factory = T::Require(t.klass);
  if (!factory)
    throw std::runtime_error("missing " + t.klass);
  return the<T>(factory->Create(t));
}
struct P : Processor {
  the<Processor> p;
  explicit P(const Ticket &t) : Processor(t), p(make<Processor>(t)) {}
  ProcessResult ProcessKeyEvent(const KeyEvent &k) override {
    Span s(name_space_);
    return p->ProcessKeyEvent(k);
  }
};
struct S : Segmentor {
  the<Segmentor> p;
  explicit S(const Ticket &t) : Segmentor(t), p(make<Segmentor>(t)) {}
  bool Proceed(Segmentation *v) override {
    Span s("segment");
    return p->Proceed(v);
  }
};
struct Stream : Translation {
  an<Translation> p;
  string label;
  Stream(an<Translation> v, string key)
      : p(std::move(v)), label(std::move(key)) {
    set_exhausted(p->exhausted());
  }
  ~Stream() {
    Span s(label + ".release");
    p.reset();
  }
  bool Next() override {
    Span s(label + ".next");
    bool ok = p->Next();
    set_exhausted(p->exhausted());
    return ok;
  }
  an<Candidate> Peek() override {
    Span s(label + ".peek");
    return p->Peek();
  }
  int Compare(an<Translation> other, const CandidateList &cs) override {
    return p->Compare(other, cs);
  }
};
struct T : Translator {
  the<Translator> p;
  string label;
  explicit T(const Ticket &t)
      : Translator(t), p(make<Translator>(t)), label(t.klass.substr(6)) {}
  an<Translation> Query(const string &input, const Segment &seg) override {
    Span s(label);
    auto v = p->Query(input, seg);
    return v ? std::make_shared<Stream>(v, label) : nullptr;
  }
};
struct F : Filter {
  the<Filter> p;
  explicit F(const Ticket &t) : Filter(t), p(make<Filter>(t)) {}
  bool AppliesToSegment(Segment *seg) override {
    Span s(name_space_);
    return p->AppliesToSegment(seg);
  }
  an<Translation> Apply(an<Translation> t, CandidateList *c) override {
    Span s(name_space_);
    auto v = p->Apply(t, c);
    return v && v != t ? std::make_shared<Stream>(v, name_space_) : v;
  }
};
inline void install() {
  auto &r = Registry::instance();
  r.Register("timed_tiger_dispatch", new Component<T>);
  r.Register("timed_tiger_native_processor", new Component<P>);
  r.Register("timed_lua_processor", new Component<P>);
  r.Register("timed_lua_segmentor", new Component<S>);
  r.Register("timed_lua_translator", new Component<T>);
  r.Register("timed_tiger_native_translator", new Component<T>);
  r.Register("timed_lua_filter", new Component<F>);
}
} // namespace timing
extern "C" void tiger_timer(int action) {
  timing::active = action == 1;
  if (action == 2)
    for (auto &[key, v] : timing::totals)
      std::fprintf(stderr, "span %s %d %.5f\n", key.c_str(), v.calls, v.ms);
}
