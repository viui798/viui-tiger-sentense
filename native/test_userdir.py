#!/usr/bin/env python3
"""验证用户目录加载路径：不改前端应用包也能启用原生引擎。

检查项：
  1. 只放用户目录时走原生路径，候选与 Lua 一致
  2. 插件缺失 / 损坏时自动回退，输入结果不变
  3. 移除后恢复纯 Lua
  4. rime.lua 里的加载块可重复安装而不叠加

用法：python3 native/test_userdir.py /path/to/build
构建目录需同时包含 tiger-host 和 user/libtiger-native.dylib。
"""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import os
import select
import shutil
import struct
import subprocess
import sys
import tempfile

if __package__:
    from . import install as installer
else:
    import install as installer

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
APP = Path("/Library/Input Methods/Squirrel.app/Contents")
SHARED = APP / "SharedSupport"
LUA = APP / "Frameworks/rime-plugins/librime-lua.dylib"


def deploy(profile):
    subprocess.run([APP / "MacOS/rime_deployer", "--build", profile, SHARED],
                   check=True)


def stage_clean_profile(profile):
    """Stage the working-tree scheme without experimental native pre-wiring."""
    profile.mkdir()
    for pattern in ("*.yaml", "tiger_sentence.*.txt", "rime.lua"):
        for source in ROOT.glob(pattern):
            if source.name != "squirrel.custom.yaml":
                shutil.copyfile(source, profile / source.name)
    for name in ("lua", "opencc", "dicts", "tiger_dicts", "models"):
        shutil.copytree(ROOT / name, profile / name)


def replay(host, profile, text, mode="native", scheme=None, unit=None, switch=False,
           comments=False, *, with_rss=False, with_startup=False, lua_cache=True,
           index_mmap=True):
    env = {"DYLD_LIBRARY_PATH": str(APP / "Frameworks"),
           "PATH": "/usr/bin:/bin"}
    if not lua_cache:
        env["TIGER_DISABLE_LUA_CACHE"] = "1"
    if not index_mmap:
        env["TIGER_DISABLE_INDEX_MMAP"] = "1"
    if comments:
        env["TIGER_TEST_COMMENTS"] = "1"
    if switch:
        env["TIGER_TEST_SWITCH"] = "1"
    if unit:
        env["TIGER_TEST_BACKSPACE"] = unit
    if scheme:
        env["TIGER_TEST_YIN"] = "yin_" + scheme
    if with_startup:
        env["TIGER_TEST_STARTUP"] = "1"
    result = subprocess.run(
        [host, profile, SHARED, LUA, "-", mode], input=text, cwd=profile,
        text=True, capture_output=True, env=env, timeout=120)
    if result.returncode or "error(" in result.stderr:
        raise RuntimeError(result.stderr[-800:])
    rows = [line.split("\t") for line in result.stdout.splitlines()]
    if with_rss or with_startup:
        peak = next(int(line.split()[1]) for line in result.stderr.splitlines()
                    if line.startswith("maxrss "))
        mib = peak / (1024 * 1024)  # macOS ru_maxrss uses bytes.
        if with_startup:
            stages = next(line.split()[1:] for line in result.stderr.splitlines()
                          if line.startswith("startup "))
            return rows, mib, tuple(map(float, stages))
        return rows, mib
    return rows


def menu(rows):
    return [(row[0], *row[3:]) for row in rows]


def routes(rows):
    return [row[2] for row in rows]


def check_learning_lock(host, profile):
    """用真实 librime-lua LevelDb 和原生锁互相竞争，全程不写学习记录。"""
    rime = profile / "rime.lua"
    original = rime.read_bytes()
    probe = r"""
local store = require("tiger_sentence_learning_text")
local name = "自学习-跨进程测试"
local mode = os.getenv("TIGER_TEST_LOCK")
if mode == "legacy" then
    tiger_native_learning_lock = nil
else
    assert(type(tiger_native_learning_lock) == "function")
    LevelDb = function() error("unexpected fallback") end
end
local ok, db = pcall(store.open, name)
if ok then
    if mode == "native" then
        assert(tiger_native_learning_lock(name) == false)
        assert(not pcall(tiger_native_learning_lock, "../unsafe"))
    end
    io.stdout:write("held\n"):flush()
    io.read("*l")
    db:close()
    db:close()
    if mode == "native" then
        local again = assert(tiger_native_learning_lock(name))
        again:close()
        again:close()
        assert(tiger_native_learning_lock(name))
        collectgarbage("collect")
        assert(tiger_native_learning_lock(name)):close()
    end
    io.stdout:write("released\n"):flush()
elseif tostring(db):find("自学习文件正在被其他进程使用", 1, true) then
    io.stdout:write("busy\n"):flush()
else
    error(db)
end
"""
    args = [host, profile, SHARED, LUA, "-", "native"]
    env = {"DYLD_LIBRARY_PATH": str(APP / "Frameworks"), "PATH": "/usr/bin:/bin"}

    def attempt(mode, expected):
        result = subprocess.run(args, cwd=profile, text=True, capture_output=True,
                                env=dict(env, TIGER_TEST_LOCK=mode), input="", timeout=15)
        assert result.returncode == 0 and result.stdout.strip() == expected, (
            mode, result.stdout, result.stderr[-500:])

    try:
        rime.write_bytes(original + probe.encode())
        for mode in ("native", "legacy"):
            with subprocess.Popen(args, cwd=profile, stdin=subprocess.PIPE, text=True,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                  env=dict(env, TIGER_TEST_LOCK=mode)) as holder:
                try:
                    assert select.select([holder.stdout], [], [], 15)[0], mode
                    assert holder.stdout.readline().strip() == "held", mode
                    attempt("native", "busy")
                    if mode == "native":
                        attempt("legacy", "busy")
                        attempt("native", "busy")
                finally:
                    output, err = holder.communicate("", timeout=15)
                    assert holder.returncode == 0 and output.strip() == "released", err[-500:]
        attempt("native", "held\nreleased")
        assert not (profile / "自学习-跨进程测试.txt").exists()
    finally:
        rime.write_bytes(original)
    print("learning lock: 新旧锁双向互斥，释放后可以重新打开")


