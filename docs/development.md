# Development

MacPulse is a macOS application written in Swift/AppKit with a Python standard-library backend. Product priorities are storage history, growth attribution and deliberate cleanup; performance monitoring supports that workflow.

## Requirements

- A macOS development host supported by the selected Xcode. Release applications target macOS 13 or newer.
- Xcode 26 or newer, or equivalent Command Line Tools with the macOS 26 SDK. The current UI uses SDK types introduced with macOS 26 while retaining a macOS 13 deployment target.
- Python 3 for repository scripts. Release applications embed their own runtime.
- Git. Homebrew is optional and only needed to use the Homebrew management page.

There is no Python package installation step for the backend. Native sources are compiled directly with `swiftc`, in Swift 5 language mode. The release builder also needs the versioned standalone Python distribution described below.

## Check and build

From the repository root:

```bash
python3 scripts/check.py
python3 scripts/check_native.py
python3 scripts/build_macos.py --output .build/MacPulse.app
```

The check script runs Python syntax checks and unit tests. Native regression checks compile and execute Swift fixtures with isolated application data. The development build script produces an app bundle and command-line helpers without installing the app, registering a launchd job or changing Keychain trust. The output must be a new `.app` path; an existing bundle is not overwritten. This development app still depends on the source checkout and uses isolated development data.

## Build release packages

All three builders embed `app/widget/PerformanceWidget.swift` as `Contents/PlugIns/MacPulseWidget.appex`. The extension and host share the Codable aggregate in `app/native/Core/WidgetSnapshot.swift` through an App Group. Development builds use `group.local.macpulse.development`, while installed source and release builds use `group.local.macpulse`. Signing grants the matching application-group entitlement to both bundles and the sandbox entitlement to the extension. Keep App Group identifiers and signing authorization aligned when moving to a provisioned distribution. Verify gallery discovery, shared-container access and click navigation on the signed installation as part of distribution testing. A compile and signature check alone does not verify WidgetKit loading.

The host writes at most once per minute from the existing sampling queue and requests WidgetKit reloads every 15 minutes. WidgetKit also requests a new timeline after 15 minutes, subject to the system budget. A timeline entry marks readings stale after 20 minutes, and normal application exit publishes a stopped state. The extension performs no independent sampling or backend launches.

The release builder includes the backend, native helpers and a pinned CPython distribution. It verifies the runtime archive's SHA-256 before extraction and keeps its license notices in the app. Build each architecture separately:

```bash
python3 scripts/build_release.py --version 1.0.3 --arch arm64
python3 scripts/build_release.py --version 1.0.3 --arch x86_64
```

Outputs are written to `.build/releases/`: an app bundle, DMG, ZIP and checksum file for each architecture. `--output-dir` selects another destination; `--runtime-archive` accepts a previously downloaded archive, subject to the same pinned checksum. The build does not install the app or register a launchd job. A self-contained app installed in `/Applications` or `~/Applications` registers its per-user scan job when first launched.

Current packages use ad-hoc signatures and are not notarized by Apple. Verification must cover both the native application and the bundled Python runtime after relocating the app away from the checkout. Hardware sensors also require testing on actual supported devices. A successful build alone does not establish compatibility with every Mac.

The [release workflow](../.github/workflows/release.yml) runs for `v*` tags. Keep the tag version consistent with `macpulse.VERSION`; it builds both architectures, checks the bundles and publishes the installers, archives and `SHA256SUMS.txt` to GitHub Releases after validation.

The first attempt builds each target on its native architecture. If GitHub cannot assign an arm64 runner and no steps run, choose **Re-run failed jobs**. Retries cross-compile arm64 on `macos-26-intel` with the pinned arm64 Python runtime. During sustained shortages, set the Actions repository variable `MACPULSE_CROSS_BUILD_ARM64=true` before pushing a new tag to use Intel from the first attempt. Clear it to restore native builds. This routing applies to tags containing this workflow change.

