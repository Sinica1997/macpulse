<div align="center">
  <img src="assets/icon-128.png" width="88" height="88" alt="MacPulse icon">
  <h1>MacPulse</h1>
  <p><strong>Understand where storage grows before deciding what to clean.</strong></p>
  <p>Storage growth monitoring and cleanup for macOS · 1.0.4 stable</p>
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
  <p><a href="https://github.com/Sinica1997/macpulse/releases/latest"><strong>Download MacPulse</strong></a></p>
  <p><a href="README.md">简体中文</a> · <strong>English</strong></p>
  <p><a href="#screenshots">Screenshots</a> · <a href="#install-and-update">Install</a> · <a href="docs/development.md">Develop</a> · <a href="https://github.com/Sinica1997/macpulse/issues">Issues</a></p>
</div>

## Features

MacPulse includes a small performance widget for CPU and memory pressure, and a medium widget that also shows disk and network rates. Add it from macOS Edit Widgets after opening the installed app once. Keep MacPulse running for new readings. macOS schedules refreshes, and each card shows its sample time. Click the card to open performance monitoring.

MacPulse records storage history to help identify growing files, directories and applications. Performance monitoring supports the storage workflow.

- **Growth ranking**: compare size, change, rate and trends, with optional AI summaries of the selected period.
- **Application growth**: attribute existing snapshots to application bundles, caches and data.
- **Storage browser**: explore directories and compare current usage with history.
- **Reviewed cleanup**: inspect caches, large files and app associations; select individual files or all eligible items, review their count and size, then confirm batch cleanup to Trash.
- **AI tool management**: separate conversations, caches, update packages and runtime components of ChatGPT / Codex, Claude and similar tools, with cleanup suggestions.
- **Cleanup history**: restore recorded batches while their Trash items remain available.
- **Homebrew management**: browse and search packages, then use the local brew installation for package changes and cleanup previews.
- **Scan history**: browse scan times, full or incremental mode, duration, recorded items and restricted locations.
- **Background monitoring**: periodic full scans, short-lived FSEvents replay, storage alerts and a configurable history size limit.
- **Supporting metrics**: menu bar CPU, memory pressure, disk I/O, network and whole-system power. CPU, memory, disk and temperature colors follow numeric thresholds. Power colors follow macOS thermal state. Whole-system and hot-process AI resource analysis is available.
- **In-app updates**: linked to GitHub Releases. A download icon appears below Settings and a system banner announces new versions; confirm to download, verify and restart. Release notes support Markdown formatting and clickable links.
- **Low overhead**: reads system data directly and runs system tools only when needed; low, medium and high sampling presets and custom intervals.

## Screenshots

Actual native interface using synthetic data and sample AI results. The interface is currently in Chinese. See the [usage guide (Chinese)](docs/guide.zh-CN.md) for the full walkthrough.

### Storage overview

![Free space, cleanup candidates, growth and storage distribution](assets/screenshots/overview.png)

### Growth ranking and AI summary

![Growth ranking and a summary of the selected comparison period](assets/screenshots/growth.png)

### Application growth

![Usage, change and growth rate per application](assets/screenshots/app-growth.png)

### Cache cleanup

![Review cleanup candidates by application and category](assets/screenshots/cleanup.png)

### Large files and batch cleanup

![Select large files, review the total size and move the selection to Trash](assets/screenshots/large-files.png)

Select individual items or use Select All, review the count and size at the bottom of the list, then choose Move to Trash. Hover over truncated names or values to read the full text.

### Performance monitoring and AI resource analysis

![AI resource analysis with live CPU and memory readings and charts](assets/screenshots/performance.png)

