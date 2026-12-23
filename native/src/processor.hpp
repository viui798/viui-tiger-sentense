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
              bool correction = false, bool allowFull = false,
              bool ignoreDelegate = false) {
  if (ctx->get_option("tiger_sentence_early_commit") &&
      (!session || ctx->get_option("tiger_sentence_early_commit_to_preedit")))
    return false;
  // 繁体态下提前上屏需要经过 OpenCC（Lua 侧 early_opencc_state 处理），
  // 原生直接 CommitText 会绕过 simplifier 滤镜，故仅在简体态启用原生提前上屏。
  if (session && ctx->get_option("tiger_sentence_early_commit") &&
      (ctx->get_option("s2t") || ctx->get_option("s2hk") ||
       ctx->get_option("s2tw")))
    return false;
  if (!ctx->get_option("tiger_native") || ctx->get_option("ascii_mode"))
    return false;
  if (!allowFull && ctx->get_option("tiger_sentence_characters_full"))
    return false;
  if (!correction)
    for (auto key :
         {"tiger_sentence_key_correction", "tiger_sentence_correction_weak",
          "tiger_sentence_correction_medium",
          "tiger_sentence_correction_strong"})
      if (ctx->get_option(key))
        return false;
  if (!ignoreDelegate && !ctx->get_property("_tiger_delegate").empty())
    return false;
  for (auto key :
       {"tiger_sentence_locks", "tiger_sentence_buffered_text",
        "tiger_sentence_committed_raw", "tiger_sentence_committed_text",
        "_tiger_personal"})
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
// "s" (or "ss"...) followed by digits (with at most one decimal point) is
// shared with the Lua digit-spelling translator (一 / 壹 / 壹元整 ...).
// Strictly require at least one digit after leading 's' and at most one '.',
// so "s." and "s3.14." are NOT swallowed and still commit with "。".
bool digit_prefix(const std::string &s) {
  return !s.empty() && s.find_first_not_of('s') == std::string::npos;
}
bool digit_spelling(const std::string &s) {
  auto i = s.find_first_not_of('s');
  if (i == 0 || i == std::string::npos || s[i] < '0' || s[i] > '9')
    return false;
  bool seenDot = false;
  for (size_t j = i + 1; j < s.size(); ++j) {
    if (s[j] == '.') {
      if (seenDot)
        return false;
      seenDot = true;
    } else if (s[j] < '0' || s[j] > '9') {
      return false;
    }
  }
  return true;
}
bool digit_dot_allowed(const std::string &s) {
  auto i = s.find_first_not_of('s');
  return i > 0 && i != std::string::npos &&
         s.find_first_not_of("0123456789", i) == std::string::npos;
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
    int k = event.keycode();
    if (!event.modifier() && c->caret_pos() == raw.size()) {
      if (k >= '0' && k <= '9' && (digit_prefix(raw) || digit_spelling(raw))) {
        if (raw.size() >= 128)
          return kAccepted;
        return c->PushInput(char(k)) ? kAccepted : delegate();
      }
      if (k == '.' && digit_dot_allowed(raw)) {
        if (raw.size() >= 128)
          return kAccepted;
        return c->PushInput('.') ? kAccepted : delegate();
      }
      if (k == 0xff08 && digit_spelling(raw))
        return c->PopInput(1) ? kAccepted : delegate();
    }
    if (event.modifier() ||
        (!raw.empty() && (!code(raw) || digit_spelling(raw) ||
                          raw != c->get_property(marker) ||
                          c->caret_pos() != raw.size())))
      return delegate();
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
