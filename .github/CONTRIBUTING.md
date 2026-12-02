# Contributing to MacPulse

欢迎用中文或英文提交问题、文档改进和 Pull Request。MacPulse 优先关注存储增长监控、可靠的扫描比较和用户可核对的清理流程。

## Report a bug or propose a feature

Search [existing issues](https://github.com/Sinica1997/macpulse/issues) first, then use the bug report or feature request template. Include your macOS version, processor architecture, source commit, steps and expected behavior. Hardware readings vary by device, so include the Mac model for sensor issues.

Redact usernames, personal file paths, API keys and document names from logs or screenshots. Do not upload your history database, `ai.json`, Keychain exports or a full scan report. Use [SECURITY.md](SECURITY.md) for suspected vulnerabilities.

## Make a change

1. Fork the repository and create a focused branch from `main`.
2. Keep unrelated formatting and refactors out of the change.
3. Add a regression test for behavior changes when practical, using synthetic directories or histories.
4. Update user-facing documentation when behavior, settings or installation steps change.
5. Run `python3 scripts/check.py`. For Swift changes, also run `python3 scripts/check_native.py` and `python3 scripts/build_macos.py --output .build/MacPulse.app` on a macOS development host with Xcode 26+.
6. Open a Pull Request explaining the user-visible problem, resulting behavior and validation performed.

See the [development guide](../docs/development.md) for architecture, isolated data paths and build details. Checks and development builds do not require installing the app or trusting a signing identity.

## Storage and cleanup expectations

- Preserve the distinction between zero, unknown, partial and unavailable data.
- Keep permission or coverage changes from appearing as real growth.
- Reuse snapshots for comparisons; avoid additional recursive scans for view changes.
- Default cleanup to reviewed Trash operations; preserve path and ownership checks at execution time.
- Treat shared resources, symlinks, running applications and changed file identities conservatively.
- Keep AI optional. Remote suggestions must not override local protections or silently execute cleanup.

Do not test destructive behavior against your real files. A performance change should state the build, scenario and measurement duration rather than extrapolating from a brief sample.

## Licensing and community

Original contributions are submitted under the project's [MIT License](../LICENSE). Third-party material retains its applicable license and must be identified separately. Only contribute material you have the right to share. Retain third-party notices and include the source, version and compatible license for any added code or assets.

Follow the [Code of Conduct](CODE_OF_CONDUCT.md). Maintainers may request a smaller scope, additional evidence or revisions before accepting a contribution. There is no guaranteed response or release schedule.