def is_claw(build):
    cache = build / "CMakeCache.txt"
    if cache.is_file():
        for line in cache.read_text().splitlines():
            if line.startswith("TIGCITR_ENGINE:PATH="):
                return bool(line.partition("=")[2])
    return (build / "claw-import").is_file()


def check_schema(profile, installed):
    """检查实际部署结果，避免仅有翻译器时误判安装成功。"""
    schema = (profile / "build/tiger_sentence.schema.yaml").read_text()
    lines = [line.strip() for line in schema.splitlines()]
    assert "page_size: 9" in lines
    assert lines.count("- tiger_native_translator") == 1
    assert lines.count("- tiger_native_processor") == int(installed)


def trace_claw(init):
    # 记录成功返回的原生调用，避免 Lua 回退掩盖入口失效。
    with init.open("a") as f:
        f.write(r"""
local function traced(fn)
    return function(op, ...)
        local a, b = fn(op, ...)
        if a ~= nil then
            local file = assert(io.open("stage2.trace", "a"))
            file:write(op, "\n")
            file:close()
        end
        return a, b
    end
end
local hash = assert(tiger_native_learning_hash)
local reference = require("tiger_sentence_learning").hash
local bytes = ""
assert(hash(bytes) == reference(bytes))
for byte = 0, 255 do
    bytes = bytes .. string.char(byte)
    assert(hash(bytes) == reference(bytes))
end
tiger_native_learning_hash = function(data)
    local id = hash(data)
    assert(id == reference(data))
    local file = assert(io.open("stage2.trace", "a"))
    file:write("learning_hash\n")
    file:close()
    return id
end
local old_mark, old_bridge = correction_mark_state, zaoci_bridge
correction_mark_state = {get = function() return "★" end}
zaoci_bridge = {is_user_word = function(t) return t == "测试" end}
local c = tiger_native_display("reverse_candidate", {text="测试", correction_count=1}, 0, 6, "ceshi", {})
correction_mark_state, zaoci_bridge = old_mark, old_bridge
assert(c.comment == "★〔自造词〕" and c.preedit == "`ceshi")
local calls, pending = 0, {test={native=true}}
local notify = tiger_native_commit_callback(pending, "test", function() calls=calls+1 end, error)
local ctx = {input="`ni", get_commit_text=function() return "拟" end}
notify(ctx)
notify(ctx)
assert(calls == 1 and pending.test == nil)
local listener = tiger_native_listener
local count, saves, counts = 0, 0, {}
local notifier = {connect=function(_, cb)
    return {fire=cb, disconnect=function() count=count+1 end}
end}
local reverse = tiger_native_reverse
tiger_native_reverse = function(op, ...)
    if op == "save" then return false end
    return reverse(op, ...)
end
pending.test = {native=true, counts=counts, code="ni", first="你", texts={["拟"]=true}}
local conn = listener("connect", notifier, pending, "test", error, error,
    function() saves=saves+1 end, 8)
conn.fire(ctx)
conn.fire(ctx)
listener("disconnect", conn)
tiger_native_reverse = reverse
assert(counts.ni["拟"] == 1 and saves == 1 and count == 1)
tiger_native_listener = traced(listener)
local stream = tiger_native_stream
tiger_native_stream = function(op, ...)
    local file = assert(io.open("stage2.trace", "a"))
    file:write("stream_", op, "\n")
    file:close()
    return stream(op, ...)
end
tiger_native_display = traced(tiger_native_display)
tiger_native_reverse = traced(tiger_native_reverse)
tiger_native_frequency = traced(tiger_native_frequency)
tiger_native_query = traced(tiger_native_query)
""")


def check_frequency(host, profile, claw):
    init = profile / "rime.lua"
    original = init.read_bytes()
    if claw:
        trace = profile / "stage2.trace"
        trace_claw(init)
    freq = profile / "reverse_freq.txt"
    freq.write_text("hao\t好\t99\nbad row\n")
    replay(host, profile, "`ni \n", "native", "qp")
    assert freq.read_text() == "hao\t好\t99\nbad row\n"
    selected = replay(host, profile, "`ni\x1e\n`ni\n", "native", "qp")
    second = selected[2][5]
    assert set(freq.read_text().splitlines()) == {"hao\t好\t8", f"ni\t{second}\t1"}
    assert selected[3][-1] == "=" + second and selected[-1][4] == second, selected
    if claw:
        replay(host, profile, "zhhmn`ceshi\n`nihaozhhmn\n", "native", "qp")
        replay(host, profile, "`nihc\n", "native", "flypy")
        required = {
            "connect", "disconnect", "stream_reverse_candidate", "stream_mixed_candidate",
            "groups", "mixed_candidate", "reverse_candidate", "split", "filter", "accept",
            "load", "save", "convert", "forward", "reverse", "rank", "record", "learning_hash",
        }
        missing = required - set(trace.read_text().splitlines())
        assert not missing, f"未调用的原生入口 {sorted(missing)}"
        expected = replay(host, profile, "`ni\n", "native", "qp", switch=True)
        with init.open("a") as f:
            f.write(r"""
local display = tiger_native_display
tiger_native_display = function(op, item, ...)
    if op == "reverse_candidate" and item.text == "你" then error("test fallback") end
    return display(op, item, ...)
end
""")
        assert expected[-1][5] == "你", expected
        assert menu(replay(host, profile, "`ni\n", "native", "qp")) == menu(expected)
        init.write_bytes(original)
    for mode in ("native", "lua"):
        assert replay(host, profile, "`ni\n", mode, "qp")[-1][4] == second
    (profile / "reverse_freq.txt").unlink()
    print("反查首选不记、非首选调频与跨引擎重启恢复通过")


