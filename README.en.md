<div align="center">
  <img src="assets/icon-128.png" width="88" height="88" alt="MacPulse icon">
  <h1>MacPulse</h1>
  <p><strong>Understand where storage grows before deciding what to clean.</strong></p>
  <p>Storage growth monitoring and cleanup for macOS</p>
  <p>
    <a href="https://github.com/Sinica1997/macpulse/stargazers"><img src="https://img.shields.io/github/stars/Sinica1997/macpulse?style=flat-square" alt="GitHub Stars"></a>
    <a href="https://github.com/Sinica1997/macpulse/forks"><img src="https://img.shields.io/github/forks/Sinica1997/macpulse?style=flat-square" alt="GitHub Forks"></a>
    <a href="https://github.com/Sinica1997/macpulse/issues"><img src="https://img.shields.io/github/issues/Sinica1997/macpulse?style=flat-square" alt="GitHub Issues"></a>
    <a href="LICENSE"><img src="https://img.shields.io/github/license/Sinica1997/macpulse?style=flat-square" alt="MIT License"></a>
    <a href="https://github.com/Sinica1997/macpulse/actions/workflows/ci.yml"><img src="https://github.com/Sinica1997/macpulse/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  </p>
  <p>
    <img src="https://img.shields.io/badge/macOS-13%2B-111111?style=flat-square&logo=apple" alt="macOS 13+">
    <img src="https://img.shields.io/badge/Swift-AppKit-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift / AppKit">
    <img src="https://img.shields.io/badge/Python-stdlib-3776AB?style=flat-square&logo=python&logoColor=white" alt="Python standard library">
  </p>
  <p><a href="README.md">简体中文</a> · <strong>English</strong></p>
  <p><a href="#screenshots">Screenshots</a> · <a href="#install-and-update">Install</a> · <a href="docs/development.md">Develop</a> · <a href="https://github.com/Sinica1997/macpulse/issues">Issues</a></p>
</div>

## Features

MacPulse records storage history to help identify growing files, directories and applications. Performance monitoring supports the storage workflow.

- **Growth ranking**: compare size, change, rate and trends, including growth and shrinkage.
- **Application growth**: attribute existing snapshots to application bundles, caches and data.
- **Storage browser**: explore directories and compare current usage with history.
- **Reviewed cleanup**: inspect caches, large files and app associations; default to Trash.
- **Cleanup history**: restore recorded batches while their Trash items remain available.
- **Background monitoring**: periodic full scans, short-lived FSEvents replay and storage alerts.
- **Supporting metrics**: menu bar CPU, memory, disk I/O, network and available hardware sensors.

## Screenshots

Actual native interface using fictional sample data. The interface is currently in Chinese.

### Storage overview

![Capacity, storage distribution and historical trends](assets/screenshots/overview.png)

### Growth ranking

![Directory growth, percentage changes and trends](assets/screenshots/growth.png)

### Cache cleanup

![Review cleanup candidates by category](assets/screenshots/cleanup.png)

## Install and update

Requires **macOS 13+, Python 3 and Xcode Command Line Tools**. No third-party Python packages are required. Builds target the local Intel or Apple silicon architecture.

```bash
# Complete the system installer first if Command Line Tools are missing
xcode-select --install

git clone https://github.com/Sinica1997/macpulse.git
cd macpulse
/usr/bin/python3 macpulse.py signing setup --trust
/usr/bin/python3 macpulse.py install
/usr/bin/python3 macpulse.py open
```

Installation creates `~/Applications/MacPulse.app` and a per-user launchd job. Keep the source checkout: the app uses its Python backend. Grant Full Disk Access to include protected directories, then run a first scan. Local signing preserves update identity; it is not Apple notarization. Sensor availability depends on hardware.

Quit MacPulse and wait for scanning or cleanup to finish before updating:

```bash
git pull --ff-only
/usr/bin/python3 macpulse.py install
/usr/bin/python3 macpulse.py open
```

Source installation is the current distribution path. See the [detailed guide (Chinese)](docs/guide.zh-CN.md) for signing, permissions and removal.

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

Scanning, storage comparisons and performance monitoring run locally. AI requires a configured endpoint and a user-triggered action. Requests can include paths, names, sizes and selected metrics, but not file contents. API keys are stored in macOS Keychain.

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

[MIT](LICENSE). Third-party attribution and full notices are retained in [THIRD_PARTY_NOTICES.txt](THIRD_PARTY_NOTICES.txt).
