#include "Grapheme.h"
#include "MappedSentenceSupplement.h"
#include "SentenceCharacterRanks.h"
#include "SentenceFivegram.h"
#include "SentenceLexicalPrior.h"
#include "SentenceSession.h"
#include "Text.h"
#include "claw_personal.hpp"
#include "file_stamp.hpp"
#include "processor.hpp"
#include "register.hpp"
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <map>
#include <memory>
#include <rime/component.h>
#include <rime/module.h>
#include <rime/registry.h>
#include <rime/segmentation.h>
#include <rime/translation.h>
#include <rime_api.h>
#include <string>
#include <string_view>

namespace {
using namespace tiger;

SentenceLexicon::Characters chars(const std::filesystem::path &p) {
  std::ifstream f(p);
  SentenceLexicon::Characters out;
  for (std::string line; std::getline(f, line);) {
    if (line.empty() || line.front() == '#')
      continue;
    auto text = utf16(line);
    for (auto &c : wordTextElements(text))
      out.insert(c);
  }
  if (out.empty())
    throw std::runtime_error(p.string());
  return out;
}

int correctionLevel(rime::Context *c) {
  int count = 0, level = 0, i = 0;
  for (auto key :
       {"tiger_sentence_correction_off", "tiger_sentence_correction_weak",
        "tiger_sentence_correction_medium",
        "tiger_sentence_correction_strong"}) {
    if (c->get_option(key)) {
      ++count;
      level = i;
    }
    ++i;
  }
  return count == 1 ? level
                    : (c->get_option("tiger_sentence_key_correction") ? 2 : 0);
}

std::filesystem::path userDataDir() {
  char root[4096] = {};
  rime_get_api()->get_user_data_dir_s(root, sizeof root);
  const std::string_view path(root);
  return std::filesystem::path(std::u8string(path.begin(), path.end()));
}

bool hasFullDictionary() {
  std::error_code error;
  return std::filesystem::is_regular_file(userDataDir() / "claw-full.tcd", error);
}

bool supported(rime::Context *c, bool ignoreDelegate = false) {
  bool allowFull = !c->get_option("tiger_sentence_characters_full") ||
                   hasFullDictionary();
  return eligible(c, true, true, allowFull, ignoreDelegate);
}

// Keep one active base charset on this thread. Never put personal words,
// learning, candidate paths or a decoder into this cache. SentenceDecoder
// creates a private querySession() from the root model on construction.
struct BaseResources {
  std::shared_ptr<const SentenceLexicon> lexicon;
  std::shared_ptr<const SentenceFivegram> model;
  std::shared_ptr<const Dictionary> extra;
  std::shared_ptr<const MappedSentenceSupplement> supplement;
  std::shared_ptr<const SentenceLexicalPrior> prior;
  SentenceLexicon::Characters commonChars, whitelistChars;
  std::filesystem::path root;
  FileStamp commonStamp{}, whitelistStamp{}, priorStamp{};

  void refresh(const std::filesystem::path &dir, bool full) {
    if (root != dir) {
      *this = {};
      root = dir;
    }
    auto dict = Dictionary::Open(dir / (full ? "claw-full.tcd" : "claw.tcd"));
    auto common = dir / "tiger_sentence.common_characters.txt";
    auto whitelist = dir / "tiger_sentence.full_code_whitelist.txt";
    auto currentCommon = full ? FileStamp{} : fileStamp(common);
    auto currentWhitelist = fileStamp(whitelist);
    if (!lexicon || lexicon->dictionary() != dict ||
        currentCommon != commonStamp || currentWhitelist != whitelistStamp) {
      whitelistChars = chars(whitelist);
      commonChars = full ? SentenceLexicon::Characters{} : chars(common);
      lexicon = std::make_shared<SentenceLexicon>(
          dict, sentenceTopCharacters(1500), whitelistChars, commonChars);
      commonStamp = currentCommon;
      whitelistStamp = currentWhitelist;
    }
    model = SentenceFivegram::Open(dir / "models/sentence-fivegram-mobile.bin");
    auto graph = Dictionary::Open(dir / "claw-extra.tcd");
    if (extra != graph) {
      supplement = std::make_shared<MappedSentenceSupplement>(graph);
      extra = std::move(graph);
    }
    auto path = dir / "models/tiger_sentence.lexical.bin";
    std::error_code error;
    if (!std::filesystem::is_regular_file(path, error)) {
      prior.reset(); // Optional, as in SentenceLexicalPrior::Open.
    } else {
      auto stamp = fileStamp(path);
      if (!prior || priorStamp != stamp) {
        prior = SentenceLexicalPrior::Open(path);
        priorStamp = stamp;
      }
    }
  }
};

#if defined(__APPLE__)
thread_local BaseResources sharedBase;
#endif

struct DecoderResources {
#if !defined(__APPLE__)
  // Only the macOS build keys the upstream weak caches by file generation.
  BaseResources sharedBase;
#endif
  std::shared_ptr<const SentenceLexicon> base, lexicon;

