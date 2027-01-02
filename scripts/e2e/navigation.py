"""One trace and one latency gate for the packaged native launchers."""
import math
import sqlite3
import sys
from pathlib import Path

SIZES = (1000, 10000, 100000)


def plan(size):
    yield "Down", 4, 5
    yield "Up", 4, 1
    for i in range(1, 17):
        yield "PageDown", 3, i * 24 + 1
    for i in range(15, 3, -1):
        yield "PageUp", 3, i * 24 + 1
    yield "End", 1, size
    yield "PageUp", 2, size - 16
    yield "Home", 1, 1


def seed(root):
    # The live catalog and cold-install assertions run before this point.
    # Use synthetic indexed paths; do not create 111,000 filesystem entries.
    db = root / "file-index.sqlite3"
    if not db.is_file() or not (root / "navigation.tsv").is_file():
        raise RuntimeError("missing active acceptance catalog")
    with sqlite3.connect(db, timeout=30) as conn:
        for size in SIZES:
            term = f"fcload{size}z"
            conn.executemany(
                "INSERT INTO files(path,name,folded_name) VALUES(?,?,?)",
                ((str(root / f"project-{i:06d}" / (term + ".c")), term + ".c", term + ".c")
                 for i in range(size)))
    conn.close()
    with (root / "steps.tsv").open("w", encoding="ascii", newline="") as out:
        for size in SIZES:
            for action, repeat, expected in plan(size):
                print(size, action, repeat, expected, sep="\t", file=out)


def stats(samples):
    values = sorted(samples)
    return tuple(values[math.ceil(len(values) * q) - 1] for q in (0.5, 0.95))


def verify(root):
    lines = (root / "navigation.tsv").read_text(encoding="utf-8").splitlines()
    failures = []
    for size in SIZES:
        groups = {}
        bases = []
        # The launchers also poll a growing catalog with the window API.
        # All three drivers start each completed snapshot with Down.
        # Include every subsequent boundary, including Home and misses.
        navigating = False
        for line in lines:
            event, base, backend, rpc, local, source, total = line.split("\t")
            if int(total) != size:
                continue
            if event == "move":
                navigating = True
            if not navigating:
                continue
            elapsed = int(local) + int(backend) + int(rpc)
            groups.setdefault(event, []).append(elapsed)
            if event == "load":
                bases.append(int(base))
                if int(base) > 0:
                    groups.setdefault("nonzero", []).append(elapsed)
                groups.setdefault(source, []).append(elapsed)
        for name, samples in groups.items():
            median, tail = stats(samples)
            print(f"navigation {size} {name} n={len(samples)} p50={median}us p95={tail}us")
        if (len(bases) < 20 or max(bases) != size - 64 or 0 not in bases
                or not any(a > b > 0 for a, b in zip(bases, bases[1:]))
                or not groups.get("frame") or not groups.get("move")):
            failures.append(f"{size} incomplete trace {bases}")
            continue
        for kind in ("load", "nonzero"):
            median, tail = stats(groups[kind])
            if median > 4000 or tail > 8000:
                failures.append(f"{size} {kind} p50={median}us p95={tail}us")
    if failures:
        raise RuntimeError("navigation gate: " + "; ".join(failures))


if __name__ == "__main__":
    directory = Path(sys.argv[2]).resolve()
    if Path(".rivet/acceptance") not in [Path(*p.parts[-2:]) for p in directory.parents]:
        raise RuntimeError("expected isolated acceptance directory")
    {"seed": seed, "verify": verify}[sys.argv[1]](directory)
