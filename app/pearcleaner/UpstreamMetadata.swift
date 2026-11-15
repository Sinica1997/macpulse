// Extracted from Pearcleaner 7724df7111bff82ae243301cf701992ef05ecf19.
// Copyright Alin Lupascu. Apache-2.0 WITH Commons Clause.
// Original full sources and per-excerpt hashes: third_party/pearcleaner/dependencies/.
// GUI-only state and return-type adaptation live outside the original algorithms.
import Foundation
import AppKit
import CoreServices
import Security

private func readInfoPlistDirect(at appPath: URL) -> [String: Any]? {
    let infoPlistURL = appPath.appendingPathComponent("Contents/Info.plist")
    return NSDictionary(contentsOf: infoPlistURL) as? [String: Any]
}

class MetadataAppInfoFetcher {
    static func getAppInfo(fromMetadata metadata: [String: Any], atPath path: URL) -> AppInfo? {
        // Extract metadata attributes for known fields
        var displayName = metadata["kMDItemDisplayName"] as? String ?? ""
        displayName = displayName.replacingOccurrences(of: ".app", with: "")
        let fsName = metadata["kMDItemFSName"] as? String ?? path.lastPathComponent
        let appName = displayName.isEmpty ? fsName : displayName

        let bundleIdentifier = metadata["kMDItemCFBundleIdentifier"] as? String ?? ""

        // Get version and build number directly from bundle Info.plist instead of metadata (always up-to-date)
        let (version, buildNumber): (String, String?) = {
            // Try Bundle(url:) first
            if let bundle = Bundle(url: path) {
                // Extract marketing version (CFBundleShortVersionString), fallback to CFBundleVersion if missing
                let shortVersion = bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
                let buildVer = bundle.infoDictionary?["CFBundleVersion"] as? String ?? ""

                // Use shortVersion if available, otherwise use buildVersion
                let marketingVersion = shortVersion.isEmpty ? buildVer : shortVersion

                // Build number is CFBundleVersion (only set if different from marketing version)
                let build = shortVersion.isEmpty ? nil : buildVer
                return (marketingVersion, build)
            }

            // Fallback: Read Info.plist directly from disk (useful for newly installed apps)
            if let infoDict = readInfoPlistDirect(at: path) {
                let shortVersion = infoDict["CFBundleShortVersionString"] as? String ?? ""
                let buildVer = infoDict["CFBundleVersion"] as? String ?? ""

                let marketingVersion = shortVersion.isEmpty ? buildVer : shortVersion
                let build = shortVersion.isEmpty ? nil : buildVer
                return (marketingVersion, build)
            }

            return ("", nil)
        }()

        // Size
        let logicalSize = metadata["kMDItemLogicalSize"] as? Int64 ?? 0

        // Extract optional date fields early so we can pass them to fallback if needed
        let creationDate = metadata["kMDItemFSCreationDate"] as? Date
        let contentChangeDate = metadata["kMDItemFSContentChangeDate"] as? Date
        let lastUsedDate = metadata["kMDItemLastUsedDate"] as? Date
        let dateAdded = metadata["kMDItemDateAdded"] as? Date

        // Check if any of the critical fields are missing or invalid
        // Note: Size can be 0 for some apps where Spotlight hasn't indexed size yet, so only require core identifiers
        if appName.isEmpty || bundleIdentifier.isEmpty || version.isEmpty {
            // Fallback to the regular AppInfoFetcher for this app, but preserve dates we extracted from metadata
            return AppInfoFetcher.getAppInfo(atPath: path, dates: (creationDate, contentChangeDate, lastUsedDate, dateAdded))
        }

        // Determine architecture type
        let arch = checkAppBundleArchitecture(at: path.path)

        // Use similar helper functions as `AppInfoFetcher` for attributes not found in metadata
        let wrapped = AppInfoFetcher.isDirectoryWrapped(path: path)
        let appIcon = AppInfoUtils.fetchAppIcon(for: path, wrapped: wrapped, md: true)
        let webApp = AppInfoUtils.isWebApp(appPath: path)
        let system = !path.path.contains(NSHomeDirectory())

        // Get cask metadata (includes cask name and auto_updates flag)
        // Pass both display name, path, and bundle ID to handle various matching scenarios
        let caskInfo = getCaskInfo(for: appName, appPath: path, bundleId: bundleIdentifier)
        let cask = caskInfo?.caskName
        let autoUpdates = caskInfo?.autoUpdates

        // Get entitlements for the app
        let entitlements = getEntitlements(for: path.path)
        let teamIdentifier = getTeamIdentifier(for: path.path)

        // Detect update sources (done at load time for performance)
        let bundle = Bundle(url: path)
        let hasSparkle = AppCategoryDetector.checkForSparkle(bundle: bundle, infoDict: bundle?.infoDictionary)
        let isAppStore = AppCategoryDetector.checkForAppStore(bundle: bundle, path: path, wrapped: wrapped)

        // Extract App Store adamID from metadata (if available)
        let adamID: UInt64? = {
            if let adamValue = metadata["kMDItemAppStoreAdamID"] {
                // Handle NSNumber conversion
                if let number = adamValue as? NSNumber {
                    return number.uint64Value
                }
                // Handle direct UInt64
                if let uint = adamValue as? UInt64 {
                    return uint
                }
            }
            return nil
        }()

        return AppInfo(id: UUID(), path: path, bundleIdentifier: bundleIdentifier, appName: appName,
                       appVersion: version, appBuildNumber: buildNumber, appIcon: appIcon, webApp: webApp, wrapped: wrapped, system: system,
                       arch: arch, cask: cask, steam: false, hasSparkle: hasSparkle, isAppStore: isAppStore, adamID: adamID, autoUpdates: autoUpdates, bundleSize: logicalSize, fileSize: [:],
                       fileIcon: [:], creationDate: creationDate, contentChangeDate: contentChangeDate, lastUsedDate: lastUsedDate, dateAdded: dateAdded, entitlements: entitlements, teamIdentifier: teamIdentifier)
    }
}

