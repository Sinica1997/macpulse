<div align="center">
  <img src="assets/icon-128.png" width="88" height="88" alt="MacPulse icon">
  <h1>MacPulse</h1>
  <p><strong>Understand where storage grows before deciding what to clean.</strong></p>
  <p>Storage growth monitoring and cleanup for macOS</p>
  <p>
    <a href="https://github.com/Sinica1997/macpulse/stargazers"><img src="https://img.shields.io/github/stars/Sinica1997/macpulse?style=flat-square" alt="GitHub Stars"></a>
    <a href="https://github.com/Sinica1997/macpulse/forks"><img src="https://img.shields.io/github/forks/Sinica1997/macpulse?style=flat-square" alt="GitHub Forks"></a>
    <a href="https://github.com/Sinica1997/macpulse/issues"><img src="https://img.shields.io/github/issues/Sinica1997/macpulse?style=flat-square" alt="GitHub Issues"></a>
    <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue?style=flat-square" alt="MIT License"></a>
    <a href="https://github.com/Sinica1997/macpulse/actions/workflows/ci.yml"><img src="https://github.com/Sinica1997/macpulse/actions/workflows/ci.yml/badge.svg?branch=main&event=push" alt="CI"></a>
  </p>
  <p>
    <img src="https://img.shields.io/badge/macOS-13%2B-111111?style=flat-square&logo=apple" alt="macOS 13+">
    <img src="https://img.shields.io/badge/Swift-AppKit-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift / AppKit">
    <img src="https://img.shields.io/badge/Python-stdlib-3776AB?style=flat-square&logo=python&logoColor=white" alt="Python standard library">
  </p>
  <p><a href="#install-and-update"><strong>Install MacPulse</strong></a></p>
  <p><a href="README.md">简体中文</a> · <strong>English</strong></p>
  <p><a href="#screenshots">Screenshots</a> · <a href="#install-and-update">Install</a> · <a href="docs/development.md">Develop</a> · <a href="https://github.com/Sinica1997/macpulse/issues">Issues</a></p>
</div>

## Features

MacPulse records storage history to help identify growing files, directories and applications. Performance monitoring supports the storage workflow.

- **Growth ranking**: compare size, change, rate and trends, with optional AI summaries of the selected period.
- **Application growth**: attribute existing snapshots to application bundles, caches and data.
- **Storage browser**: explore directories and compare current usage with history.
- **Reviewed cleanup**: inspect caches, large files and app associations; default to Trash.
- **Cleanup history**: restore recorded batches while their Trash items remain available.
- **Homebrew management**: browse and search packages, then use the local brew installation for package changes and cleanup previews.
- **Scan history**: browse scan times, full or incremental mode, duration, recorded items and restricted locations.
- **Background monitoring**: periodic full scans, short-lived FSEvents replay, storage alerts and a configurable history size limit.
- **Supporting metrics**: menu bar CPU, memory pressure, disk I/O, network and whole-system power. CPU and disk colors follow load thresholds. Temperature and power colors follow macOS thermal state. Whole-system and per-app AI resource analysis is available.
- **Sampling and appearance**: low, medium and high sampling presets, custom intervals and adjustable menu panel transparency.

## Screenshots

Actual native interface using synthetic data and sample AI results. The interface is currently in Chinese.

### Storage overview

![Capacity, storage distribution and historical trends](assets/screenshots/overview.png)

### Growth ranking and AI summary

![Growth ranking and a summary of the selected comparison period](assets/screenshots/growth.png)

### Cache cleanup

![Review cleanup candidates by category](assets/screenshots/cleanup.png)

### Optional per-application AI analysis

![Application and helper-process usage, observations and suggested actions](assets/screenshots/application-ai.png)

### Performance monitoring and menu bar settings

![Live metrics, whole-system power and menu bar display and cycling settings](assets/screenshots/performance.png)

Reorder, hide or cycle individual menu bar items. Power shows measured whole-system watts, with colors following the macOS thermal state. See the [usage guide (Chinese)](docs/guide.zh-CN.md#菜单栏与实时监控) for color thresholds and setup steps.

## Install and update

The app supports **macOS 13 or newer**. Install from source with Python 3 and Xcode 26+, or Command Line Tools containing the macOS 26 SDK.

```bash
git clone https://github.com/Sinica1997/macpulse.git
cd macpulse
/usr/bin/python3 macpulse.py signing setup --trust
/usr/bin/python3 macpulse.py install
/usr/bin/python3 macpulse.py open
```

Installation creates `~/Applications/MacPulse.app` and registers the per-user scan job. Follow the Full Disk Access guide, then run a first scan.

To update, quit MacPulse and wait for scanning or cleanup to finish. Run `git pull`, then `/usr/bin/python3 macpulse.py install`, and reopen the app. Later builds reuse the local signing identity configured during setup.

The repository includes standalone package building and release workflows. Once packages are published, DMG and ZIP downloads will be available from [Releases](https://github.com/Sinica1997/macpulse/releases). Those builds include Python and the backend, use ad-hoc signatures and have not been notarized by Apple. See the development guide for build commands.

See the [detailed guide (Chinese)](docs/guide.zh-CN.md) for permissions, signing, command-line use and source installation. Hardware sensor availability varies by device.

## Establish a baseline

Run a first scan, keep monitoring enabled, then compare after a second comparable snapshot. Defaults are a full scan every six hours and incremental updates every hour.

<details>
<summary>Storage accounting and cleanup</summary>

- Missing history and changes in permissions or scan scope can make comparisons unavailable.
- After changing minimum recording sizes, establish a new full-scan baseline and wait for another comparable scan.
- APFS snapshots, shared blocks and unreadable data can make directory totals differ from disk usage. The difference is not automatically reclaimable space.
- Permanent deletion, emptying Trash and Homebrew maintenance cannot be reversed through cleanup history.
- Conservative app association may miss unusual residual files. Review evidence before cleaning.

</details>

## Privacy

Scanning, storage comparisons and performance monitoring run locally. AI requires a configured endpoint and a user-triggered action. It can explain storage growth, review cleanup candidates, or analyze system and selected application resource usage. Requests can include paths, names, sizes and selected metrics, but not file contents. API keys are stored in macOS Keychain.

History and settings default to `~/Library/Application Support/MacPulse/`; caches and logs use the corresponding `Library/Caches/` and `Library/Logs/` locations. See the [security policy](.github/SECURITY.md).

## Contribute

```bash
python3 scripts/check.py
python3 scripts/build_macos.py --output .build/MacPulse.app
```

Read the [development guide](docs/development.md) and [contribution guidelines](.github/CONTRIBUTING.md), or open an [issue](https://github.com/Sinica1997/macpulse/issues).

## Star History

If MacPulse helps you, consider giving it a star.

[![Star history by actual date](assets/star-history.svg)](https://github.com/Sinica1997/macpulse/stargazers)

Generated from actual GitHub star timestamps. The date axis uses UTC; this chart is refreshed with releases.

## License

[MIT](LICENSE). Third-party attribution and full notices are retained in [THIRD_PARTY_NOTICES.txt](THIRD_PARTY_NOTICES.txt).
