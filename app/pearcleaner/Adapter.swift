// MacPulse CLI compatibility adapter. No matching rules live in this file.
// The upstream AppPathFinder and Locations are compiled by macpulse_pearcleaner.py.
import Foundation
import AppKit

var home = FileManager.default.homeDirectoryForCurrentUser.path
var engineFixtureMode = false
var engineSearchTextContent = false
func engineRuntimeHome() -> String { home }

func engineGroupContainer(identifier: String) -> URL? {
    if engineFixtureMode {
        return URL(fileURLWithPath: home).appendingPathComponent("Library/Group Containers/" + identifier)
    }
    return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier)
}

func engineContainersDirectory() -> URL? {
    if engineFixtureMode || home != FileManager.default.homeDirectoryForCurrentUser.path {
        return URL(fileURLWithPath: home).appendingPathComponent("Library/Containers")
    }
    return FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first?.appendingPathComponent("Containers")
}

// The original finder has a GUI entry point alongside its CLI entry point.
// These minimal types satisfy its unused GUI references without persisting settings.
protocol ObservableObject: AnyObject {}
enum SearchSensitivityLevel: Int { case strict, enhanced, deep }
enum Arch { case empty }

@propertyWrapper struct AppStorage<Value> {
    var wrappedValue: Value
    init(wrappedValue: Value, _ key: String) {
        if key == "settings.general.searchTextContent", let value = engineSearchTextContent as? Value {
            self.wrappedValue = value
        } else {
            self.wrappedValue = wrappedValue
        }
    }
}

struct AppInfo {
    var path: URL
    var bundleIdentifier: String
    var appName: String
    var entitlements: [String]? = nil
    var teamIdentifier: String? = nil
    var steam = false
    var webApp = false
    var wrapped = false
    var appVersion = ""
    var appBuildNumber: String? = nil
    var fileSize: [URL: Int64] = [:]
    var fileIcon: [URL: NSImage?] = [:]
    var arch: Arch = .empty
    var appIcon: NSImage? = nil
}

class AppState {
    var appInfo: AppInfo
    var selectedItems: Set<URL> = []
    var progressStep = 0
    var showProgress = false
    init(_ appInfo: AppInfo) { self.appInfo = appInfo }
}
class FolderSettingsManager {
    static let shared = FolderSettingsManager()
    var fileFolderPathsApps: [String] = []
}
class GlobalConsoleManager {
    static let shared = GlobalConsoleManager()
    func appendOutput(_ output: String, source: String) {}
}
enum CurrentPage {
    case applications, orphans
    var title: String { "" }
}
class ZombieFileStorage {
    static let shared = ZombieFileStorage()
    func getAssociatedFiles(for path: URL) -> [URL] { [] }
}
func printOS(_ text: String) {
    FileHandle.standardError.write(Data((text + "\n").utf8))
}
func updateOnMain(_ body: @escaping () -> Void) { body() }
func createOptimalChunks<T>(from values: [T]) -> [[T]] { [values] }
func checkAppBundleArchitecture(at path: String) -> Arch { .empty }
func totalSizeOnDisk(for url: URL) -> Int64 { 0 }
func getIconForFileOrFolderNS(atPath path: URL) -> NSImage? { nil }
