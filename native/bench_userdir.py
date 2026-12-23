#!/usr/bin/env python3
"""在临时鼠须管用户目录中测量新进程启动、首键、热键和宿主峰值内存。"""
import argparse
from contextlib import contextmanager
import math
from pathlib import Path
from statistics import mean, median
import subprocess
import sys
import tempfile

import test_userdir as userdir


PINYIN_KEYS = ("nihc", "vsgo", "ceui", "pbyb", "uuru", "viui", "gszo")


def measure_pinyin(host, profile, rounds, lua_cache):
    """分开统计引导键、首次访问索引和后续按键，换文件只动临时目录。"""
    text = "".join(f"`{code}\n" for code in PINYIN_KEYS)
    (profile / "tiger_sentence.options.yaml").write_text(
        "options:\n  yin: true\n  tiger_sentence_yin_scheme: yin_flypy\n")
    reference = None
    print("小鹤双拼，每轮新进程，耗时中位数（ms）。后续 P95 统计第 3 至 35 键。")
    print("索引         引导键   首字母   前5键    后30键   35键合计  后续P95   峰值MiB")
    for fresh in (False, True):
        samples = []
        for i in range(-1 if not fresh else 0, rounds):
            if fresh:
                for name in ("codes", "flypy"):
                    for ext in ("idx", "dat", "pool"):
                        path = profile / f"models/pinyin.{name}.{ext}"
                        temp = path.with_suffix(".new")
                        subprocess.run(["/bin/cp", "-c", path, temp], check=True)
                        temp.replace(path)
            rows, rss = userdir.replay(host, profile, text, "native", "flypy",
                                       comments=True, with_rss=True, lua_cache=lua_cache)
            routes = userdir.routes(rows)
            if (len(rows) != 35 or routes[1] != "pinyin" or
                    any(route != "pinyin" for route in routes[4::5]) or
                    rows[4][4].partition("\x1f")[0] != "你好"):
                raise RuntimeError("小鹤反查回放不完整或发生回退")
            result = routes, userdir.menu(rows)
            if reference is not None and result != reference:
                raise RuntimeError("小鹤反查回放结果不一致")
            reference = result
            if i < 0:
                continue
            ms = [float(row[1]) for row in rows]
            later = sorted(ms[2:])
            samples.append((ms[0], ms[1], sum(ms[:5]), sum(ms[5:]), sum(ms),
                            later[math.ceil(.95 * len(later)) - 1], rss))
        label = "更换文件" if fresh else "复用文件"
        print(label, *(f"{v:8.3f}" for v in map(median, zip(*samples))), flush=True)


def measure_sessions(host, profile, rounds, lua_cache):
    """同一进程重建或并存会话，另测两种引擎的首次查询。"""
    (profile / "tiger_sentence.options.yaml").write_text(
        "options:\n  yin: true\n  tiger_sentence_yin_scheme: yin_flypy\n")
    first = "zhhmn\n"
    mixed = "zhhmn`nihc\n"
    reverse = "".join(f"`{code}\n" for code in PINYIN_KEYS)
    native = ["native"] * 5
    combined = native + ["mixed"] * 5
    scenarios = (
        ("重建常用", "early", first + ("@new_session\n" + first) * 6, native * 7,
         range(5, 35, 5)),
        ("重建全字集", "full_early", first + ("@new_session\n" + first) * 4, native * 5,
         range(5, 25, 5)),
        ("并存第二会话", "early", first + ("@peer\n" + first) * 2, native * 3, [5]),
        ("混输反引号", "early", mixed * 7, combined * 7, [5]),
        ("混输后首字母", "early", mixed + reverse, combined + [None] * len(PINYIN_KEYS) * 5, [11]),
        ("反查后混输", "early", reverse + mixed, [None] * len(PINYIN_KEYS) * 5 + combined,
         [len(PINYIN_KEYS) * 5 + 5]),
    )
    print("逐轮启动新进程。目标键取轮内中位数，P95 跨轮计算，时间为 ms。")
    print("场景              目标键     P95   全部按键合计   峰值 MiB")
    for name, mode, text, expected, focus in scenarios:
        samples = []
        reference = None
        for turn in range(-1, rounds):
            rows, rss = userdir.replay(host, profile, text, mode, "flypy", comments=True,
                                        with_rss=True, lua_cache=lua_cache)
            routes = userdir.routes(rows)
            if (len(routes) != len(expected) or
                    any(b and a != b for a, b in zip(routes, expected)) or
                    (None in expected and routes[expected.index(None) + 1] != "pinyin")):
                raise RuntimeError(f"{name} 回放不完整或发生回退")
            result = routes, userdir.menu(rows)
            if reference is not None and reference != result:
                raise RuntimeError(f"{name} 逐键回放不一致")
            reference = result
            if turn >= 0:
                ms = [float(row[1]) for row in rows]
                samples.append((median(ms[i] for i in focus), sum(ms), rss))
        target, total, peak = map(median, zip(*samples))
        p95 = sorted(s[0] for s in samples)[math.ceil(.95 * rounds) - 1]
        print(f"{name:<10} {target:8.3f} {p95:8.3f} {total:10.3f} {peak:11.2f}", flush=True)