class AppInfoUtils {
    static func isWebApp(appPath: URL) -> Bool {
        let infoPlistURL = appPath.appendingPathComponent("Contents/Info.plist")
        guard let infoDict = NSDictionary(contentsOf: infoPlistURL) as? [String: Any] else {
            return false
        }
        return (infoDict["LSTemplateApplication"] as? Bool ?? false) ||
        (infoDict["CFBundleExecutable"] as? String == "app_mode_loader")
    }

    static func isWebApp(bundle: Bundle?) -> Bool {
        guard let infoDict = bundle?.infoDictionary else { return false }
        return (infoDict["LSTemplateApplication"] as? Bool ?? false) ||
        (infoDict["CFBundleExecutable"] as? String == "app_mode_loader")
    }

    // The CLI does not display icons; scanner identity is unaffected.
    static func fetchAppIcon(for path: URL, wrapped: Bool, md: Bool = false) -> NSImage? { nil }
}

func getMDLSMetadata(for paths: [String]) -> [String: [String: Any]]? {
    let kMDItemLogicalSize: CFString = "kMDItemLogicalSize" as CFString
    let kMDItemPhysicalSize: CFString = "kMDItemPhysicalSize" as CFString
    let kMDItemAppStoreAdamID: CFString = "kMDItemAppStoreAdamID" as CFString

    // List of metadata attributes to fetch
    let attributes: [CFString] = [
        kMDItemFSCreationDate,
        kMDItemFSContentChangeDate,
        kMDItemLastUsedDate,
        kMDItemDateAdded,
        kMDItemDisplayName,
        kMDItemCFBundleIdentifier,
        kMDItemFSName,
        kMDItemLogicalSize,
        kMDItemPhysicalSize,
        kMDItemAppStoreAdamID
    ]

    // OPTIMIZATION: Process in parallel chunks
    let chunks = createOptimalChunks(from: paths, minChunkSize: 15, maxChunkSize: 50)
    let queue = DispatchQueue(label: "com.pearcleaner.metadata", qos: .userInitiated, attributes: .concurrent)
    let group = DispatchGroup()

    var allResults: [String: [String: Any]] = [:]
    let resultsQueue = DispatchQueue(label: "com.pearcleaner.metadata.results")

    for chunk in chunks {
        group.enter()
        queue.async {
            autoreleasepool {
                var chunkResults: [String: [String: Any]] = [:]

                // Process each path in this chunk
                for path in chunk {
                    autoreleasepool {
                        guard let mdItem = MDItemCreate(nil, path as CFString) else {
                            return
                        }

                        var itemMetadata = [String: Any]()
                        for attribute in attributes {
                            if let value = MDItemCopyAttribute(mdItem, attribute) {
                                itemMetadata[attribute as String] = value
                            }
                        }
                        chunkResults[path] = itemMetadata
                    }
                }

                // Safely merge results
                resultsQueue.sync {
                    allResults.merge(chunkResults) { _, new in new }
                }
            }
            group.leave()
        }
    }

    group.wait()
    return allResults.isEmpty ? nil : allResults
}

