"""Run from the repository root with the Release build directory as argv[1]."""
from test_host import (Path, TemporaryDirectory, app, build, ceil, early, here,
                       inputs, mean, median, menu, plugin, replay, run, shared, sys)

claw = build / "rime-plugins/librime-tiger-native.dylib"
cases = inputs.splitlines()
targets = [line.split("\t")[0] for line in
           (here.parent / "pinyin_bench_cases.txt").read_text().splitlines()]
n = sum(map(len, cases))


def sentences(rows):
    offset = 0
    assert len(cases) == len(targets)
    for raw, target in zip(cases, targets):
        part = rows[offset:offset+len(raw)]
        offset += len(raw)
        assert part[-1][0] == raw
        text = "".join(r[-1][1:] for r in part if r[-1].startswith("="))
        text += next((s for s in part[-1][4:] if not s.startswith("=")), "")
        yield text


def score(rows):
    return sum(a == b for a, b in zip(sentences(rows), targets))


def compare(user, enabled):
    modes = ("early_lua", "early") if enabled else ("lua", "native")
    paths = [(modes[0], plugin), (modes[1], plugin), (modes[1], claw)]
    stats = {p: [] for p in paths}
    baseline = None
    for i in range(5):
        for path in paths[i % 3:] + paths[:i % 3]:
            mode, module = path
            rows, rss, _ = replay(user, mode, inputs*3, module)
            assert len(rows) == n*3
            hits = sum(r[2] == "native" for r in rows)
            assert hits == (3*n if module == claw or mode == "native" else 0)
            if baseline is None:
                baseline = menu(rows[:n])
                expected = list(sentences(rows[:n]))
            for start in range(0, n*3, n):
                sample = rows[start:start+n]
                diff = [a[0] for a, b in zip(baseline, menu(sample)) if a != b]
                assert not diff, diff
                assert list(sentences(sample)) == expected
            times = sorted(float(r[1]) for r in rows[n:])
            stats[path].append((float(rows[0][1]), mean(times),
                                times[ceil(.95*len(times))-1], rss))
            if not i:
                print(mode, module.name, "top1", score(rows[:n]), "/", len(cases),
                      "different keys", diff)
    for (mode, module), values in stats.items():
        print(mode, module.name, "first mean p95 MiB",
              *(round(median(x), 3) for x in zip(*values)))


with TemporaryDirectory() as work:
    user = Path(work) / "user"
    run([sys.executable, here / "prepare_host.py", user, early], check=True)
    run([app / "MacOS/rime_deployer", "--build", user, shared], check=True)
    smoke = "zhhmn\n"
    missing = replay(user, "native", smoke, claw)[0]
    assert all(r[2] == "lua" for r in missing) and missing[-1][4] == "虎码"
    run([build / "claw-import", user], check=True)
    journal = user / "自学习-tiger_sentence.txt"
    assert not journal.exists()
    edits = ("zhhmn\bmn\nzhh\b\no;\no2\no0\no'\no\t \nzhhmn \nfj`nihao\n"
             "zhhmn`nihao\n`nihao\no\t\t \no;zhhmn\no2zhhmn\nzhhmn\b\bzhhmn\n"
             "zhhmnzhhmn\ntcozhhmn\nzhhmntco\nzhhmno\nzhhmnzhh\ntjanencukrnvzhhmn\n"
             "awmenamcuntazhhmn\ns12\ns12.3\nzhh\x1dmn\nawmenamcunta\t \n")
    for base, mode in (("lua", "native"), ("early_lua", "early")):
        expected = replay(user, base, edits, claw)[0]
        if journal.exists():
            journal.rename(user / (base+".txt"))
        actual = replay(user, mode, edits, claw)[0]
        if journal.exists():
            journal.rename(user / (mode+".txt"))
        assert menu(expected) == menu(actual), [(x, y) for x, y in
            zip(menu(expected), menu(actual)) if x != y][:3]
        print(mode, "edit keys", len(actual))
    # Journal only, no manual dictionary. This isolates the learning reward
    # from the separate decision to withdraw a custom phrase bonus.
    learned = user / "native.txt"
    assert learned.exists()
    learned.rename(journal)
    probe = "awmenamcu\nawmenamcunta\n"
    expected = replay(user, "lua", probe, claw)[0]
    actual = replay(user, "native", probe, claw)[0]
    assert expected[6][4] == "买午门", expected[6]
    assert menu(expected) == menu(actual) and all(r[2] == "native" for r in actual)
    journal.rename(learned)
    print("journal-only reranking passed")
    typo = "ptue\nqduujhi\nkispfidy\njaefmfmvqcbzl\nzhhmn\n"
    for mode in ("weak", "medium", "strong"):
        expected = replay(user, mode+"_lua", typo, claw)[0]
        corrected = replay(user, mode, typo, claw)[0]
        assert all(r[2] == "native" for r in corrected)
        assert any("✨" in "".join(r[4:]) for r in corrected)
        assert menu(expected) == menu(corrected)
        print(mode, "correction keys", len(corrected))
    for mode, raw in (("full", smoke), ("native", "`nihao\n")):
        rows = replay(user, mode, raw, claw)[0]
        assert all(r[2] == "lua" for r in rows)
        assert rows[-1][4] == ("虎码" if raw == smoke else "你好")
    print("fallback and edits passed")
    for enabled in (False, True):
        compare(user, enabled)
    assert not journal.exists()
    words = user / "custom_phrase.txt"
    words.write_text("芝士虎整\tzhhmn\t99\n芝士虎整\tzhhmn\t98\n")
    sample = "zhhmn\t \nzhhmn\n"
    reference = replay(user, "lua", sample, claw)[0]
    assert journal.exists()
    journal.rename(user / "reference.txt")
    actual = replay(user, "native", sample, claw)[0]
    assert menu(reference) == menu(actual), (menu(reference), menu(actual))
    assert actual[4][2] == actual[-1][2] == "native"
    assert actual[4][4] == "芝士虎整" and actual[-1][4] == "虎码"
    assert journal.read_text().count("\n学习\t") == 1
    for mode in ("native", "early", "lua"):
        result = replay(user, mode, smoke, claw)[0][-1]
        assert result[4] == "虎码" and result[2] == ("lua" if mode == "lua" else "native")
    print("personal native overlay, Tab, journal and restart passed")
