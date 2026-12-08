#!/usr/bin/env python3
"""从 lua/data/ 简繁源表编译原生 OpenCC .ocd2 字典与 JSON 配置（供虎整句原生 simplifier 使用）。

用法：
    python3 tools/build_opencc_s2t.py .

产出（opencc/ 目录，均带 ts_ 前缀避免与系统自带 OpenCC 配置冲突）：
    ts_STPhrases.ocd2 / ts_STCharacters.ocd2
    ts_HKVariantsPhrases.ocd2 / ts_HKVariants.ocd2
    ts_TWVariantsPhrases.ocd2 / ts_TWVariants.ocd2
    ts_s2t.json / ts_s2hk.json / ts_s2tw.json
"""

import argparse
import json
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


DICT_SPECS = [
    ("ts_STPhrases", ["STPhrases.txt", "STPhrases_GeneratedFromRegionalPhrases.txt"]),
    ("ts_STCharacters", ["STCharacters.txt"]),
    ("ts_HKVariantsPhrases", ["HKVariantsPhrases.txt"]),
    ("ts_HKVariants", ["HKVariants.txt"]),
    ("ts_TWVariantsPhrases", ["TWVariantsPhrases.txt"]),
    ("ts_TWVariants", ["TWVariants.txt"]),
]


def load_merged_entries(data_dir: Path, filenames: list[str]) -> list[tuple[str, str]]:
    """按加载顺序合并词条，后出现的覆盖先出现的；多候选按 | 取首选以与原 super_replacer 保持一致。"""
    entries: dict[str, str] = {}
    for fname in filenames:
        src = data_dir / fname
        if not src.exists():
            sys.exit(f"✗ 缺少源表：{src}")
        for raw in src.read_text(encoding="utf-8").splitlines():
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            parts = line.split("\t", 1)
            if len(parts) != 2:
                continue
            key = parts[0].strip()
            val = parts[1].split("|", 1)[0].strip()
            if key and val:
                entries[key] = val
    return sorted(entries.items(), key=lambda kv: kv[0])


def write_json(path: Path, obj: dict) -> None:
    path.write_text(json.dumps(obj, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("repo", nargs="?", default=".", help="仓库根目录")
    parser.add_argument("--opencc-dict", help="opencc_dict 可执行文件路径")
    args = parser.parse_args()

    repo = Path(args.repo).resolve()
    data_dir = repo / "lua" / "data"
    opencc_dir = repo / "opencc"
    opencc_dir.mkdir(parents=True, exist_ok=True)

    tool = args.opencc_dict or shutil.which("opencc_dict")
    if not tool:
        sys.exit("✗ 找不到 opencc_dict；请安装 OpenCC 或用 --opencc-dict 指定路径")

    with tempfile.TemporaryDirectory(prefix="ts-opencc-") as tmp:
        tmp_dir = Path(tmp)
        for name, sources in DICT_SPECS:
            entries = load_merged_entries(data_dir, sources)
            txt_path = tmp_dir / f"{name}.txt"
            txt_path.write_text(
                "".join(f"{k}\t{v}\n" for k, v in entries),
                encoding="utf-8",
            )
            dst_path = opencc_dir / f"{name}.ocd2"
            subprocess.run(
                [tool, "-i", str(txt_path), "-o", str(dst_path), "-f", "text", "-t", "ocd2"],
                check=True,
            )
            print(f"✓ {dst_path.name:28s}  {len(entries):6d} 条  {dst_path.stat().st_size:7d} bytes")

    s2t_group = {
        "type": "group",
        "dicts": [
            {"type": "ocd2", "file": "ts_STPhrases.ocd2"},
            {"type": "ocd2", "file": "ts_STCharacters.ocd2"},
        ],
    }
    hk_group = {
        "type": "group",
        "dicts": [
            {"type": "ocd2", "file": "ts_HKVariantsPhrases.ocd2"},
            {"type": "ocd2", "file": "ts_HKVariants.ocd2"},
        ],
    }
    tw_group = {
        "type": "group",
        "dicts": [
            {"type": "ocd2", "file": "ts_TWVariantsPhrases.ocd2"},
            {"type": "ocd2", "file": "ts_TWVariants.ocd2"},
        ],
    }

    configs = {
        "ts_s2t.json": {
            "name": "Tiger Sentence Simplified to Traditional",
            "segmentation": {"type": "mmseg", "dict": s2t_group},
            "conversion_chain": [{"dict": s2t_group}],
        },
        "ts_s2hk.json": {
            "name": "Tiger Sentence Simplified to Hong Kong Traditional",
            "segmentation": {"type": "mmseg", "dict": s2t_group},
            "conversion_chain": [{"dict": s2t_group}, {"dict": hk_group}],
        },
        "ts_s2tw.json": {
            "name": "Tiger Sentence Simplified to Taiwan Traditional",
            "segmentation": {"type": "mmseg", "dict": s2t_group},
            "conversion_chain": [{"dict": s2t_group}, {"dict": tw_group}],
        },
    }
    for fname, cfg in configs.items():
        out = opencc_dir / fname
        write_json(out, cfg)
        print(f"✓ {out.name}")


if __name__ == "__main__":
    main()