class AppInfoFetcher {
    static let fileManager = FileManager.default

    public static func getAppInfo(atPath path: URL, wrapped: Bool = false, dates: (creation: Date?, contentChange: Date?, lastUsed: Date?, dateAdded: Date?)? = nil) -> AppInfo? {
        if isDirectoryWrapped(path: path) {
            return handleWrappedDirectory(atPath: path, dates: dates)
        } else {
            return createAppInfoFromBundle(atPath: path, wrapped: wrapped, dates: dates)
        }
    }

    public static func isDirectoryWrapped(path: URL) -> Bool {
        let wrapperURL = path.appendingPathComponent("Wrapper")
        return fileManager.fileExists(atPath: wrapperURL.path)
    }

    private static func handleWrappedDirectory(atPath path: URL, dates: (creation: Date?, contentChange: Date?, lastUsed: Date?, dateAdded: Date?)? = nil) -> AppInfo? {
        let wrapperURL = path.appendingPathComponent("Wrapper")
        do {
            let contents = try fileManager.contentsOfDirectory(at: wrapperURL, includingPropertiesForKeys: nil)
            guard let firstAppFile = contents.first(where: { $0.pathExtension == "app" }) else {
                printOS("No .app files found in the 'Wrapper' directory: \(wrapperURL)")
                return nil
            }
            let fullPath = wrapperURL.appendingPathComponent(firstAppFile.lastPathComponent)
            return getAppInfo(atPath: fullPath, wrapped: true, dates: dates)
        } catch {
            printOS("Error reading contents of 'Wrapper' directory: \(error.localizedDescription)\n\(wrapperURL)")
            return nil
        }
    }