def scenarios(claw):
    text = subprocess.run(["lua", "-e", """
package.path = "./lua/?.lua;" .. package.path
rime_api = {get_user_data_dir = function() return "." end}
local _, cases = assert(loadfile("tools/fivegram/cases.lua"))("tiger")
for _, raw in ipairs(cases) do print(raw) end
"""], cwd=userdir.ROOT, check=True, text=True, capture_output=True).stdout
    yield "native", text
    if claw:
        yield "early", text
        yield "full", text
        yield "level", "@native\nzhhmn\n@weak\nzhhmn\n@medium\nzhhmn\n@strong\nzhhmn\n"
        yield "charset", "@native\nzhhmn\n@full\nzhhmn\n"


@contextmanager
def round_profile(profile, fresh_files):
    if not fresh_files:
        yield profile
        return
    # 每轮使用不同的文件节点。复制在计时外完成，不要求清除系统缓存。
    with tempfile.TemporaryDirectory(dir=profile.parent) as temp:
        clone = Path(temp) / profile.name
        subprocess.run(["/bin/cp", "-cR", profile, clone], check=True)
        yield clone


def measure(host, profile, name, text, rounds, fresh_files=False, lua_cache=True):
    switching = text.startswith("@")
    size = sum(len(line) for line in text.splitlines() if not line.startswith("@"))
    repeats = 4 if switching else 3
    samples = []
    reference = None
    for _ in range(rounds):
        with round_profile(profile, fresh_files) as user:
            (user / "tiger_sentence.options.yaml").write_text(
                "options:\n  yin: true\n  tiger_sentence_yin_scheme: yin_qp\n")
            rows, rss, stages = userdir.replay(
                host, user, text * repeats, "native" if switching else name,
                scheme="qp", comments=True, with_startup=True, lua_cache=lua_cache)
        if len(rows) != repeats * size or set(userdir.routes(rows)) != {"native"}:
            raise RuntimeError(f"{name} 回放不完整或发生回退")
        menu = userdir.menu(rows)
        if reference is not None and menu != reference:
            raise RuntimeError(f"{name} 多轮回放结果不一致")
        reference = menu
        # 首遍预热。切换场景只统计设置变更后的首键，宿主在计时区间外切换选项。
        times = sorted(float(row[1]) for row in rows[size:] if not switching or row[0] == "z")
        load, init, create, select, options, total = stages
        first = float(rows[0][1])
        if not math.isclose(load + init + create + select + options + first, total, rel_tol=1e-5):
            raise RuntimeError(f"{name} 启动分段耗时与总计不符")
        samples.append((init, create, first, total, mean(times), times[math.ceil(.95 * len(times)) - 1], rss))
    init, create, first, total, avg, p95, peak = map(median, zip(*samples))
    print(f"{name:10} {init:9.3f} {create:9.3f} {first:9.3f} {total:9.3f}"
          f" {avg:9.4f} {p95:9.4f} {peak:9.1f}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("build", type=Path)
    parser.add_argument("--rounds", type=int, default=7)
    tests = parser.add_mutually_exclusive_group()
    tests.add_argument("--fresh-files", action="store_true",
                       help="每轮新建 APFS 用户目录副本，模拟文件首次读取")
    tests.add_argument("--sessions", action="store_true",
                       help="Claw 重建会话、双会话与混输和反查交替使用")
    tests.add_argument("--pinyin", action="store_true",
                       help="回放小鹤反查 35 键，分别复用和更换六个索引文件")
    parser.add_argument("--no-lua-cache", action="store_true",
                        help="仅在回放进程中禁用 Lua 预编译缓存，保留原生解码")
    args = parser.parse_args()
    if args.rounds < 1:
        parser.error("--rounds 必须大于零")
    build = args.build.resolve()
    if args.sessions and not userdir.is_claw(build):
        parser.error("--sessions 需要 Claw 版")
    with tempfile.TemporaryDirectory() as temp:
        profile = Path(temp) / "基准 目录"
        userdir.stage_clean_profile(profile)
        subprocess.run([sys.executable, userdir.HERE / "install.py", "--user-dir", profile,
                        "--source", build / "user/libtiger-native.dylib"],
                       check=True, stdout=subprocess.DEVNULL)
        userdir.deploy(profile)
        if args.sessions:
            measure_sessions(build / "tiger-host", profile, args.rounds, not args.no_lua_cache)
            return
        if args.pinyin:
            measure_pinyin(build / "tiger-host", profile, args.rounds, not args.no_lua_cache)
            return
        print("每轮新建进程，耗时取中位数（ms）。启动总计从 main 入口到首次取回候选。")
        print("各轮使用新的文件副本。" if args.fresh_files else "各轮复用同一临时目录。")
        if args.no_lua_cache:
            print("Lua 预编译缓存已禁用。")
        if not args.fresh_files:
            userdir.replay(build / "tiger-host", profile, "z\n", "native", scheme="qp",
                           lua_cache=not args.no_lua_cache)
            print("已预热一轮，首次启动耗时不计入日常启动。")
        print("场景          初始化  创建会话      首键  启动总计      热均       P95  峰值 MiB")
        for name, text in scenarios(userdir.is_claw(build)):
            measure(build / "tiger-host", profile, name, text, args.rounds, args.fresh_files,
                    not args.no_lua_cache)


if __name__ == "__main__":
    main()
