"""Opt-in workflow and transport tests using an already installed local Ollama model."""
from pathlib import Path
import shutil
import subprocess
import tempfile
import sys

products = Path(__file__).resolve().parents[2] / ".build/Build/Products/Debug"
binaries = products / "Talos.app/Contents/MacOS"
with tempfile.TemporaryDirectory() as temp:
    root = Path(temp).resolve()
    binary = root / "TalosLiveAgent"
    # Pin one app build for every case. An incremental Xcode rebuild between
    # processes can otherwise swap out the dylib used by the compiled driver.
    library = root / "Talos.debug.dylib"
    shutil.copyfile(binaries / library.name, library)
    subprocess.run(["swiftc", "-parse-as-library", "-I", products, Path(__file__).with_name("LiveAgentTests.swift"),
                    library, "-Xlinker", "-rpath", "-Xlinker", root,
                    "-o", binary], check=True)
    # Build once, then give every case an independent home, defaults and process.
    groups = {
        "media": ["image", "pdf"],
        "suite": ["plain", "edit", "project", "json"],
        "transports": ["chat-api", "responses-api", "messages-api"],
        "workflows": ["side", "review", "plan", "skill", "ask", "steer", "goal"],
    }
    target = sys.argv[1] if len(sys.argv) > 1 else "read"
    cases = [case for group in groups.values() for case in group] if target == "all" else groups.get(target, [target])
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
