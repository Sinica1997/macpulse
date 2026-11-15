# Pearcleaner reference sources

- Upstream project: https://github.com/alienator88/Pearcleaner
- Upstream revision: `7724df7111bff82ae243301cf701992ef05ecf19`
- Original author: Alin Lupascu (`alienator88`). Original author and creation notices remain in each source file.
- License: Apache License 2.0 with Commons Clause License Condition v1.0; the exact upstream text is in [LICENSE.md](LICENSE.md).

The four Swift files in this directory are unmodified pinned upstream copies. MacPulse now compiles `AppPathsFetch.swift`, `Locations.swift`, and `Conditions.swift` into the application-association scanner. `ReversePathsFetch.swift` remains a reference because the current product has no separate orphan-cleanup page. Their exact upstream locations are:

- [AppPathsFetch.swift](https://github.com/alienator88/Pearcleaner/blob/7724df7111bff82ae243301cf701992ef05ecf19/Pearcleaner/Logic/AppPathsFetch.swift)
- [ReversePathsFetch.swift](https://github.com/alienator88/Pearcleaner/blob/7724df7111bff82ae243301cf701992ef05ecf19/Pearcleaner/Logic/ReversePathsFetch.swift)
- [Locations.swift](https://github.com/alienator88/Pearcleaner/blob/7724df7111bff82ae243301cf701992ef05ecf19/Pearcleaner/Logic/Locations.swift)
- [Conditions.swift](https://github.com/alienator88/Pearcleaner/blob/7724df7111bff82ae243301cf701992ef05ecf19/Pearcleaner/Logic/Conditions.swift)

## Runtime integration

`macpulse_pearcleaner.py` builds a small Swift CLI and calls the original
`AppPathFinder.findPathsCLI()` implementation. The complete upstream application
search locations, three sensitivity levels, entitlements, application-specific
include/exclude/forced paths, Steam rules, UUID container discovery, Spotlight
supplemental query and final path filtering execute from the pinned Swift source.
The previous Python matching and traversal implementation has been removed.

The build adapter removes an unavailable dependency import and supplies the
original dependency functions plus minimal compatibility types for unused GUI
references. Explicitly redirected home/container calls behave like the original
Foundation calls in production. Temporary fixture requests redirect these calls
and disable real Spotlight so tests cannot scan user files. Source hashes and
exact extracted-function comparisons make these changes reviewable. See
[engine adapter](../../../app/pearcleaner/README.md) and
[dependency manifest](dependencies/MANIFEST.json).

The original metadata methods supply the application's matching identity,
including name, Bundle ID, entitlements, Team ID, wrapped/Steam/web-app state.
CLI compatibility types omit updater, Homebrew and graphical fields that do not
participate in association matching. MacPulse does not compile or reproduce the
entire Pearcleaner application, application inventory UI, updater or deletion UI.

`macpulse_apps.py` receives the upstream candidate paths without adding or
removing matching candidates. It records the authoritative `engine_paths`, then
adds sizes, ownership evidence, immutable metadata snapshots and selection
protection. A disappearing or unreadable path remains visible as a protected,
unselectable placeholder, so the displayed path set retains every candidate.
Shared files, system services, running applications and protected locations retain
MacPulse's confirmation and Trash safeguards. These safeguards can change whether
a discovered candidate can be selected; they do not change the upstream matching
result. AI advice also does not change discovery, selection or deletion rights.

## Redistribution

Keep the complete license, including the Commons Clause condition, the upstream attribution, and prominent notices identifying changes when distributing this adaptation. The Commons Clause limits selling products or services whose value derives entirely or substantially from the Software's functionality, including related paid hosting, consulting or support. This source availability does not grant unrestricted commercial sale rights. MacPulse's distributed `THIRD_PARTY_NOTICES.txt` includes the complete upstream license so the notice remains available in an installed app.
