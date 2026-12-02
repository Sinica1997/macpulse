# Changelog

User-visible changes are recorded here. `Unreleased` describes changes in source and is not a downloadable release.

## Unreleased

### Changed

- Position MacPulse around storage growth monitoring and reviewed cleanup, with performance monitoring as a supporting feature.
- Put storage analysis and cleanup ahead of performance in the main navigation.
- Replace the bundled Pearcleaner application-association engine with a conservative local metadata discovery implementation.
- Make optional AI configuration explicit rather than supplying a private default endpoint.
- Read Homebrew package metadata through its supported JSON command interface.
- Preserve previous storage values when a directory size cannot be read, preventing false shrinkage from failed measurements.

### Added

- MIT project license and preserved notices for retained sensor components.
- Chinese and English project introductions, detailed usage reference, development guide and roadmap.
- Contribution, security and community guidance; issue and Pull Request templates.
- Repository checks, an isolated macOS development build command and GitHub Actions validation.

Earlier development history is available in [Git commits](https://github.com/Sinica1997/macpulse/commits/main).
