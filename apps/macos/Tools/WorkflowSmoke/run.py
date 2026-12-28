"""Render Talos windows against a fresh home without sending system input."""
import os
from pathlib import Path
import subprocess
import tempfile

tools = Path(__file__).resolve().parent
products = Path(os.environ.get("TALOS_QA_PRODUCTS", tools.parents[1] / ".build/Build/Products/Debug")).resolve()
binaries = products / "Talos.app/Contents/MacOS"
with tempfile.TemporaryDirectory() as temp:
    home = Path(temp).resolve()
    binary = home / ("TalosWorkflowSmoke-" + home.name)
    subprocess.run(["swiftc", "-parse-as-library", "-I", products, *sorted(tools.glob("*.swift")),
                    binaries / "Talos.debug.dylib", "-Xlinker", "-rpath", "-Xlinker", binaries,
                    "-o", binary], check=True)
    env = {"CFFIXED_USER_HOME": str(home), "HOME": str(home), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
           "TALOS_TOKENIZER_DIR": str(products / "Talos.app/Contents/Resources")}
    if "LLVM_PROFILE_FILE" in os.environ:
        env["LLVM_PROFILE_FILE"] = os.environ["LLVM_PROFILE_FILE"]
    repo = home / "project"
    repo.mkdir()
    env.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull, GIT_TERMINAL_PROMPT="0")
    def git(*args):
        subprocess.run(["/usr/bin/git", *args], cwd=repo, env=env, check=True, timeout=20)

    git("init", "-q", "-b", "main")
    source = repo / "Fixture.swift"
    source.write_text("let version = 1\n")
    git("add", "Fixture.swift")
    git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-qm", "base")
    git("worktree", "add", "-q", "-b", "topic", home / "topic")
    source.write_text("let version = 2\n")
    subprocess.run([binary, home, "-AppleLanguages", "(en)", "-AppleLocale", "en_US"],
                   cwd=home, timeout=180, check=True, env=env)