Reorder, hide or cycle individual menu bar items. Power shows measured whole-system watts, with colors following the macOS thermal state. See the [usage guide (Chinese)](docs/guide.zh-CN.md#菜单栏与面板) for color thresholds and setup steps.

### Software updates

![Software update settings and the download entry below Settings in the sidebar](assets/screenshots/update.png)

## Install and update

The current stable version is **1.0.4**. Software Update now shows a download progress bar, and the update button turns grey while a download is in progress. The performance page separates MacPulse's own usage from the system metrics.

The app supports **macOS 13 or newer**. Download the package matching your Mac from the [Releases page](https://github.com/Sinica1997/macpulse/releases/latest):

| Mac | DMG installer | ZIP archive |
|---|---|---|
| Apple silicon (M1 / M2 / M3 / M4 and later) | [Download arm64.dmg](https://github.com/Sinica1997/macpulse/releases/download/v1.0.4/MacPulse-1.0.4-arm64.dmg) | [Download arm64.zip](https://github.com/Sinica1997/macpulse/releases/download/v1.0.4/MacPulse-1.0.4-arm64.zip) |
| Intel | [Download x86_64.dmg](https://github.com/Sinica1997/macpulse/releases/download/v1.0.4/MacPulse-1.0.4-x86_64.dmg) | [Download x86_64.zip](https://github.com/Sinica1997/macpulse/releases/download/v1.0.4/MacPulse-1.0.4-x86_64.zip) |

1. Open the DMG and drag `MacPulse.app` to Applications, or extract the ZIP and move the app there.
2. Open MacPulse from Applications. Packages include the Python runtime and backend; **no Python, Xcode or source checkout is required**.
3. Follow the Full Disk Access guide, then run a first scan. The first launch from `/Applications` or `~/Applications` registers the per-user scan job.

Current packages are ad-hoc signed and have not been notarized by Apple. If macOS blocks the app, verify the download source and use **System Settings → Privacy & Security → Open Anyway**. A [SHA-256 checksum file](https://github.com/Sinica1997/macpulse/releases/download/v1.0.4/SHA256SUMS.txt) is included in the release.

Open Settings → Software Update to check GitHub Releases and configure automatic checks, automatic installation and update prompts. Checks and prompts are enabled by default, with checks every six hours. Automatic installation is opt-in. A download icon appears below Settings when an update is available; click it and confirm to download and restart into the new version. After you confirm, the update page opens and shows the download progress. A system banner with an **Update Now** action is also shown, and is repeated at launch (at most once a day) while the update is still pending. Apps installed in a writable `/Applications` or `~/Applications` support verified in-app updates and restart after active tasks finish. Users running 1.0.0 or later can upgrade directly to 1.0.4 through the in-app updater. Earlier versions need to download the latest stable release and replace the app once. macOS may require Full Disk Access to be granted again.

<details>
<summary>Developers: install from source</summary>

Requires Python 3 and Xcode 26+, or Command Line Tools containing the macOS 26 SDK.

```bash
git clone https://github.com/Sinica1997/macpulse.git
cd macpulse
/usr/bin/python3 macpulse.py signing setup --trust
/usr/bin/python3 macpulse.py install
/usr/bin/python3 macpulse.py open
```

Source installation creates `~/Applications/MacPulse.app` and registers the per-user scan job. Keep the source checkout. To update, quit the app and wait for scanning or cleanup to finish, then run `git pull --ff-only` and `/usr/bin/python3 macpulse.py install`. Later builds reuse the local signing identity configured during setup.

</details>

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

Scanning, storage comparisons and performance monitoring run locally. AI requires a configured endpoint and a user-triggered action. It can explain storage growth, review cleanup candidates, or analyze system and hot-process resource usage. Requests can include paths, names, sizes and selected metrics, but not file contents. API keys are stored in macOS Keychain.

History and settings default to `~/Library/Application Support/MacPulse/`; caches and logs use the corresponding `Library/Caches/` and `Library/Logs/` locations. See the [security policy](.github/SECURITY.md).

## Contribute

```bash
python3 scripts/check.py
python3 scripts/build_macos.py --output .build/MacPulse.app
```

Read the [development guide](docs/development.md) and [contribution guidelines](.github/CONTRIBUTING.md), or open an [issue](https://github.com/Sinica1997/macpulse/issues).

## Star History

If MacPulse helps you, consider giving it a star.

[![Star History Chart](https://api.star-history.com/svg?repos=Sinica1997/macpulse&type=Date)](https://www.star-history.com/#Sinica1997/macpulse&Date)

## License

MacPulse original code is licensed under [MIT](LICENSE). Third-party material, derivative portions and historical distributions retain their applicable licenses; see [THIRD_PARTY_NOTICES.txt](THIRD_PARTY_NOTICES.txt) for complete provenance and terms. Pearcleaner includes the Commons Clause; its protected material and derivatives are not relicensed by the MacPulse MIT license.
