"""Exercise the debug app's actual AppModel with an isolated loopback provider."""
from collections import Counter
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

    def fail_request(self, status, retry_after=None):
        self.send_response(status)
        self.send_header("Content-Length", "0")
        if retry_after is not None:
            self.send_header("Retry-After", str(retry_after))
        self.end_headers()

    def compaction(self, request, page):
        assert request.get("tools") is None
        assert page.startswith("Summary focus requested by the user: retain timeline\n\nPrevious summary:\n")
        self.server.events["pages"] += 1
        number = self.server.events["pages"]
        previous, excerpt = page.split("\n\nNext excerpt:\n")
        assert "recent correction" not in excerpt
        if number in (1, 3):
            assert previous.endswith("Previous summary:\n")
            assert len(excerpt) == 48000 and excerpt.startswith("user:\narchive turn\n\nassistant:\nstart-")
            summary = "timeline page one"
        else:
            assert previous.endswith("Previous summary:\ntimeline page one") and excerpt.endswith("-end\n\n")
            if number == 2:
                # A failure on the final page must leave the original session intact.
                return self.fail_request(400)
            assert number == 4
            summary = "timeline both pages"
        return self.respond({"message": {"content": summary}, "done": True})

    def goal_response(self, contents):
        last = contents[-1]
        assert "This is a goal run." in contents[0]
        assert "timeline both pages" in contents[1] and "recent correction" in contents
        if last == "persisted goal":
            step = "write"
            text = '```tool\n{"name":"write_file","arguments":{"path":"goal.txt","content":"saved state"}}\n```'
        elif last.startswith("Tool result (write_file): succeeded"):
            step = "premature"
            text = "Unverified success\n[GOAL VERIFIED]"
        elif last.startswith("Tool result (verification): failed"):
            assert "Read back each changed file" in last
            self.server.events["interrupted"] += 1
            # Leave this request in flight until the first process exits.
            (self.server.home / "interrupt-goal").touch()
            self.connection.settimeout(20)
            try:
                assert self.connection.recv(1) == b""
            except ConnectionResetError:
                pass
            return
        elif last.startswith("Tool result (run_recovery)"):
            assert "Read back each changed file" in contents[0]
            assert any(item.startswith("Tool result (verification): failed") for item in contents)
            step = "resumed"
            text = "Still unverified\n[GOAL VERIFIED]"
        elif last.startswith("Continue pursuing the original goal"):
            step = "continue"
            text = '```tool\n{"name":"read_file","arguments":{"path":"goal.txt"}}\n```'
        else:
            assert last.startswith("Tool result (read_file): succeeded") and "saved state" in last
            step = "verified"
            text = "Verified saved state\n[GOAL VERIFIED]"
        self.server.events[step] += 1
        return self.respond({"message": {"content": text}, "done": True})

    def branch_response(self, contents):
        last = contents[-1]
        assert "fixture-guide-branches" in contents[0]
        if last.startswith("lineage source\n"):
            assert "frozen attachment" in last and "modified attachment" not in last
            self.server.events["original and retry"] += 1
            text = "original result"
        elif last == "prior plan":
            text = '```tool\n{"name":"update_plan","arguments":{"steps":[{"title":"retained step"}]}}\n```'
        elif last.startswith("Tool result (update_plan): succeeded"):
            assert "retained step" in contents[0]
            text = "prior plan saved"
        elif last == "branch plan":
            assert "This is a goal run." in contents[0]
            plan = {"name": "update_plan", "arguments": {"steps": [
                {"title": "future step", "status": "in_progress"}]}}
            write = {"name": "write_file", "arguments": {"path": "branch.txt", "content": "preserved"}}
            text = "\n".join("```tool\n" + json.dumps(call) + "\n```" for call in [plan, write])
        elif last.startswith("Tool result (write_file): succeeded"):
            assert "future step" in contents[0]
            text = '```tool\n{"name":"read_file","arguments":{"path":"branch.txt"}}\n```'
        elif last.startswith("Tool result (read_file): succeeded"):
            assert "preserved" in last
            text = "branch complete\n[GOAL VERIFIED]"
        else:
            assert last == "revised request"
            assert "retained step" in contents[0]
            text = "stale plan" if "future step" in contents[0] or "branch plan" in contents[0] else "clean revision"
        return self.respond({"message": {"content": text}, "done": True})

    def do_GET(self):
        self.respond({"models": [{"name": "fixture"}, {"name": "fixture-specialist"}]})

    def hosted_route(self, request):
        provider, operation = self.path[1:].split("/v1/")
        assert request["stream"] is True
        assert bool(self.headers.get("x-opencode-session")) == (provider == "openCode")
        if operation == "messages":
            assert self.headers.get("x-api-key") == "fixture-" + provider
        else:
            assert self.headers.get("Authorization") == "Bearer fixture-" + provider
        text = provider + " via " + operation
        if operation == "responses":
            events = [{"type": "response.output_text.delta", "delta": text},
                      {"type": "response.completed", "response": {"status": "completed"}}]
        elif operation == "messages":
            events = [{"type": "content_block_delta", "delta": {"type": "text_delta", "text": text}},
                      {"type": "message_stop"}]
        else:
            assert operation == "chat/completions"
            assert ("temperature" in request) == (provider != "openAI")
            events = [{"choices": [{"delta": {"content": text}}]}, "[DONE]"]
        body = "".join("data: " + (e if isinstance(e, str) else json.dumps(e)) + "\n\n" for e in events).encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path.startswith(("/openAI/", "/anthropic/", "/gemini/", "/openCode/")):
            return self.hosted_route(request)
        if self.path == "/v1/chat/completions":
            assert self.headers.get("Authorization") == "Bearer fixture-current"
            assert request["model"] == "fixture"
            return self.fail_request(401)
        if self.path == "/api/show":
            capabilities = ["thinking", "tools"] if request["model"] in ("gemma4:12b", "fixture-specialist") else []
            size = "3.8B" if request["model"] == "fixture" else "12B"
            return self.respond({"capabilities": capabilities, "details": {"parameter_size": size},
                                 "model_info": {"fixture.context_length": 65536}})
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
        if contents[-1].startswith("side fixture "):
            assert not request.get("tools")
            assert all(set(message) == {"role", "content"} for message in messages)
            if contents[-1] == "side fixture one":
                assert contents == ["side fixture one"]
                text = "short explanation"
            elif contents[-1] == "side fixture two":
                assert contents == ["side fixture one", "short explanation", "side fixture two"]
                self.server.side_done.set()
                text = '```tool\n{"name":"write_file","arguments":{"path":"side.txt","content":"wrong"}}\n```'
            elif contents[-1] == "side fixture context":
                assert contents == ["main waiting", "finished main", "side fixture context"]
                text = "saw main"
            else:
                raise AssertionError("Unexpected side chat request")
            return self.respond({"message": {"content": text}, "done": True})
        if contents[-1] == "main waiting":
            assert self.server.side_done.wait(8)
            return self.respond({"message": {"content": "finished main"}, "done": True})
        if contents[0].startswith("Update the running summary"):
            return self.compaction(request, contents[1])
        if any("SESSION_FIXTURE_47" in part for part in contents):
            if contents[-1] in ("SESSION_FIXTURE_47 sample", "SESSION_FIXTURE_47 delayed"):
                assert contents[0] == "Sampling fixture" and not request.get("tools")
                first = request["options"]["num_predict"] == 8
                if first and contents[-1].endswith(" delayed"):
                    (self.server.home / "sampling-started").touch()
                    deadline = time.monotonic() + 10
                    while not (self.server.home / "sampling-resume").exists():
                        assert time.monotonic() < deadline, "Timed out switching the sampling destination"
                        time.sleep(0.01)
                text = "" if first else "sample reply"
            elif "Review this high-impact tool call" in contents[-1]:
                text = json.dumps({"verdict": "caution", "summary": "Inspect the changes",
                                   "risk": "medium", "reasons": ["Writes files"]})
            elif contents[-1].startswith("SESSION_FIXTURE_47 implement"):
                write = {"name": "write_file", "arguments": {"path": "change.txt", "content": "isolated"}}
                text = "```tool\n" + json.dumps(write) + "\n```"
            elif contents[-1] == "SESSION_FIXTURE_47 save":
                calls = [{"name": "remember", "arguments": {"text": "fixture preference"}},
                         {"name": "update_goal", "arguments": {"text": "fixture goal", "status": "active"}}]
                text = "\n".join("```tool\n" + json.dumps(call) + "\n```" for call in calls)
            elif contents[-1] in ("SESSION_FIXTURE_47 completed", "SESSION_FIXTURE_47 remove"):
                goal = {"name": "update_goal", "arguments": {"text": "Fixture Goal", "status": contents[-1].split()[-1]}}
                text = "```tool\n" + json.dumps(goal) + "\n```"
            else:
                text = "session-reply"
            return self.respond({"message": {"content": text}, "done": True})
        assert "fixture-guide" in contents[0]
        last = contents[-1]
        if last == "transient fault":
            self.server.events[last] += 1
            if self.server.events[last] == 1:
                self.server.retry_request = request
                return self.fail_request(503)
            assert self.server.retry_request == request
            return self.respond({"message": {"content": "retry verified"}, "done": True})
        if last == "long rate limit":
            self.server.events[last] += 1
            return self.fail_request(429, retry_after=90)
        if last == "stream disconnect":
            self.server.events[last] += 1
            # End the HTTP stream after a complete-looking tool fence but
            # before the provider's terminal event. Never execute this action.
            text = 'partial evidence\n```tool\n{"name":"write_file","arguments":{"path":"lost.txt","content":"x"}}\n```'
            self.send_response(200)
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write((json.dumps({"message": {"content": text}, "done": False}) + "\n").encode())
            self.close_connection = True
            return
        if last == "archive turn":
            return self.respond({"message": {"content": "start-" + "a" * 50000 + "-end"}, "done": True})
        if last == "recent correction":
            return self.respond({"message": {"content": "retained reply"}, "done": True})
        if "persisted goal" in contents:
            return self.goal_response(contents)
        if contents[1].startswith("lineage source\n"):
            return self.branch_response(contents)
        if last in ("initial objective", "revised objective"):
            assert "This is a goal run." in contents[0]
            text = '```tool\n{"name":"ask_user","arguments":{"question":"Continue?"}}\n```'
            return self.respond({"message": {"content": text}, "done": True})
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
        if contents[1] in ("last read", "extra call"):
            read = '<tool>{"name":"read_file","path":"source.swift"}</tool>'
            if last in ("last read", "extra call"):
                text = read
            else:
                assert "smokeValue" in last and "tools" not in request
                assert "tool limit has been reached" in contents[0]
                text = "read complete" if contents[1] == "last read" else read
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
    default_products = Path(__file__).resolve().parents[2] / ".build/Build/Products/Debug"
    products = Path(os.environ.get("TALOS_QA_PRODUCTS", default_products)).resolve()
    binaries = products / "Talos.app/Contents/MacOS"
    with tempfile.TemporaryDirectory() as temp, ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as server:
        home = str(Path(temp).resolve())
        binary = home + "/TalosAgentSmoke-" + Path(home).name
        subprocess.run(["swiftc", "-whole-module-optimization", "-parse-as-library", "-I", products, *sorted(Path(__file__).parent.glob("*Tests.swift")),
                        binaries / "Talos.debug.dylib", "-Xlinker", "-rpath", "-Xlinker", binaries,
                        "-o", binary], check=True)
        server.home = Path(home)
        server.side_done = threading.Event()
        server.events = Counter()
        server.empty_attempts = 0
        server.post_action_attempts = 0
        threading.Thread(target=server.serve_forever, daemon=True).start()
        cycles = max(1, int(os.environ.get("TALOS_SMOKE_CYCLES", "3")))
        environment = {"CFFIXED_USER_HOME": home, "HOME": home, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                       "TALOS_SMOKE_CYCLES": str(cycles)}
        if "LLVM_PROFILE_FILE" in os.environ:
            environment["LLVM_PROFILE_FILE"] = os.environ["LLVM_PROFILE_FILE"]
        for flags in ([], ["--recover"]):
            resources = Path(home) / "missing-tokenizer" if flags else products / "Talos.app/Contents/Resources"
            environment["TALOS_TOKENIZER_DIR"] = str(resources)
            subprocess.run([binary, home, str(server.server_port), *flags], cwd=home, timeout=45 + 4 * cycles,
                           check=True, env=environment)
        for mode in ("--sessions", "--preferences", "--routes"):
            with tempfile.TemporaryDirectory() as independent:
                directory = str(Path(independent).resolve())
                server.home = Path(directory)
                subprocess.run([binary, directory, str(server.server_port), mode], cwd=directory, timeout=60,
                               check=True, env={**environment, "HOME": directory, "CFFIXED_USER_HOME": directory,
                                                "TALOS_TOKENIZER_DIR": str(products / "Talos.app/Contents/Resources")})
        expected = Counter({"transient fault": 2, "long rate limit": 1, "stream disconnect": 1,
                            "pages": 4, "write": 1, "premature": 1, "interrupted": 1,
                            "resumed": 1, "continue": 1, "verified": 1, "original and retry": 2})
        if server.events != expected:
            raise AssertionError(f"Unexpected request counts: {server.events}")