Both paths verify signatures and the target architecture of the app, helpers, widget and bundled Python. Intel cannot run the arm64 relocation check. When cross-compiling, test the same commit on Apple silicon with the arm64 build command above. Verify the downloaded ZIP against `SHA256SUMS.txt`, extract it to an empty directory with `ditto -x -k`, and run `MacPulse.app/Contents/MacOS/MacPulse storage` from there. Check the native test annotations for a main-thread stack if a test times out. Keep system dialogs out of headless tests by testing their inputs and responses separately.

The native updater reads this repository's GitHub Releases API and selects a newer SemVer release with `MacPulse-<version>-<architecture>.zip`. Retain that filename format and publish the ZIP assets with each release. Downloads require GitHub's `sha256:` asset digest or the matching entry in `SHA256SUMS.txt`. The app also validates bundle identity, full version, architecture, minimum macOS version and code signatures before installation. Developer ID builds require the new bundle to retain the installed Team ID. A detached native helper holds `scan.lock`, waits for the GUI to exit, atomically exchanges bundles on the same volume and restores the old bundle if reopening fails. The next launch refreshes the existing per-user scan registration. Update preferences use the `MacPulseUpdate.*` keys in the app's UserDefaults domain. Automatic checks and prompts default to enabled, automatic installation defaults to disabled, and only stable releases are eligible for updates. In-app updates are available from 1.0.0 onward; earlier installations need one manual replacement. Installation requires a writable Applications directory. Installed source builds can also transition to a self-contained release through the updater. Development builds outside Applications explain where to move the app before enabling installation.

Stable versions such as `1.0.0` are published as GitHub's latest release, which the in-app updater offers to existing installations. A version with a prerelease suffix would be published with GitHub's pre-release flag and `--latest=false` and is never offered by the updater. README download links point to the current version's assets and the latest-release page; update them together with `macpulse.VERSION`. Apple's short version stays numeric, and the build number is maintained separately in `macpulse.BUILD_NUMBER`. Increase the numeric build number when publishing a new binary build.

The manual **Run workflow** form also accepts an optional `supersedes_tag`, empty by default. Use an exact `v`-prefixed application SemVer tag, such as `v3.1.0`, only when withdrawing a mistaken earlier release. The tag must differ from the new version and identify an existing release. The workflow publishes the new release and verifies all five uploaded downloads and their sizes before changing that specified earlier release to a draft, marking it as a pre-release and removing its latest status. All old assets are retained for recovery and remain visible to repository maintainers. Validation or upload failures leave the old release unchanged. Ordinary tag pushes and manual runs with an empty input do not withdraw any release.

Release notes link the third-party notices at the exact source commit and distinguish MacPulse-owned MIT code from applicable third-party terms, including the Pearcleaner Commons Clause. Complete notices are also bundled with the application.

Run the unit tests directly when iterating on Python behavior:

```bash
python3 -m unittest discover -s tests -v
```