    private static func createAppInfoFromBundle(atPath path: URL, wrapped: Bool, dates: (creation: Date?, contentChange: Date?, lastUsed: Date?, dateAdded: Date?)? = nil) -> AppInfo? {
        // Try Bundle(url:) first
        if let bundle = Bundle(url: path), let bundleIdentifier = bundle.bundleIdentifier {
            let appName = wrapped ? path.deletingLastPathComponent().deletingLastPathComponent().deletingPathExtension().lastPathComponent : path.localizedName()

            // Extract marketing version (CFBundleShortVersionString) - no fallback to build number
            let appVersion = (bundle.infoDictionary?["CFBundleShortVersionString"] as? String)?.isEmpty ?? true
                ? ""
                : bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""

            // Extract build number (CFBundleVersion) separately
            let appBuildNumber = bundle.infoDictionary?["CFBundleVersion"] as? String

            let appIcon = AppInfoUtils.fetchAppIcon(for: path, wrapped: wrapped)
            let webApp = AppInfoUtils.isWebApp(bundle: bundle)

            let system = !path.path.contains(NSHomeDirectory())

            // Get cask metadata (includes cask name and auto_updates flag)
            // Pass both display name, path, and bundle ID to handle various matching scenarios
            let caskInfo = getCaskInfo(for: appName, appPath: path, bundleId: bundleIdentifier)
            let cask = caskInfo?.caskName
            let autoUpdates = caskInfo?.autoUpdates

            let arch = checkAppBundleArchitecture(at: path.path)

            // Get entitlements for the app
            let entitlements = getEntitlements(for: path.path)
            let teamIdentifier = getTeamIdentifier(for: path.path)

            // Detect update sources (done at load time for performance)
            let hasSparkle = AppCategoryDetector.checkForSparkle(bundle: bundle, infoDict: bundle.infoDictionary)
            let isAppStore = AppCategoryDetector.checkForAppStore(bundle: bundle, path: path, wrapped: wrapped)

            // adamID not available in fallback path (no mdls metadata)
            let adamID: UInt64? = nil

            return AppInfo(id: UUID(), path: path, bundleIdentifier: bundleIdentifier, appName: appName, appVersion: appVersion, appBuildNumber: appBuildNumber, appIcon: appIcon,
                           webApp: webApp, wrapped: wrapped, system: system, arch: arch, cask: cask, steam: false, hasSparkle: hasSparkle, isAppStore: isAppStore, adamID: adamID, autoUpdates: autoUpdates, bundleSize: 0, fileSize: [:], fileIcon: [:], creationDate: dates?.creation, contentChangeDate: dates?.contentChange, lastUsedDate: dates?.lastUsed, dateAdded: dates?.dateAdded, entitlements: entitlements, teamIdentifier: teamIdentifier)
        }

        // Fallback: Read Info.plist directly from disk (useful for newly installed apps where Bundle cache isn't ready)
        if let infoDict = readInfoPlistDirect(at: path), let bundleIdentifier = infoDict["CFBundleIdentifier"] as? String {
            let appName = wrapped ? path.deletingLastPathComponent().deletingLastPathComponent().deletingPathExtension().lastPathComponent : path.localizedName()

            // Extract marketing version (CFBundleShortVersionString) - no fallback to build number
            let appVersion = (infoDict["CFBundleShortVersionString"] as? String)?.isEmpty ?? true
                ? ""
                : infoDict["CFBundleShortVersionString"] as? String ?? ""

            // Extract build number (CFBundleVersion) separately
            let appBuildNumber = infoDict["CFBundleVersion"] as? String

            let appIcon = AppInfoUtils.fetchAppIcon(for: path, wrapped: wrapped)
            let webApp = AppInfoUtils.isWebApp(appPath: path)  // Use path-based version since we don't have bundle

            let system = !path.path.contains(NSHomeDirectory())

            // Get cask metadata (includes cask name and auto_updates flag)
            // Pass both display name, path, and bundle ID to handle various matching scenarios
            let caskInfo = getCaskInfo(for: appName, appPath: path, bundleId: bundleIdentifier)
            let cask = caskInfo?.caskName
            let autoUpdates = caskInfo?.autoUpdates

            let arch = checkAppBundleArchitecture(at: path.path)

            // Get entitlements for the app
            let entitlements = getEntitlements(for: path.path)
            let teamIdentifier = getTeamIdentifier(for: path.path)

            // Detect update sources (done at load time for performance)
            let hasSparkle = AppCategoryDetector.checkForSparkle(bundle: nil, infoDict: infoDict)
            let isAppStore = AppCategoryDetector.checkForAppStore(bundle: nil, path: path, wrapped: wrapped)

            // adamID not available in fallback path (no mdls metadata)
            let adamID: UInt64? = nil

            return AppInfo(id: UUID(), path: path, bundleIdentifier: bundleIdentifier, appName: appName, appVersion: appVersion, appBuildNumber: appBuildNumber, appIcon: appIcon,
                           webApp: webApp, wrapped: wrapped, system: system, arch: arch, cask: cask, steam: false, hasSparkle: hasSparkle, isAppStore: isAppStore, adamID: adamID, autoUpdates: autoUpdates, bundleSize: 0, fileSize: [:], fileIcon: [:], creationDate: dates?.creation, contentChangeDate: dates?.contentChange, lastUsedDate: dates?.lastUsed, dateAdded: dates?.dateAdded, entitlements: entitlements, teamIdentifier: teamIdentifier)
        }

        // If both Bundle and direct reading failed, check if this might be a Steam game
        if let steamAppInfo = SteamAppInfoFetcher.checkForSteamGame(launcherPath: path) {
            return steamAppInfo
        }

        printOS("Bundle not found or missing bundle identifier at path: \(path)")
        return nil
    }

}

