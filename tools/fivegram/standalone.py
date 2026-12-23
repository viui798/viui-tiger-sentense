"""Compare complete menus with pure Lua and time prefix replay in one session."""
from math import ceil
from pathlib import Path
from statistics import mean, median
from subprocess import check_output, run
import sys

ROOT = Path(__file__).resolve().parents[2]
cli = Path(sys.argv[1]).resolve()
for scheme in ("tiger", "pinyin"):
    expected = check_output(["lua", "tools/fivegram/reference.lua", scheme],
                            cwd=ROOT, text=True).splitlines()
    inputs = [line.split("\t")[0] for line in expected]
    cmd = [cli, "--root", ROOT, "--scheme", scheme]
    actual = check_output(cmd, input="\n".join(inputs)+"\n", text=True).splitlines()
    if len(actual) != len(expected):
        raise AssertionError((len(actual), len(expected)))
    for i, (got, want) in enumerate(zip(actual, expected)):
        if got != want:
            raise AssertionError((scheme, i, got[:250], want[:250]))
    print(scheme, len(inputs), "calls", sum(x.count("\t") for x in actual), "candidates")
    # The first eight blocks replay every prefix of the benchmark sentences.
    end = [i for i, raw in enumerate(inputs) if not raw][8]
    lines = inputs[:end]
    n = sum(bool(x) for x in lines)
    samples = []
    for _ in range(3):
        result = run([*cmd, "--time"], input=("\n".join(lines)+"\n")*2,
                     capture_output=True, text=True, check=True)
        times = list(map(float, result.stderr.splitlines()))
        assert len(times) == 2*n
        samples.append([value for block in (times[:n], times[n:])
                        for value in (mean(block), sorted(block)[ceil(n*.95)-1])])
    print(n, "keys, first and repeat mean/p95 ms",
          *(round(median(column), 4) for column in zip(*samples)))
