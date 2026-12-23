#pragma once
#include <rime/candidate.h>
#include <rime/context.h>
#include <rime/engine.h>
#include <rime/key_event.h>
#include <rime/processor.h>
#include <rime/schema.h>
#include <rime/translator.h>

namespace {
constexpr auto marker = "_tiger_native_raw";
bool eligible(rime::Context *ctx, bool session = false,
              bool correction = false) {
  if (ctx->get_option("tiger_sentence_early_commit") &&
      (!session || ctx->get_option("tiger_sentence_early_commit_to_preedit")))
    return false;
  if (!ctx->get_option("tiger_native") || ctx->get_option("ascii_mode"))
    return false;
  if (ctx->get_option("tiger_sentence_characters_full"))
    return false;
  if (!correction)
    for (auto key :
         {"tiger_sentence_key_correction", "tiger_sentence_correction_weak",
          "tiger_sentence_correction_medium",
          "tiger_sentence_correction_strong"})
      if (ctx->get_option(key))
        return false;
  for (auto key :
       {"tiger_sentence_locks", "tiger_sentence_buffered_text",
        "tiger_sentence_committed_raw", "tiger_sentence_committed_text",
        "_tiger_delegate", "_tiger_personal"})
    if (!ctx->get_property(key).empty())
      return false;
  auto committed = ctx->get_property("tiger_sentence_committed");
  return committed.empty() || committed == "\t";
}
bool code(const std::string &s) {
  return !s.empty() && s[0] >= 'a' && s[0] <= 'z' &&
         s.find_first_not_of("abcdefghijklmnopqrstuvwxyz;'0123456789") ==
             std::string::npos;
}
// Preserve the original lua_translator prescription on hosts without this
// module. With it, the adapter avoids creating an empty Lua coroutine.
class Dispatch final : public rime::Translator {
  std::unique_ptr<rime::Translator> lua;

public:
  explicit Dispatch(const rime::Ticket &t) : Translator(t) {
    auto ticket = t;
    ticket.klass = "lua_translator";
    lua.reset(Require(ticket.klass)->Create(ticket));
  }
  rime::an<rime::Translation> Query(const std::string &raw,
                                    const rime::Segment &seg) override {
    if (!raw.empty() && engine_->context()->get_property(marker) == raw)
      return nullptr;
    return lua->Query(raw, seg);
  }
};
class TigerProcessor : public rime::Processor {
public:
  explicit TigerProcessor(const rime::Ticket &t) : Processor(t) {
    if (!rime::Translator::Require("lua_translator"))
      return;
    auto list = t.schema->config()->GetList("engine/translators");
    if (!list)
      return;
    for (size_t i = 0; i < list->size(); ++i) {
      auto v = rime::As<rime::ConfigValue>(list->GetAt(i));
      if (v && v->str() == "lua_translator@tiger_sentence_dispatch")
        v->SetString("tiger_dispatch@tiger_sentence_dispatch");
      else if (v && v->str() == "timed_lua_translator@tiger_sentence_dispatch")
        v->SetString("timed_tiger_dispatch@tiger_sentence_dispatch");
    }
  }
  rime::ProcessResult ProcessKeyEvent(const rime::KeyEvent &event) override {
    using namespace rime;
    auto c = engine_->context();
    if (event.release())
      return kNoop;
    const auto &raw = c->input();
    if (raw.empty()) {
      if (!c->get_property("_tiger_delegate").empty())
        c->set_property("_tiger_delegate", "");
      if (!c->get_property(marker).empty())
        c->set_property(marker, "");
    }
    if (!eligible(c))
      return kNoop;
    auto delegate = [&]() {
      if (!raw.empty())
        c->set_property("_tiger_delegate", "lua");
      return kNoop;
    };
    if (event.modifier() ||
        (!raw.empty() && (!code(raw) || raw != c->get_property(marker) ||
                          c->caret_pos() != raw.size())))
      return delegate();
    int k = event.keycode();
    bool letter = k >= 'a' && k <= 'z';
    bool rank = !raw.empty() && (k == ';' || k == 39 || (k >= '0' && k <= '9'));
    if (letter || rank) {
      if (raw.size() >= 128)
        return kAccepted;
      if (rank && raw[0] == 's')
        return delegate();
      return c->PushInput(char(k)) ? kAccepted : kNoop;
    }
    if (k == ' ' && !raw.empty() && c->HasMenu() && !c->composition().empty() &&
        c->composition().back().selected_index == 0) {
      return c->ConfirmCurrentSelection() ? kAccepted : delegate();
    }
    if (k == 0xff08 && !raw.empty() &&
        !c->get_option("tiger_sentence_backspace_code_then_character")) {
      size_t count = 1;
      auto selected = c->GetSelectedCandidate();
      if (selected && !c->get_option("tiger_sentence_backspace_code")) {
        auto pre = selected->preedit();
        auto split = pre.rfind(' ');
        auto tail = pre.substr(split == std::string::npos ? 0 : split + 1);
        if (tail.empty() || tail.size() > raw.size() ||
            raw.compare(raw.size() - tail.size(), tail.size(), tail))
          return delegate();
        count = tail.size();
      }
      if (count == raw.size())
        c->Clear();
      else if (!c->PopInput(count))
        return delegate();
      return kAccepted;
    }
    return delegate();
  }
};
} // namespace