  const BaseResources &refresh(const std::filesystem::path &dir, bool full,
                               const Personal &data, bool sameWords) {
    sharedBase.refresh(dir, full);
    if (base != sharedBase.lexicon || !sameWords) {
      auto target = sharedBase.lexicon;
      // 用户主动写入 custom_phrase.txt 的自造单字（如生僻字/繁体字）不受常用字集过滤。
      if (!full && !sharedBase.commonChars.empty() && !data.words.empty()) {
        SentenceLexicon::Characters extraChars;
        for (const auto &entry : data.words) {
          for (const auto &text : entry.candidates) {
            if (wordTextElements(text).size() == 1 &&
                !sharedBase.commonChars.count(text))
              extraChars.insert(text);
          }
        }
        if (!extraChars.empty()) {
          auto extended = sharedBase.commonChars;
          extended.merge(extraChars);
          target = std::make_shared<SentenceLexicon>(
              sharedBase.lexicon->dictionary(), sentenceTopCharacters(1500),
              sharedBase.whitelistChars, std::move(extended));
        }
      }
      lexicon = SentenceLexicon::withAddedWords(target, data.words);
      base = sharedBase.lexicon;
    }
    return sharedBase;
  }
};

auto loadDecoder(DecoderResources &resources, const Personal &data, int level,
                 bool fullCharset, bool sameWords) {
  auto dir = userDataDir();
  const auto &base = resources.refresh(dir, fullCharset, data, sameWords);
  SentenceDecoderOptions opts;
  opts.keyCorrection = level;
  opts.beamWidth = 200;
  opts.emittedCharacterReward = 2;
  opts.wholeInputSingleCharacterReward = 5;
  opts.lexicalPriorWeight = .1;
  opts.canonicalIsolationFactor = 0;
  opts.preserveTruncatedEarlyCommitEvidence = true;
  auto decoder = std::make_unique<SentenceDecoder>(
      resources.lexicon, base.model, opts, base.supplement, base.prior);
  decoder->setLearning(data.learning, data.mode);
  return decoder;
}

class ClawProcessor;
thread_local std::map<rime::Context *, ClawProcessor *> sessions;

class ClawProcessor final : public TigerProcessor {
  SentenceSession state;
  DecoderResources resources;
  std::unique_ptr<SentenceDecoder> decoder;
  Personal personal;
  int level = 0;
  bool automatic = false;
  bool fullCharset = false;
  std::string revision;
  bool failed = false;
  int remaining = -1;

  int deletionCount() {
    const bool code = c->get_option("tiger_sentence_backspace_code");
    const bool whole = c->get_option("tiger_sentence_backspace_character");
    const bool hybrid = c->get_option("tiger_sentence_backspace_code_then_character");
    const int span = state.lastUnitRawLength();
    if (code + whole + hybrid != 1 || !hybrid) {
      remaining = -1;
      return code && !whole && !hybrid ? 1 : span;
    }
    // Freeze the first unit even when the shortened input resegments.
    // The ASCII processor and option switch clear this shared token.
    if (remaining < 0 || c->get_property("tiger_sentence_backspace_run") != "1") {
      remaining = span;
      c->set_property("tiger_sentence_backspace_run", "1");
    }
    if (!remaining) return span;
    --remaining;
    return 1;
  }
  rime::Context *c;
  rime::connection confirmation;