def check_buffered(host, profile):
    # 暂存模式由 Lua 负责。只剩内部标记时，Rime 会同时打上 abc 和 punct 标签。
    options = profile / "tiger_sentence.options.yaml"
    original = options.read_bytes()
    init = profile / "rime.lua"
    original_init = init.read_bytes()
    prefix = "beuegmmup2"
    keys = (prefix + "\b \n" + prefix + "\b\b\b \n" +
            prefix + "\b" * 5 + "zhhmn \n~\n")
    try:
        # 候选相同时也要检查空缓冲是否真正跳过了 Lua 滤镜。
        with init.open("a") as f:
            f.write(r"""
local filter = tiger_sentence_buffer_filter
local run_filter = filter.func
filter.func = function(input, env)
    local text = env.engine.context:get_property("tiger_sentence_buffered_text") or ""
    local log = assert(io.open("buffer.trace", "a"))
    log:write(text == "" and "empty\n" or "buffered\n")
    log:close()
    return run_filter(input, env)
end
""")
        options.write_text("options:\n  tiger_sentence_early_commit_to_preedit: true\n"
                           "  tiger_sentence_early_commit: true\n"
                           "  tiger_sentence_backspace_unit: character\n"
                           "  tiger_sentence_yin_scheme: yin_qp\n  yin: true\n")
        rows = replay(host, profile, keys, "early", unit="character")
        ref = replay(host, profile, keys, "early_lua", unit="character")
    finally:
        options.write_bytes(original)
        init.write_bytes(original_init)
    assert set((profile / "buffer.trace").read_text().splitlines()) == {"buffered"}
    assert menu(rows) == menu(ref) and set(routes(rows[:-1])) == {"lua"}
    assert not any("~" in field for row in rows[:-1] for field in row[3:]), rows
    assert [r[-1] for r in rows if r[-1].startswith("=")] == ["=她的美达", "=她的", "=虎码"]
    # 连续回删时只有末段、暂存前缀和空串，不能提前上屏或引入标点候选。
    edits = [r[3:] for r in rows if r[0].endswith("<BS>")]
    assert edits[-5:] == [["她的美 mu", "达"], ["她的美"], ["她的"], ["她"], [""]], edits
    assert rows[-1][3] == "~" and rows[-1][4].startswith("~"), rows[-1]
    print("暂存前缀显示、连续回删、空格提交与普通波浪号通过")


def check_pinyin_index(host, profile):
    """在临时目录中直接验证原生返回值，防止 Lua 回退掩盖索引损坏。"""
    init = profile / "rime.lua"
    source = init.read_bytes()
    paths = [profile / f"models/pinyin.codes.{ext}" for ext in ("idx", "dat", "pool")]
    assert all(p.is_file() and not p.is_symlink() and p.stat().st_nlink == 1 for p in paths)
    idx, dat, pool = paths
    original = {p: p.read_bytes() for p in paths}
    sample = "`nihao\nzhh`nihao\n"
    rows = replay(host, profile, sample, comments=True)
    copied = replay(host, profile, sample, comments=True, index_mmap=False)
    assert routes(rows) == routes(copied) and menu(rows) == menu(copied)
    assert {"mixed", "pinyin"} <= set(routes(rows))

    # Two keys on distant pages. Read the second one only after modifying
    # the pool. A cached first result alone would miss a stale mapping.
    header = struct.pack("<8sIIHHB", b"PCOD0001", 2, 2, 2, 1, 2)
    keys = header + b"".join(struct.pack("<24sIHxx", key, i, 1)
                             for i, key in enumerate((b"aa", b"bb")))
    records = struct.pack("<IHBxIHBx", 0, 3, 0, 131072, 3, 0)
    words = "你".encode().ljust(131072, b"\0") + "好".encode()
    probe = rb"""
local function query(code)
    local rows = tiger_native_query("pinyin", code, true, false, false, 200, 24, 48)
    if not rows then return "-" end
    return rows[1] and rows[1].text or "empty"
end
"""

    def check(body, expected):
        init.write_bytes(source + b"\n" + probe + body)
        actual = replay(host, profile, "")
        assert actual == [expected], (actual, expected)

    try:
        idx.unlink()
        fallback = replay(host, profile, "`nihao\n")
        assert set(routes(fallback)) == {"lua"} and fallback[-1][4] == "你好"
        for p, content in ((idx, keys), (dat, records), (pool, words)):
            p.write_bytes(content)
        for p, damaged in ((idx, keys[:19]), (idx, keys[:8] + b"\xff" * 4 + keys[12:]),
                           (idx, keys[:45] + b"\xff" * 4 + keys[49:]),
                           (dat, records[:-1]), (dat, b"\xff" * 4 + records[4:]),
                           (pool, b""), (pool, b"\0" * 3)):
            good = p.read_bytes()
            p.write_bytes(damaged)
            check(b'print(query("aa"))', ["-"])
            p.write_bytes(good)
        check(rb"""
local name = "models/pinyin.codes.pool"
local a = query("aa")
-- Atomic replacement must leave the active reader on its old inode.
assert(io.open(name .. ".new", "wb")):close()
assert(os.rename(name .. ".new", name))
print(a, query("bb"))
""", ["你", "好"])
        pool.write_bytes(words)
        pool.with_name(pool.name + ".fixed").write_bytes(words[:-3] + "对".encode())
        check(rb"""
local name = "models/pinyin.codes.pool"
local a = query("aa")
assert(io.open(name, "wb")):close()
local b = query("bb")
assert(os.rename(name .. ".fixed", name))
print(a, b, query("bb"))
""", ["你", "-", "对"])
    finally:
        init.write_bytes(source)
        for p, content in original.items():
            p.write_bytes(content)
    print("拼音索引映射与整读一致，缺失回退、越界、截断、原子替换和修复通过")


