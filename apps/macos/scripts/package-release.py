"""Stage, sign, archive, and revalidate a universal Talos build on macOS."""
import argparse
import hashlib
import os
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
ENTITLEMENTS = ROOT / "Signing/Talos.entitlements"
EXTENSION = {"manifest.json", "popup.html", "popup.js", "background.js", "bridge.js", "README.md"}
HELPER = Path("Contents/Helpers/TalosNativeHost")
RESOURCES = Path("Contents/Resources")


def require(condition, reason):
    if not condition:
        raise SystemExit(reason)


def output(*args):
    return subprocess.check_output(args)


def run(*args):
    subprocess.run(args, check=True)


def credentials():
    identity = os.environ.get("TALOS_DEVELOPER_ID", "").strip()
    profile = os.environ.get("TALOS_NOTARY_PROFILE", "").strip()
    require(identity.startswith("Developer ID Application: ") and profile,
            "Set TALOS_DEVELOPER_ID to a Developer ID Application identity and "
            "TALOS_NOTARY_PROFILE to a notarytool keychain profile.")
    identities = output("/usr/bin/security", "find-identity", "-v", "-p", "codesigning").decode()
    matches = [fingerprint for fingerprint, name in re.findall(r'([A-Fa-f0-9]{40}) "([^"]+)"', identities)
               if name == identity]
    require(len(matches) == 1, "Expected one valid matching Developer ID Application identity with a private key.")
    return matches[0], profile


def inspect_product(app, *, stapled=False):
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    require(info.get("CFBundleIdentifier") == "app.talos.macos" and
            info.get("CFBundleExecutable") == "Talos" and info.get("LSMinimumSystemVersion") == "14.0",
            "Unexpected app identifier, executable, or deployment target.")
    for key in ("NSMicrophoneUsageDescription", "NSSpeechRecognitionUsageDescription", "NSLocalNetworkUsageDescription"):
        require(info.get(key), f"Missing {key}")
    version, build = info["CFBundleShortVersionString"], info["CFBundleVersion"]
    require(all(re.fullmatch(r"[0-9]+(?:\.[0-9]+)*", value) for value in (version, build)), "Invalid app version.")
    for binary in (app / "Contents/MacOS/Talos", app / HELPER):
        require(os.access(binary, os.X_OK), f"Missing executable {binary.name}")
        architectures = set(output("/usr/bin/lipo", "-archs", binary).split())
        require(architectures == {b"arm64", b"x86_64"}, f"Expected universal executable {binary.name}")
    resources = app / RESOURCES
    required = {"Talos.icns", "Assets.car", "cl100k_base.tiktoken", "o200k_base.tiktoken",
                "en.lproj/Localizable.stringsdict", "fr.lproj/Localizable.stringsdict",
                "fr.lproj/Localizable.strings", "fr.lproj/InfoPlist.strings"}
    for path in required:
        require((resources / path).stat().st_size > 0, f"Missing resource {path}")
    for name in EXTENSION:
        require((resources / "talos-browser" / name).read_bytes() ==
                (ROOT / "Extension/talos-browser" / name).read_bytes(), f"Stale browser resource {name}")
    allowed = {"Contents/Info.plist", "Contents/PkgInfo", "Contents/MacOS/Talos", str(HELPER),
               "Contents/_CodeSignature/CodeResources"}
    if stapled:
        # The stapled ticket is separate from the signature's resource seal.
        allowed.add("Contents/CodeResources")
    allowed.update(str(RESOURCES / path) for path in required)
    allowed.update(str(RESOURCES / "talos-browser" / name) for name in EXTENSION)
    for path in app.rglob("*"):
        require(not path.is_symlink() and (path.is_dir() or str(path.relative_to(app)) in allowed),
                f"Unexpected file in release build {path.relative_to(app)}")
    return f"Talos-{version}-{build}"


