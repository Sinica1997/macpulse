// MacPulse JSON-only entry point for Pearcleaner's original AppPathFinder CLI.
import Foundation

let upstreamRevision = "7724df7111bff82ae243301cf701992ef05ecf19"

func emit(_ object: [String: Any]) {
    if let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) {
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data([10]))
    }
}

func run() throws -> [String: Any] {
    let data = FileHandle.standardInput.readDataToEndOfFile()
    guard let request = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          let input = request["app"] as? [String: Any],
          let inputPath = input["path"] as? String, inputPath.hasPrefix("/") else {
        return ["ok": false, "error": "An absolute application path is required"]
    }
    if let requestedHome = request["home"] as? String, requestedHome.hasPrefix("/") {
        home = URL(fileURLWithPath: requestedHome).standardizedFileURL.path
    }
    engineSearchTextContent = request["search_text_content"] as? Bool ?? false
    FolderSettingsManager.shared.fileFolderPathsApps = request["excluded_paths"] as? [String] ?? []
    let sensitivityName = request["sensitivity"] as? String ?? "strict"
    let sensitivity: SearchSensitivityLevel
    switch sensitivityName {
    case "strict": sensitivity = .strict
    case "enhanced": sensitivity = .enhanced
    case "deep": sensitivity = .deep
    default: return ["ok": false, "error": "Unknown search sensitivity"]
    }
    guard let app = inspectOriginalApp(at: URL(fileURLWithPath: inputPath)) else {
        return ["ok": false, "error": "The original Pearcleaner metadata reader could not inspect this application"]
    }
    let locations = Locations()
    let paths = AppPathFinder(appInfo: app, locations: locations, sensitivityOverride: sensitivity)
        .findPathsCLI().map { $0.path }.sorted()
    return [
        "ok": true, "paths": paths, "engine": "pearcleaner-swift", "revision": upstreamRevision,
        "sensitivity": sensitivityName, "search_text_content": engineSearchTextContent,
        "spotlight_enabled": true, "location_count": locations.apps.paths.count,
        "selected_path": inputPath,
        "app": ["path": app.path.path, "name": app.appName, "bundle_id": app.bundleIdentifier,
                "entitlements": app.entitlements ?? [], "team_id": app.teamIdentifier ?? "",
                "steam": app.steam, "web_app": app.webApp, "wrapped": app.wrapped]
    ]
}

do { emit(try run()) }
catch { emit(["ok": false, "error": error.localizedDescription]) }
