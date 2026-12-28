# Preparing Talos for macOS distribution

Run the commands from the repository root on a Mac with full Xcode selected. Use the version and build number in `apps/macos/project.yml` to identify a candidate. Run `make project` after any version change and check in the resulting Xcode files. The package name includes both numbers.

## Local verification

1. Run `make check semantic-eval` and `node --test tools/comparison.test.mjs` with Python 3 and Node 20 or newer available.
2. Run `make release-check`. This builds both Apple silicon and Intel slices and signs the native browser helper before the app. It checks the app's resources, hardened runtime, architecture slices, entitlements and signatures, then repeats the checks after ZIP extraction. It also exercises the bundled extension and helper with a temporary home and simulated Chrome APIs.
3. Run `make release-smoke` on a Mac with Accessibility access. Leave the keyboard and mouse free. The check drives an isolated copy with a unique bundle identifier, temporary storage and a local test workspace. The copy is re-signed after changing its identifier. The signature checks in step 2 use the original package.
4. Run `make release-live` with local Ollama on port 11434 and the small `qwen3.5:4b-q4_K_M` model installed, or set `RELEASE_LIVE_MODEL` to another installed small model tag. This optional foreground check verifies the warning and selected model, submits a synthetic Chat request in a fresh copy, and checks the exact visible reply, saved history and reported token counts. It requires Accessibility access. An incorrect model reply fails the check.
5. Review the [validation report](Validation.md) and [live model commands](../../README.md#build). Include a small model to check the warning and a model that can reliably execute the target tasks. Model responses can vary across runs.

`apps/macos/.build/Release` contains an ad hoc signed app, a `-local.zip` and its SHA-256 file. Keep these local. They lack a trusted Developer ID signature and Apple notarization.

## Distribution signing

An authorized maintainer needs a valid **Developer ID Application** certificate and private key in the signing keychain. Create a [notarytool keychain profile](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow) outside the repository. Keep private keys, passwords and tokens out of source control, logs and shell history.

Running this command **uploads a signed build to Apple** for notarization. Replace both example values with the exact certificate name and the saved profile name.

```sh
TALOS_DEVELOPER_ID='Developer ID Application: Example Organization (TEAMID)' \
TALOS_NOTARY_PROFILE='talos-notary' make release-distribution
```

The distribution target checks for a signing identity before building, runs the local package checks, signs with a secure timestamp and submits for notarization. Only an accepted result proceeds to stapling, ticket validation, Gatekeeper assessment and packaging. Failed checks leave any earlier verified package in place. A previous file's existence alone does not prove this run succeeded.

After a successful run, use the new ZIP and corresponding checksum in `apps/macos/.build/Distribution`. From that directory use `shasum -a 256 -c <filename>.zip.sha256` with the actual filename. Before publishing, test a downloaded copy on a clean Mac with Gatekeeper enabled, including macOS 14 and current macOS, Intel and Apple silicon. Check first launch, denied and granted permissions, model setup, tool approvals, upgrades with existing history, and the optional Chrome installation. The build targets do not tag the repository or publish a GitHub release.
