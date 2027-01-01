"""Render Talos windows against a fresh home without sending system input."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading


class LocalModel(BaseHTTPRequestHandler):
    """Supply only the local UI fixture. Never forward a prompt or execute a tool."""

    def log_message(self, *_):
        pass

    def reply(self, data):
        body = json.dumps(data).encode() + b"\n"
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/v1/models":
            return self.reply({"data": [{"id": "fixture-a"}, {"id": "fixture-b"}, {"id": "fixture-a"}]})
        if self.path == "/api/tags":
            return self.reply({"models": [{"name": "fixture:2b", "size": 1234567,
                                           "details": {"parameter_size": "2B"}}]})
        self.send_error(404)

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path == "/api/show":
            return self.reply({"capabilities": ["tools", "thinking"], "details": {"parameter_size": "2B"},
                               "model_info": {"fixture.context_length": 32768}})
        if self.path != "/api/chat":
            return self.send_error(404)
        last = request["messages"][-1]["content"]
        patch = "--- a/Fixture.swift\n+++ b/Fixture.swift\n@@ -1 +1 @@\n-let version = 2\n+let version = 3\n"
        calls = {
            "UI question": ("ask_user", {"question": "Choose a direction", "options": ["North", "South"]}),
            "UI patch": ("apply_patch", {"patch": patch}),
            "UI replacement": ("write_file", {"path": "Fixture.swift", "old_text": "version = 2",
                                              "content": "version = 3"}),
        }
        if "Review this high-impact tool call" in last:
            assert not request.get("tools")
            verdict = "allow" if "UI replacement" in last else "deny"
            message = {"content": json.dumps({"verdict": verdict, "summary": "Review " + verdict,
                       "reasons": ["Fixture change"], "risk": "low" if verdict == "allow" else "high"})}
        elif last.startswith("Return only these digits"):
            message = {"content": last.split()[-1]}
        elif last.startswith("Return a JSON object with one key value"):
            message = {"content": json.dumps({"value": last.split(".")[0].split()[-1]})}
        elif last.startswith("Call read_file once with path probe-"):
            message = {"content": "", "tool_calls": [{"function": {
                "name": "read_file", "arguments": {"path": last.split()[5].removesuffix(".")}}}]}
        elif last in calls:
            name, arguments = calls[last]
            message = {"content": "", "tool_calls": [{"function": {"name": name, "arguments": arguments}}]}
        else:
            message = {"content": "Confirmed North" if "User answer: North" in last else "Action declined"}
        self.reply({"message": {"role": "assistant", **message}, "done": True, "done_reason": "stop"})


tools = Path(__file__).resolve().parent
products = Path(os.environ.get("TALOS_QA_PRODUCTS", tools.parents[1] / ".build/Build/Products/Debug")).resolve()
binaries = products / "Talos.app/Contents/MacOS"
with tempfile.TemporaryDirectory() as temp, ThreadingHTTPServer(("127.0.0.1", 0), LocalModel) as server:
    home = Path(temp).resolve()
    binary = home / ("TalosWorkflowSmoke-" + home.name)
    subprocess.run(["swiftc", "-whole-module-optimization", "-parse-as-library", "-I", products, *sorted(tools.glob("*.swift")),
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
    threading.Thread(target=server.serve_forever, daemon=True).start()
    subprocess.run([binary, home, str(server.server_port), "-AppleLanguages", "(en)", "-AppleLocale", "en_US"],
                   cwd=home, timeout=300, check=True, env=env)