  void publish(SentenceSession &session) {
    std::string rows;
    for (auto &e : session.takeLearning())
      rows += utf8(e.mode) + "\t" + utf8(e.code) + "\t" + utf8(e.text) +
              "\t" + utf8(e.context) + "\t" + std::to_string(e.levels) + "\n";
    if (!rows.empty()) {
      c->set_property("_claw_feedback", rows);
      c->set_property("_claw_feedback", "");
    }
  }

  void ensureDecoder(int currentLevel, bool full, bool checkRevision) {
    if (!decoder || level != currentLevel || full != fullCharset ||
        (checkRevision && revision != c->get_property("_claw_revision"))) {
      Personal next(c->get_property("_claw_data"));
      const bool sameWords = next.sameWords(personal);
      if (decoder && level == currentLevel && fullCharset == full && sameWords) {
        // setLearning 会使旧解码缓存失效，保留词典与模型映射。
        decoder->setLearning(next.learning, next.mode);
        // 个人词升降权在解码时计算，独立变化时也要清除旧排序。
        if (next.promoted != personal.promoted || next.reward != personal.reward)
          decoder->resetDecodeCache();
      } else {
        decoder = loadDecoder(resources, next, currentLevel, full, sameWords);
      }
      personal = std::move(next);
      level = currentLevel;
      fullCharset = full;
      revision = c->get_property("_claw_revision");
    }
  }

public:
  const SentenceSession &sessionState() const { return state; }

  // s+数字由原生提供虎码候选（如 s1→说），保留 Lua number 翻译器补全大写数字，
  // 避免委托到 Lua 整句时把 9 MB Lua 码表载入堆内存。
  std::optional<SentenceDecodeResult> decodeDigitSpelling(const std::string &input) {
    if (failed || !supported(c, true))
      return std::nullopt;
    if (!code(input))
      return SentenceDecodeResult{};
    try {
      ensureDecoder(correctionLevel(c),
                    c->get_option("tiger_sentence_characters_full"), false);
      PersonalScope scope(personal);
      return decoder->decode(utf16(input), 20, false, u"", nullptr, {}, 0);
    } catch (const std::exception &ex) {
      failed = true;
      std::fprintf(stderr, "claw disabled: %s\n", ex.what());
      return std::nullopt;
    }
  }