class SteamAppInfoFetcher {
    static let fileManager = FileManager.default
    
    /// Check if a failed app bundle is actually a Steam game launcher and find the real bundle
    static func checkForSteamGame(launcherPath: URL) -> AppInfo? {
        // Extract the app name from the launcher path (e.g., "Helltaker" from "Helltaker.app")
        let appName = launcherPath.deletingPathExtension().lastPathComponent
        
        // Check if this app exists in the Steam common directory
        let steamCommonPath = "\(NSHomeDirectory())/Library/Application Support/Steam/steamapps/common"
        let steamGamePath = steamCommonPath + "/" + appName
        
        guard fileManager.fileExists(atPath: steamGamePath) else {
            return nil
        }
        
        // Look for the actual .app bundle within the Steam game directory
        guard let actualAppBundle = findAppBundle(in: steamGamePath) else {
            return nil
        }
        
        // Create AppInfo using the actual Steam game bundle but keep the launcher path
        return createSteamAppInfo(launcherPath: launcherPath, actualBundlePath: actualAppBundle, gameFolderName: appName)
    }
    
    /// Find the .app bundle within a Steam game directory
    private static func findAppBundle(in directory: String) -> URL? {
        do {
            let contents = try fileManager.contentsOfDirectory(atPath: directory)
            
            // Look for .app files
            for item in contents {
                if item.hasSuffix(".app") {
                    let appPath = directory + "/" + item
                    let appURL = URL(fileURLWithPath: appPath)
                    
                    // Verify it has an Info.plist
                    let infoPlistPath = appPath + "/Contents/Info.plist"
                    if fileManager.fileExists(atPath: infoPlistPath) {
                        return appURL
                    }
                }
            }
        } catch {
            printOS("Error searching for app bundle in \(directory): \(error)")
        }
        
        return nil
    }
    
    /// Create AppInfo for Steam games using the launcher path but actual bundle info
    private static func createSteamAppInfo(launcherPath: URL, actualBundlePath: URL, gameFolderName: String) -> AppInfo? {
        guard let bundle = Bundle(url: actualBundlePath) else {
            printOS("Steam game bundle not found at path: \(actualBundlePath)")
            return nil
        }
        
        // Handle missing bundle identifier by providing a fallback
        let bundleIdentifier = bundle.bundleIdentifier?.isEmpty == false ? bundle.bundleIdentifier! : "com.no.bundleid"
        
        // Use the game folder name as the app name
        let appName = gameFolderName.capitalizingFirstLetter()

        // Extract marketing version (CFBundleShortVersionString) - no fallback to build number
        let appVersion = (bundle.infoDictionary?["CFBundleShortVersionString"] as? String)?.isEmpty ?? true
            ? ""
            : bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""

        // Extract build number (CFBundleVersion) separately
        let appBuildNumber = bundle.infoDictionary?["CFBundleVersion"] as? String

        // Use the actual bundle path for the icon (proper game icon) instead of launcher
        let appIcon = AppInfoUtils.fetchAppIcon(for: actualBundlePath, wrapped: false)
        let webApp = false
        let system = false // Steam games are never system apps
        let arch = checkAppBundleArchitecture(at: actualBundlePath.path)
        
        // Use the launcher path as the main path (so users see the ~/Applications version)
        // but store the actual bundle path info
        // Get entitlements for the Steam app
        let entitlements = getEntitlements(for: actualBundlePath.path)
        let teamIdentifier = getTeamIdentifier(for: actualBundlePath.path)

        // Steam games: typically no Sparkle or App Store (distributed via Steam)
        let hasSparkle = AppCategoryDetector.checkForSparkle(bundle: bundle, infoDict: bundle.infoDictionary)
        let isAppStore = false  // Steam games are never from App Store
        let adamID: UInt64? = nil  // Steam games don't have App Store adamID
        let autoUpdates: Bool? = nil  // Steam games don't use Homebrew

        return AppInfo(id: UUID(), path: launcherPath, bundleIdentifier: bundleIdentifier, appName: appName,
                       appVersion: appVersion, appBuildNumber: appBuildNumber, appIcon: appIcon, webApp: webApp, wrapped: false,
                       system: system, arch: arch, cask: nil, steam: true, hasSparkle: hasSparkle, isAppStore: isAppStore, adamID: adamID, autoUpdates: autoUpdates, bundleSize: 0, fileSize: [:],
                       fileIcon: [:], creationDate: nil, contentChangeDate: nil, lastUsedDate: nil, dateAdded: nil, entitlements: entitlements, teamIdentifier: teamIdentifier)
    }
}

