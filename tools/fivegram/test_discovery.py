"""Exercise default Squirrel librime discovery without explicit dlopen or user profile edits."""
from pathlib import Path
from subprocess import run
from tempfile import TemporaryDirectory
import os
import shutil
import sys

here = Path(__file__).resolve().parent
app = Path("/Library/Input Methods/Squirrel.app/Contents")
fw = app / "Frameworks"
build = Path(sys.argv[1]).resolve()
name = "librime-tiger-native.dylib"


def check(root):
    profile = root / "临时方案"
    plugins = root / "rime-plugins"
    run(["cmake", "--install", build, "--prefix", root, "--component", "tiger"], check=True)
    plugin = plugins / name
    importer = root / "bin/claw-import"
    for binary in (plugin, importer):
        run(["codesign", "--force", "--sign", "-", binary], check=True)
        run(["codesign", "--verify", "--all-architectures", binary], check=True)
    shutil.copy2(fw / "librime.1.dylib", root)
    shutil.copy2(fw / "rime-plugins/librime-lua.dylib", plugins)
    run([sys.executable, here / "prepare_host.py", profile, "--auto"], check=True)
    shared = app / "SharedSupport"
    run([app / "MacOS/rime_deployer", "--build", profile, shared], check=True)
    run([importer, profile], check=True)
    cmd = [build / "tiger-host", profile, shared, "-", "auto", "auto"]

    def replay(label, route, mode="auto"):
        (profile / "tiger_sentence.options.yaml").write_text(
            "options:\n  tiger_sentence_yin_scheme: yin_qp\n  yin: true\n  tiger_sentence_early_commit: true\n")
        result = run([*cmd[:-1], mode], input="zhhmn\nzhhmn \n`nihao\n",
                     cwd=profile, text=True, capture_output=True,
                     env=dict(os.environ, DYLD_LIBRARY_PATH=str(root)))
        assert not result.returncode and "error(" not in result.stderr, result.stderr[-1200:]
        rows = [line.split("\t") for line in result.stdout.splitlines()]
        assert len(rows) == 17 and all(r[2] == route for r in rows[:5]), rows
        assert rows[4][4] == "虎码" and rows[10][-1] == "=虎码", rows
        assert rows[-1][4:5] == ["你好"] and rows[-1][2] == "lua", rows
        print(label, route)
        return [r[3:] for r in rows]

    baseline = replay("default discovery", "native")
    assert replay("explicit opt out", "lua", "lua") == baseline
    saved = root / "disabled.bundle.bak"
    plugin.rename(saved)
    assert replay("missing module", "lua") == baseline
    plugin.write_bytes(b"invalid test module")
    assert replay("invalid module", "lua") == baseline
    saved.replace(plugin)
    table = profile / "claw.tcd"
    table.rename(root / table.name)
    assert replay("missing dictionary", "lua") == baseline
    table.write_bytes(b"invalid test dictionary")
    assert replay("invalid dictionary", "lua") == baseline
    (root / table.name).replace(table)
    assert replay("restored on restart", "native") == baseline


with TemporaryDirectory() as tmp:
    check(Path(tmp))
