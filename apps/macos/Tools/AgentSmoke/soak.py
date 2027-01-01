"""Repeat isolated stress + relaunch checks for a minimum duration on a pinned build."""
import argparse
import os
from pathlib import Path
import resource
import shutil
import subprocess
import sys
import tempfile
import time


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--seconds", type=int, default=3600)
    parser.add_argument("--cycles", type=int, default=50)
    args = parser.parse_args()
    if args.seconds <= 0 or not 1 <= args.cycles <= 500:
        parser.error("Use a positive duration and 1–500 cycles per batch")
    source = Path(__file__).resolve().parents[2] / ".build/Build/Products/Debug"
    with tempfile.TemporaryDirectory() as tmp:
        products = Path(tmp) / "Debug"
        # Keep the driver and loaded Swift modules consistent during rebuilds.
        shutil.copytree(source, products, symlinks=True)
        driver = Path(tmp) / "AgentSmoke"
        shutil.copytree(Path(__file__).parent, driver, ignore=shutil.ignore_patterns("__pycache__"))
        env = dict(os.environ, TALOS_QA_PRODUCTS=str(products), TALOS_SMOKE_CYCLES=str(args.cycles))
        start = time.monotonic()
        batch = 0
        while True:
            subprocess.run([sys.executable, "-B", driver / "run.py"], env=env, check=True)
            batch += 1
            elapsed = time.monotonic() - start
            peak = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
            print(f"SOAK batches={batch} turns={batch * args.cycles * 4} seconds={elapsed:.1f} "
                  f"peak_child_mib={peak / 1048576:.1f}", flush=True)
            if elapsed >= args.seconds:
                return


if __name__ == "__main__":
    main()