Current installations use the stable local signing identity described in the [detailed guide](guide.zh-CN.md#从源码安装开发者). The release workflow can publish self-contained apps to [Releases](https://github.com/Sinica1997/macpulse/releases). Installing is a separate operation that changes the user's app and launchd configuration.

GitHub Actions runs the Python checks on Linux and native fixtures plus the app build on a macOS runner with Xcode 26+. Review [`.github/workflows/ci.yml`](../.github/workflows/ci.yml) for the exact runners and commands. A cancelled check differs from a failed test; inspect the run's annotations and logs before attributing it to the code.

## Source map

| Path | Responsibility |
|---|---|
| `macpulse.py` | CLI, storage snapshots, incremental scan orchestration, interface data, optional AI and installation. |
| `macpulse_app_growth.py` | On-demand application attribution using existing storage history. |
| `macpulse_apps.py`, `macpulse_discovery.py` | App metadata, conservative association, cleanup plans and validation. |
| `macpulse_storage.py` | Data-directory accounting and maintenance. |
| `macpulse_signing.py` | Local update identity and signing. |
| `app/native/App/`, `Window/`, `Panel/` | App lifecycle, navigation and menu bar interface. |
| `app/native/Core/` | Sampling, SQLite history, notifications, protection and restoration. |
| `app/native/Pages/Storage/`, `Cleanup/`, `Applications/` | Primary storage and cleanup workflows. |
| `app/native/Pages/Performance/` | Supporting performance views. |
| `app/HardwareSensors.swift` | Read-only hardware integration. |
| `app/mpwatch.swift`, `app/mpmon.swift` | Short-lived FSEvents replay and CLI performance collection. |
| `assets/` | Application icons and image assets. |
| `tests/` | Fixture-based Python regression tests. |

## Data flow

1. The scheduled user job records free space and decides whether a full scan or incremental replay is due. It exits when work is complete.
2. Storage snapshots are saved locally. Comparisons read those snapshots instead of starting a new scan when a time filter changes.
3. The native interface requests structured data through the Python backend. App growth reuses stored sizes and does not recursively rescan each application.
4. Cleanup candidates are reviewed in the interface. Execution revalidates paths and metadata; Trash operations are recorded for restoration where possible.
5. Performance samples are collected in the native process and stored separately from full storage snapshots.

## Isolate development data

Use temporary directories for tests and experiments. Do not point fixtures at real application data, a user's Trash or system directories. Python paths can be isolated through environment variables:

```bash
MACPULSE_DIR="$PWD/.build/dev-data" \
MACPULSE_CACHE_DIR="$PWD/.build/dev-cache" \
MACPULSE_LOG_DIR="$PWD/.build/dev-logs" \
python3 macpulse.py storage
```

`storage` only reports paths. Commands such as `scan`, `config` and interface-data generation may create local data. Do not run a second installed instance with conflicting storage configuration.

## Review expectations

Add regression tests when changing comparison semantics, path ownership, permissions, exclusions, symlink handling or cleanup validation. Prefer fixture trees and synthetic SQLite histories. UI-only changes should include a short manual verification note for both appearances and a narrow window.

Keep unknown or unreadable sizes distinct from zero. Do not count newly accessible data as growth. Avoid adding periodic scans, subprocesses or background network requests for UI-only features. Cleanup remains explicitly requested, with local protection independent of AI advice.

Preserve applicable third-party notices and document the provenance of newly introduced code. See [CONTRIBUTING.md](../.github/CONTRIBUTING.md) and [THIRD_PARTY_NOTICES.txt](../THIRD_PARTY_NOTICES.txt).


## Project priorities

The next priorities are clearer scan coverage and comparison spans, better application and shared-data attribution, and bounded scan cost for large or frequently changing directories. Cleanup work should improve evidence, previews, running-state checks and restoration feedback while preserving user data and configuration.

Distribution work includes hardware compatibility reports, accessibility and localization, and improving signing and update delivery for the self-contained release packages. These are directions for contributions, not committed release dates. Performance features remain secondary to the storage workflow.

## Repository configuration

GitHub recognizes contribution, security and conduct guidance in `.github/`. Issue and Pull Request templates and CI also live there. Branch protection, merge settings, repository topics and other server-side options must be configured in the GitHub repository settings; adding a Markdown file does not enable them.

## Development history

The current source includes storage growth summaries, a paged scan-history browser, bounded storage-history retention, adjustable menu panel material, sampling presets, and whole-system and hot-process AI analysis. Application analysis automatically includes leading CPU, memory, disk and network processes, with short paragraph conclusions. Application association uses local metadata; Homebrew operations use its JSON command interface. Incomplete measurements preserve existing storage history, and AI providers are configured explicitly. See [commits](https://github.com/Sinica1997/macpulse/commits/main) and [releases](https://github.com/Sinica1997/macpulse/releases) for the authoritative history and published versions.
