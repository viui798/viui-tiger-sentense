#include "LexiconSerialize.h"
#include "SentenceLexicon.h"
#include "SentenceSupplement.h"
#include "Text.h"
#include <fstream>
#include <iostream>
#include <sstream>
using namespace tiger;
namespace fs = std::filesystem;
void write(const fs::path &path, const ImportedLexicon &lex) {
  if (fs::exists(path))
    throw std::runtime_error("existing dictionary");
  auto bytes = serializeImportedLexicon(lex);
  std::ofstream out(path, std::ios::binary);
  out.write(reinterpret_cast<const char *>(bytes.data()), bytes.size());
  out.close();
  if (!out)
    throw std::runtime_error("dictionary write failed");
}
#ifdef _WIN32
int wmain(int argc, wchar_t **argv) try {
#else
int main(int argc, char **argv) try {
#endif
  if (argc != 2)
    return 2;
  fs::path root = argv[1];
  std::vector<ImportedLexiconEntry> entries;
  std::map<std::string, size_t> ids;
  std::ifstream codes(root / "tiger_sentence.codes.txt"),
      words(root / "tiger_sentence.supplement.txt");
  if (!codes || !words)
    throw std::runtime_error("missing input");
  for (std::string line; getline(codes, line);) {
    if (line.empty() || line[0] == '#')
      continue;
    std::string word, code;
    if (!(std::istringstream(line) >> word >> code))
      continue;
    auto [it, added] = ids.emplace(code, entries.size());
    if (added)
      entries.push_back({utf16(code), {}});
    entries[it->second].candidates.push_back(utf16(word));
  }
  std::vector<SentenceSupplementEntry> supplements;
  for (std::string line; getline(words, line);) {
    if (line.empty() || line[0] == '#')
      continue;
    std::istringstream input(line);
    std::string word;
    int weight;
    if (input >> word) {
      if (!(input >> weight))
        weight = 1000;
      supplements.push_back(
          SentenceSupplementEntry::create(utf16(word), weight));
    }
  }
  write(root / "claw.tcd", prepareSentenceLexicon(entries));
  write(root / "claw-extra.tcd",
        SentenceSupplementMatcher(supplements).serializeGraph());
  std::cout << "codes " << entries.size() << " supplements "
            << supplements.size() << '\n';
} catch (const std::exception &e) {
  std::cerr << e.what() << '\n';
  return 1;
}