private func getEntitlements(for appPath: String) -> [String]? {
    return autoreleasepool { () -> [String]? in
        let appURL = URL(fileURLWithPath: appPath) as CFURL
        var staticCode: SecStaticCode?

        // Create a static code object for the app
        guard SecStaticCodeCreateWithPath(appURL, [], &staticCode) == errSecSuccess,
              let code = staticCode else {
            return nil
        }

        // 1 << 2 is the bitmask for entitlements (kSecCSEntitlements)
        var info: CFDictionary?
        if SecCodeCopySigningInformation(code,
                                         SecCSFlags(rawValue: 1 << 2),
                                         &info) == errSecSuccess,
           let dict = info as? [String: Any],
           let entitlements = dict[kSecCodeInfoEntitlementsDict as String] as? [String: Any] {

            var results: [String] = []

            // com.apple.security.application-groups
            if let appGroups = entitlements["com.apple.security.application-groups"] as? [String] {
                results.append(contentsOf: appGroups)
            }

            // com.apple.developer.icloud-container-identifiers
            if let icloudContainers = entitlements["com.apple.developer.icloud-container-identifiers"] as? [String] {
                results.append(contentsOf: icloudContainers)
            }

            // Note: Path-based entitlements (like temporary-exception.files paths) are not extracted
            // as they cause false positives by matching generic folder names like "Desktop", "Documents"

            // Skip generic binary names that could cause false positives
            let excludedNames = ["crashhandler", "crash handler", "electron"]

            // Scan Contents/MacOS folder for binary names
            // App binaries often leave behind files/folders matching their names
            let macosPath = URL(fileURLWithPath: appPath).appendingPathComponent("Contents/MacOS")
            if FileManager.default.fileExists(atPath: macosPath.path) {
                do {
                    let files = try FileManager.default.contentsOfDirectory(atPath: macosPath.path)
                    for file in files where !file.hasPrefix(".") {
                        let fileNameLower = file.lowercased()
                        // Add binary name if not already present, length >= 5, and not excluded
                        if !results.contains(file) && file.count >= 5 && !excludedNames.contains(fileNameLower) {
                            results.append(file)
                        }
                    }
                } catch {
                    // Silently ignore errors (e.g., permission denied, folder doesn't exist)
                }
            }

            // Scan nested bundles one level deep in Contents/*/ for helper apps
            // Example: Contents/SharedSupport/wpscloudsvr.app
            let contentsPath = URL(fileURLWithPath: appPath).appendingPathComponent("Contents")
            if FileManager.default.fileExists(atPath: contentsPath.path) {
                do {
                    let subdirs = try FileManager.default.contentsOfDirectory(at: contentsPath, includingPropertiesForKeys: nil)
                    for subdir in subdirs where subdir.hasDirectoryPath {
                        // Check for .app bundles in this subdirectory
                        if let bundles = try? FileManager.default.contentsOfDirectory(at: subdir, includingPropertiesForKeys: nil) {
                            for bundle in bundles where bundle.pathExtension == "app" {
                                // Add bundle name (without .app extension)
                                let bundleName = bundle.deletingPathExtension().lastPathComponent
                                let bundleNameLower = bundleName.lowercased()
                                if !results.contains(bundleName) && bundleName.count >= 5 && !excludedNames.contains(bundleNameLower) {
                                    results.append(bundleName)
                                }

                                // Scan nested bundle's MacOS folder for binary names
                                let nestedMacOS = bundle.appendingPathComponent("Contents/MacOS")
                                if let binaries = try? FileManager.default.contentsOfDirectory(atPath: nestedMacOS.path) {
                                    for binary in binaries where !binary.hasPrefix(".") && binary.count >= 5 {
                                        let binaryNameLower = binary.lowercased()
                                        if !results.contains(binary) && !excludedNames.contains(binaryNameLower) {
                                            results.append(binary)
                                        }
                                    }
                                }
                            }
                        }
                    }
                } catch {
                    // Silently ignore errors (e.g., permission denied, folder doesn't exist)
                }
            }

            return results.isEmpty ? nil : results
        }

        return nil
    }
}

