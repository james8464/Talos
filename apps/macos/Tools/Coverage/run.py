"""Measure production Swift coverage. Opt in to foreground testing with --ui."""
import argparse
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def record(lines, directory, suite, executable, command, env):
    with tempfile.TemporaryDirectory(dir=directory) as scratch:
        folder = Path(scratch)
        profile = folder / "merged.profdata"
        subprocess.run(command, check=True, env={**env, "LLVM_PROFILE_FILE": str(folder / "%p-%m.profraw")})
        raw = [p for p in folder.glob("*.profraw") if p.stat().st_size]
        if not raw:
            raise SystemExit(f"No profiles collected for {suite}")
        subprocess.run(["xcrun", "llvm-profdata", "merge", "-sparse", "-o", profile, *raw], check=True)
        data = subprocess.check_output(["xcrun", "llvm-cov", "export", "-format=lcov", "-skip-functions",
                                        "-instr-profile", profile, executable], text=True)
    # The test bundle and app compile many of the same files. Union line
    # identities and their hits, never add the two targets' denominators.
    source = None
    hits = 0
    for entry in data.splitlines():
        if entry.startswith("SF:"):
            source = lines.get(Path(entry[3:]).resolve())
        elif source is not None and entry.startswith("DA:"):
            number, count = map(int, entry[3:].split(",")[:2])
            hits += count > 0
            source[number] = source.get(number, False) or count > 0
    if not hits:
        raise SystemExit(f"No production Swift coverage for {suite}")


def main(directory, ui):
    root = Path(__file__).resolve().parents[2]
    products = directory / "Build/Products/Debug"
    headless = directory / "lines.tsv"
    live = directory / "lines-live.tsv"
    headless.unlink(missing_ok=True)
    partial = directory / "lines-partial.tsv"
    if ui:
        live.unlink(missing_ok=True)
        partial.unlink(missing_ok=True)
    tests = products / "TalosTests.xctest"
    library = products / "Talos.app/Contents/MacOS/Talos.debug.dylib"
    host = products / "TalosNativeHost"
    developer = Path(subprocess.check_output(["xcode-select", "-p"], text=True).strip())
    xctest = developer / "Platforms/MacOSX.platform/Developer/Library/Xcode/Agents/xctest"
    lines = {p: {} for folder in ("Talos", "ToolParser", "NativeHost") for p in (root / folder).rglob("*.swift")}
    env = dict(os.environ, TALOS_QA_PRODUCTS=str(products), TALOS_NATIVE_HOST_BIN=str(host))
    record(lines, directory, "XCTest", tests / "Contents/MacOS/TalosTests", [xctest, tests], env)
    record(lines, directory, "agent", library, [sys.executable, "-B", root / "Tools/AgentSmoke/run.py"], env)
    record(lines, directory, "browser", host, ["node", "--test", *sorted((root / "Tools/BrowserBridge").glob("*.mjs"))], env)
    write_report(root, headless, lines)
    if ui:
        driver = directory / "localization-eval"
        subprocess.run(["swiftc", root / "Tools/LocalizationEval/main.swift", "-o", driver], check=True)
        record(lines, directory, "workflows", library, [sys.executable, "-B", root / "Tools/WorkflowSmoke/run.py"], env)
        # Preserve the last completed suite if another app takes focus.
        # Only a successful full traversal can produce lines-live.tsv.
        write_report(root, partial, lines)
        record(lines, directory, "desktop", library, [sys.executable, "-B", root / "Tools/DesktopSmoke/run.py", "--live"], env)
        write_report(root, partial, lines)
        record(lines, directory, "localization", library, [driver, products / "Talos.app"], env)
        write_report(root, live, lines)
        partial.unlink(missing_ok=True)


def write_report(root, report, lines):
    total = sum(map(len, lines.values()))
    covered = sum(sum(file.values()) for file in lines.values())
    rows = ["source\thit\tmapped\tmissed_lines"]
    for path, file in sorted(lines.items()):
        missed = ",".join(str(n) for n in sorted(file) if not file[n])
        rows.append(f"{path.relative_to(root)}\t{sum(file.values())}\t{len(file)}\t{missed}")
    report.write_text("\n".join(rows) + "\n", encoding="utf-8")
    mapped = sum(bool(file) for file in lines.values())
    touched = sum(any(file.values()) for file in lines.values())
    print(f"Production Swift: {covered}/{total} mapped lines ({covered / total:.2%})")
    print(f"{touched} files exercised, {mapped - touched} with zero hits, {len(lines) - mapped} unmapped")
    print(f"Per-file results and missed lines: {report}", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--ui", action="store_true", help="Focus the disposable app and editor fixtures.")
    args = parser.parse_args()
    main(args.directory.resolve(), args.ui)
