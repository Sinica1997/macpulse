import Foundation

/// SemVer ordering includes beta/rc identifiers and ignores build metadata.
struct UpdateVersion: Comparable {
    let core: [String]
    let prerelease: [String]

    init?(_ value: String) {
        let value = value.hasPrefix("v") ? String(value.dropFirst()) : value
        let pattern = #"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$"#
        guard value.range(of: pattern, options: .regularExpression) != nil else { return nil }
        let plain = String(value.split(separator: "+")[0])
        let parts = plain.split(separator: "-", maxSplits: 1)
        core = parts[0].split(separator: ".").map(String.init)
        prerelease = parts.count == 2 ? parts[1].split(separator: ".").map(String.init) : []
        guard !prerelease.contains(where: { Self.numeric($0) && $0.count > 1 && $0.hasPrefix("0") }) else { return nil }
    }

    private static func numeric(_ value: String) -> Bool { value.allSatisfy { $0.isASCII && $0.isNumber } }
    private static func numberLess(_ lhs: String, _ rhs: String) -> Bool {
        lhs.count == rhs.count ? lhs < rhs : lhs.count < rhs.count
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        for (a, b) in zip(lhs.core, rhs.core) where a != b { return numberLess(a, b) }
        if lhs.prerelease.isEmpty || rhs.prerelease.isEmpty { return !lhs.prerelease.isEmpty && rhs.prerelease.isEmpty }
        for (a, b) in zip(lhs.prerelease, rhs.prerelease) where a != b {
            let an = numeric(a), bn = numeric(b)
            if an && bn { return numberLess(a, b) }
            if an != bn { return an }
            return a < b
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }
}

struct UpdateRelease: Codable {
    struct Asset: Codable {
        let name: String
        let browser_download_url: URL
        let size: Int64
        let digest: String?
    }
    let tag_name: String
    let html_url: URL
    let body: String?
    let draft: Bool
    let prerelease: Bool
    let assets: [Asset]

    static let repository = "Sinica1997/macpulse"
    static let releasesURL = URL(string: "https://github.com/\(repository)/releases")!
    var version: String { tag_name.hasPrefix("v") ? String(tag_name.dropFirst()) : tag_name }

    func archive(architecture: String) -> Asset? {
        assets.first { $0.name == "MacPulse-\(version)-\(architecture).zip" && $0.size > 0 && trustedAssetURL($0.browser_download_url) }
    }

    func trustedAssetURL(_ url: URL) -> Bool {
        url.scheme == "https" && url.host == "github.com" && url.user == nil && url.password == nil &&
            url.path.hasPrefix("/\(Self.repository)/releases/download/\(tag_name)/")
    }

    var checksums: Asset? { assets.first { $0.name == "SHA256SUMS.txt" && trustedAssetURL($0.browser_download_url) } }

    static func newest(_ releases: [Self], current: String, architecture: String) -> Self? {
        guard let installed = UpdateVersion(current) else { return nil }
        return releases.filter {
            guard !$0.draft, let version = UpdateVersion($0.version), version > installed,
                  !$0.prerelease && version.prerelease.isEmpty,
                  $0.html_url.scheme == "https", $0.html_url.host == "github.com",
                  $0.html_url.path.hasPrefix("/\(repository)/releases/tag/"),
                  $0.archive(architecture: architecture) != nil else { return false }
            return true
        }.max { UpdateVersion($0.version)! < UpdateVersion($1.version)! }
    }

    static func sha256(_ value: String) -> String? {
        let digest = value.hasPrefix("sha256:") ? String(value.dropFirst(7)) : value
        return digest.range(of: #"^[0-9a-fA-F]{64}$"#, options: .regularExpression) != nil ? digest.lowercased() : nil
    }

    static func checksum(in data: Data, filename: String) -> String? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let matches = text.components(separatedBy: .newlines).compactMap { line -> String? in
            let fields = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count == 2, fields[1].trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "*", with: "") == filename else { return nil }
            return sha256(String(fields[0]))
        }
        return matches.count == 1 ? matches[0] : nil
    }
}

/// 更新横幅（系统通知）什么时候发：新版本第一次被发现时提醒一次；之后每次真正启动 MacPulse
/// （不含轻量模式下的进程交接）时，只要还没更新，至多每 20 小时再提醒一次。
enum UpdateBanner {
    static let tagKey = "MacPulseUpdate.notified"
    static let dateKey = "MacPulseUpdate.notifiedAt"
    static let category = "macpulse-update"
    static let updateAction = "update-now"
    static let launchInterval: TimeInterval = 20 * 3600

    static func shouldPost(tag: String, atLaunch: Bool, lastTag: String?, lastDate: Date?, now: Date = Date()) -> Bool {
        guard tag == lastTag else { return true }
        guard atLaunch else { return false }
        guard let lastDate else { return true }
        return now.timeIntervalSince(lastDate) >= launchInterval
    }
}
