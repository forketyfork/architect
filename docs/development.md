# Development

This document covers local setup, build/test commands, and release steps.

## Prerequisites

- Nix with flakes enabled (the dev shell is defined in `flake.nix` at the repository root)
- macOS: Xcode Command Line Tools if you plan to use Homebrew dependencies

## Setup

1. (Optional) Pre-fetch the build dependencies to speed up the first build:
   ```bash
   just setup
   ```
   `just setup` runs `zig build --fetch`; the regular build fetches the dependencies automatically if you skip this step. It does not use `zig fetch`, which in Zig 0.17 caches a tarball that later builds cannot read (https://codeberg.org/ziglang/zig/issues/37053).

2. Enter the development shell:
   ```bash
   nix develop
   ```

   Or, if using direnv:
   ```bash
   direnv allow
   ```

   On macOS hosts where the active `MacOSX.sdk` only exposes `arm64e` targets, the dev shell retains a workaround, added during the Zig 0.16.0 migration, for native Darwin linking errors such as `undefined symbol: __availability_version_check`. The upstream tracker for this regression is https://codeberg.org/ziglang/zig/issues/31756.

   If `MacOSX15.4.sdk` is installed, the dev shell can expose it through a fake `DEVELOPER_DIR` whose `usr/bin/xcrun` is a narrow shim for `xcrun --sdk macosx --show-sdk-path`. If that legacy SDK has been removed, the helper is a no-op and the build uses the active SDK instead. `build.zig` resolves the SDK through `SDKROOT`, `DEVELOPER_DIR`, `xcrun`, and known installation paths, then supplies its framework and system-library directories explicitly.

   Keep the workaround until a macOS host confirms that Zig handles the arm64e-only SDK stubs correctly. If the active `MacOSX.sdk/usr/lib/libSystem.tbd` advertises `arm64-macos` again, or the legacy 15.4 SDK is unavailable, the shell hook becomes a no-op. Newer SDK framework stubs may re-export `/usr/lib/libobjc.A.dylib`; the build links `objc` explicitly so Zig can resolve that dependency from the selected SDK.

   The Homebrew formula sources the same helper while building from source, so Homebrew installs receive the SDK selection even though they do not run inside the Nix development shell.

3. Verify the environment:
   ```bash
   zig version  # Should show 0.17.1 (the version zwanzig v0.18.0 accepts)
   just --list  # Show available commands
   ```

## Build and Run

Build the project:
```bash
just build
# or
zig build
```

Build optimized release:
```bash
zig build -Doptimize=ReleaseFast
```

`-Dversion=<version>` sets the version Architect reports to terminal applications in its XTVERSION reply (`Architect <version>`); it defaults to `dev`. The release workflow and the Homebrew formula pass the tag version.

Run the application:
```bash
just run
# or
zig build run
```

Run with a custom log directory (see `docs/configuration.md` for logging details):
```bash
just run --log-dir .tmp/architect-debug-logs
# or
zig build run -- --log-dir .tmp/architect-debug-logs
```

## Dependencies and Tooling

- **ghostty-vt** is fetched as a pinned tarball via the Zig package manager (`build.zig.zon`).
- **Zwanzig v0.18.0** is pinned as a Zig build dependency and runs as a host-targeted `ReleaseFast` build tool through `zig build lint`. Architect passes its requested target architecture and operating system to Zwanzig for target-aware analysis.
- **SDL3** and **SDL3_ttf** are provided by Nix. SDL3 is pinned to 3.4.18 via `overlays/sdl3-3-4-18.nix` with binaries cached in the public `forketyfork` Cachix to avoid rebuilds.
  When bumping SDL, re-check the workaround in `src/platform/sdl_mouse_workaround.zig` against the new SDL's Cocoa sources; its `verified_sdl_version` test fails until you either delete the workaround or bump the constant.

SDL3 and the platform C APIs are translated at build time with Zig's built-in
`addTranslateC` steps using the small header shims under `src/c/`. When SDL is
provided outside the compiler's default search paths, `SDL3_INCLUDE_PATH` and
`SDL3_TTF_INCLUDE_PATH` supply the include paths to both translation and
compilation. The Homebrew formula sets these variables from the installed SDL
formula prefixes before starting the build. On macOS, framework headers use
the SDK path discovered from `SDKROOT`, `DEVELOPER_DIR`, or `xcrun`, in that
order. The macOS cwd query uses a narrow declaration in `src/c/libproc.h` and
the compiled `src/c/libproc.c` wrapper rather than translating Apple's full
Mach/libproc header tree, whose layout is incompatible with Zig's translate-c and the
new SDK headers.

## Tests and Formatting

Run tests:
```bash
just test
# or
zig build test
```

`just test` also runs the Python script tests (`scripts/test_*.py`); `zig build test` runs only the Zig tests.

Tests live next to the code they cover. Zig only collects tests from files it
actually analyzes, so **a new file with tests must be listed in the
`test { _ = @import(...); }` block at the bottom of `src/main.zig`** — otherwise
its tests compile but silently never run. `scripts/check-test-registry.sh`
(part of `just lint`) fails the build when a file with tests is missing from
that block.

`scripts/check-unchecked-utf8.sh` (also part of `just lint`) rejects
`std.unicode.Utf8Iterator` literals and `Utf8View.initUnchecked`. Both assume
valid UTF-8, and a malformed byte is undefined behavior in release builds. Use
`src/ui/utf8_text.zig` for UI text instead.

The MCP test binary drives a complete stdio `tools/call` request against an
isolated runtime directory and verifies the structured error returned when
Architect is not running. This also covers environment initialization before
control-socket discovery. It also checks the tool catalog against the control
schema: every `control.Op` has a tool, and every property a tool's input schema
lists is a field the argument parser knows.

Unit tests cannot cover the window. To check the MCP tools against a real app,
run `scripts/mcp_smoke.py` while Architect is running (see
[`docs/ai-integration.md`](ai-integration.md#smoke-test)); it calls every tool
through `architect-mcp` and verifies the results, including what the terminals
show.

Keyboard regression tests cover all combinations of Shift, Ctrl, Option, and
Command on navigation and function keys in normal/application cursor modes and
legacy/Kitty encoding. They also verify exact app shortcuts, compatibility
bindings with left/right/both-side SDL modifiers, negotiated terminal options,
and Kitty press/repeat/release actions. A property test checks every mapped key
with every Command combination across legacy, modifyOtherKeys, and Kitty
encodings: the output is empty, an explicit macOS line-editing binding, or a
sequence whose modifier parameter carries Command. Pipe-backed input tests verify event
delivery, press ownership across focus changes, invalidation on session restart,
and deferred Escape tap/hold behavior. Extend this coverage when adding a key
mapping or shortcut; use side-specific SDL masks to model real keyboard events.

Check formatting and script linting:
```bash
just lint
# or
zig fmt --check src/
shellcheck scripts/*.sh scripts/verify-setup.sh
ruff check scripts/*.py
```

Format code:
```bash
zig fmt src/
```

## Release Process

macOS release binaries are automatically built for ARM64 (Apple Silicon) via GitHub Actions when a version tag is pushed:

```bash
git tag v0.1.0
git push origin v0.1.0
```

The Release workflow bundles the app, then signs its libraries, MCP helper and app with Developer ID, the hardened runtime and secure timestamps. [Signing](../scripts/sign-macos.sh) uses a temporary keychain with a fresh password. When `codesign` fails, the script prints its message with the signing identity redacted, and for each identity in the temporary keychain its kind and whether it matches the configured identity, without printing names. The keychain joins the user's keychain search list while signing so `codesign` can resolve the identity by name. The keychain is deleted before [notarization](../scripts/notarize-macos.sh). The workflow requires Apple's `Accepted` result, staples the ticket, checks Gatekeeper and verifies the signature and ticket again after extracting the archive.

Only a `v*` tag push publishes a release and starts the formula update. A tag push with missing credentials fails before building. Manual runs with missing credentials warn and skip the build. Forks skip the release workflow jobs. For local testing, `scripts/bundle-macos.sh` uses ad-hoc signing by default.

Pull request CI (`.github/workflows/build.yml`) builds, tests, and lints on Linux and Apple Silicon, so a problem that only affects the macOS release target shows up before the tag. Intel Macs are not supported, so neither workflow has an Intel runner.

After the binaries are built, the `update-formula` job downloads the tag's source tarball and runs `scripts/update_formula.py`, then opens a PR that updates `Formula/architect.rb`. The script sets the formula's `url` and `sha256` from the tarball and reads the Zig version the tag pins as `minimum_zig_version` in its own `build.zig.zon`. It sets the formula's Zig build dependency to plain `zig` when homebrew-core's `zig` is that minor release (same major.minor, patch at least the pin), and to `zig@X.Y` when that versioned formula is. When neither formula provides the pinned Zig, the script fails and the job fails with it; nothing falls back to a default, and the formula is left unchanged. Bumping Zig therefore needs no manual formula edit, but a release cannot update the formula until Homebrew ships the pinned Zig. `scripts/test_update_formula.py` covers the mapping and the formula edit on a fixture formula and runs as part of `just test`.

Each release includes `architect-macos-arm64.tar.gz` (Apple Silicon). The archive contains `Architect.app` with both `Contents/MacOS/architect` and the stdio MCP helper `Contents/MacOS/architect-mcp`.

The release archive is built on a GitHub-hosted macOS arm64 runner.

The QA branches qa/am-* exercise the Air auto-merge loop on this repository.

### Code Signing and Notarization Setup

Use an Apple Developer Program account. In Keychain Access, export the **Developer ID Application** certificate and its private key together as a password-protected PKCS#12 file. In [App Store Connect](https://appstoreconnect.apple.com/access/integrations/api), create a team API key with the Developer role. Download its private key when you create it and keep it in secure storage.

Add these repository secrets in **Settings → Secrets and variables → Actions**. Keep key material out of terminal output, shell history and the checkout.

| Secret | Value |
| --- | --- |
| `APPLE_CERTIFICATE_P12` | Base64-encoded PKCS#12 file |
| `APPLE_CERTIFICATE_PASSWORD` | Export password |
| `APPLE_SIGNING_IDENTITY` | Full certificate common name, including the `Developer ID Application: ` prefix and team ID |
| `APPLE_API_KEY_ID` | App Store Connect team key ID |
| `APPLE_API_ISSUER_ID` | Team issuer ID |
| `APPLE_API_KEY_P8` | Complete multiline private key from the downloaded file |

### Verify a release candidate

Run **Actions → Release → Run workflow** on a trusted ref with the signing configuration in place. A manual run submits the app to Apple and uploads a workflow artifact without publishing a release or updating Homebrew. Confirm the build ran, download the artifact in a browser, and extract the tarball on an Apple Silicon Mac. Leave quarantine intact. Check that Finder opens Architect, that a terminal starts, and that an MCP client can connect to the bundled helper.

Pull request tests run the release preflight with simulated push and manual events. They check the workflow's permission declarations, credential checks and publication conditions. Stand-ins for Apple's tools exercise signing order, cleanup and rejection paths. The app alone receives the privacy entitlements. The MCP helper relays requests over standard I/O and the local control socket.

GitHub evaluates the workflow expressions and grants token permissions at runtime. A signed manual run checks integration with Apple and Gatekeeper. Publication and the formula update run only on a version tag push.