def sign(app, identity):
    args = ("/usr/bin/codesign", "--force", "--sign", identity, "--options", "runtime",
            "--timestamp=none" if identity == "-" else "--timestamp")
    run(*args, "--identifier", "app.talos.nativehost", app / HELPER)
    run(*args, "--entitlements", ENTITLEMENTS, app)


def verify(app, distribution):
    run("/usr/bin/codesign", "--verify", "--deep", "--strict", "--all-architectures", app)
    for arch in ("arm64", "x86_64"):
        for item in (app, app / HELPER):
            detail = subprocess.check_output(["/usr/bin/codesign", "-dvv", "--arch", arch, item],
                                             stderr=subprocess.STDOUT)
            require(re.search(rb"flags=0x[0-9a-f]+\([^)]*\bruntime\b", detail), f"Hardened runtime missing on {item.name} ({arch})")
            if distribution:
                require(b"Authority=Developer ID Application:" in detail and b"Timestamp=" in detail,
                        f"Missing Developer ID or secure timestamp on {item.name}")
        entitlements = output("/usr/bin/codesign", "-d", "--arch", arch, "--xml", "--entitlements", "-", app)
        require(plistlib.loads(entitlements) == plistlib.loads(ENTITLEMENTS.read_bytes()),
                f"Incorrect app entitlements ({arch})")
    if distribution:
        run("xcrun", "stapler", "validate", app)
        run("/usr/sbin/spctl", "--assess", "--type", "execute", "--verbose=2", app)


def archive(app, target):
    run("/usr/bin/ditto", "-c", "-k", "--keepParent", app, target)


def notarize(app, profile):
    upload = app.parent / "submission.zip"
    archive(app, upload)
    result = plistlib.loads(output("xcrun", "notarytool", "submit", upload, "--wait",
                                   "--keychain-profile", profile, "--output-format", "plist"))
    require(result.get("status") == "Accepted", f"Apple did not accept submission {result.get('id')}.")
    run("xcrun", "stapler", "staple", app)


def install(files, destination):
    # Replace only our own outputs, restoring the prior set if any rename fails.
    with tempfile.TemporaryDirectory(dir=destination) as backup:
        replaced = []
        installed = []
        try:
            for source in files:
                target = destination / source.name
                if target.exists() or target.is_symlink():
                    target.rename(Path(backup) / target.name)
                    replaced.append(target)
                source.rename(target)
                installed.append((source, target))
        except BaseException:
            for source, target in reversed(installed):
                target.rename(source)
            for target in replaced:
                (Path(backup) / target.name).rename(target)
            raise


def package(product, distribution):
    identity, profile = credentials() if distribution else ("-", None)
    destination = ROOT / ".build" / ("Distribution" if distribution else "Release")
    destination.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=destination) as temp:
        stage = Path(temp)
        app = stage / "Talos.app"
        run("/usr/bin/ditto", product, app)
        name = inspect_product(app)
        sign(app, identity)
        if distribution:
            run("/usr/bin/codesign", "--verify", "--deep", "--strict", "--all-architectures", app)
            notarize(app, profile)
        verify(app, distribution)
        package = stage / (name + (".zip" if distribution else "-local.zip"))
        archive(app, package)
        extracted = stage / "unpacked"
        run("/usr/bin/ditto", "-x", "-k", package, extracted)
        restored = extracted / app.name
        inspect_product(restored, stapled=distribution)
        verify(restored, distribution)
        checksum = stage / (package.name + ".sha256")
        digest = hashlib.sha256(package.read_bytes()).hexdigest()
        checksum.write_text(f"{digest}  {package.name}\n")
        install([app, package, checksum], destination)
        print("Notarized" if distribution else "Ad hoc, local testing only", destination / package.name, digest)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("local", "preflight", "distribution"))
    parser.add_argument("product", nargs="?", type=Path)
    options = parser.parse_args()
    if options.mode == "preflight":
        credentials()
    elif options.product is None:
        parser.error("Provide the Release product path.")
    else:
        package(options.product, options.mode == "distribution")
