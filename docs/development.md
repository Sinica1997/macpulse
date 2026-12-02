# Development

MacPulse is a macOS application written in Swift/AppKit with a Python standard-library backend. Product priorities are storage history, growth attribution and deliberate cleanup; performance monitoring supports that workflow.

## Requirements

- macOS 13 or newer.
- Xcode Command Line Tools, including `swiftc` and the macOS SDK.
- Python 3; `/usr/bin/python3` is used for the installed application when available.
- Git. Homebrew is optional and only needed to use the Homebrew management page.

There is no Python package installation step. Native sources are compiled directly with `swiftc`, in Swift 5 language mode, for the host architecture.

## Check and build

From the repository root:

```bash
python3 scripts/check.py
python3 scripts/build_macos.py --output .build/MacPulse.app
```

The check script runs Python syntax checks and unit tests. The build script produces a development app bundle and command-line helpers without installing the app, registering a launchd job or changing Keychain trust. The output must be a new `.app` path; an existing bundle is not overwritten. The development app still depends on the source checkout and uses isolated development data. A successful build does not imply that Apple has notarized the result or that all hardware sensors are available.

Run the unit tests directly when iterating on Python behavior:

```bash
python3 -m unittest discover -s tests -v
```

For an installed copy, use the [source installation instructions](../README.md#安装与更新) and stable local signing identity described in the [detailed guide](guide.zh-CN.md). Installing is a separate operation that changes the user's app and launchd configuration.

GitHub Actions runs the repository checks and the macOS native build. Review the workflow in [`.github/workflows/ci.yml`](../.github/workflows/ci.yml) for the exact runner and commands.

## Source map

| Path | Responsibility |
|---|---|
| `macpulse.py` | CLI, storage snapshots, incremental scan orchestration, reports, optional AI and installation. |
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
| `report_template.html`, `assets/` | Exported report template and application assets. |
| `tests/` | Fixture-based Python regression tests. |

## Data flow

1. The scheduled user job records free space and decides whether a full scan or incremental replay is due. It exits when work is complete.
2. Storage snapshots are saved locally. Comparisons read those snapshots instead of starting a new scan when a time filter changes.
3. The native interface requests report data through the Python backend. App growth reuses stored sizes and does not recursively rescan each application.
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

`storage` only reports paths. Commands such as `scan`, `config` and report generation may create local data. Do not run a second installed instance with conflicting storage configuration.

## Review expectations

Add regression tests when changing comparison semantics, path ownership, permissions, exclusions, symlink handling or cleanup validation. Prefer fixture trees and synthetic SQLite histories. UI-only changes should include a short manual verification note for both appearances and a narrow window.

Keep unknown or unreadable sizes distinct from zero. Do not count newly accessible data as growth. Avoid adding periodic scans, subprocesses or background network requests for UI-only features. Cleanup remains explicitly requested, with local protection independent of AI advice.

Preserve applicable third-party notices and document the provenance of newly introduced code. See [CONTRIBUTING.md](../.github/CONTRIBUTING.md) and [THIRD_PARTY_NOTICES.txt](../THIRD_PARTY_NOTICES.txt).


## Project priorities

The next priorities are clearer scan coverage and comparison spans, better application and shared-data attribution, and bounded scan cost for large or frequently changing directories. Cleanup work should improve evidence, previews, running-state checks and restoration feedback while preserving user data and configuration.

Distribution work includes hardware compatibility reports, accessibility and localization, and packaging that can eventually work independently of the checkout. These are directions for contributions, not committed release dates. Performance features remain secondary to the storage workflow.

## Repository configuration

GitHub recognizes contribution, security and conduct guidance in `.github/`. Issue and Pull Request templates and CI also live there. Branch protection, merge settings, repository topics and other server-side options must be configured in the GitHub repository settings; adding a Markdown file does not enable them.

## Development history

The current source puts storage analysis and cleanup first, uses a local metadata association scanner and Homebrew's JSON command interface, and preserves existing storage history after incomplete measurements. AI providers are configured explicitly. See [commits](https://github.com/Sinica1997/macpulse/commits/main) and [releases](https://github.com/Sinica1997/macpulse/releases) for the authoritative history and published versions.
