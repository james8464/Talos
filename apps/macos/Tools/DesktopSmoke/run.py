"""Verify desktop controls on a disposable AppKit editor. Pass --live to focus it."""
import argparse
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import uuid


def run():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--live", action="store_true",
                        help="Briefly activate one disposable window and type only into its editor.")
    args = parser.parse_args()
    here = Path(__file__).resolve().parent
    products = Path(os.environ.get("TALOS_QA_PRODUCTS", here.parents[1] / ".build/Build/Products/Debug")).resolve()
    binaries = products / "Talos.app/Contents/MacOS"
    with tempfile.TemporaryDirectory(prefix="talos-desktop-") as temp:
        home = Path(temp).resolve()
        runner = home / "DesktopSmoke"
        subprocess.run(["swiftc", "-parse-as-library", "-I", products, here / "DesktopSmokeTests.swift",
                        binaries / "Talos.debug.dylib", "-Xlinker", "-rpath", "-Xlinker", binaries,
                        "-o", runner], check=True)
        env = {"CFFIXED_USER_HOME": str(home), "HOME": str(home),
               "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"}
        if os.environ.get("LLVM_PROFILE_FILE"):
            env["LLVM_PROFILE_FILE"] = os.environ["LLVM_PROFILE_FILE"]
        command = [runner]
        if args.live:
            bundle = home / "Fixture.app/Contents"
            (bundle / "MacOS").mkdir(parents=True)
            shutil.copy2(runner, bundle / "MacOS/Fixture")
            identifier = "app.talos.desktopfixture." + uuid.uuid4().hex
            (bundle / "Info.plist").write_bytes(plistlib.dumps({
                "CFBundleIdentifier": identifier, "CFBundleName": "Talos Desktop Fixture",
                "CFBundleExecutable": "Fixture", "CFBundlePackageType": "APPL",
                "CFBundleVersion": "1",
            }))
            command.extend(["--live", identifier])
        result = subprocess.run(command, env=env, cwd=home, timeout=35)
        return result.returncode


if __name__ == "__main__":
    raise SystemExit(run())
