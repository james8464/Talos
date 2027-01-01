"""Compare only complete reports with identical case sets."""
from collections import Counter
import json
import math
from pathlib import Path
import statistics
import sys


def compare(paths):
    if not paths:
        raise ValueError("Supply at least one report")
    keys = None
    baseline = None
    for path in paths:
        rows = [json.loads(line) for line in Path(path).read_text().splitlines()]
        labels = {(r["client"], r["model"], r["revision"]) for r in rows}
        cases = {(r["kind"], r["name"], r["fixture"]) for r in rows}
        if (len(labels) != 1 or len(rows) != len(cases) or
                any(r["requested"] != len(rows) or not math.isfinite(r["seconds"]) or r["seconds"] < 0 for r in rows)):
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
            if any(r.get("estimated") for r in subset):
                cost += " (includes estimates)"
            p95 = sorted(times)[math.ceil(0.95 * len(times)) - 1]
            print(f"{kind:10} {buckets['passed']:3}/{len(subset):3}   median {statistics.median(times):6.2f}s"
                  f"   p95 {p95:6.2f}s   tokens {cost}   {dict(buckets)}")
        passes = {r["fixture"] for r in rows if r["status"] == "passed"}
        if baseline is None:
            baseline = passes
        else:
            print(f"Compared to first report: {len(passes - baseline)} additional passes, "
                  f"{len(baseline - passes)} lost passes, {len(passes & baseline)} passed both")


if __name__ == "__main__":
    compare(sys.argv[1:])
