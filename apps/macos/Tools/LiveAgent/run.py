"""Opt-in AppModel smoke test using an already installed local Ollama model."""
from pathlib import Path
import subprocess
import tempfile
import sys

products = Path(__file__).resolve().parents[2] / ".build/Build/Products/Debug"
binaries = products / "Talos.app/Contents/MacOS"
with tempfile.TemporaryDirectory() as temp:
    root = Path(temp).resolve()
    binary = root / "TalosLiveAgent"
    subprocess.run(["swiftc", "-parse-as-library", "-I", products, Path(__file__).with_name("main.swift"),
                    binaries / "Talos.debug.dylib", "-Xlinker", "-rpath", "-Xlinker", binaries,
                    "-o", binary], check=True)
    # Build once, then give every case an independent home, defaults and process.
    cases = (["plain", "edit", "project"] if sys.argv[1:2] == ["suite"]
             else [sys.argv[1] if len(sys.argv) > 1 else "read"])
    failed = False
    for index, case in enumerate(cases):
        home = root / str(index)
        home.mkdir(mode=0o700)
        try:
            subprocess.run([binary, home, case, *sys.argv[2:]], cwd=home, timeout=190, check=True,
                           env={"HOME": str(home), "CFFIXED_USER_HOME": str(home), "PATH": "/usr/bin:/bin"})
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
            failed = True
            print(f"FAIL {case} ({type(error).__name__})", file=sys.stderr)
    sys.exit(int(failed))