def check_claw_validation(host, profile):
    """破坏临时模型最后一阶的桶偏移和索引键，验证预读后仍逐项校验。"""
    path = profile / "models/sentence-fivegram-mobile.bin"
    assert not path.is_symlink() and path.stat().st_nlink == 1
    with path.open("r+b") as model:
        def read_u64(offset):
            model.seek(offset)
            return struct.unpack("<Q", model.read(8))[0]

        assert model.read(8) == b"TCSKNM03"
        pointer = read_u64(64 + 3 * 24) + 255 * 40 + 16
        index = read_u64(pointer)
        for offset, size in ((pointer, 8), (index, 2)):
            model.seek(offset)
            saved = model.read(size)
            assert len(saved) == size
            try:
                model.seek(offset)
                model.write(b"\xff" * size)
                model.flush()
                assert routes(replay(host, profile, "z\n")) == ["lua"]
            finally:
                model.seek(offset)
                model.write(saved)
                model.flush()
    assert routes(replay(host, profile, "z\n")) == ["native"]
    print("model: 末桶越界和无效索引均被拒绝，恢复后重新走原生")


def check_claw_sessions(host, profile):
    """两个会话可共享基础词典，不能按会话内的修订号共享个人词。"""
    init = profile / "rime.lua"
    original = init.read_bytes()
    try:
        with init.open("a") as out:
            out.write(r"""
local sessions = 0
tiger_claw_snapshot = function(env)
    local c = env.engine.context
    if c:get_property("_claw_revision") == "" then
        sessions = sessions + 1
        local word = ({"芝士虎整", "测试词语"})[sessions]
        local data = word and ("p3\n16\nW\tzzxx\t" .. word .. "\t\n1\tabcd\t测试\t\t") or ""
        c:set_property("_claw_data", data)
        c:set_property("_claw_revision", "1")
    end
    return true
end
""")
        phrase = "zzxx`nihao\n"
        keys = phrase + ("@peer\n" + phrase) * 2 + "@new_session\n" + phrase
        rows = replay(host, profile, keys, "native", "qp")
        assert len(rows) == 4 * (len(phrase) - 1)
        for i, word in enumerate(("芝士虎整", "测试词语", "芝士虎整", None)):
            base = i * (len(phrase) - 1)
            direct, mixed = rows[base+3], rows[base+len(phrase)-2]
            assert direct[2] == "native" and mixed[2] == "mixed", (direct, mixed)
            for candidate in ("芝士虎整", "测试词语"):
                assert (candidate in direct[4:]) == (candidate == word), direct
                assert (candidate + "你好" in mixed[4:]) == (candidate == word), mixed
    finally:
        init.write_bytes(original)
    keys = "tqtq\n@peer\n@full\ntqtq\n@peer\n@native\ntqtq\n@new_session\ntqtq\n"
    rows = replay(host, profile, keys)
    assert set(routes(rows)) == {"native"}
    assert ["靐" in row[4:] for row in rows[3::4]] == [False, True, False, False]
    print("Claw 重建会话、双会话字集与同修订号个人词隔离通过")


def check_claw_replacement(host, profile):
    """旧会话仍存活时，原子替换为同长度、同 mtime 的坏文件，再恢复。"""
    env = {"DYLD_LIBRARY_PATH": str(APP / "Frameworks"), "PATH": "/usr/bin:/bin"}
    with tempfile.TemporaryFile() as log, subprocess.Popen(
            [host, profile, SHARED, LUA, "-", "native"], cwd=profile, env=env,
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=log, text=True) as proc:
        def key(control=""):
            proc.stdin.write(control + "z\n")
            proc.stdin.flush()
            if not select.select([proc.stdout], [], [], 15)[0]:
                raise TimeoutError("会话回放无响应")
            row = proc.stdout.readline().rstrip("\n").split("\t")
            assert len(row) >= 4 and row[0] == "z", row
            return row[2:]

        try:
            baseline = key()
            assert baseline[0] == "native"
            for name in ("claw.tcd", "claw-extra.tcd", "models/sentence-fivegram-mobile.bin",
                         "models/tiger_sentence.lexical.bin", "tiger_sentence.common_characters.txt",
                         "tiger_sentence.full_code_whitelist.txt"):
                path = profile / name
                stat = path.stat()
                assert not path.is_symlink() and stat.st_nlink == 1
                saved, broken = path.with_suffix(".saved"), path.with_suffix(".broken")
                with broken.open("xb") as file:
                    file.write(b"#")
                    file.truncate(stat.st_size)
                os.utime(broken, ns=(stat.st_atime_ns, stat.st_mtime_ns))
                os.link(path, saved)
                try:
                    broken.replace(path)
                    assert key("@peer\n@new_session\n")[0] == "lua", name
                    assert key("@peer\n") == baseline, name
                finally:
                    saved.replace(path)
                assert key("@new_session\n") == baseline, name
            proc.communicate(timeout=15)
            assert proc.returncode == 0
            log.seek(0)
            assert log.read().count(b"claw disabled:") == 6
        finally:
            if proc.poll() is None:
                proc.kill()
    print("Claw 同路径同长度同时间戳替换、旧会话继续使用和修复后重开通过")


