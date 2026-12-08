#!/usr/bin/env python3
"""从 tiger_full.dict.yaml 生成虎整句全字集生僻字分页索引。

产物（写到 models/，复用 lua/tiger_sentence_pinyin_index.lua 的 PCOD0001 格式）：
  models/tiger_rare.idx   排序 code 表 + 每段在 dat 中的起点/条数
  models/tiger_rare.dat   每条 8 字节：text_off(u32) text_len(u16) flags(u8)
  models/tiger_rare.pool  所有生僻字文本拼接（UTF-8）

规则：
  1. 严格排除已在 tiger_sentence.common_characters.txt（常用字集）中的单字，
     确保常用字集模式（common）与原版 100% 零差异。
  2. 严格排除已在 tiger_sentence.codes.txt 中的 (字, 码) 对，不重复、不覆盖
     原有码表排序。
  3. 保留 tiger_full.dict.yaml 中的原有排序（按词频权重从高到低）。
"""
import argparse
import struct
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
KEY_LEN = 24


def load_common_chars(path: Path) -> set[str]:
    text = path.read_text(encoding="utf-8")
    return {ch for ch in text if not ch.isspace() and ch != "\ufeff"}


def load_existing_pairs(path: Path) -> set[tuple[str, str]]:
    pairs: set[tuple[str, str]] = set()
    for line in path.read_text(encoding="utf-8").splitlines():
        s = line.strip()
        if not s or s.startswith("#"):
            continue
        parts = s.split("\t")
        if len(parts) >= 2:
            pairs.add((parts[0], parts[1].lower()))
    return pairs


def extract_rare_entries(
    full_dict: Path, common: set[str], existing: set[tuple[str, str]]
) -> list[tuple[str, str]]:
    entries: list[tuple[str, str]] = []
    seen = set(existing)
    in_body = False
    for line in full_dict.read_text(encoding="utf-8").splitlines():
        s = line.strip()
        if not in_body:
            if s == "...":
                in_body = True
            continue
        if not s or s.startswith("#"):
            continue
        parts = s.split("\t")
        if len(parts) < 2:
            continue
        text, code = parts[0], parts[1].lower()
        if len(text) != 1:
            continue
        if text in common:
            continue
        if not code.isascii() or not code.isalpha() or len(code) > KEY_LEN:
            continue
        pair = (text, code)
        if pair in seen:
            continue
        seen.add(pair)
        entries.append(pair)
    return entries


def build_index(entries: list[tuple[str, str]], out_dir: Path, prefix: str) -> None:
    by_code: dict[str, list[str]] = {}
    dict_first: dict[str, str] = {}
    codes_by_char: dict[str, list[str]] = {}
    for word, code in entries:
        by_code.setdefault(code, []).append(word)
        if code not in dict_first:
            dict_first[code] = word
        codes_by_char.setdefault(word, []).append(code)

    primary: dict[str, str] = {}
    optimal: dict[str, str] = {}
    for ch, codes in codes_by_char.items():
        best_first = best_any = None
        for code in codes:
            if len(code) >= 2:
                if best_any is None or len(code) < len(best_any):
                    best_any = code
                if dict_first.get(code) == ch:
                    if best_first is None or len(code) < len(best_first):
                        best_first = code
        chosen = best_first or best_any
        if chosen:
            primary[ch] = chosen
        optimal[ch] = min(codes, key=len)

    sorted_codes = sorted(by_code)
    lengths = sorted({len(c) for c in sorted_codes})
    dat = bytearray()
    pool = bytearray()
    records: list[tuple[str, int, int]] = []
    for code in sorted_codes:
        words = by_code[code]
        records.append((code, len(dat) // 8, len(words)))
        for word in words:
            flags = 0
            if optimal.get(word) == code:
                flags |= 1
            if primary.get(word) == code:
                flags |= 2
            encoded = word.encode("utf-8")
            dat += struct.pack("<IHBx", len(pool), len(encoded), flags)
            pool += encoded

    header = b"PCOD0001" + struct.pack(
        "<IIHH", len(sorted_codes), len(dat) // 8, max(lengths), len(lengths)
    )
    header += bytes(lengths)
    body = bytearray()
    for code, offset, count in records:
        body += code.encode("latin-1").ljust(KEY_LEN, b"\0")
        body += struct.pack("<IH", offset, count)
        body += b"\0\0"

    out_dir.mkdir(parents=True, exist_ok=True)
    idx_path = out_dir / f"{prefix}.idx"
    dat_path = out_dir / f"{prefix}.dat"
    pool_path = out_dir / f"{prefix}.pool"
    idx_path.write_bytes(header + body)
    dat_path.write_bytes(dat)
    pool_path.write_bytes(pool)
    print(
        f"generated {prefix}: {len(sorted_codes)} codes, {len(entries)} entries, "
        f"{len(codes_by_char)} unique rare chars, lengths={lengths}"
    )
    print(
        f"sizes: idx={idx_path.stat().st_size}B dat={dat_path.stat().st_size}B "
        f"pool={pool_path.stat().st_size}B"
    )


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--full-dict", default=str(REPO / "tiger_full.dict.yaml"))
    parser.add_argument(
        "--common", default=str(REPO / "tiger_sentence.common_characters.txt")
    )
    parser.add_argument("--base-codes", default=str(REPO / "tiger_sentence.codes.txt"))
    parser.add_argument("--out-dir", default=str(REPO / "models"))
    parser.add_argument("--prefix", default="tiger_rare")
    args = parser.parse_args()

    common = load_common_chars(Path(args.common))
    existing = load_existing_pairs(Path(args.base_codes))
    entries = extract_rare_entries(Path(args.full_dict), common, existing)
    if not entries:
        sys.exit("no rare entries extracted")
    build_index(entries, Path(args.out_dir), args.prefix)


if __name__ == "__main__":
    main()
