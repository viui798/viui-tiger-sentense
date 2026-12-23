"""Compare incremental decoding with the original Lua and native readers."""
import shlex
import sys
from pathlib import Path
from statistics import median
from subprocess import check_call, check_output
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[2]


def main(directory):
    module = directory / "tiger_native.so"
    flags = check_output(["pkg-config", "--cflags", "--libs", "lua"], text=True)
    check_call(["c++", "-std=c++17", "-O3", "-ffp-contract=off", "-shared", "-fPIC",
                *(["-DEXPANSION"] if "--expansion" in sys.argv else []),
                *(["-DBOUNDARY"] if "--boundary" in sys.argv else []), "-Wall", "-Wextra", "tools/fivegram/bridge.cpp", *shlex.split(flags),
                "-o", module], cwd=ROOT)
    if "--index" in sys.argv:
        check_call(["lua", "tools/fivegram/test_codes.lua", module], cwd=ROOT)
        return
    for mode in ("tiger", "pinyin"):
        if "--expansion" in sys.argv:
            for name in ("state", "unified"):
                print(mode, name, flush=True)
                check_call(["lua", "tools/fivegram/decode.lua", module, mode, directory / mode, name], cwd=ROOT)
            continue
        if "--boundary" in sys.argv:
            for name in ("codes", "state"):
                print(mode, name, flush=True)
                check_call(["lua", "tools/fivegram/boundary.lua", module, mode,
                            directory / mode, name], cwd=ROOT)
            continue
        if "--profile" in sys.argv:
            check_call(["lua", "tools/fivegram/profile.lua", module, mode, directory / mode], cwd=ROOT)
            continue
        for name in ("lua", "beam", "codes", "state", "unified"):
            check_call(["lua", "tools/fivegram/decode.lua", module if name != "lua" else "lua",
                        mode, directory / name, name, "edits"], cwd=ROOT)
            if (directory / "lua").read_bytes() != (directory / name).read_bytes():
                raise ValueError(f"{mode} edit or confidence mismatch in {name}")
        if "--edits" in sys.argv:
            print(mode, "edits passed", len((directory / "lua").read_bytes().splitlines()))
            continue
        samples = {"beam": [], "codes": []}
        if "--compare-codes" not in sys.argv:
            samples = {"lua": [], "native": [], **samples, "state": [], "unified": []}
        if "--state" in sys.argv:
            samples = {"codes": [], "state": []}
        if "--unified" in sys.argv:
            samples = {"state": [], "unified": []}
        reference = None
        if "--unified" in sys.argv:
            trace = directory / "pure"
            check_output(["lua", "tools/fivegram/decode.lua", "lua", mode, trace, "lua"], cwd=ROOT)
            reference = trace.read_bytes()
        for trial in range(5):
            order = list(samples)
            for name in order[trial % len(order):] + order[:trial % len(order)]:
                trace = directory / name
                result = check_output(["lua", "tools/fivegram/decode.lua",
                                       module if name != "lua" else "lua", mode, trace, name],
                                      cwd=ROOT, text=True)
                rows = [line.split() for line in result.splitlines()]
                if reference is None:
                    reference = trace.read_bytes()
                if trace.read_bytes() != reference:
                    raise ValueError(f"{mode} candidate mismatch in {name} trial {trial}")
                samples[name].append([float(x) for row in rows for x in row[2:]])
        print(mode, "keys, candidates:", *rows[0][:2])
        for name, runs in samples.items():
            print(name, "first mean/p95, repeat mean/p95 ms:",
                  *(round(median(col), 4) for col in zip(*runs)))


if __name__ == "__main__":
    with TemporaryDirectory() as tmp:
        main(Path(tmp))
