# MacPulse

**Understand where your storage grows before deciding what to clean.**

MacPulse is a native macOS menu bar utility focused on **storage growth monitoring**. It records storage history, identifies growing directories and applications, and helps you review cleanup candidates. CPU, memory, network and hardware monitoring are supporting features.

[简体中文](README.md) · [Detailed guide (Chinese)](docs/guide.zh-CN.md) · [Development](docs/development.md) · [Contributing](CONTRIBUTING.md)

## Features

- Compare directory and file sizes across hours, days and weeks, including both growth and shrinkage.
- Attribute existing storage snapshots to applications without running a full cleanup scan for every app.
- Browse storage by directory, inspect large files and review cache or application cleanup candidates.
- Move selected items to Trash and restore recorded cleanup batches while the items remain available.
- Run periodic full scans and short-lived FSEvents replays; notify on low space or unusual growth.
- View optional menu bar performance metrics and available read-only hardware sensors.

MacPulse takes inspiration from [Stats](https://github.com/exelban/stats), with storage changes as its primary focus. It is an independent project and is not affiliated with Stats.

## Install from source

Requires **macOS 13+, Python 3 and Xcode Command Line Tools**. Python dependencies are standard-library only. Builds target the local Intel or Apple silicon architecture; sensor availability varies by device.

```bash
# If Command Line Tools are missing, complete the system installer first
xcode-select --install

git clone https://github.com/Sinica1997/macpulse.git
cd macpulse
/usr/bin/python3 macpulse.py signing setup --trust
/usr/bin/python3 macpulse.py install
/usr/bin/python3 macpulse.py open
```

The app is installed at `~/Applications/MacPulse.app`. Installation also registers a per-user launchd job at `~/Library/LaunchAgents/local.macpulse.plist`. Keep the source checkout in a stable location: the installed app uses its Python backend and resources. Re-run `install` after moving it.

The local signing identity preserves the app's identity across updates; it is not Apple notarization or a distribution certificate. Grant Full Disk Access in System Settings to include protected directories. Without it, some storage remains unmeasured.

Before updating, quit MacPulse and let scanning or cleanup finish:

```bash
git pull --ff-only
/usr/bin/python3 macpulse.py install
/usr/bin/python3 macpulse.py open
```

Source installation is the current distribution path; these instructions do not assume a prebuilt release.

## Start with a baseline

Run a first scan, keep periodic monitoring enabled, then compare growth after a second comparable snapshot. Defaults are a full scan every six hours and incremental updates every hour; both are configurable.

Missing history and detected changes in permissions or scan coverage are shown as unavailable comparisons. Recording thresholds are not stored per snapshot: after changing minimum file or directory sizes, establish a new full-scan baseline and wait for another comparable scan before interpreting growth. APFS snapshots, shared blocks and unreadable data can make directory totals differ from disk usage. That difference is not automatically reclaimable space.

Cleanup defaults to Trash. Permanent deletion, emptying Trash and Homebrew cleanup cannot be reversed through cleanup history. Application association uses conservative local metadata matches and may miss residual files; review the evidence before cleaning.

## Privacy

Storage scanning, growth analysis and performance monitoring run locally and do not require AI. History and settings are stored in `~/Library/Application Support/MacPulse/`; caches and logs use the corresponding `~/Library/Caches/` and `~/Library/Logs/` locations.

AI is optional and requires a configured endpoint and a user-triggered request. Requests may include paths, app or process names, sizes, timestamps, association evidence and selected performance readings, but not file contents. API keys are stored in macOS Keychain. Paths can still be sensitive; review your provider's policy. HTTP endpoints transmit data in plaintext. See [SECURITY.md](SECURITY.md).

## Develop

```bash
python3 scripts/check.py
python3 scripts/build_macos.py --output .build/MacPulse.app
```

See the [development guide](docs/development.md), [contribution guidelines](CONTRIBUTING.md), [roadmap](docs/roadmap.md) and [changelog](CHANGELOG.md). Please redact personal paths and credentials before opening an [issue](https://github.com/Sinica1997/macpulse/issues).

## License

[MIT](LICENSE). Sensor integration includes MIT-licensed work from [pulse-sensors](https://github.com/elpofigisto/pulse-sensors) and [Stats](https://github.com/exelban/stats). Attribution and full license notices are retained in [THIRD_PARTY_NOTICES.txt](THIRD_PARTY_NOTICES.txt).
