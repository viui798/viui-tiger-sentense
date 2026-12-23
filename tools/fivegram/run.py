"""从仓库中的固定样例采集查询，比较两种读取器的进程 CPU 时间。"""
from pathlib import Path
from statistics import median
from subprocess import check_call, check_output
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[2]
MODEL = ROOT / "models/sentence-fivegram-mobile.bin"


def measure(*args):
    lines = check_output(args, cwd=ROOT, text=True).splitlines()
    header = lines[0].split()
    times = [float(line.split()[1]) for line in lines[1:9]]
    return int(header[1]), [float(header[3]), times[0], median(times[1:])], lines[-1]


def main():
    with TemporaryDirectory() as directory:
        binary = Path(directory) / "bench"
        trace = Path(directory) / "queries"
        check_call(["c++", "-std=c++17", "-O3", "-ffp-contract=off", "-Wall", "-Wextra",
                    "tools/fivegram/bench.cpp", "-o", binary], cwd=ROOT)
        for mode in ("tiger", "pinyin"):
            runs = []
            for _ in range(5):
                count, lua, _ = measure("lua", "tools/fivegram/bench.lua", trace, mode)
                seen, cpp, error = measure(binary, MODEL, trace)
                assert count == seen
                runs.append(lua + cpp)
                print(mode, count, error)
            values = list(map(median, zip(*runs)))
            for label, a, b in zip(("load", "first", "repeat"), values, values[3:]):
                print(f"{label}: Lua {a:.3f} ms  C++ {b:.3f} ms  {a/b:.2f}x")


if __name__ == "__main__":
    main()
