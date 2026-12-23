#include "Grapheme.h"
#include "MappedSentenceSupplement.h"
#include "SentenceCharacterRanks.h"
#include "SentenceFivegram.h"
#include "SentenceLexicalPrior.h"
#include "SentenceSession.h"
#include "Text.h"
#include "claw_personal.hpp"
#include "processor.hpp"
#include <filesystem>
#include <fstream>
#include <map>
#include <rime/segmentation.h>
#include <rime/translation.h>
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
bool supported(rime::Context *c) {
  return eligible(c, true, !c->get_option("tiger_sentence_early_commit"));
}
auto loadDecoder(const Personal &data, int level) {
  char root[4096] = {};
  rime_get_api()->get_user_data_dir_s(root, sizeof root);
  const std::string_view path(root);
  const std::filesystem::path dir(std::u8string(path.begin(), path.end()));
  auto lex = std::make_shared<SentenceLexicon>(
      Dictionary::Open(dir / "claw.tcd"), sentenceTopCharacters(1500),
      chars(dir / "tiger_sentence.full_code_whitelist.txt"),
      chars(dir / "tiger_sentence.common_characters.txt"));
  auto model =
      SentenceFivegram::Open(dir / "models/sentence-fivegram-mobile.bin");
  SentenceDecoderOptions opts;
  opts.keyCorrection = level;
  opts.beamWidth = 200;
  opts.emittedCharacterReward = 2;
  opts.wholeInputSingleCharacterReward = 5;
  opts.lexicalPriorWeight = .1;
  opts.canonicalIsolationFactor = 0;
  opts.preserveTruncatedEarlyCommitEvidence = true;
  auto decoder = std::make_unique<SentenceDecoder>(
      SentenceLexicon::withAddedWords(lex, data.words), model, opts,
      std::make_shared<MappedSentenceSupplement>(
          Dictionary::Open(dir / "claw-extra.tcd")),
      SentenceLexicalPrior::Open(dir / "models/tiger_sentence.lexical.bin"));
  decoder->setLearning(data.learning, data.mode);
  return decoder;
}
thread_local std::map<rime::Context *, SentenceSession *> sessions;
class ClawProcessor final : public TigerProcessor {
  SentenceSession state;
  std::unique_ptr<SentenceDecoder> decoder;
  Personal personal;
  int level = 0;
  bool automatic = false;
  std::string revision;
  bool failed = false;
  rime::Context *c;

public:
  explicit ClawProcessor(const rime::Ticket &t)
      : TigerProcessor(t), c(engine_->context()) {
    c->set_property("_claw_enabled", "1");
    sessions[c] = &state;
  }
  ~ClawProcessor() { sessions.erase(c); }
  rime::ProcessResult ProcessKeyEvent(const rime::KeyEvent &e) override {
    using namespace rime;
    if (e.release())
      return kNoop;
    auto raw = c->input();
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
    if (!raw.empty() && c->get_property(marker) == raw &&
        (level != currentLevel || early != automatic)) {
      delegate();
      c->RefreshNonConfirmedComposition();
      return kNoop;
    }
    if (failed || !supported(c) || e.modifier() ||
        raw != utf8(state.liveRaw()) || c->caret_pos() != raw.size())
      return delegate();
    int k = e.keycode();
    bool letter = k >= 'a' && k <= 'z';
    bool rank = !raw.empty() && raw.front() != 's' &&
                (k == ';' || k == 39 || (k >= '0' && k <= '9'));
    bool back = k == 0xff08 && !raw.empty() &&
                !c->get_option("tiger_sentence_backspace_code_then_character");
    if (k == ' ' && c->HasMenu() && !c->composition().empty() &&
        !c->composition().back().selected_index)
      return c->ConfirmCurrentSelection() ? kAccepted : delegate();
    if (k == 0xff09 && !raw.empty()) {
      delegate();
      c->RefreshNonConfirmedComposition();
      return kNoop;
    }
    if (!letter && !rank && !back)
      return delegate();
    try {
      automatic = early;
      if (!decoder || level != currentLevel ||
          (raw.empty() && revision != c->get_property("_claw_revision"))) {
        revision = c->get_property("_claw_revision");
        personal = Personal(c->get_property("_claw_data"));
        level = currentLevel;
        decoder = loadDecoder(personal, level);
      }
      PersonalScope scope(personal);
      SentencePathQueries q{
          [&](auto... a) { return decoder->hasCompleteCandidate(a...); },
          [&](auto s) { return decoder->isProperCodePrefix(s); },
          [&](auto... a) { return decoder->competingBoundaryEnd(a...); }};

      std::optional<std::u16string> commit;
      if (back)
        state.backspace(c->get_option("tiger_sentence_backspace_code")
                            ? 1
                            : std::max(1, state.lastUnitRawLength()));
      else if (raw.empty())
        state.start(std::u16string(1, k), 1);
      else if (raw.size() >= 128)
        return kAccepted;
      else
        commit = state.appendAutomatic(k, early, 0, q);
      if (auto t = state.request())
        state.apply(*t, decoder->decode(t->raw, 20, early, t->requiredPrefix,
                                        t->lockedPrefix, {}, t->committedRaw));
      if (early && !commit && letter)
        commit = state.tryAutoCommit(true, 0, q);
      if (commit)
        engine_->CommitText(utf8(*commit));
      if (state.liveRaw().empty())
        c->Clear();
      else
        c->set_input(utf8(state.liveRaw()));
      return kAccepted;
    } catch (const std::exception &ex) {
      failed = true;
      fprintf(stderr, "claw disabled %s\n", ex.what());
      return delegate();
    }
  }
};
class ClawTranslator final : public rime::Translator {
public:
  using Translator::Translator;
  rime::an<rime::Translation> Query(const std::string &input,
                                    const rime::Segment &seg) override {
    auto c = engine_->context();
    c->set_property(marker, "");
    auto i = sessions.find(c);
    if (i == sessions.end() || !supported(c) || seg.start ||
        !seg.HasTag("abc") || input != c->input() ||
        input != utf8(i->second->liveRaw()) || !code(input))
      return nullptr;
    auto &s = *i->second;
    auto results = std::make_shared<rime::FifoTranslation>();
    for (size_t n = 0; n < s.result().candidates.size(); ++n) {
      auto text = utf8(s.candidateText(n));
      std::string comment;
      if (s.result().candidates[n].source & SentenceSourceCorrected) {
        if (!engine_->schema()->config()->GetString(
                "tiger_sentence/correction_mark", &comment))
          comment = "✨";
      }
      if (!text.empty())
        results->Append(std::make_shared<rime::SimpleCandidate>(
            "sentence", seg.start, seg.end, text, comment,
            utf8(s.displayCode())));
    }
    c->set_property(marker, input);
    return results;
  }
};
} // namespace
static void rime_tiger_native_initialize() {
  rime::Registry::instance().Register("tiger_native_processor",
                                      new rime::Component<ClawProcessor>);
  rime::Registry::instance().Register("tiger_dispatch",
                                      new rime::Component<Dispatch>);
  rime::Registry::instance().Register("tiger_native_translator",
                                      new rime::Component<ClawTranslator>);
}
static void rime_tiger_native_finalize() {}
RIME_REGISTER_MODULE(tiger_native)
