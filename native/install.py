#!/usr/bin/env python3
"""把用户目录版原生引擎装进一个 Rime 用户目录，或从中移除。

只写用户目录，不动前端应用包：插件是一个普通 .dylib，由 rime.lua 用
package.loadlib 加载。缺少插件、架构不匹配、librime 版本不符时，
loadlib 失败，方案自动回退到原来的 Lua 引擎。

用法：
    python3 native/install.py --user-dir ~/Library/Rime            # 安装
    python3 native/install.py --user-dir ~/Library/Rime --remove   # 移除
    python3 native/install.py --user-dir ~/Library/Rime --status   # 查看
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
SOURCES = (
    HERE / "libtiger-native.dylib",             # 随发行包附带的预编译版
    HERE / "build/user/libtiger-native.dylib",  # 本地构建目录
)
MARKER = "tiger_native_loader"
BLOCK_BEGIN = "-- >>> tiger_native_loader (managed by native/install.py)"
BLOCK_END = "-- <<< tiger_native_loader"

# 只缓存随方案提供的模块。不要扫描用户目录中的存档、个人脚本或第三方模块。
LUA_CACHE = "build/.tiger-native-lua"
LUA_MODULES = """
calculator_translator chaifen charset_comment_filter core2022_filter db exe
input_statistics input_statistics_proc key_counter number option_persist
pinyin_keymaps reverse_freq set_schema shijian2 tiger_kf tiger_mixed tiger_pinyin_map
tiger_sentence tiger_sentence_aux_filter tiger_sentence_backspace tiger_sentence_cache
tiger_sentence_characters tiger_sentence_common_data tiger_sentence_correction
tiger_sentence_dispatch tiger_sentence_features tiger_sentence_fivegram
tiger_sentence_learning tiger_sentence_learning_text tiger_sentence_lexical
tiger_sentence_ngram tiger_sentence_pinyin tiger_sentence_pinyin_index
tiger_sentence_proc_dispatch tiger_symbol_select tiger_zaoci unicode_display
userdb yin_full yin_pick
"""

SNIPPET = f"""{BLOCK_BEGIN}
-- Keep every host-dependent operation inside pcall. Some frontends replace
-- package.loadlib or expose a different rime_api surface.
local function tiger_native_log(message)
  pcall(function() io.stderr:write("tiger_native: " .. tostring(message) .. "\\n") end)
