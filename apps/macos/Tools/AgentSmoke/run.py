"""Exercise the debug app's actual AppModel with an isolated loopback provider."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import time


class Fixture(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def respond(self, obj):
        body = (json.dumps(obj) + "\n").encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.respond({"models": [{"name": "fixture"}, {"name": "fixture-specialist"}]})

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path == "/v1/chat/completions":
            assert self.headers.get("Authorization") == "Bearer fixture-current"
            assert request["model"] == "fixture"
            self.send_response(401)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if self.path == "/api/show":
            capabilities = ["thinking", "tools"] if request["model"] in ("gemma4:12b", "fixture-specialist") else []
            return self.respond({"capabilities": capabilities, "model_info": {"fixture.context_length": 65536}})
        if self.path != "/api/chat":
            return self.send_error(404)
        if request.get("stream") is False and request.get("options", {}).get("num_predict") == 1:
            names = {item["function"]["name"] for item in request.get("tools", [])}
            count = 507 if "write_file" in names else (505 if "read_file" in names else 500)
            if names:
                assert "ask_user" in names
            return self.respond({"message": {"content": ""}, "done": True, "prompt_eval_count": count})
        messages = request["messages"]
        contents = [message["content"] for message in messages]
        assert "fixture-guide" in contents[0]
        last = contents[-1]
        if last == "counter sample":
            return self.respond({"message": {"content": "text only"}, "done": True})
        if contents[1].startswith("Use the Manual Check skill"):
            instructions = contents[0]
            assert instructions.index("personal-marker") < instructions.index("fixture-guide")
            assert instructions.count("fixture-guide") == 1 and "subtree-marker" not in instructions
            assert "advertised-helper-marker" in instructions and "loaded-helper-marker" not in instructions
            assert "private-manual-marker" not in instructions and "Manual Check" not in instructions
            assert contents[1].endswith("Inspect task-$HOME") and "disable-model-invocation" not in contents[1]
            if last == contents[1]:
                call = {"name": "read_skill", "arguments": {"name": "helper"}}
            elif "Tool result (read_skill)" in last:
                assert "loaded-helper-marker" in last
                call = {"name": "read_file", "arguments": {"path": "nested/fixture.txt"}}
            else:
                assert "Tool result (read_file)" in last and "nested-file-marker" in last
                assert "subtree-marker" in last and "personal-marker" not in last and "fixture-guide" not in last
                return self.respond({"message": {"content": "skill context verified"}, "done": True})
            return self.respond({"message": {"content": "```tool\n" + json.dumps(call) + "\n```"}, "done": True})
        if contents[1] == "history step 0":
            if last.startswith("history step "):
                path = "created.txt" if last == "history step 1" else "history.txt"
                call = {"name": "write_file", "arguments": {"path": path, "content": last}}
                text = "```tool\n" + json.dumps(call) + "\n```"
            else:
                assert "Tool result (write_file): succeeded" in last
                text = "revision complete"
            return self.respond({"message": {"content": text}, "done": True})
        if last == "targeted preview":
            call = {"name": "write_file", "arguments": {
                "path": "source.swift", "old_text": "42", "content": "43"}}
            return self.respond({"message": {"content": "", "tool_calls": [{"function": call}]},
                                 "done": True, "done_reason": "stop"})
        if contents[1] == "native read":
            if last == "native read":
                call = {"name": "read_file", "arguments": {"path": "source.swift"}}
                return self.respond({"message": {"content": "", "tool_calls": [{"function": call}]},
                                     "done": True, "done_reason": "stop"})
            assert messages[-2]["role"] == "assistant"
            assert messages[-2]["tool_calls"][0]["function"] == {
                "name": "read_file", "arguments": {"path": "source.swift"}}
            assert messages[-1]["role"] == "tool" and messages[-1]["tool_name"] == "read_file"
            assert "let smokeValue = 42" in last and "If this satisfies the request" in last
            return self.respond({"message": {"content": "native result verified"}, "done": True})
        if contents[1] in ("plan check", "skip question", "stop question"):
            names = {item["function"]["name"] for item in request["tools"]}
            assert "read_file" in names and "ask_user" in names
            assert ("write_file" in names) == (contents[1] == "stop question")
            if "Tool result (ask_user)" in last:
                assert "User answer: Two" in last
                assert messages[-2]["tool_calls"][0]["function"]["name"] == "ask_user"
                assert messages[-1]["role"] == "tool" and messages[-1]["tool_name"] == "ask_user"
                calls = [{"name": "read_file", "arguments": {"path": "source.swift"}},
                         {"name": "write_file", "arguments": {"path": "result.txt", "content": "blocked"}}]
            else:
                calls = [{"name": "ask_user", "arguments": {"question": "Which?", "options": ["One", "Two"]}}]
                if contents[1] == "plan check":
                    return self.respond({"message": {"content": "", "tool_calls": [{"function": calls[0]}]}, "done": True})
            text = "\n".join("```tool\n" + json.dumps(call) + "\n```" for call in calls)
            return self.respond({"message": {"content": text}, "done": True})
        if contents[1] == "empty after action":
            if last == "empty after action":
                text = '```tool\n{"name":"read_file","arguments":{"path":"source.swift"}}\n```'
            else:
                self.server.post_action_attempts += 1
                text = "" if self.server.post_action_attempts == 1 else "unexpected retry"
            return self.respond({"message": {"content": text}, "done": True})
        if last == "empty reply":
            self.server.empty_attempts += 1
            text = "" if self.server.empty_attempts == 1 else "recovered"
            return self.respond({"message": {"content": text}, "done": True})
        if contents[1] in ("Read absent.txt", "Read source.swift"):
            text = "I cannot access external files or tools."
            if last == "Read source.swift":
                text = "I am ready to read source.swift. Please wait for the tool result."
            elif contents[1] == "Read source.swift" and "No file tool was attempted" in last:
                text = '```tool\n{"name":"read_file","arguments":{"path":"source.swift"}}\n```'
            elif "Tool result (read_file)" in last:
                assert "smokeValue" in last
                text = "verified read"
            return self.respond({"message": {"content": text}, "done": True})
        if last.startswith(("stress-", "queued-")):
            assert "fixture-guide-left" in contents[0] or "fixture-guide-right" in contents[0]
            time.sleep(0.04)
            return self.respond({"message": {"content": "done-" + last}, "done": True})
        if last == "distinct":
            assert request["model"] == "fixture-specialist" and "audit-marker" in contents[0]
            return self.respond({"message": {"content": "specialist verified"}, "done": True})
        if contents[1] in ("left", "right"):
            assert "fixture-guide-" + contents[1] in contents[0]
            if contents[1] == "left":
                assert request["model"] == "fixture"
            if last in ("left", "right"):
                calls = [{"name": "write_file", "arguments": {"path": path, "content": contents[1]}}
                         for path in ("one.txt", "two.txt")]
                text = "\n".join("```tool\n" + json.dumps(call) + "\n```" for call in calls)
            else:
                assert "Tool result (write_file)" in last
                text = "project complete"
            return self.respond({"message": {"content": text}, "done": True})
        if contents[1] == "steering":
            if last == "steering":
                (self.server.home / "steering").touch()
                for _ in range(500):
                    if (self.server.home / "redirected").exists():
                        break
                    time.sleep(0.02)
                else:
                    raise AssertionError("No steering correction received")
                stale = {"name": "write_file", "arguments": {"path": "stale.txt", "content": "unexpected"}}
                return self.respond({"message": {"content": "```tool\n" + json.dumps(stale) + "\n```"}, "done": True})
            assert last == "replace" and messages[-1]["role"] == "user"
            assert "stale.txt" not in "".join(contents)
            return self.respond({"message": {"content": "corrected"}, "done": True})
        if last in ("waiting", "alpha", "beta"):
            if last == "waiting":
                (self.server.home / "waiting").touch()
                time.sleep(0.15)
            else:
                time.sleep(0.3)
            reply = "stale report" if last == "waiting" else last + " finished"
            try:
                return self.respond({"message": {"content": reply}, "done": True})
            except (BrokenPipeError, ConnectionResetError):
                return
        assert "let smokeValue = 42" in contents[1]
        if last.startswith("first\n"):
            text = '```json\n{"name":"write_file","arguments":{"path":"result.txt","content":"must not run"}\n```'
        elif last == "next":
            text = "queue complete"
        elif "Tool result (write_file)" in last:
            text = '```tool\n{"name":"read_file","arguments":{"path":"result.txt"}}\n```'
        elif "Tool result (read_file)" in last:
            assert "42" in last
            text = "verified"
        else:
            assert last == "switch" or "Retry only write_file" in last
            value = "blocked" if last == "switch" else "42"
            call = {"name": "write_file", "arguments": {"path": "result.txt", "content": value}}
            if last != "switch":
                return self.respond({"message": {"content": "", "tool_calls": [{"function": call}]},
                                     "done": True, "done_reason": "stop"})
            text = "```tool\n" + json.dumps(call) + "\n```"
        self.respond({"message": {"role": "assistant", "content": text}, "done": True,
                      "done_reason": "stop", "prompt_eval_count": 500, "eval_count": 20})


if __name__ == "__main__":
    products = Path(__file__).resolve().parents[2] / ".build/Build/Products/Debug"
    binaries = products / "Talos.app/Contents/MacOS"
    with tempfile.TemporaryDirectory() as temp, ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as server:
        home = str(Path(temp).resolve())
        binary = home + "/TalosAgentSmoke"
        subprocess.run(["swiftc", "-parse-as-library", "-I", products, Path(__file__).with_name("main.swift"),
                        binaries / "Talos.debug.dylib", "-Xlinker", "-rpath", "-Xlinker", binaries,
                        "-o", binary], check=True)
        server.home = Path(home)
        server.empty_attempts = 0
        server.post_action_attempts = 0
        threading.Thread(target=server.serve_forever, daemon=True).start()
        cycles = max(1, int(os.environ.get("TALOS_SMOKE_CYCLES", "3")))
        for flags in ([], ["--recover"]):
            subprocess.run([binary, home, str(server.server_port), *flags], cwd=home, timeout=45 + 4 * cycles,
                           check=True, env={"CFFIXED_USER_HOME": home, "HOME": home,
                                            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                                            "TALOS_SMOKE_CYCLES": str(cycles)})
