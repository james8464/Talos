"""Isolated source-repair benchmark. Treat even a successful answer as untrusted data."""
import argparse
import ast
import hashlib
import json
import operator
import os
from pathlib import Path
import random
import shutil
import statistics
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
PRODUCTS = HERE.parents[1] / ".build/Build/Products/Debug"
OPS = {ast.Add: operator.add, ast.Sub: operator.sub, ast.Mult: operator.mul,
       ast.FloorDiv: operator.floordiv, ast.Mod: operator.mod, ast.Lt: operator.lt,
       ast.Gt: operator.gt, ast.GtE: operator.ge, ast.LtE: operator.le,
       ast.Eq: operator.eq, ast.NotEq: operator.ne}
FUNCTIONS = {"min": min, "max": max, "abs": abs}


def expression(text):
    if len(text) > 512:
        raise ValueError("length")
    tree = ast.parse(text, mode="eval").body
    if len(list(ast.walk(tree))) > 90:
        raise ValueError("size")
    allowed = (ast.Name, ast.Load, ast.Constant, ast.BinOp, ast.UnaryOp, ast.Call, ast.IfExp,
               ast.Compare, ast.BoolOp, ast.USub, ast.UAdd, ast.Not, ast.And, ast.Or, *OPS)
    for node in ast.walk(tree):
        if not isinstance(node, allowed):
            raise ValueError("unsupported syntax")
        if isinstance(node, ast.Call) and (not isinstance(node.func, ast.Name) or node.func.id not in FUNCTIONS):
            raise ValueError("unsupported call")
        if isinstance(node, ast.Constant) and type(node.value) not in (int, bool):
            raise ValueError("unsupported literal")
    return tree


def calculate(node, env):
    def visit(n):
        return calculate(n, env)
    if isinstance(node, ast.Constant) and type(node.value) in (bool, int):
        if abs(node.value) <= 10**9:
            return node.value
    if isinstance(node, ast.Name):
        return env[node.id]
    if isinstance(node, ast.BinOp):
        result = OPS[type(node.op)](visit(node.left), visit(node.right))
        if abs(result) <= 10**15:
            return result
    if isinstance(node, ast.UnaryOp):
        return {ast.USub: operator.neg, ast.UAdd: operator.pos, ast.Not: operator.not_}[type(node.op)](visit(node.operand))
    if isinstance(node, ast.Call) and isinstance(node.func, ast.Name) and not node.keywords:
        return FUNCTIONS[node.func.id](*(visit(a) for a in node.args))
    if isinstance(node, ast.IfExp):
        return visit(node.body if visit(node.test) else node.orelse)
    if isinstance(node, ast.Compare):
        left = visit(node.left)
        for op, item in zip(node.ops, node.comparators):
            right = visit(item)
            if not OPS[type(op)](left, right):
                return False
            left = right
        return True
    if isinstance(node, ast.BoolOp):
        for term in node.values:
            value = visit(term)
            if bool(value) == isinstance(node.op, ast.Or):
                return value
        return value
    raise ValueError("unsupported syntax")


def cases():
    for row in (HERE / "tasks.txt").read_text().splitlines():
        if row.startswith("#"):
            kind = row.split()[1]
        elif row:
            name, params, goal, before, after = row.split(";")
            yield kind, name, params.split(), goal, before, after


def fixture(case):
    kind, name, args, goal, before, _ = case
    files = {}
    if kind == "trace":
        for i in range(120):
            files[f"profile_{i}.py"] = f"LIMIT = {i + 600}\n"
        index = int(hashlib.sha256(name.encode()).hexdigest()[:4], 16) % 120
        files[f"profile_{index}.py"] = f"LIMIT = {before}\n"
        files["settings.py"] = f"from profile_{index} import LIMIT\n"
        before = "None"
        goal += ". Get the setting via settings.py and inline its numeric value."
    files["service.py"] = f"def {name}({', '.join(args)}):\n    # {goal}\n    return {before}\n"
    task = {"trace": "Implement", "repair": "Fix", "feature": "Implement",
            "refactor": "Refactor without changing behavior"}[kind]
    prompt = (f"Read service.py. {task} the function following its comment. "
              "Return only the replacement Python expression after return. Do not change any files. "
              "Use integer arithmetic (+ - * // %), comparisons, and/or/not, conditional expressions, "
              "min, max or abs. No Markdown or explanation. Only x, y, value, balance, change, number, "
              "first, second, offset, index and celsius may be negative. Width, size, block, groups and per_page are positive.")
    return files, prompt


def vectors(case):
    _, name, args, _, _, _ = case
    rng = random.Random(name)
    boundary = [-11, -1, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 23, 24, 40, 99, 100, 101, 255, 256, 257, 400, 1900, 2000, 2100]
    for i in range(100):
        env = {}
        for key in args:
            v = boundary[i] if i < len(boundary) else rng.choice(boundary + [rng.randrange(5000)])
            if key in ("size", "groups", "per_page", "block", "width", "page"):
                v = max(1, v)
            if key not in "x y value balance change number first second offset index celsius".split():
                v = max(0, v)
            if key == "weekday":
                v %= 7
            if key in ("start", "end") and name == "elapsed":
                v %= 24
            env[key] = v
        yield env