def check_claw(host, profile):
    check_claw_sessions(host, profile)
    check_claw_replacement(host, profile)
    check_claw_validation(host, profile)
    # 同一会话切换纠错和字集，防止复用词库时带入上个模式的候选或注释。
    modes = ("native", "weak", "medium", "strong", "full", "strong_full", "weak_full", "native")

    def switches(suffix):
        keys = "".join(f"@{mode}{suffix}\ntqtq\nqduujhi\nkispfidy\n" for mode in modes)
        return replay(host, profile, keys, comments=True)

    rows, ref = switches(""), switches("_lua")
    assert set(routes(rows)) == {"native"} and set(routes(ref)) == {"lua"}
    assert menu(rows) == menu(ref), [(x, y) for x, y in zip(rows, ref) if x[3:] != y[3:]]
    rare = [row for row in rows if row[0] == "tqtq"]
    assert ["靐" in row[4:] for row in rare] == ["full" in mode for mode in modes]
    corrected = [row for row in rows if row[0] == "qduujhi"]
    assert ["✨" in row[4] for row in corrected] == [m not in ("native", "full") for m in modes]
    print("Claw 同一会话切换字集、纠错档位并切回常用字集通过")

    # 连续回删时锁定第一次的末段长度。补码打断连续回删。
    edits = "zhhmnzhhmn\b\b\b\nzhhmn\bn\bn\n"
    for unit, expected in (("code", "zhh mn zh"), ("character", "zhh"),
                           ("code_then_character", "zhh mn")):
        rows = replay(host, profile, edits, "early", unit=unit)
        assert all(r[2] == "native" for r in rows), rows
        assert rows[12][3] == expected, (unit, rows[12])
        ref = replay(host, profile, edits, "early_lua", unit=unit)
        assert menu(rows) == menu(ref), (unit, [(x,y) for x,y in zip(rows,ref) if x[3:]!=y[3:]])

    # 选重键也能让前缀达到提交条件。回删只能影响尚未提交的末段。
    for selector in ("2", ";"):
        keys = "beuegmmup" + selector + "\b \n"
        rows = replay(host, profile, keys, "early", unit="character")
        ref = replay(host, profile, keys, "early_lua", unit="character")
        assert all(r[2] == "native" for r in rows), rows
        assert menu(rows) == menu(ref), (selector, rows[-3:], ref[-3:])
        assert rows[-3][3:] == ["mu p" + selector, "达起来", "=美"], rows[-3:]
        assert rows[-2][3:] == ["mu", "达"] and rows[-1][-1] == "=达", rows[-2:]

    # 纠错时保留概率提前上屏，禁止空码顶屏、纠错首选和搜索耗尽触发误提交。
    combined = "zhhmn\bn \nqduujhi\nkispfidy\njaefmfmvqcbzl \nbeuegmmup \n"
    for mode in ("weak_early", "medium_early", "strong_early", "strong_early_full"):
        rows = replay(host, profile, combined, mode, unit="code_then_character")
        ref = replay(host, profile, combined, mode + "_lua", unit="code_then_character")
        assert all(r[2] == "native" for r in rows), (mode, rows)
        assert menu(rows) == menu(ref), (mode, [(x,y) for x,y in zip(rows,ref) if x[3:]!=y[3:]])
        assert any("✨" in str(r[4:]) for r in rows)
        assert any(r[0].startswith("beu") and not r[0].endswith(" ") and
                   r[-1].startswith("=") for r in rows), (mode, rows[-10:])
        assert any(r[-1] == "=今天天气不错" for r in rows)
    print("Claw: 三种回删、选重、纠错与提前上屏逐键回放通过")

    words = profile / "custom_phrase.txt"
    journal = profile / "自学习-tiger_sentence.txt"
    words.write_text("芝士虎整\tzzxx\t100\n")
    journal.write_text("")
    phrase = "zzxx`nihao"
    for mode in ("native", "full"):
        row = replay(host, profile, phrase + "\n", mode, "qp")[-1]
        assert row[2] == "mixed" and row[4] == "芝士虎整你好", row
    replay(host, profile, "zzxx\t\n", "native", "qp")
    assert "学习\t" not in journal.read_text()
    feedback = replay(host, profile, "zzxx\t \nzzxx\n" + phrase + "\n", "native", "qp")
    assert feedback[5][2] == "native" and feedback[5][-1] == "=哥危", feedback
    assert feedback[9][2] == "native" and feedback[9][4] == "哥危", feedback
    assert feedback[-1][2] == "mixed" and feedback[-1][4] == "哥危你好", feedback
    assert journal.read_text().count("\n学习\t") == 1
    assert replay(host, profile, phrase + "\n", "native", "qp")[-1][4] == "哥危你好"
    assert replay(host, profile, phrase + "\n", "lua", "qp")[-1][4] == "哥危你好"
    # 旧插件缺少规则标识入口或入口出错时，仍使用相同的学习记录。
    init = profile / "rime.lua"
    original = init.read_bytes()
    for replacement in ("nil", 'function() error("test fallback") end', 'function() return "bad" end'):
        init.write_bytes(original + f"\ntiger_native_learning_hash = {replacement}\n".encode())
        row = replay(host, profile, "zzxx\n", "native", "qp")[-1]
        assert row[2] == "native" and row[4] == "哥危", (replacement, row)
    init.write_bytes(original)
    words.unlink()
    journal.unlink()
    print("personal: 原生个人词、取消、Tab 确认、即时排序与重启恢复通过")


