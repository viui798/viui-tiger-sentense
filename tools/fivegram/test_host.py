"""Replay through Squirrel's librime in a disposable profile on macOS."""
from math import ceil
from pathlib import Path
from statistics import mean, median
from subprocess import run
from tempfile import TemporaryDirectory
import sys
import os
import re


here = Path(__file__).resolve().parent
build = Path(sys.argv[1]).resolve()
early = build / "libtiger_early.so"
app = Path("/Library/Input Methods/Squirrel.app/Contents")
shared = app / "SharedSupport"
lua = app / "Frameworks/rime-plugins/librime-lua.dylib"
# Accept both layouts: the fivegram probe build and the standalone
# native/ package, which installs the module under rime-plugins/.
plugin = next(p for p in (build / "librime-tiger-native.so",
                          build / "rime-plugins/librime-tiger-native.dylib")
              if p.exists())
inputs = run(["lua", "-e", """
package.path="./lua/?.lua;"..package.path
rime_api={get_user_data_dir=function() return "." end}
local _,cases=assert(loadfile("tools/fivegram/cases.lua"))("tiger")
for _,raw in ipairs(cases) do print(raw) end
"""], cwd=here.parents[1], check=True, capture_output=True, text=True).stdout


def replay(profile, mode, text, module=plugin, timing=False):
    # Reset only this disposable profile. Lua persists full charset and correction.
    (profile / "tiger_sentence.options.yaml").write_text(
        "options:\n  tiger_sentence_yin_scheme: yin_qp\n  yin: true\n")
    cmd = [build / "tiger-host", profile, shared, lua, module, mode]
    env = os.environ.copy()
    if timing:
        env["TIGER_TIMING"] = "1"
    proc = run(cmd, env=env, cwd=profile, input=text, text=True, capture_output=True)
    if proc.returncode or "error(" in proc.stderr:
        raise RuntimeError((proc.returncode, proc.stderr[-1000:]))
    rows = [line.split("\t") for line in proc.stdout.splitlines()]
    rss = next(int(x.split()[1]) for x in proc.stderr.splitlines()
               if x.startswith("maxrss ")) / 2**20
    return rows, rss, proc.stderr


def menu(rows):
    return [(x[0], *x[3:]) for x in rows]


def check(profile):
    smoke = "zhhmn\n"
    baseline = replay(profile, "lua", smoke)[0]
    assert baseline[-1][3:] == ["zhh mn", "虎码"]
    missing = replay(profile, "native", smoke, "-")[0]
    assert menu(missing) == menu(baseline) and all(x[2] == "lua" for x in missing)
    switches = ["native", "lua", "early", "native"]
    switched = replay(profile, "lua", "".join("@"+m+"\n"+smoke for m in switches))[0]
    assert menu(switched) == menu(baseline)*4
    assert [x[2] for x in switched[4::5]] == ["native", "lua", "lua", "native"]
    for mode in ("full", "correction"):
        fallback = replay(profile, mode, smoke)[0]
        assert all(x[2] == "lua" for x in fallback) and fallback[-1][4] == "虎码"
    reverse = replay(profile, "native", "`nihao\n")[0]
    assert reverse[-1][4] == "你好" and all(x[2] == "lua" for x in reverse)
    committed = replay(profile, "native", "zhhmn \n")[0]
    assert committed[-1][-1] == "=虎码"
    edits = "zhhmn\b\nzhh\b\nzhhmn\bmn\no;\no'\no2\no0\no\t \nzhhmn \n"
    assert menu(replay(profile, "lua", edits)[0]) == menu(replay(profile, "native", edits)[0])
    expected = replay(profile, "early_lua", inputs)[0]
    actual, _, log = replay(profile, "early", inputs, timing=True)
    assert menu(expected) == menu(actual)
    assert any(row[-1].startswith("=") for row in actual)
    if early.exists():
        assert "early selected" in log and "advance evidence" in log, log
        keeps = [int(x.split()[-1]) for x in log.splitlines() if x.startswith("beam keep ")]
        assert any(keeps)
        print("native evidence / incremental calls / reused", log.count("advance evidence"), len(keeps), sum(k>0 for k in keeps))
        print("native prefix selections", log.count("early selected"))
        init = profile / "rime.lua"
        original = init.read_text()
        try:
            init.write_text(original.replace(str(early), str(early) + ".missing"))
            fallback, _, log = replay(profile, "early", inputs, timing=True)
            assert "early selected" not in log and menu(fallback) == menu(expected)
        finally:
            init.write_text(original)
    lexical = profile / "models/tiger_sentence.lexical.bin"
    backup = lexical.with_suffix(".bak")
    lexical.rename(backup)
    try:
        failed, _, log = replay(profile, "native", smoke)
        assert "tiger_native disabled" in log and menu(failed) == menu(baseline)
        assert all(x[2] == "lua" for x in failed)
    finally:
        backup.rename(lexical)
    print("switch, early, missing plugin/data, reverse and commit passed")


