# Pearcleaner scanner dependencies

The full reference files in this directory were fetched without modification
from Pearcleaner revision `7724df7111bff82ae243301cf701992ef05ecf19` and its
Package.resolved-pinned AlinFoundation revision
`f61241c2ea1856ef41cbfc965afe9d756121456f`.
`MANIFEST.json` records the original URL, Git blob SHA-1 and SHA-256 of every
source. Each downloaded file was verified against its repository tree entry.

`app/pearcleaner/UpstreamHelpers.swift` extracts the original localized name,
`pearFormat`, Darwin cache/temp directories and Application Support folder
listing functions. The last two functions have isolated fixture I/O branches;
production follows the original code. Steam's `capitalizingFirstLetter`
extension comes from AlinFoundation and is covered by its complete MIT license
in `AlinFoundation/LICENSE`. Other extracted Pearcleaner code is covered by the
complete Apache 2.0 + Commons Clause license in `../LICENSE.md`.

`app/pearcleaner/UpstreamMetadata.swift` copies the original metadata-first
AppInfo construction, wrapped application discovery, Steam launcher fallback,
web-app detection, entitlements/binary names and signing Team ID functions.
The CLI compatibility adapter omits display-only icon/update/Homebrew metadata;
these values are not consumed by `AppPathFinder` matching. `EXCERPTS.json`
records the original source line ranges and hashes for all extracted functions.

The complete reference files are not compiled wholesale because they also
contain the upstream application's unrelated UI and update integrations.
