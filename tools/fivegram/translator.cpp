#include "engine.hpp"
#include "processor.hpp"
#include "timing.hpp"
#include <cstdio>
#include <rime/context.h>
#include <rime/engine.h>
#include <rime/segmentation.h>
#include <rime/translation.h>
#include <rime/translator.h>

namespace {
class TigerTranslator final : public rime::Translator {
  std::unique_ptr<tiger::Engine> decoder;
  bool failed = false;

public:
  using Translator::Translator;
  rime::an<rime::Translation> Query(const std::string &input,
                                    const rime::Segment &seg) override {
    auto ctx = engine_->context();

    if (!ctx->get_property(marker).empty())
      ctx->set_property(marker, "");
    if (failed || !eligible(ctx) || seg.start || !seg.HasTag("abc") ||
        input != ctx->input() || !code(input))
      return nullptr;
    try {
      if (!decoder) {
        char root[4096] = {};
        rime_get_api()->get_user_data_dir_s(root, sizeof(root));
        decoder = std::make_unique<tiger::Engine>(root);
      }
      auto menu = decoder->decode(input);
      if (menu.empty()) {
        ctx->set_property(marker, input);
        return nullptr;
      }
      auto results = std::make_shared<rime::FifoTranslation>();
      for (auto &item : menu)
        results->Append(std::make_shared<rime::SimpleCandidate>(
            "sentence", seg.start, seg.end, item.text, "", item.preedit));
      ctx->set_property(marker, input);
      return results;
    } catch (const std::exception &e) {
      failed = true;
      std::fprintf(stderr, "tiger_native disabled for session: %s\n", e.what());
      return nullptr;
    }
  }
};
} // namespace
static void rime_tiger_native_initialize() {
  if (std::getenv("TIGER_TIMING"))
    timing::install();
  rime::Registry::instance().Register("tiger_native_processor",
                                      new rime::Component<TigerProcessor>);
  rime::Registry::instance().Register("tiger_dispatch",
                                      new rime::Component<Dispatch>);
  rime::Registry::instance().Register("tiger_native_translator",
                                      new rime::Component<TigerTranslator>);
}
static void rime_tiger_native_finalize() {}
RIME_REGISTER_MODULE(tiger_native)
