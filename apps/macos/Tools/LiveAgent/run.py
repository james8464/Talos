"""Opt-in AppModel smoke test using an already installed local Ollama model."""
from pathlib import Path
import subprocess
import tempfile
import sys

products = Path(__file__).resolve().parents[2] / ".build/Build/Products/Debug"
binaries = products / "Talos.app/Contents/MacOS"
with tempfile.TemporaryDirectory() as temp:
    home = Path(temp).resolve()
    binary = home / "TalosLiveAgent"
    subprocess.run(["swiftc", "-parse-as-library", "-I", products, Path(__file__).with_name("main.swift"),
                    binaries / "Talos.debug.dylib", "-Xlinker", "-rpath", "-Xlinker", binaries,
                    "-o", binary], check=True)
    subprocess.run([binary, home, *sys.argv[1:]], cwd=home, timeout=190, check=True,
                   env={"HOME": str(home), "CFFIXED_USER_HOME": str(home), "PATH": "/usr/bin:/bin"})