  explicit ClawProcessor(const rime::Ticket &t)
      : TigerProcessor(t), c(engine_->context()) {
    c->set_property("_claw_enabled", "1");
    sessions[c] = this;
    confirmation = c->commit_notifier().connect(-90, [this](rime::Context *ctx) {
      if (!state.current() || ctx->input().empty() ||
          ctx->get_property(marker) != ctx->input() ||
          ctx->get_property("_claw_feedback_ready") != "1") return;
      auto actual = ctx->GetCommitText();
      for (size_t i = 0; i < state.result().candidates.size(); ++i) {
        if (actual != utf8(state.candidateText(i))) continue;
        auto copy = state;
        copy.commitCandidate(i);
        publish(copy);
        break;
      }
    });
  }
  ~ClawProcessor() {
    confirmation.disconnect();
    auto it = sessions.find(c);
    if (it != sessions.end() && it->second == this)
      sessions.erase(it);
  }
  rime::ProcessResult ProcessKeyEvent(const rime::KeyEvent &e) override {
    using namespace rime;
    if (e.release())
      return kNoop;
    auto raw = c->input();
    if (raw.empty() || e.keycode() != 0xff08 || e.modifier())
      remaining = -1;
    if (raw.empty()) {
      state.clear();
      c->set_property("_tiger_delegate", "");
      c->set_property(marker, "");
    }
    auto delegate = [&]() {
      if (!raw.empty() && c->get_property(marker) == raw &&
          !state.committedText().empty() && raw == utf8(state.liveRaw())) {
        auto prefix =
            state.raw().substr(0, state.raw().size() - state.liveRaw().size());
        c->set_property("tiger_sentence_committed",
                        utf8(prefix) + "\t" + utf8(state.committedText()));
      }
      c->set_property(marker, "");
      if (!raw.empty())
        c->set_property("_tiger_delegate", "lua");
      return kNoop;
    };
    auto currentLevel = correctionLevel(c);
    bool early = c->get_option("tiger_sentence_early_commit");
    bool full = c->get_option("tiger_sentence_characters_full");
    if (!raw.empty() && c->get_property(marker) == raw &&
        (level != currentLevel || early != automatic || full != fullCharset)) {
      delegate();
      c->RefreshNonConfirmedComposition();
      return kNoop;
    }
    int k = e.keycode();
    if (!failed && supported(c, true) && !e.modifier() &&
        c->caret_pos() == raw.size() && state.committedText().empty()) {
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
    if (failed || !supported(c) || e.modifier() || digit_spelling(raw) ||
        raw != utf8(state.liveRaw()) || c->caret_pos() != raw.size())
      return delegate();
    bool letter = k >= 'a' && k <= 'z';
    bool rank = !raw.empty() && raw.front() != 's' &&
                (k == ';' || k == 39 || (k >= '0' && k <= '9'));
    bool back = k == 0xff08 && !raw.empty();
    // With the default Lua policy, cycling back to item zero cancels the
    // selection. Arm a prefix lock only when confirming a non-first item.
    if ((letter || k == ' ') && state.selectedIndex() != 0)
      state.moveSelection(0, 10, true);
    if (k == ' ' && c->HasMenu() && !c->composition().empty() &&
        (!c->composition().back().selected_index || state.tabSelectionPending()))
      return c->ConfirmCurrentSelection() ? kAccepted : delegate();
    if (k == 0xff09 && !raw.empty()) {
      // Claw cycles up to ten candidates. Keep longer menus on Rime's
      // full-menu navigation path, including its first-choice option.
      if (c->get_property("_claw_feedback_ready") == "1" &&
          c->get_property(marker) == raw && state.current() && c->HasMenu() &&
          !state.result().candidates.empty() && state.result().candidates.size() <= 10) {
        auto next = state;
        next.moveSelection(1, 10);
        // Highlight returns false when a one-item menu wraps back to itself.
        if (c->Highlight(next.selectedIndex()) ||
            (state.result().candidates.size() == 1 &&
             !c->composition().empty() && !c->composition().back().selected_index)) {
          state = std::move(next);
          return kAccepted;
        }
      }
      delegate();
      c->RefreshNonConfirmedComposition();
      return kNoop;
    }
    if (!letter && !rank && !back)
      return delegate();
    try {
      automatic = early;
      ensureDecoder(currentLevel, full, raw.empty());
      PersonalScope scope(personal);
      SentencePathQueries q{
          [&](auto... a) { return decoder->hasCompleteCandidate(a...); },
          [&](auto s) { return decoder->isProperCodePrefix(s); },
          [&](auto... a) { return decoder->competingBoundaryEnd(a...); }};

      std::optional<std::u16string> commit;
      if (back)
        state.backspace(deletionCount());
      else if (raw.empty())
        state.start(std::u16string(1, k), 1);
      else if (raw.size() >= 128)
        return kAccepted;
      else if (level && !state.tabSelectionPending())
        // An exact-code dead end can still become a corrected sentence.
        state.append(k);
      else
        commit = state.appendAutomatic(k, early, 0, q);
      if (auto t = state.request())
        state.apply(*t, decoder->decode(t->raw, 20, early, t->requiredPrefix,
                                        t->lockedPrefix, {}, t->committedRaw));
      // Like Lua, evaluate stable prefixes after appending a rank selector
      // as well as a letter. A backspace must never trigger a new commit.
      if (early && !commit && (letter || rank) && state.current()) {
        const auto &result = state.result();
        const auto &evidence = result.earlyCommitEvidence;
        if (level && ((!result.candidates.empty() &&
                       (result.candidates.front().source & SentenceSourceCorrected)) ||
                      (evidence.confidenceTruncated && evidence.prefixes.empty())))
          state.resetAutomaticState();
        else
          commit = state.tryAutoCommit(true, 0, q);
      }
      if (commit) {
        engine_->CommitText(utf8(*commit));
        publish(state);
      }
      if (state.liveRaw().empty())
        c->Clear();
      else
        c->set_input(utf8(state.liveRaw()));
      return kAccepted;
    } catch (const std::exception &ex) {
      failed = true;
      std::fprintf(stderr, "claw disabled: %s\n", ex.what());
      return delegate();
    }
  }
};

// Rime switches candidates without querying the translator again. Keep the
// boundaries of each path, showing only the keys after any committed prefix.
std::string candidatePreedit(const SentenceCandidate &candidate,
                             const std::string &input, size_t committed) {
  std::string preedit;
  size_t pos = 0;
  for (auto ch : candidate.segmentedCode) {
    if (ch == u' ') {
      if (pos && pos < input.size())
        preedit += ' ';
    } else if (committed) {
      --committed;
    } else if (pos < input.size()) {
      preedit += input[pos++];
    }
  }
  return pos == input.size() ? preedit : input;
}

class ClawTranslator final : public rime::Translator {
public:
  using Translator::Translator;
  rime::an<rime::Translation> Query(const std::string &input,
                                    const rime::Segment &seg) override {
    auto c = engine_->context();
    c->set_property(marker, "");
    c->set_property("_tiger_native_sentence_done", "");
    auto i = sessions.find(c);
    if (i == sessions.end() || seg.start || !seg.HasTag("abc") ||
        input != c->input())
      return nullptr;
    if (digit_spelling(input)) {
      if (!supported(c, true))
        return nullptr;
      auto decoded = i->second->decodeDigitSpelling(input);
      if (!decoded)
        return nullptr;
      c->set_property("_tiger_native_sentence_done", input);
      if (decoded->candidates.empty())
        return nullptr;
      auto results = std::make_shared<rime::FifoTranslation>();
      for (const auto &candidate : decoded->candidates) {
        auto text = utf8(candidate.text);
        std::string comment;
        if (candidate.source & SentenceSourceCorrected) {
          if (!engine_->schema()->config()->GetString(
                  "tiger_sentence/correction_mark", &comment))
            comment = "✨";
        }
        if (!text.empty())
          results->Append(std::make_shared<rime::SimpleCandidate>(
              "sentence", seg.start, seg.end, text, comment,
              candidatePreedit(candidate, input, 0)));
      }
      return results;
    }
    if (!supported(c))
      return nullptr;
    const auto &s = i->second->sessionState();
    if (input != utf8(s.liveRaw()) || !code(input))
      return nullptr;
    auto results = std::make_shared<rime::FifoTranslation>();
    const auto committed = s.raw().size() - input.size();
    for (size_t n = 0; n < s.result().candidates.size(); ++n) {
      const auto &candidate = s.result().candidates[n];
      auto text = utf8(s.candidateText(n));
      std::string comment;
      if (candidate.source & SentenceSourceCorrected) {
        if (!engine_->schema()->config()->GetString(
                "tiger_sentence/correction_mark", &comment))
          comment = "✨";
      }
      if (!text.empty())
        results->Append(std::make_shared<rime::SimpleCandidate>(
            "sentence", seg.start, seg.end, text, comment,
            candidatePreedit(candidate, input, committed)));
    }
    c->set_property(marker, input);
    return results;
  }
};
} // namespace

namespace tiger_native {
void register_components() {
#if defined(__APPLE__)
  sharedBase = {};
#endif
  auto &r = rime::Registry::instance();
  r.Register("tiger_native_processor", new rime::Component<ClawProcessor>);
  r.Register("tiger_dispatch", new rime::Component<Dispatch>);
  r.Register("tiger_native_translator", new rime::Component<ClawTranslator>);
}
} // namespace tiger_native

static void rime_tiger_native_initialize() {
  tiger_native::register_components();
}
static void rime_tiger_native_finalize() {
#if defined(__APPLE__)
  sharedBase = {};
#endif
}
RIME_REGISTER_MODULE(tiger_native)
