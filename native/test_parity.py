#!/usr/bin/env python3
"""原生与 Lua 逐键对照，检查路由、预编辑、候选顺序、注释及上屏文本。

用法：python3 native/test_parity.py /path/to/build
"""
from pathlib import Path
import subprocess
import sys
import tempfile

if __package__:
    from . import test_userdir as userdir
else:
    import test_userdir as userdir


def cases(claw):
    # 逐键给出预期，避免两个引擎同时回退 Lua 或同时无候选时误判通过。
    native, lua = ["native"], ["lua"]
    tab = native if claw else lua
    return [
        # 场景、按键、每键路由、最后一键的首选或上屏文本
        ("虎码整句", "zhhmn", native * 5, "虎码"),
        ("空格提交", "zhhmn ", native * 6, "=虎码"),
        ("编码回删", "zhhmn\b", native * 6, "其送"),
        ("回删补码", "zhhmn\bn", native * 7, "虎码"),
        ("单候选 Tab 后续输", "zhhmn\tn", native * 5 + tab * 2, "其送巨"),
        ("Tab 选重上屏", "o\t ", native + tab * 2, "=自己"),
        ("Tab 选重分段与回删", "zhhmnzhhmn\t\b", native * 10 + tab * 2, "虎码其送"),
        ("Tab 回首项后续输", "o\t\t\tn", native + tab * 4, "早"),
        ("连续输入", "zhhmnzhhmn", native * 10, "虎码虎码"),
        ("数字大写", "s1", native + lua, "说"),
        ("数字双s引导", "ss1", native * 2 + lua, "尚"),
        ("数字大写多位", "s12", native + lua * 2, "一十二"),
        ("数字小数", "s3.14", native + lua * 4, "三点一四"),
        ("数字零小数", "s0.5", native + lua * 3, "零点五"),
        ("单s接句号", "s.", native + lua, "=说。"),
        ("小数接句号", "s3.14.", native + lua * 5, "=三点一四。"),
        ("数字回删回虎码", "s12\b\ba", native + lua * 3 + native * 2, "话"),
        ("数字选次项上屏", "s1\t ", native + lua * 3, "=一"),
        ("计算器", "=1+2", lua * 4, "1+2=3"),
        ("计算器补齐参数", "=sqrt()\b9)", lua * 10, "sqrt(9)=3"),
        ("计算器除零后改码", "=1%0\b2", lua * 6, "1%2=1"),
        ("计算器零步长", "=range(0,3,0)", lua * 13, ""),
        ("计算器倒序", "=range(3,0,-1)", lua * 14, "range(3,0,-1)={3, 2, 1}"),
        ("快符", ";;", lua * 2, "=；"),
        ("快符字母", ";a", lua * 2, "=！"),
        ("造词", "'abc", lua * 4, None),
        ("拼音反查", "`nihao", lua + ["pinyin"] * 5, "你好"),
        ("混输", "je`ji", native * 2 + ["mixed"] * 3, "他给"),
        ("符号菜单", "/date", lua * 5, None),
        ("分号选重", "o;", native * 2, "自己"),
        ("撇号选重", "o'", native * 2, "知道"),
        ("数字选重", "o2", native * 2, "自己"),
        ("空码", "vuj", native * 3, ""),
        ("单字母", "o", native, "是"),
        ("普通短码", "wo", native * 2, "得"),
        ("s 开头普通码", "sb", native * 2, "尝"),
    ]


def replay(host, profile, keys, native):
    (profile / "tiger_sentence.options.yaml").write_text(
        "options:\n  yin: true\n  tiger_sentence_yin_scheme: yin_qp\n"
        f"  tiger_native: {'true' if native else 'false'}\n"
        "  tiger_sentence_early_commit: false\n")
    return userdir.replay(host, profile, keys + "\n", "auto", comments=True)


def main(build):
    host = build / "tiger-host"
    loader = build / "user/libtiger-native.dylib"
    for path in (host, loader):
        if not path.exists():
            sys.exit(f"缺少 {path}")

    with tempfile.TemporaryDirectory() as tmp:
        profile = Path(tmp) / "user"
        userdir.stage_clean_profile(profile)
        # 从随包的空 patch 开始，由安装器完成两个组件的接线。
        subprocess.run([sys.executable, str(userdir.HERE / "install.py"),
                        "--user-dir", str(profile), "--source", str(loader)],
                       check=True, capture_output=True)
        userdir.deploy(profile)

        failures = 0
        checks = cases(userdir.is_claw(build))
        for label, keys, expected, first in checks:
            assert len(expected) == len(keys), label
            native = replay(host, profile, keys, True)
            lua = replay(host, profile, keys, False)
            actual = userdir.routes(native)
            reference = userdir.routes(lua)
            route_ok = actual == expected and reference == ["lua"] * len(keys)
            # 宿主以单元分隔符区分候选文本与注释。下方菜单仍逐项比较完整内容。
            result = native[-1][4].partition("\x1f")[0] if native and len(native[-1]) > 4 else ""
            native_menu, lua_menu = userdir.menu(native), userdir.menu(lua)
            if not route_ok or native_menu != lua_menu or (first is not None and first != result):
                failures += 1
                print(f"✗ {label} ({keys!r})，路由={actual}，预期={expected}，Lua={reference}")
                if first is not None and result != first:
                    print(f"    首选或上屏文本 {result!r}，预期 {first!r}")
                for i, (a, b) in enumerate(zip(native_menu, lua_menu)):
                    if a != b:
                        print(f"    第 {i+1} 键，原生 {a}，Lua {b}")
            else:
                print(f"✓ {label}")

        if failures:
            sys.exit(f"{failures} 组逐键验证失败")
        print(f"{len(checks)} 组原生/Lua 逐键一致，共 {sum(len(c[1]) for c in checks)} 键")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    main(Path(sys.argv[1]).resolve())
