# Original Pearcleaner CLI engine

MacPulse compiles `third_party/pearcleaner/AppPathsFetch.swift`, `Locations.swift`, and
`Conditions.swift` from upstream revision `7724df7111bff82ae243301cf701992ef05ecf19`.
`AppPathFinder.findPathsCLI()` performs matching, recursive traversal, sensitivity
rules, forced inclusions/exclusions, container discovery, Spotlight, and final
deduplication. Python does not reproduce those rules.

`macpulse_pearcleaner.py` makes only explicit, checked build adaptations: remove
the unavailable `AlinFoundation` import, route home/container lookup through the
runtime home, and add an early Spotlight return exclusively for isolated test
fixtures. Original sources are never edited. `Adapter.swift` provides the minimal
GUI compatibility types required to compile the original file; their GUI-only
methods are not invoked by `findPathsCLI()`. `AppStorage` reads request settings
without changing the user's defaults. Production uses the complete original
`Locations.apps` scope and original Spotlight code.

`UpstreamMetadata.swift` and `UpstreamHelpers.swift` retain extracted upstream
dependency functions and source attribution. All exact upstream reference files
and the complete Apache 2.0 + Commons Clause license are retained under
`third_party/pearcleaner`. The reverse scanner remains an original reference
source; the application uninstall feature invokes the application CLI scanner.

Fixture requests explicitly pass `test_locations` and a temporary home containing
the application and all requested scan locations. Such requests do not query
Spotlight, discover the current user's containers, or inspect real app metadata.