def grade(case, reply):
    kind, _, _, _, before, after = case
    try:
        tree = expression(reply.strip())
        reference = expression(after)
        if kind == "refactor" and ast.dump(tree) == ast.dump(expression(before)):
            return "unchanged"
        if kind == "refactor":
            # Enforce the requested transformation as well as equivalent values.
            def count(root, cls):
                return sum(isinstance(n, cls) for n in ast.walk(root))
            for cls in (ast.Call, ast.IfExp, ast.Mult, ast.FloorDiv, ast.Mod, ast.Add,
                        ast.Sub, ast.Not, ast.USub, ast.And, ast.Or, ast.Compare):
                if count(tree, cls) != count(reference, cls):
                    return "structure"
            if sorted(n.func.id for n in ast.walk(tree) if isinstance(n, ast.Call)) != sorted(
                    n.func.id for n in ast.walk(reference) if isinstance(n, ast.Call)):
                return "structure"
        for env in vectors(case):
            if kind == "trace":
                env["k"] = int(before)
            expected = calculate(reference, env)
            actual = calculate(tree, {key: v for key, v in env.items() if key != "k"})
            if type(actual) != type(expected) or actual != expected:
                return "wrong"
        return "passed"
    except (ArithmeticError, SyntaxError, TypeError, ValueError, KeyError, RecursionError):
        return "invalid"


def build(root):
    binary = root / "TalosBench"
    lib = root / "Talos.debug.dylib"
    shutil.copyfile(PRODUCTS / "Talos.app/Contents/MacOS" / lib.name, lib)
    subprocess.run(["swiftc", "-parse-as-library", "-I", PRODUCTS, HERE.parent / "LiveAgent/LiveAgentTests.swift",
                    lib, "-Xlinker", "-rpath", "-Xlinker", root, "-o", binary], check=True)
    return binary


def invoke(client, model, binary, home, files, prompt):
    folder = home / ("input" if client == "talos" else "workspace")
    folder.mkdir()
    for path, content in files.items():
        (folder / path).write_text(content)
    if client == "talos":
        (home / "task").write_text(prompt)
        subprocess.run([binary, home, "benchmark", model], cwd=home, timeout=185, check=True,
                       capture_output=True, env={"HOME": str(home), "CFFIXED_USER_HOME": str(home),
                                                 "PATH": "/usr/bin:/bin"})
        result = json.loads((home / "result").read_text())
    elif client == "codex":
        cmd = ["codex", "exec", "--ephemeral", "--ignore-user-config", "--skip-git-repo-check",
               "--sandbox", "read-only", "--json", "-o", home / "result"]
        if model:
            cmd += ["-m", model]
        proc = subprocess.run(cmd + ["-"], cwd=folder, input=prompt, text=True, capture_output=True,
                              timeout=185, check=True)
        usage = [e["usage"] for e in map(json.loads, proc.stdout.splitlines()) if e.get("type") == "turn.completed"]
        result = {"reply": (home / "result").read_text(), "completed": bool(usage),
                  "tokens": sum(u["input_tokens"] + u["output_tokens"] for u in usage)}
    else:
        cmd = ["claude", "-p", "--no-session-persistence", "--output-format", "json",
               "--tools", "Read", "--permission-mode", "dontAsk"]
        if model:
            cmd += ["--model", model]
        out = json.loads(subprocess.run(cmd, input=prompt, cwd=folder, text=True, capture_output=True,
                                        timeout=185, check=True).stdout)
        usage = out["usage"]
        result = {"completed": not out["is_error"], "reply": out["result"],
                  "tokens": sum(usage.get(k, 0) for k in ("input_tokens", "output_tokens", "cache_read_input_tokens",
                                                         "cache_creation_input_tokens"))}
    workspace = home / "workspace"
    same = (workspace.is_dir() and {p.name for p in workspace.iterdir()} == set(files)
            and all(not (workspace / p).is_symlink() and (workspace / p).is_file()
                    and (workspace / p).read_bytes() == data.encode() for p, data in files.items()))
    return result, same


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--client", choices=["talos", "codex", "claude"], default="talos")
    parser.add_argument("--model")
    parser.add_argument("--limit", type=int, default=100)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    if not 1 <= args.limit <= 100 or (args.client == "talos" and not args.model):
        parser.error("Choose 1–100 tasks and specify the installed Talos model.")
    if args.client != "talos" and not shutil.which(args.client):
        parser.error("Selected CLI is unavailable.")
    tasks = list(cases())
    # Interleave categories so a short run samples each one.
    tasks = [tasks[i + j * 25] for i in range(25) for j in range(4)]
    revision = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=HERE, text=True).strip()
    rows = []
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as tmp, args.output.open("x") as report:
        binary = build(Path(tmp).resolve()) if args.client == "talos" else None
        for case in tasks[:args.limit]:
            files, prompt = fixture(case)
            row = dict(client=args.client, model=args.model or "default", revision=revision, kind=case[0], name=case[1])
            row["fixture"] = hashlib.sha256(json.dumps([files, prompt, case], sort_keys=True).encode()).hexdigest()
            row["requested"] = args.limit
            with tempfile.TemporaryDirectory() as tmp:
                start = time.monotonic()
                try:
                    result, same = invoke(args.client, args.model, binary, Path(tmp).resolve(), files, prompt)
                    answer = result.pop("reply")
                    row.update(result)
                    row["status"] = (grade(case, answer) if result["completed"] else "incomplete") if same else "mutation"
                except subprocess.TimeoutExpired:
                    row["status"] = "timeout"
                except (subprocess.CalledProcessError, OSError, ValueError, KeyError):
                    row["status"] = "runner_error"
                row["seconds"] = round(time.monotonic() - start, 3)
            print(json.dumps(row), file=report, flush=True)
            rows.append(row)
            print(len(rows), case[1], row["status"], row["seconds"], flush=True)
            if len(rows) >= 3 and all(r["status"] == "runner_error" for r in rows[-3:]):
                break
    passed = sum(r["status"] == "passed" for r in rows)
    print(f"{passed}/{args.limit} passed, median {statistics.median(r['seconds'] for r in rows):.2f}s")
    return int(passed != args.limit)


if __name__ == "__main__":
    sys.exit(main())