def personal(profile):
    words = profile / "custom_phrase.txt"
    journal = profile / "自学习-tiger_sentence.txt"
    assert not words.exists() and not journal.exists()
    words.write_text("芝士虎整\tzhhmn\t99\n芝士虎整\tzhhmn\t98\n")
    try:
        sample = "zhhmn\t \nzhhmn\n"
        reference = replay(profile, "lua", sample)[0]
        assert reference[4][4] == "芝士虎整" and reference[6][-1] == "=虎码"
        assert reference[-1][4] == "虎码" and journal.exists()
        journal.unlink()
        actual, _, log = replay(profile, "native", sample, timing=True)
        assert menu(reference) == menu(actual) and journal.exists()
        if early.exists():
            assert "user merged 1" in log and "learning positive" in log, log
        for mode in ("native","lua"):
            assert replay(profile,mode,"zhhmn\n")[0][-1][4] == "虎码"
        print("custom phrase, Tab learning and restart passed")
    finally:
        words.unlink()
        journal.unlink(missing_ok=True)


def benchmark(profile, modes=("lua", "native")):
    n = sum(map(len, inputs.splitlines()))
    stats = {mode: [] for mode in modes}
    reference = None
    # Keys the native path deliberately hands back to Lua: the `s`-prefixed
    # digit spelling is shared with number.lua, so the native engine must not
    # claim it. Output must still match Lua exactly; only the route differs.
    def handed_back(raw):
        return raw[:1] == "s" and raw[1:].isdigit()
    for i in range(5):
        for mode in (modes if i % 2 == 0 else reversed(modes)):
            rows, rss, _ = replay(profile, mode, inputs*3)
            assert len(rows) == n*3
            if reference is None:
                reference = menu(rows)
            assert menu(rows) == reference
            hits = sum(x[2] == "native" for x in rows[:n])
            expected = (sum(not handed_back(x[0]) for x in rows[:n])
                        if mode == "native" else 0)
            assert hits == expected, (mode, hits, expected)
            times = sorted(float(x[1]) for x in rows[n:])
            long = [float(x[1]) for x in rows[n:] if len(x[0]) >= 25]
            stats[mode].append((float(rows[0][1]), mean(times),
                                times[ceil(len(times)*.95)-1], mean(long), rss))
    print(n, "keys/pass, first / warm mean / P95 / >=25 keys mean (ms) / peak MiB")
    for mode, values in stats.items():
        print(mode, *(round(median(x), 3) for x in zip(*values)))


def main(work):
    user = Path(work) / "user"
    run([sys.executable, here / "prepare_host.py", user, *([early] if early.exists() else [])], check=True)
    run([app / "MacOS/rime_deployer", "--build", user, shared], check=True)
    check(user)
    personal(user)
    benchmark(user)
    if early.exists():
        benchmark(user, ("early_lua", "early"))

    # Only instrument the disposable copy after latency measurements.
    schema = user / "build/tiger_sentence.schema.yaml"
    schema.write_text(re.sub(r"lua_(?:processor|translator|segmentor|filter)@|tiger_native_(?:translator|processor)",
                             r"timed_\g<0>", schema.read_text()))
    engine = user / "lua/tiger_sentence.lua"
    source = engine.read_text()
    for fn in ("ensure_lexicon(env)", "ensure_kn()"):
        header = "local function " + fn
        assert source.count(header) == 1
        source = source.replace(header, header + '\n    io.stderr:write("probe ' + fn + '\\n")')
    engine.write_text(source)
    for mode in ("lua", "native"):
        rows, _, log = replay(user, mode, inputs*3, timing=True)
        print(mode, "Lua lexicon/model calls", log.count("probe ensure_lexicon"), log.count("probe ensure_kn"))
        for token in ("probe ensure_lexicon", "probe ensure_kn"):
            assert (token in log) == (mode == "lua")
        assert "span " in log
        print("\n".join(x for x in log.splitlines() if x.startswith("span ")))

    if early.exists():
        with (user / "rime.lua").open("a") as f:
            f.write("\n" + (here / "session_check.lua").read_text())
        # Compare every prefix, including model-only and personalized weights,
        # on identical path objects. Keep this outside all timed measurements.
        source = engine.read_text()
        start = source.index("local function build_prefix_evidence(pool)")
        stop = source.index("local function has_low_confidence_completed_generation", start)
        original = source[source.index("    if #pool == 0", start):stop]
        engine.write_text(source[:start] + "function ranking_prior.reference(pool)\n" +
                          original + r"""
local function build_prefix_evidence(pool)
    local expected = ranking_prior.reference(pool)
    local actual = tiger_session.evidence(pool)
    assert(#actual == #expected)
    for i,p in ipairs(expected) do
        for k,v in pairs(p) do assert(actual[i][k] == v,k) end
        assert(actual._by_boundary[p.raw_length][p.text] == actual[i])
    end
    io.stderr:write("prefix verified\n")
    return actual
end
""" + source[stop:])
        _, _, log = replay(user, "early", inputs, timing=True)
        assert "gap checks passed" in log and "prefix verified" in log, log[-1000:]
        print("gap checks and prefix comparisons passed", log.count("prefix verified"))


if __name__ == "__main__":
    with TemporaryDirectory() as work:
        main(work)
