"""Compare only complete reports with identical case sets."""
from collections import Counter
import json
from pathlib import Path
import statistics
import sys


def compare(paths):
    keys = None
    for path in paths:
        rows = [json.loads(line) for line in Path(path).read_text().splitlines()]
        labels = {(r["client"], r["model"], r["revision"]) for r in rows}
        cases = {(r["kind"], r["name"], r["fixture"]) for r in rows}
        if len(labels) != 1 or len(rows) != len(cases) or len(rows) != rows[0]["requested"]:
            raise ValueError(f"Incomplete, mixed or duplicate results in {path}")
        if keys is not None and keys != cases:
            raise ValueError("Different fixtures cannot be compared")
        keys = cases
        client, model, revision = labels.pop()
        print(f"{client} / {model} ({revision[:8]})")
        for kind in sorted({r["kind"] for r in rows}) + ["total"]:
            subset = [r for r in rows if kind in (r["kind"], "total")]
            buckets = Counter(r["status"] for r in subset)
            times = [r["seconds"] for r in subset]
            tokens = [r["tokens"] for r in subset if "tokens" in r]
            cost = str(sum(tokens)) if len(tokens) == len(subset) else "incomplete"
            print(f"{kind:10} {buckets['passed']:3}/{len(subset):3}   median {statistics.median(times):6.2f}s"
                  f"   tokens {cost}   {dict(buckets)}")


if __name__ == "__main__":
    compare(sys.argv[1:])