def check_standalone(host, profile):
    early = replay(host, profile, "zhhmn\n", "early")
    assert routes(early) == ["lua"] * 5 and early[-1][4] == "虎码"
    assert menu(early) == menu(replay(host, profile, "zhhmn\n", "early_lua"))
    words = profile / "custom_phrase.txt"
    words.write_text("芝士虎整\tzzxx\t100\n")
    personal = replay(host, profile, "zzxx\n")
    assert routes(personal) == ["lua"] * 4 and personal[-1][4] == "芝士虎整"
    assert menu(personal) == menu(replay(host, profile, "zzxx\n", "lua"))
    words.unlink()
    print("独立版提前上屏与个人词回退 Lua 通过")


def identity(path):
    s = path.stat()
    return s.st_ino, s.st_mtime_ns, s.st_size


def check_reinstall(profile, loader, install, claw):
    plugin = profile / loader.name
    model = profile / "models/sentence-fivegram-mobile.bin"
    dictionaries = [profile / name for name in ("claw.tcd", "claw-extra.tcd", "claw-full.tcd")]
    tracked = [plugin, model] + (dictionaries if claw else [])
    stamps = {p: identity(p) for p in tracked}
    model_digest = installer.digest(model)
    if claw:
        state = profile / installer.DICT_STATE
        before = identity(state)
        os.utime(profile / "tiger_sentence.codes.txt", None)
    install()
    assert all(identity(p) == stamps[p] for p in tracked)
    if claw:
        assert identity(state) == before, "只改时间不应触发重编译"
        normal, extra, full = dictionaries
        data = extra.read_bytes()
        supp = profile / "tiger_sentence.supplement.txt"
        stamp = supp.stat()
        original = supp.read_bytes()
        changed = original.replace(b"3000", b"4000", 1)
        assert changed != original
        for text in (changed, original):
            supp.write_bytes(text)
            os.utime(supp, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
            install()
            assert (extra.read_bytes() == data) == (text == original)
            assert all(identity(p) == stamps[p] for p in (normal, full, plugin))
        extra.write_bytes(b"\0" * len(data))
        extra_stamp = identity(extra)
        install()
        assert extra.read_bytes() == data and identity(extra)[0] != extra_stamp[0]
        extra.unlink()
        install()
        assert extra.read_bytes() == data and identity(normal) == stamps[normal]

        # 没有编译器时从发行包复制，沿用相同内容，覆盖差异文件。
        with tempfile.TemporaryDirectory(dir=profile.parent) as tmp:
            bundle = Path(tmp)
            for path in dictionaries:
                shutil.copy2(path, bundle / path.name)
            before = [identity(p) for p in dictionaries]
            def bundled():
                assert installer.ensure_claw_dicts(profile, bundle / loader.name, bundle / "absent")
            bundled()
            assert [identity(p) for p in dictionaries] == before
            extra.write_bytes(b"bad")
            bundled()
            assert extra.read_bytes() == data and identity(extra)[0] != before[1][0]
        print("词典复用、同时间戳内容变更、损坏或缺失修复与捆绑词典通过")

    # 同长度、同时间戳但字节不同仍必须原子替换，老文件句柄不能被改写。
    original = plugin.read_bytes()
    stamp = plugin.stat()
    damaged = original[:-1] + bytes([original[-1] ^ 1])
    plugin.write_bytes(damaged)
    os.utime(plugin, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
    with plugin.open("rb") as old:
        install()
        assert plugin.stat().st_ino != os.fstat(old.fileno()).st_ino
        assert plugin.read_bytes() == original and old.read() == damaged
    plugin.chmod(0o666)
    install()
    assert plugin.stat().st_mode & 0o777 == loader.stat().st_mode & 0o777
    plugin.unlink()
    plugin.symlink_to(loader)
    install()
    assert not plugin.is_symlink() and plugin.read_bytes() == original
    assert identity(model) == stamps[model] and installer.digest(model) == model_digest
    print("同版沿用插件与模型，差异插件、异常权限及符号链接原子替换通过")


def check_lua_cache(host, profile):
    cache = profile / installer.LUA_CACHE
    source = profile / "lua/number.lua"
    record = cache / "number.luac"
    other = cache / "tiger_sentence.luac"
    private = profile / "lua/input_stats_cache_test.lua"
    trace = profile / "cache.trace"
    initial = source.read_bytes()
    assert initial.startswith(b"\xef\xbb\xbf")
    probe = b'''local name, file = ...
assert(name == "number" and file == rime_api.get_user_data_dir() .. "/lua/number.lua")
assert(debug.getinfo(1, "S").source == "@" .. file)
assert(require("input_stats_cache_test") == 42)
local probe = assert(io.open(rime_api.get_user_data_dir() .. "/cache.trace", "a"))
probe:write("VALUE"):close()
'''
    private.write_text("return 42\n")
    assert other.is_file() and record.is_file()
    assert cache.stat().st_mode & 0o777 == 0o700
    assert all(p.stem in installer.LUA_MODULES.split() and p.stat().st_mode & 0o777 == 0o600
               for p in cache.iterdir())
    unchanged = identity(other)

    def run():
        assert routes(replay(host, profile, "z\n")) == ["native"]

    def edit(value):
        source.write_bytes(initial[:3] + probe.replace(b"VALUE", value) + initial[3:])

    try:
        edit(b"A")
        run()
        assert trace.read_bytes() == b"A" and not (cache / (private.stem + ".luac")).exists()
        stamp = source.stat()
        first = identity(record)
        run()
        assert identity(record) == first
        edit(b"B")
        os.utime(source, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
        assert source.stat().st_size == stamp.st_size
        run()
        assert trace.read_bytes() == b"AAB" and identity(record)[0] != first[0]
        assert identity(other) == unchanged
        good = record.read_bytes()
        for bad in (good[:10], good[:-1] + bytes([good[-1] ^ 1]), other.read_bytes()):
            record.write_bytes(bad)
            run()
            assert record.read_bytes() == good
        record.unlink()
        record.symlink_to(other)
        run()
        assert not record.is_symlink() and record.read_bytes() == good and identity(other) == unchanged
        record.unlink()
        assert routes(replay(host, profile, "z\n", lua_cache=False)) == ["native"]
        assert not record.exists()
        for mode in (0o500, 0o755):
            cache.chmod(mode)
            run()
            assert not record.exists()
        cache.chmod(0o700)
        # 两个宿主同时加载模块。首键还会竞争自学习独占锁，单独验证其路由。
        with ThreadPoolExecutor(2) as workers:
            assert list(workers.map(lambda _: replay(host, profile, ""), range(2))) == [[], []]
        assert record.read_bytes() == good and not list(cache.glob(".tmp-*"))
        assert trace.read_bytes() == b"AA" + b"B" * 10
    finally:
        cache.chmod(0o700)
        private.unlink()
        source.write_bytes(initial)
    run()
    print("Lua 缓存命中、源码等长改动、调试路径、统计排除、损坏回退、权限及并发通过")


def main(build):
    claw = is_claw(build)
    host = build / "tiger-host"
    loader = build / "user/libtiger-native.dylib"
    for path in (host, loader):
        if not path.exists():
            sys.exit(f"缺少 {path}")

    with tempfile.TemporaryDirectory() as tmp:
        profile = Path(tmp) / "用户 目录"
        stage_clean_profile(profile)
        (profile / "tiger_sentence.options.yaml").write_text(
            "options:\n  tiger_sentence_yin_scheme: yin_qp\n  yin: true\n"
            "  tiger_sentence_early_commit: false\n")

        # Partial user wiring plus an unrelated user patch exercises merging,
        # repeated installation, and safe removal of only installer-owned lines.
        # A UTF-8 BOM must stay at byte zero. Preserve CRLF and the missing
        # final newline in the user's files across reinstall and removal.
        rime = profile / "rime.lua"
        original_rime = rime.read_text(encoding="utf-8-sig").replace("\n", "\r\n").encode("utf-8-sig")
        rime.write_bytes(original_rime)
        custom_path = profile / "tiger_sentence.custom.yaml"
        original_custom = (
            "# user's existing settings\r\npatch:\r\n"
            '    "menu/page_size": 9\r\n'
            '    "engine/translators/@before 1": "tiger_native_translator"').encode("utf-8-sig")
        custom_path.write_bytes(original_custom)
        custom_path.chmod(0o640)
        deploy(profile)
        check_schema(profile, installed=False)

        sample = "zhhmn\nzhhmn \n`nihao\n"
        installed = profile / "libtiger-native.dylib"

        def install():
            subprocess.run([sys.executable, str(HERE / "install.py"),
                            "--user-dir", str(profile), "--source", str(loader)],
                           check=True, capture_output=True)
            deploy(profile)
            check_schema(profile, installed=True)
            assert custom_path.stat().st_mode & 0o777 == 0o640

        def uninstall():
            subprocess.run([sys.executable, str(HERE / "install.py"),
                            "--user-dir", str(profile), "--remove"],
                           check=True, capture_output=True)
            deploy(profile)
            check_schema(profile, installed=False)

        # 1. 干净目录：没有插件时就是纯 Lua，行为不能变
        rows = replay(host, profile, sample)
        assert routes(rows) == ["lua"] * len(sample.replace("\n", ""))
        baseline = menu(rows)
        print("baseline: 无插件时全部走 Lua，基准分页为 9")

        # 2. 只写用户目录
        install()
        custom_text = custom_path.read_text(encoding="utf-8")
        assert '"menu/page_size": 9' in custom_text
        assert custom_text.count("tiger_native_translator") == 1
        assert custom_text.count("tiger_native_processor") == 1
        status = subprocess.run(
            [sys.executable, str(HERE / "install.py"), "--user-dir", str(profile), "--status"],
            check=True, capture_output=True, text=True).stdout
        assert "翻译器接线：是" in status and "处理器接线：是" in status
        check_learning_lock(host, profile)
        check_lua_cache(host, profile)
        check_pinyin_index(host, profile)
        rows = replay(host, profile, sample)
        assert menu(rows) == baseline, (
            "候选必须与 Lua 完全一致",
            [(i, a, b) for i, (a, b) in enumerate(zip(menu(rows), baseline)) if a != b],
            len(menu(rows)), len(baseline),
        )
        assert routes(rows)[:5] == ["native"] * 5, rows
        assert rows[4][4] == "虎码"
        assert rows[10][-1] == "=虎码"
        assert rows[-1][2] == "pinyin" and rows[-1][4] == "你好"
        cases = "zhhmn`ceshi \nt`nihao\nzhh`nihao`ceshi\n`fancha\n`nihao2\n"
        mixed = replay(host, profile, cases)
        assert menu(mixed) == menu(replay(host, profile, cases, "lua"))
        assert any(r[2] == "mixed" and r[4] == "虎码测试" for r in mixed if len(r)>4)
        assert any(r[-1] == "=虎码测试" for r in mixed)
        for scheme in ("flypy", "zrm", "mspy", "sogou"):
            keys = "`nihc" if scheme == "flypy" else "`nihk"
            (profile / "tiger_sentence.options.yaml").write_text(
                f"options:\n  tiger_sentence_yin_scheme: yin_{scheme}\n  yin: true\n")
            sample_keys = keys + "\nzhh" + keys + "\n"
            if scheme == "flypy":
                sample_keys += "`jiyubeuegmmup\nje`jiyubeuegmmup\n"
            native = replay(host, profile, sample_keys, "native", scheme)
            lua = replay(host, profile, sample_keys, "lua", scheme)
            assert menu(native) == menu(lua), (scheme, menu(native), menu(lua))
            assert native[4][2] == "pinyin" and native[4][4] == "你好", (scheme, native)
            assert native[-1][2] == "mixed", (scheme, native)
        (profile / "tiger_sentence.options.yaml").write_text(
            "options:\n  tiger_sentence_yin_scheme: yin_qp\n  yin: true\n")
        rare = "tqtq`nihao\n"
        full = replay(host, profile, rare, "full", "qp")
        assert full[-1][2] == "mixed" and any("靐" in t for t in full[-1][4:]), full
        assert menu(full)[4:] == menu(replay(host, profile, rare, "full_lua", "qp"))[4:]
        print("user dir: 虎码、五种反查、双向混输与全字集回放一致")

        check_frequency(host, profile, claw)
        check_buffered(host, profile)
        if claw:
            check_claw(host, profile)
        else:
            check_standalone(host, profile)

        check_reinstall(profile, loader, install, claw)
        assert menu(replay(host, profile, sample)) == baseline

        # 3. 插件损坏 → 回退
        installed.write_bytes(b"not a mach-o")
        deploy(profile)
        rows = replay(host, profile, sample)
        assert menu(rows) == baseline and routes(rows) == ["lua"] * len(rows)
        print("corrupt: 自动回退 Lua，候选一致")

        # 4. 保留组件接线和加载块，只移除插件文件。
        installed.unlink()
        rows = replay(host, profile, sample)
        assert menu(rows) == baseline and routes(rows) == ["lua"] * len(rows)
        print("missing: 自动回退 Lua，候选一致")

        # 5. 重新安装 → 恢复
        install()
        rows = replay(host, profile, sample)
        assert menu(rows) == baseline and routes(rows)[:5] == ["native"] * 5
        print("restore: 重新启用原生路径")

        # Plugins built for another architecture or librime minor must not
        # register components, and all keys must return to the Lua route.
        for label, fixture in (
            ("architecture mismatch", build / "user/libtiger-native-x86_64.dylib"),
            ("ABI mismatch", build / "user/libtiger-native-rime17.dylib"),
        ):
            if not fixture.exists():
                continue
            subprocess.run([sys.executable, str(HERE / "install.py"),
                            "--user-dir", str(profile), "--source", str(fixture)],
                           check=True, capture_output=True)
            deploy(profile)
            rows = replay(host, profile, sample)
            assert menu(rows) == baseline and routes(rows) == ["lua"] * len(rows), (label, rows)
            print(f"{label}: 拒绝加载并回退 Lua，候选一致")
            install()

        # 6. 重复安装不叠加加载块
        before = rime.read_bytes()
        custom_before = custom_path.read_bytes()
        assert before.startswith(b"\xef\xbb\xbf-- >>> tiger_native_loader")
        assert before.count(b"-- >>> tiger_native_loader") == 1
        assert b"\n" not in (before + custom_before).replace(b"\r\n", b"")
        stamp_before = custom_path.stat().st_mtime_ns
        for _ in range(2):
            subprocess.run([sys.executable, str(HERE / "install.py"),
                            "--user-dir", str(profile), "--source", str(loader)],
                           check=True, capture_output=True)
        assert rime.read_bytes() == before
        assert custom_path.read_bytes() == custom_before
        assert custom_path.stat().st_mtime_ns == stamp_before
        deploy(profile)
        assert routes(replay(host, profile, sample))[:5] == ["native"] * 5
        print("idempotent: 重复安装只保留一份加载块")

        # 7. 移除后回到 Lua，rime.lua 恢复原样
        uninstall()
        assert not (profile / installer.LUA_CACHE).exists()
        assert not (profile / installer.DICT_STATE).exists()
        rows = replay(host, profile, sample)
        assert menu(rows) == baseline and routes(rows) == ["lua"] * len(rows)
        assert rime.read_bytes() == original_rime
        assert custom_path.read_bytes() == original_custom
        print("remove: 回到 Lua，用户补丁、UTF-8 文件头和换行逐字节还原")

        # 旧版安装器复制了文件时间，源码已接线但部署产物缺处理器。
        stamp = custom_path.stat()
        custom_path.write_bytes(custom_before)
        os.utime(custom_path, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
        install()
        assert custom_path.read_bytes() == custom_before
        uninstall()
        print("repair: 重装修复旧时间戳导致的处理器缺失")

        # Reject ambiguous patches before replacing any user file.
        rime.write_text("user rime.lua sentinel\n")
        installed.write_bytes(b"user plugin sentinel")
        for contents, reason in (
            ('patch: { "menu/page_size": 9 }\n', "行内 patch"),
            ("patch: {}\n'patch': {}\n", "多个顶层 patch"),
            ("patch:\n  'engine/processors/@before 4': user_processor\n", "已被其他组件占用"),
            ('{patch: {"menu/page_size": 9}}\n', "顶格"),
        ):
            custom_path.write_text(contents)
            rejected = subprocess.run(
                [sys.executable, str(HERE / "install.py"), "--user-dir", str(profile),
                 "--source", str(loader)], capture_output=True, text=True)
            assert rejected.returncode != 0 and reason in rejected.stderr, rejected.stderr
            assert custom_path.read_text() == contents
            assert rime.read_text() == "user rime.lua sentinel\n"
            assert installed.read_bytes() == b"user plugin sentinel"
        print("preflight: 行内、重复或存在键冲突的 patch 在写入前拒绝，现有文件不变")

    print("用户目录加载路径全部通过")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    main(Path(sys.argv[1]).resolve())