private func getTeamIdentifier(for appPath: String) -> String? {
    return autoreleasepool {
        let appURL = URL(fileURLWithPath: appPath) as CFURL
        var staticCode: SecStaticCode?

        // Create a static code object for the app
        guard SecStaticCodeCreateWithPath(appURL, [], &staticCode) == errSecSuccess,
              let code = staticCode else {
            return nil
        }

        // Get signing information with team identifier
        var info: CFDictionary?
        if SecCodeCopySigningInformation(code,
                                         SecCSFlags(rawValue: kSecCSSigningInformation),
                                         &info) == errSecSuccess,
           let dict = info as? [String: Any],
           let teamIdentifier = dict[kSecCodeInfoTeamIdentifier as String] as? String {
            return teamIdentifier
        }

        return nil
    }
}

// Adapter for the display/update fields that the path finder never reads.
// Matching identity, entitlements, wrapped and Steam flags retain original values.
extension AppInfo {
    init(id: UUID, path: URL, bundleIdentifier: String, appName: String,
         appVersion: String, appBuildNumber: String?, appIcon: NSImage?,
         webApp: Bool, wrapped: Bool, system: Bool, arch: Arch, cask: String?,
         steam: Bool, hasSparkle: Bool, isAppStore: Bool, adamID: UInt64?,
         autoUpdates: Bool?, bundleSize: Int64, lipoSavings: Int64? = nil,
         fileSize: [URL: Int64], fileIcon: [URL: NSImage?],
         creationDate: Date?, contentChangeDate: Date?, lastUsedDate: Date?, dateAdded: Date?,
         entitlements: [String]?, teamIdentifier: String?) {
        self.init(path: path, bundleIdentifier: bundleIdentifier, appName: appName)
        self.appVersion = appVersion
        self.appBuildNumber = appBuildNumber
        self.appIcon = appIcon
        self.webApp = webApp
        self.wrapped = wrapped
        self.steam = steam
        self.arch = arch
        self.fileSize = fileSize
        self.fileIcon = fileIcon
        self.entitlements = entitlements
        self.teamIdentifier = teamIdentifier
    }
}
private struct OriginalCaskDisplayInfo { let caskName: String; let autoUpdates: Bool }
private func getCaskInfo(for name: String, appPath: URL, bundleId: String) -> OriginalCaskDisplayInfo? { nil }
private enum AppCategoryDetector {
    static func checkForSparkle(bundle: Bundle?, infoDict: [String: Any]?) -> Bool { false }
    static func checkForAppStore(bundle: Bundle?, path: URL, wrapped: Bool) -> Bool { false }
}
// Chunk size changes scheduling only; it does not alter returned metadata.
private func createOptimalChunks<T>(from values: [T], minChunkSize: Int, maxChunkSize: Int) -> [[T]] { [values] }

// Follow the original metadata-first inventory pipeline and its exact fallback.
func inspectOriginalApp(at path: URL) -> AppInfo? {
    if let values = getMDLSMetadata(for: [path.path])?[path.path] {
        return MetadataAppInfoFetcher.getAppInfo(fromMetadata: values, atPath: path)
    }
    return AppInfoFetcher.getAppInfo(atPath: path)
}
