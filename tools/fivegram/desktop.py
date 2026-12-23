"""Build a private AppKit editor with Squirrel's runtime. Never edit the system bundle."""
import argparse
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
SQUIRREL = Path("/Library/Input Methods/Squirrel.app/Contents")
MARK = ".tiger-desktop-v1"


def run(*args):
    subprocess.run(args, check=True)


def test(root):
    with tempfile.TemporaryDirectory(dir=root) as tmp:
        profile = Path(tmp) / "profile"
        run("cp", "-cR", root / "profile", profile)
        run(root / "Tiger.app/Contents/MacOS/Tiger", "--test", profile)


def install(root, build, headers):
    root.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=root.parent) as tmp:
        stage = Path(tmp) / "trial"
        app = stage / "Tiger.app"
        contents = app / "Contents"
        fw = contents / "Frameworks"
        plugins = fw / "rime-plugins"
        plugins.mkdir(parents=True)
        (contents / "MacOS").mkdir()
        (contents / "Info.plist").write_bytes(plistlib.dumps(dict(
            CFBundleIdentifier="local.tiger.desktop.trial", CFBundleExecutable="Tiger",
            CFBundleName="芝士虎整试打", CFBundlePackageType="APPL",
            CFBundleVersion="1", NSHighResolutionCapable=True)))
        for name in ("librime.1.dylib", "rime-plugins/librime-lua.dylib"):
            shutil.copy2(SQUIRREL / "Frameworks" / name, fw / name)
        plugin = plugins / "librime-tiger-native.dylib"
        shutil.copy2(build / "rime-plugins" / plugin.name, plugin)
        run("codesign", "--force", "--sign", "-", plugin)
        run("clang++", "-std=c++17", "-fobjc-arc", "-framework", "Cocoa",
            "-I", headers, HERE / "desktop.mm", fw / "librime.1.dylib",
            "-Wl,-rpath,@executable_path/../Frameworks", "-o", contents / "MacOS/Tiger")
        run("codesign", "--sign", "-", app)
        run("codesign", "--verify", "--deep", "--strict", app)
        profile = stage / "profile"
        run(sys.executable, HERE / "prepare_host.py", profile, "--auto")
        run(SQUIRREL / "MacOS/rime_deployer", "--build", profile, SQUIRREL / "SharedSupport")
        run(build / "claw-import", profile)
        (profile / "tiger_sentence.options.yaml").write_text(
            "options:\n  tiger_sentence_yin_scheme: yin_qp\n  yin: true\n  tiger_sentence_early_commit: false\n")
        test(stage)
        (stage / MARK).touch()
        stage.rename(root)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=["install", "test", "rollback", "restore"])
    parser.add_argument("directory", type=Path)
    parser.add_argument("--build", type=Path)
    parser.add_argument("--headers", type=Path)
    args = parser.parse_args()
    root = args.directory.absolute()
    saved = root.with_name(root.name + ".disabled")
    src, dst = (saved, root) if args.action == "restore" else (root, saved)
    if args.action == "install":
        if not args.build or not args.headers:
            parser.error("install requires --build and --headers")
        if any(p.exists() or p.is_symlink() for p in (root, saved)):
            parser.error("destination already exists")
        install(root, args.build, args.headers)
        return
    if src.is_symlink() or not (src / MARK).is_file():
        parser.error("unknown trial directory")
    if args.action == "test":
        test(src)
        return
    if dst.exists() or dst.is_symlink():
        parser.error("destination already exists")
    src.rename(dst)


if __name__ == "__main__":
    main()