end
pcall(function()
  local user_dir = rime_api.get_user_data_dir()
  local path = user_dir .. "/libtiger-native.dylib"
  local file = io.open(path, "rb")
  if not file then return end
  file:close()
  local loader, err = package.loadlib(path, "luaopen_tiger_native_plugin")
  if type(loader) ~= "function" then
    if err then tiger_native_log(err) end
    return
  end
  local ok, info = pcall(loader)
  if not ok then
    tiger_native_log(info)
  elseif type(info) ~= "table" or not info.active then
    tiger_native_log(type(info) == "table" and info.reason or "invalid loader result")
  elseif type(info.lua_cache) == "function" and _VERSION == "Lua 5.4" then
    local fetch = info.lua_cache(user_dir)
    if not fetch then return end
    local modules = {{}}
    for name in ([[{LUA_MODULES}]]):gmatch("%S+") do modules[name] = true end
    local first = user_dir .. "/lua/?.lua;"
    -- Keep preload first. Defer to Lua if the user changes search precedence.
    table.insert(package.searchers, 2, function(name)
      if not modules[name] or package.path:sub(1, #first) ~= first then return end
      local ok, chunk, filename = pcall(fetch, name)
      if ok and chunk then return chunk, filename end
    end)
  end
end)
{BLOCK_END}"""

# 方案接线：把原生组件插到现有链路里，顺序与 prepare_host.py 的实验版一致。
PATCH_BEGIN = "# >>> tiger_native (managed by native/install.py)"
PATCH_END = "# <<< tiger_native"
PATCH_KEY = re.compile(r"""^\ufeff?(?:patch|"patch"|'patch')[ \t]*:""")
PATCH_ENTRIES = {
    "tiger_native_translator": "engine/translators/@before 1",
    "tiger_native_processor": "engine/processors/@before 4",
}


def read_user_text(path):
    # Path.read_text() turns CRLF into LF, changing every user-authored line.
    return path.read_bytes().decode("utf-8") if path.exists() else ""


def line_break(text):
    match = re.search(r"\r\n?|\n", text)
    return match[0] if match else "\n"


def strip_block(text):
    """移除已安装的加载块，保留其余内容原样。"""
    while BLOCK_BEGIN in text:
        start = text.index(BLOCK_BEGIN)
        stop = text.index(BLOCK_END, start) + len(BLOCK_END)
        if text.startswith("\r\n", stop):
            stop += 2
        elif stop < len(text) and text[stop] in "\r\n":
            stop += 1
        text = text[:start] + text[stop:]
    return text


def with_loader(text):
    # Lua only accepts a UTF-8 BOM at the start of a file. Strip the old
    # snippet first, including ones an earlier installer put before the BOM.
    body = strip_block(text)
    bom = "\ufeff" if body.startswith("\ufeff") else ""
    snippet = (SNIPPET + "\n").replace("\n", line_break(body))
    return bom + snippet + body[len(bom):]


def _remove_managed_patch(text):
    lines = text.splitlines(keepends=True)
    while True:
        start = next((i for i, line in enumerate(lines)
                      if line.strip() == PATCH_BEGIN), None)
        if start is None:
            break
        stop = next((i for i in range(start + 1, len(lines))
                     if lines[i].strip() == PATCH_END), None)
        if stop is None:
            raise ValueError("原生接线开始标记缺少结束标记")
        if start and not lines[stop].endswith(("\r", "\n")):
            # The block inherited the user's unterminated last line.
            lines[start - 1] = lines[start - 1].rstrip("\r\n")
        del lines[start:stop + 1]
    return _empty_patch_as_flow_map("".join(lines))


def _empty_patch_as_flow_map(text):
    lines = text.splitlines(keepends=True)
    for i, line in enumerate(lines):
        key = PATCH_KEY.match(line)
        if not key or line[key.end():].split("#", 1)[0].strip():
            continue
        has_value = False
        for child in lines[i + 1:]:
            stripped = child.strip()
            if not stripped or stripped.startswith("#"):
                continue
            if not child[:1].isspace():
                break
            has_value = True
        if not has_value:
            lines[i] = key.group() + " {}" + line[key.end():]
    return "".join(lines)


def strip_patch(text):
    """移除脚本接线，其他 patch 键和值保持原样。"""
    return _remove_managed_patch(text)


def _patch_components(text):
    components = set()
    for line in text.splitlines():
        code = line.split("#", 1)[0].strip()
        match = re.search(r"""(?:^-\s+|:\s*)(["']?)(tiger_native_\w+)\1$""", code)
        if match and match[2] in PATCH_ENTRIES:
            components.add(match[2])
    return components


def _merge_patch(text, wired):
    """在现有 root patch 映射里插入缺少的接线，不覆盖用户配置。"""
    text = _remove_managed_patch(text)
    lines = text.splitlines(keepends=True)
    patches = [i for i, line in enumerate(lines) if PATCH_KEY.match(line)]
    if len(patches) > 1:
        raise ValueError("custom.yaml 中有多个顶层 patch，请先合并")
    if patches:
        index = patches[0]
        line = lines[index]
        key = PATCH_KEY.match(line)
        value = line[key.end():].split("#", 1)[0].strip()
        if value and not re.fullmatch(r"\{\s*\}", value):
            raise ValueError("custom.yaml 使用非空行内 patch 映射，请先改成多行 YAML patch")
    # Existing user entries also count. Remove the old managed block first,
    # then rebuild only the entries that are still absent.
    wired = set(wired) | _patch_components(text)
    missing = set(PATCH_ENTRIES) - wired
    if not missing:
        return text
    newline = line_break(text)
    if not patches:
        first = next((line.lstrip("\ufeff") for line in lines
                      if line.strip() and not line.lstrip("\ufeff \t").startswith(("#", "---"))), "")
        if first.lstrip().startswith(("{", "[")) or PATCH_KEY.match(first.lstrip()):
            raise ValueError("custom.yaml 请使用顶格的多行 YAML patch")
        if text and not text.endswith(newline):
            text += newline
        if text and not text.endswith(newline * 2):
            text += newline
        lines = [text, "patch:" + newline]
        index = 1
    elif value:
        lines[index] = key.group() + re.sub(r"^[ \t]*\{\s*\}", "", line[key.end():])
    end = index + 1
    indent = None
    while end < len(lines):
        candidate = lines[end]
        if candidate.strip() and not candidate.lstrip().startswith("#"):
            if not candidate[:1].isspace():
                break
            if indent is None:
                if candidate.lstrip().startswith(("{", "[", "- ")):
                    raise ValueError("custom.yaml 使用行内 patch 或列表，请先改成多行 YAML patch")
                indent = candidate[:len(candidate) - len(candidate.lstrip())]
            key_name = candidate.partition(":")[0].strip().strip("'\"")
            if key_name in (PATCH_ENTRIES[name] for name in missing):
                raise ValueError(f"custom.yaml 中的 {key_name} 已被其他组件占用")
        end += 1
    terminated = lines[end - 1].endswith(("\r", "\n"))
    if not terminated:
        lines[end - 1] += newline
    entries = [f'"{key}": {name}' for name, key in PATCH_ENTRIES.items() if name in missing]
    block = newline.join((indent or "  ") + entry for entry in [PATCH_BEGIN, *entries, PATCH_END])
    lines.insert(end, block + (newline if terminated else ""))
    return "".join(lines)


def arches(path):
    try:
        return subprocess.run(["lipo", "-archs", str(path)], check=True,
                              capture_output=True, text=True).stdout.split()
    except (subprocess.CalledProcessError, FileNotFoundError):
        return []


def wired_in_schema(user):
    """返回方案本体中已注册的原生组件名称。"""
    schema = user / "tiger_sentence.schema.yaml"
    if not schema.exists():
        return set()
    return _patch_components(schema.read_text(encoding="utf-8"))


def find_claw_import(source, explicit=None):
    if explicit:
        p = Path(explicit).expanduser()
        return p if p.is_file() else None
    candidates = (
        source.parent.parent / "claw-import",  # <build>/user/libtiger-native.dylib -> <build>/claw-import
        source.parent / "claw-import",
        HERE / "build/claw-import",
        HERE / "claw-import",
    )
    return next((p for p in candidates if p.is_file()), None)


DICT_STATE = "build/.tiger-native-dicts.json"


def digest(path):
    sha = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            sha.update(chunk)
    return sha.hexdigest()


def reusable(path, mode=None):
    try:
        info = path.lstat()
    except FileNotFoundError:
        return False
    return (stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid()
            and info.st_nlink == 1 and info.st_mode & stat.S_IRUSR
            and not info.st_mode & 0o7022
            and (mode is None or stat.S_IMODE(info.st_mode) == mode))


def copy_if_changed(source, target, *, plugin=False):
    # 比对完整内容。相同的秒级时间戳和大小不能证明是同一版。
    info = source.stat()
    mode = (info.st_mode & 0o755) | stat.S_IRUSR
    if (reusable(target, mode if plugin else None) and info.st_size == target.stat().st_size
            and digest(source) == digest(target)):
        return False
    # 原地覆盖已映射的 Mach-O 会触发 macOS 签名页校验失败。
    with tempfile.TemporaryDirectory(dir=target.parent) as staging:
        temp = Path(staging) / target.name
        shutil.copy2(source, temp)
        temp.chmod(mode)
        temp.replace(target)
    return True


def ensure_claw_dicts(user, source, claw_import=None):
    """为 Claw 引擎准备 claw.tcd / claw-extra.tcd / claw-full.tcd。"""
    codes = user / "tiger_sentence.codes.txt"
    supp = user / "tiger_sentence.supplement.txt"
    rare_files = [user / "models" / f"tiger_rare.{suffix}"
                  for suffix in ("idx", "dat", "pool")]
    tcd = user / "claw.tcd"
    extra = user / "claw-extra.tcd"
    full = user / "claw-full.tcd"
    tool = find_claw_import(source, claw_import)
    if tool and codes.exists() and supp.exists():
        present_rare = [path.exists() for path in rare_files]
        if any(present_rare) and not all(present_rare):
            missing = ", ".join(str(p.relative_to(user))
                                for p, exists in zip(rare_files, present_rare) if not exists)
            raise RuntimeError(f"全字集索引不完整，缺少 {missing}")
        want_full = all(present_rare)
        if not want_full and full.exists():
            try:
                full.unlink()
            except OSError:
                pass
        srcs = [codes, supp] + (rare_files if want_full else [])
        dsts = [tcd, extra] + ([full] if want_full else [])
        state = user / DICT_STATE
        inputs = {p.name: digest(p) for p in srcs}
        inputs["importer"] = digest(tool)

        def fingerprint(outputs):
            return json.dumps([inputs, {p.name: digest(p) for p in outputs}],
                              sort_keys=True) + "\n"

        if (not state.parent.is_symlink() and reusable(state) and state.stat().st_size < 4096
                and all(reusable(p) for p in dsts)
                and state.read_bytes() == fingerprint(dsts).encode()):
            return True
        # 在独立目录生成整组，编译中断时保留当前可用的词典。
        print("校验并编译 Claw 词典…")
        with tempfile.TemporaryDirectory(dir=user) as staging:
            subprocess.run([str(tool), str(user), staging], check=True)
            generated = [Path(staging) / p.name for p in dsts]
            if not all(p.is_file() and p.stat().st_size for p in generated):
                raise RuntimeError("Claw 词典生成不完整")
            updated = fingerprint(generated)
            for path, target in zip(generated, dsts):
                copy_if_changed(path, target)
        # 指纹仅用于跳过重复编译。build 不可写时仍可安装已完整生成的词典。
        if not state.parent.is_symlink() and not state.is_symlink():
            try:
                state.parent.mkdir(exist_ok=True)
                atomic_write(state, updated)
            except OSError as exc:
                print(f"未保存词典指纹：{exc}", file=sys.stderr)
        return True
    # 若无 claw-import，检查插件同目录是否附带了预编译 .tcd
    bundled_tcd = source.parent / "claw.tcd"
    bundled_extra = source.parent / "claw-extra.tcd"
    if bundled_tcd.exists() and bundled_extra.exists():
        copy_if_changed(bundled_tcd, tcd)
        copy_if_changed(bundled_extra, extra)
        bundled_full = source.parent / "claw-full.tcd"
        if bundled_full.exists():
            copy_if_changed(bundled_full, full)
        return True
    return tcd.exists() and extra.exists()


def status(user):
    rime = user / "rime.lua"
    installed = rime.exists() and MARKER in rime.read_text(encoding="utf-8")
    lib = user / "libtiger-native.dylib"
    custom = user / "tiger_sentence.custom.yaml"
    custom_text = custom.read_text(encoding="utf-8") if custom.exists() else ""
    wired = wired_in_schema(user) | _patch_components(custom_text)
    has_tcd = (user / "claw.tcd").exists() and (user / "claw-extra.tcd").exists()
    has_full = (user / "claw-full.tcd").exists()
    print(f"用户目录：{user}")
    print(f"rime.lua 已启用：{'是' if installed else '否'}")
    print(f"翻译器接线：{'是' if 'tiger_native_translator' in wired else '否'}")
    print(f"处理器接线：{'是' if 'tiger_native_processor' in wired else '否'}")
    print(f"插件文件：{'有' if lib.exists() else '无'}"
          + (f"（{', '.join(arches(lib))}）" if lib.exists() else ""))
    cache = user / LUA_CACHE
    count = sum((cache / (name + ".luac")).is_file() for name in LUA_MODULES.split())
    print(f"Lua 预编译缓存：{count} 个模块")
    if has_tcd:
        extra_note = "含全字集" if has_full else "仅常用字集"
        print(f"Claw 词典：有（支持提前上屏与个人词库，{extra_note}）")
    else:
        print("Claw 词典：无")
    return 0


def atomic_write(path, content, recorded_time=None):
    """原子替换文本，保留权限，并让 librime 的秒级时间戳能识别配置变更。"""
    fd, tmp_name = tempfile.mkstemp(prefix=path.name + ".", suffix=".tmp", dir=path.parent)
    tmp_path = Path(tmp_name)
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="") as stream:
            stream.write(content)
        previous = None
        if path.exists():
            previous = int(path.stat().st_mtime)
            shutil.copymode(path, tmp_path)
        stamp = tmp_path.stat()
        mtime = int(stamp.st_mtime)
        # A rapid reinstall can collide with either the previous edit or
        # the last deployed timestamp, even if they differ from each other.
        while mtime in (previous, recorded_time):
            mtime += 1
        if mtime != int(stamp.st_mtime):
            os.utime(tmp_path, (stamp.st_atime, mtime + 0.5))
        tmp_path.replace(path)
    finally:
        tmp_path.unlink(missing_ok=True)


def write_custom(path, before, after):
    compiled = path.parent / "build/tiger_sentence.schema.yaml"
    schema = compiled.read_text(encoding="utf-8") if compiled.is_file() else ""
    stamp = re.search(r"(?m)^\s+tiger_sentence\.custom:\s+(\d+)\s*$", schema)
    recorded = int(stamp.group(1)) if stamp else None
    if before == after and path.exists():
        # Older installers copied the old mtime. A reinstall must also repair
        # this case when the source already contains the requested entries.
        if recorded != int(path.stat().st_mtime):
            return
        expected = wired_in_schema(path.parent) | _patch_components(after)
        if _patch_components(schema) == expected:
            return
    atomic_write(path, after, recorded)


def install(user, source, claw_import=None):
    if not user.is_dir():
        sys.exit(f"用户目录不存在：{user}")
    if not source.exists():
        sys.exit(f"缺少插件：{source}\n"
                 f"先构建（见 native/README.md），或用发行包里的那份。")
    if "arm64" not in arches(source) and "x86_64" not in arches(source):
        sys.exit(f"插件架构无法识别：{source}")
    # Preflight text edits before touching the plugin or Rime files. An
    # unsupported user patch must not leave a partial installation behind.
    rime = user / "rime.lua"
    rime_text = read_user_text(rime)
    next_rime = with_loader(rime_text)
    custom = user / "tiger_sentence.custom.yaml"
    custom_text = read_user_text(custom)
    next_custom = _merge_patch(custom_text, wired_in_schema(user))

    # Generate dictionaries before replacing the currently installed module.
    has_claw = ensure_claw_dicts(user, source, claw_import)
    if not copy_if_changed(source, user / "libtiger-native.dylib", plugin=True):
        print("插件内容及权限一致，沿用现有文件。")
    if next_rime != rime_text:
        atomic_write(rime, next_rime)
    write_custom(custom, custom_text, next_custom)
    print(f"已安装到 {user}")
    print("接下来：")
    print("  1. 重新部署（鼠须管菜单「重新部署」，或运行 README 里的 rime_deployer 命令）")
    if has_claw:
        print("  2. 打开「原生整句」开关即可（Claw 版原生支持提前上屏与个人词库）")
    else:
        print("  2. 关掉「提前上屏」，打开「原生整句」开关")
        print("独立版原生与提前上屏互斥；任一条件不满足都会自动走 Lua。")
    wired = wired_in_schema(user) | _patch_components(next_custom)
    print(f"组件接线：translator={'有' if 'tiger_native_translator' in wired else '无'}，"
          f"processor={'有' if 'tiger_native_processor' in wired else '无'}")


def remove(user):
    rime = user / "rime.lua"
    custom = user / "tiger_sentence.custom.yaml"
    rime_text = read_user_text(rime)
    custom_text = read_user_text(custom)
    next_rime = strip_block(rime_text)
    next_custom = strip_patch(custom_text)
    if next_rime != rime_text:
        atomic_write(rime, next_rime)
    if custom.exists():
        write_custom(custom, custom_text, next_custom)
    for name in ("libtiger-native.dylib", "claw.tcd", "claw-extra.tcd", "claw-full.tcd"):
        path = user / name
        if path.exists():
            path.unlink()
    cache = user / LUA_CACHE
    if not cache.parent.is_symlink():
        (user / DICT_STATE).unlink(missing_ok=True)
        if cache.is_dir() and not cache.is_symlink():
            for name in LUA_MODULES.split():
                (cache / (name + ".luac")).unlink(missing_ok=True)
            if not any(cache.iterdir()):
                cache.rmdir()
    print(f"已从 {user} 移除；重新部署后回到 Lua 引擎。")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--user-dir", default=str(Path.home() / "Library/Rime"))
    parser.add_argument("--source", default=None)
    parser.add_argument("--claw-import", default=None,
                        help="claw-import 可执行文件路径（Claw 版自动编译 .tcd 时使用）")
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--remove", action="store_true")
    group.add_argument("--status", action="store_true")
    args = parser.parse_args()
    user = Path(args.user_dir).expanduser()
    if args.status:
        return status(user)
    if args.remove:
        return remove(user)
    if args.source:
        source = Path(args.source).expanduser()
    else:
        source = next((p for p in SOURCES if p.exists()), SOURCES[0])
    install(user, source, args.claw_import)
    return 0


if __name__ == "__main__":
    sys.exit(main())
