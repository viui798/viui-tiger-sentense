#include "LexiconSerialize.h"
#include "SentenceLexicon.h"
#include "SentenceSupplement.h"
#include "Text.h"
#include <cstdint>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <map>
#include <sstream>
#include <string>
#include <vector>

using namespace tiger;
namespace fs = std::filesystem;

namespace {
void writeAtomically(const fs::path &path, const ImportedLexicon &lex) {
  auto bytes = serializeImportedLexicon(lex);
  auto tmp = path;
  tmp += ".tmp";
  {
    std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
    out.write(reinterpret_cast<const char *>(bytes.data()), bytes.size());
    out.close();
    if (!out)
      throw std::runtime_error("dictionary write failed: " + tmp.string());
  }
  fs::rename(tmp, path);
}

std::vector<uint8_t> readBinary(const fs::path &path) {
  std::ifstream in(path, std::ios::binary | std::ios::ate);
  if (!in)
    throw std::runtime_error("cannot open " + path.string());
  auto size = static_cast<size_t>(in.tellg());
  in.seekg(0);
  std::vector<uint8_t> buf(size);
  if (size > 0 && !in.read(reinterpret_cast<char *>(buf.data()), size))
    throw std::runtime_error("read failed: " + path.string());
  return buf;
}

uint16_t readU16(const uint8_t *p) {
  return static_cast<uint16_t>(p[0]) | (static_cast<uint16_t>(p[1]) << 8);
}

uint32_t readU32(const uint8_t *p) {
  return static_cast<uint32_t>(p[0]) | (static_cast<uint32_t>(p[1]) << 8) |
         (static_cast<uint32_t>(p[2]) << 16) |
         (static_cast<uint32_t>(p[3]) << 24);
}

size_t appendRareIndex(const fs::path &modelsDir,
                       std::vector<ImportedLexiconEntry> &entries,
                       std::map<std::string, size_t> &ids) {
  auto idxPath = modelsDir / "tiger_rare.idx";
  auto datPath = modelsDir / "tiger_rare.dat";
  auto poolPath = modelsDir / "tiger_rare.pool";
  if (!fs::exists(idxPath) || !fs::exists(datPath) || !fs::exists(poolPath))
    return 0;
  auto idx = readBinary(idxPath);
  auto dat = readBinary(datPath);
  auto pool = readBinary(poolPath);
  if (idx.size() < 20 || std::memcmp(idx.data(), "PCOD0001", 8) != 0)
    throw std::runtime_error("invalid tiger_rare.idx header");
  uint32_t codeCount = readU32(idx.data() + 8);
  uint32_t entryCount = readU32(idx.data() + 12);
  uint16_t lenCount = readU16(idx.data() + 18);
  size_t recStart = 20 + lenCount;
  if (recStart + static_cast<size_t>(codeCount) * 32 > idx.size())
    throw std::runtime_error("truncated tiger_rare.idx");
  if (static_cast<size_t>(entryCount) * 8 > dat.size())
    throw std::runtime_error("truncated tiger_rare.dat");

  size_t addedEntries = 0;
  for (uint32_t i = 0; i < codeCount; ++i) {
    const uint8_t *rec = idx.data() + recStart + static_cast<size_t>(i) * 32;
    size_t codeLen = 0;
    while (codeLen < 24 && rec[codeLen] != 0)
      ++codeLen;
    if (codeLen == 0)
      continue;
    std::string code(reinterpret_cast<const char *>(rec), codeLen);
    uint32_t offset = readU32(rec + 24);
    uint16_t count = readU16(rec + 28);
    if (static_cast<size_t>(offset) + count > entryCount)
      throw std::runtime_error("tiger_rare.dat range out of bounds");
    auto [it, added] = ids.emplace(code, entries.size());
    if (added)
      entries.push_back({utf16(code), {}});
    auto &cands = entries[it->second].candidates;
    for (uint16_t j = 0; j < count; ++j) {
      const uint8_t *d = dat.data() + (static_cast<size_t>(offset) + j) * 8;
      uint32_t poolOff = readU32(d);
      uint16_t byteLen = readU16(d + 4);
      if (static_cast<size_t>(poolOff) + byteLen > pool.size())
        throw std::runtime_error("tiger_rare.pool range out of bounds");
      std::string word(reinterpret_cast<const char *>(pool.data() + poolOff),
                       byteLen);
      cands.push_back(utf16(word));
      ++addedEntries;
    }
  }
  return addedEntries;
}
} // namespace

#ifdef _WIN32
int wmain(int argc, wchar_t **argv) try {
#else
int main(int argc, char **argv) try {
#endif
  if (argc != 2 && argc != 3) {
    std::cerr << "Usage: claw-import <source_dir> [output_dir]\n";
    return 2;
  }
  fs::path src = argv[1];
  fs::path dst = argc == 3 ? fs::path(argv[2]) : src;
  std::vector<ImportedLexiconEntry> entries;
  std::map<std::string, size_t> ids;
  std::ifstream codes(src / "tiger_sentence.codes.txt"),
      words(src / "tiger_sentence.supplement.txt");
  if (!codes || !words)
    throw std::runtime_error("missing input under " + src.string());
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
  size_t baseCodes = entries.size();
  writeAtomically(dst / "claw.tcd", prepareSentenceLexicon(entries));
  writeAtomically(dst / "claw-extra.tcd",
                  SentenceSupplementMatcher(supplements).serializeGraph());
  size_t rareCount = appendRareIndex(src / "models", entries, ids);
  if (rareCount > 0) {
    writeAtomically(dst / "claw-full.tcd", prepareSentenceLexicon(entries));
    std::cout << "codes " << baseCodes << " supplements " << supplements.size()
              << " full_codes " << entries.size() << " rare " << rareCount
              << '\n';
  } else {
    std::cout << "codes " << baseCodes << " supplements " << supplements.size()
              << '\n';
  }
} catch (const std::exception &e) {
  std::cerr << e.what() << '\n';
  return 1;
}
