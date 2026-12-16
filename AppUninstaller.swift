import AppKit
import Foundation

// MARK: - Data Models

enum UninstallerItemCategory: Int, CaseIterable, Comparable {
    case appBundle = 0
    case appData = 1
    case cachesAndLogs = 2
    case launchItems = 3
    case systemFiles = 4

    static func < (lhs: UninstallerItemCategory, rhs: UninstallerItemCategory) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var title: String {
        switch self {
        case .appBundle: return "应用本体"
        case .appData: return "应用数据与配置"
        case .cachesAndLogs: return "缓存与日志"
        case .launchItems: return "后台启动项"
        case .systemFiles: return "系统级残留（需管理员权限）"
        }
    }
}

struct InstalledAppInfo: Equatable, Hashable {
    let url: URL
    let displayName: String
    let bundleName: String
    let executableName: String?
    let bundleIdentifier: String?
    let version: String?
    let appGroupIdentifiers: [String]
    let isSystemProtected: Bool

    var fileNameWithoutExtension: String {
        url.deletingPathExtension().lastPathComponent
    }
}

struct UninstallerItem: Equatable, Identifiable {
    let id: String
    let url: URL
    let category: UninstallerItemCategory
    let sizeBytes: UInt64
    let requiresAdmin: Bool
    let matchReason: String
    let defaultSelected: Bool
    let isSymlink: Bool
}

struct UninstallerScanResult: Equatable {
    let app: InstalledAppInfo
    let items: [UninstallerItem]
    let skippedProtectedDirs: [String]
    let isCurrentlyRunning: Bool
    let runningPIDs: [pid_t]
}

struct AdminRemovalResult: Equatable {
    let removedPaths: [String]
    let failedItems: [(path: String, reason: String)]

    static func == (lhs: AdminRemovalResult, rhs: AdminRemovalResult) -> Bool {
        lhs.removedPaths == rhs.removedPaths &&
            lhs.failedItems.count == rhs.failedItems.count &&
            zip(lhs.failedItems, rhs.failedItems).allSatisfy { $0.path == $1.path && $0.reason == $1.reason }
    }
}

struct UninstallerExecutionReport: Equatable {
    let trashedPaths: [String]
    let adminRemovedPaths: [String]
    let unloadedLaunchAgents: [String]
    let failedItems: [(path: String, reason: String)]
    let freedBytes: UInt64

    static func == (lhs: UninstallerExecutionReport, rhs: UninstallerExecutionReport) -> Bool {
        lhs.trashedPaths == rhs.trashedPaths &&
            lhs.adminRemovedPaths == rhs.adminRemovedPaths &&
            lhs.unloadedLaunchAgents == rhs.unloadedLaunchAgents &&
            lhs.freedBytes == rhs.freedBytes &&
            lhs.failedItems.count == rhs.failedItems.count &&
            zip(lhs.failedItems, rhs.failedItems).allSatisfy { $0.path == $1.path && $0.reason == $1.reason }
    }
}

// MARK: - Environment & Protocols (Testable Seams)

struct UninstallerEnvironment {
    let homeDirectory: URL
    let systemLibraryDirectory: URL
    let applicationDirectories: [URL]
    let selfBundleIdentifier: String
    let selfBundlePath: String?

    static func live() -> UninstallerEnvironment {
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
        return UninstallerEnvironment(
            homeDirectory: home,
            systemLibraryDirectory: URL(fileURLWithPath: "/Library", isDirectory: true),
            applicationDirectories: [
                URL(fileURLWithPath: "/Applications", isDirectory: true),
                home.appendingPathComponent("Applications", isDirectory: true)
            ],
            selfBundleIdentifier: Bundle.main.bundleIdentifier ?? "com.local.lidawake",
            selfBundlePath: Bundle.main.bundleURL.standardizedFileURL.path
        )
    }
}

protocol UninstallerSystemActions {
    func runningPIDs(for app: InstalledAppInfo) -> [pid_t]
    func terminateRunningApp(_ app: InstalledAppInfo, timeout: TimeInterval) -> Bool
    @discardableResult
    func bootoutUserLaunchAgent(plistPath: String) -> Bool
    func trashItem(at url: URL) throws
    func removeAdminItems(paths: [String], launchdPlists: [String]) throws -> AdminRemovalResult
}

enum UninstallerError: LocalizedError {
    case protectedSystemApp(String)
    case selfUninstallForbidden
    case symlinkAppUnsupported(String)
    case appStillRunning(String)
    case adminCancelled
    case invalidAdminPath(String)
    case adminExecutionFailed(String)

    var errorDescription: String? {
        switch self {
        case .protectedSystemApp(let name):
            return "「\(name)」属于受 macOS 系统保护的应用，无法卸载。"
        case .selfUninstallForbidden:
            return "不能在 LidAwake 内卸载 LidAwake 自身。"
        case .symlinkAppUnsupported(let name):
            return "「\(name)」是指向其他位置的替身/符号链接，请选择真实应用本体后再卸载。"
        case .appStillRunning(let name):
            return "「\(name)」仍在运行且未能自动退出，请先手动退出该应用后再重试。"
        case .adminCancelled:
            return "已取消管理员授权，本次未执行任何删除操作。"
        case .invalidAdminPath(let path):
            return "拒绝删除不安全的系统路径：\(path)"
        case .adminExecutionFailed(let detail):
            return "管理员清理执行失败：\(detail)"
        }
    }
}

// MARK: - Safety & Matching Rules

enum AppRemnantMatcher {
    /// Generic words and macOS system subfolder names that must never be used alone for name-based matching.
    static let genericNameBlocklist: Set<String> = [
        "app", "application", "applications", "helper", "agent", "service", "services", "daemon",
        "client", "desktop", "launcher", "updater", "installer", "uninstaller",
        "player", "reader", "viewer", "editor", "manager", "monitor", "utility",
        "tool", "tools", "system", "apple", "icloud", "cloud", "sync", "drive",
        "mail", "notes", "music", "video", "chat", "code", "docs", "sheets",
        "slides", "browser", "terminal", "finder", "safari", "preview", "photos",
        "settings", "preferences", "library", "support", "cache", "caches", "logs",
        "default", "shared", "common", "core", "framework", "plugin", "extension",
        "widget", "office", "studio", "pro", "air", "mac", "one", "box", "hub",
        "byhost", "crashreporter", "diagnosticreports", "mobilesync", "clouddocs",
        "addressbook", "callhistorydb", "accounts", "calendars", "contacts",
        "cookies", "fonts", "fontcollections", "homekit", "identityservices",
        "metadata", "passkit", "receipts", "reminders", "security", "sounds",
        "spelling", "suggestions", "syncedpreferences", "webkit", "keychains"
    ]

    /// Strict allowlist of parent prefixes for any admin-level removal.
    static let allowedAdminPrefixes: [String] = [
        "/Applications/",
        "/Library/Application Support/",
        "/Library/Caches/",
        "/Library/Preferences/",
        "/Library/Logs/",
        "/Library/LaunchAgents/",
        "/Library/LaunchDaemons/",
        "/Library/PrivilegedHelperTools/"
    ]

    private static let allowedAdminPrefixesLower: [String] = allowedAdminPrefixes.map { $0.lowercased() }

    struct MatchProfile {
        let bundleIDLower: String?
        let bundleIDAllowsPrefixMatch: Bool
        let vendorSegmentLower: String?
        let appGroupsLower: Set<String>
        let sharedAppGroupsLower: Set<String>
        let otherInstalledBundleIDsLower: Set<String>
        let exactNamesLower: Set<String>
    }

    static func buildProfile(
        for app: InstalledAppInfo,
        otherInstalledApps: [InstalledAppInfo] = []
    ) -> MatchProfile {
        let bundleIDLower: String?
        let allowsPrefixMatch: Bool
        let vendorLower: String?

        if let raw = app.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           raw.count >= 5,
           raw.contains(".") {
            bundleIDLower = raw
            let parts = raw.split(separator: ".")
            // Only 3+ segment bundle IDs (e.g. com.vendor.product) may use prefix matching;
            // 2-segment IDs (e.g. com.google) are restricted to exact match to avoid wiping a whole vendor.
            allowsPrefixMatch = parts.count >= 3
            if parts.count >= 3 {
                let candidateVendor = String(parts[1])
                if candidateVendor.count >= 3 && !genericNameBlocklist.contains(candidateVendor) {
                    vendorLower = candidateVendor
                } else {
                    vendorLower = nil
                }
            } else {
                vendorLower = nil
            }
        } else {
            bundleIDLower = nil
            allowsPrefixMatch = false
            vendorLower = nil
        }

        let targetRealPath = app.url.resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
        var otherBundleIDs = Set<String>()
        var otherGroups = Set<String>()
        for other in otherInstalledApps {
            let otherRealPath = other.url.resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
            if otherRealPath == targetRealPath { continue }
            if let obid = other.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !obid.isEmpty, obid != bundleIDLower {
                otherBundleIDs.insert(obid)
            }
            for og in other.appGroupIdentifiers {
                let norm = og.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !norm.isEmpty { otherGroups.insert(norm) }
            }
        }

        var groups = Set<String>()
        var sharedGroups = Set<String>()
        for g in app.appGroupIdentifiers {
            let norm = g.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if norm.count >= 5 {
                groups.insert(norm)
                if otherGroups.contains(norm) {
                    sharedGroups.insert(norm)
                }
            }
        }

        var names = Set<String>()
        let rawCandidates: [String?] = [
            app.fileNameWithoutExtension,
            app.bundleName,
            app.displayName,
            app.executableName
        ]
        for candidate in rawCandidates {
            guard let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty else { continue }
            let lower = trimmed.lowercased()
            if isSafeExactNameToken(lower) {
                names.insert(lower)
            }
        }

        return MatchProfile(
            bundleIDLower: bundleIDLower,
            bundleIDAllowsPrefixMatch: allowsPrefixMatch,
            vendorSegmentLower: vendorLower,
            appGroupsLower: groups,
            sharedAppGroupsLower: sharedGroups,
            otherInstalledBundleIDsLower: otherBundleIDs,
            exactNamesLower: names
        )
    }

    static func isSafeExactNameToken(_ lower: String) -> Bool {
        guard lower.count >= 4 else { return false }
        if genericNameBlocklist.contains(lower) { return false }
        guard lower.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) }) else {
            return false
        }
        return true
    }

    static func normalizedBaseName(_ entryName: String) -> String {
        var name = entryName.lowercased()
        let suffixes = [
            ".lssharedfilelist.plist",
            ".savedstate",
            ".binarycookies",
            ".plist",
            ".log",
            ".db",
            ".sqlite"
        ]
        for suffix in suffixes where name.hasSuffix(suffix) {
            name = String(name.dropLast(suffix.count))
            break
        }
        return name
    }

    struct MatchOutcome: Equatable {
        let reason: String
        let isPotentiallyShared: Bool
    }

    /// Evaluates whether a directory entry name inside a Library folder belongs to the target app.
    static func match(
        entryName: String,
        profile: MatchProfile,
        isGroupContainer: Bool = false,
        allowExactNameMatch: Bool = true
    ) -> MatchOutcome? {
        let lower = entryName.lowercased()
        let base = normalizedBaseName(entryName)

        // 1. Explicit App Group identifiers
        for groupID in profile.appGroupsLower {
            if lower == groupID || base == groupID || lower.hasPrefix(groupID + ".") {
                let isShared = profile.sharedAppGroupsLower.contains(groupID)
                return MatchOutcome(
                    reason: isShared ? "共享 App Group（可能被其他应用使用）" : "App Group 匹配",
                    isPotentiallyShared: isShared
                )
            }
        }

        // 2. Bundle ID matching (highest confidence, guarded against sibling apps)
        if let bid = profile.bundleIDLower {
            if matchesBundleID(
                entryLower: lower,
                baseLower: base,
                bundleID: bid,
                allowPrefix: profile.bundleIDAllowsPrefixMatch,
                otherBundleIDs: profile.otherInstalledBundleIDsLower
            ) {
                return MatchOutcome(reason: "Bundle ID 匹配", isPotentiallyShared: false)
            }

            if isGroupContainer {
                if let stripped = stripTeamIDPrefix(lower),
                   matchesBundleID(
                       entryLower: stripped,
                       baseLower: normalizedBaseName(stripped),
                       bundleID: bid,
                       allowPrefix: profile.bundleIDAllowsPrefixMatch,
                       otherBundleIDs: profile.otherInstalledBundleIDsLower
                   ) {
                    return MatchOutcome(reason: "Group Container 匹配", isPotentiallyShared: false)
                }
                if lower.hasPrefix("group.") {
                    let rest = String(lower.dropFirst("group.".count))
                    if matchesBundleID(
                        entryLower: rest,
                        baseLower: normalizedBaseName(rest),
                        bundleID: bid,
                        allowPrefix: profile.bundleIDAllowsPrefixMatch,
                        otherBundleIDs: profile.otherInstalledBundleIDsLower
                    ) {
                        return MatchOutcome(reason: "Group Container 匹配", isPotentiallyShared: false)
                    }
                }
            }
        }

        // 3. Exact app name matching (guarded by length >= 4 and generic blocklist)
        if allowExactNameMatch {
            for token in profile.exactNamesLower {
                if base == token || lower == token {
                    return MatchOutcome(reason: "应用名精确匹配", isPotentiallyShared: false)
                }
            }
        }

        return nil
    }

    private static func matchesBundleID(
        entryLower: String,
        baseLower: String,
        bundleID: String,
        allowPrefix: Bool,
        otherBundleIDs: Set<String>
    ) -> Bool {
        if entryLower == bundleID || baseLower == bundleID {
            return true
        }
        guard allowPrefix else { return false }

        let hasBoundaryPrefix = entryLower.hasPrefix(bundleID + ".") ||
            entryLower.hasPrefix(bundleID + "-") ||
            entryLower.hasPrefix(bundleID + "_")
        guard hasBoundaryPrefix else { return false }

        // Guard against sibling apps whose bundle ID extends our bundle ID
        // (e.g. com.google.Chrome vs com.google.Chrome.canary, or com.company.app vs com.company.app-pro)
        for other in otherBundleIDs where other.count > bundleID.count {
            if entryLower == other ||
                baseLower == other ||
                entryLower.hasPrefix(other + ".") ||
                entryLower.hasPrefix(other + "-") ||
                entryLower.hasPrefix(other + "_") {
                return false
            }
        }
        return true
    }

    /// Strips an Apple 10-character alphanumeric Team ID prefix like "UBF8T346G9."
    static func stripTeamIDPrefix(_ lower: String) -> String? {
        guard lower.count > 11 else { return nil }
        let idx = lower.index(lower.startIndex, offsetBy: 10)
        guard lower[idx] == "." else { return nil }
        let prefix = lower[..<idx]
        let isAlnum = prefix.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) }
        guard isAlnum else { return nil }
        let restStart = lower.index(after: idx)
        var rest = String(lower[restStart...])
        if rest.hasPrefix("group.") {
            rest = String(rest.dropFirst("group.".count))
        }
        return rest
    }

    private static let protectedAbsolutePaths: Set<String> = [
        "/", "/system", "/applications", "/library", "/users", "/usr", "/bin", "/sbin", "/private",
        "/library/application support",
        "/library/caches",
        "/library/preferences",
        "/library/logs",
        "/library/launchagents",
        "/library/launchdaemons",
        "/library/privilegedhelpertools"
    ]

    private static let protectedHomeRelativePaths: Set<String> = [
        "",
        "/applications",
        "/library",
        "/documents",
        "/desktop",
        "/downloads",
        "/pictures",
        "/movies",
        "/music",
        "/library/keychains",
        "/library/mail",
        "/library/messages",
        "/library/safari",
        "/library/application support",
        "/library/application support/mobilesync",
        "/library/application support/clouddocs",
        "/library/application support/addressbook",
        "/library/application support/crashreporter",
        "/library/application support/callhistorydb",
        "/library/caches",
        "/library/logs",
        "/library/logs/diagnosticreports",
        "/library/preferences",
        "/library/preferences/byhost",
        "/library/containers",
        "/library/group containers",
        "/library/launchagents"
    ]

    struct ProtectedPathContext {
        let home: String
        let realHome: String?
        let selfStd: String?
        let selfReal: String?

        init(env: UninstallerEnvironment) {
            let stdHome = env.homeDirectory.standardizedFileURL.path.lowercased()
            let resolvedHome = env.homeDirectory.resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
            self.home = stdHome
            self.realHome = (resolvedHome != stdHome) ? resolvedHome : nil
            if let selfPath = env.selfBundlePath {
                let selfURL = URL(fileURLWithPath: selfPath)
                let stdSelf = selfURL.standardizedFileURL.path.lowercased()
                let resolvedSelf = selfURL.resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
                self.selfStd = stdSelf
                self.selfReal = (resolvedSelf != stdSelf) ? resolvedSelf : nil
            } else {
                self.selfStd = nil
                self.selfReal = nil
            }
        }
    }

    private static func isProtectedRelativeToHome(_ path: String, home: String) -> Bool {
        guard path.hasPrefix(home) else { return false }
        let suffix = String(path.dropFirst(home.count))
        return protectedHomeRelativePaths.contains(suffix)
    }

    private static func matchesProtectedPath(_ path: String, context: ProtectedPathContext) -> Bool {
        if protectedAbsolutePaths.contains(path) || path.hasPrefix("/system/") {
            return true
        }
        if isProtectedRelativeToHome(path, home: context.home) {
            return true
        }
        if let realHome = context.realHome, isProtectedRelativeToHome(path, home: realHome) {
            return true
        }
        if let selfStd = context.selfStd, path == selfStd {
            return true
        }
        if let selfReal = context.selfReal, path == selfReal {
            return true
        }
        return false
    }

    /// Case-insensitive + symlink-aware protected path check (using precomputed environment context).
    static func isProtectedPath(_ url: URL, context: ProtectedPathContext) -> Bool {
        let stdPath = url.standardizedFileURL.path.lowercased()
        if matchesProtectedPath(stdPath, context: context) {
            return true
        }
        let realPath = url.resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
        if realPath == stdPath {
            return false
        }
        return matchesProtectedPath(realPath, context: context)
    }

    /// Case-insensitive + symlink-aware protected path check.
    static func isProtectedPath(_ url: URL, env: UninstallerEnvironment) -> Bool {
        isProtectedPath(url, context: ProtectedPathContext(env: env))
    }

    /// Validates that a path (and its resolved parent directory) is strictly inside allowed admin prefixes.
    static func isSafeAdminRemovalPath(_ path: String) -> Bool {
        guard path.hasPrefix("/"),
              !path.contains(".."),
              !path.contains("\0"),
              !path.contains("\n"),
              !path.contains("\r") else {
            return false
        }
        let url = URL(fileURLWithPath: path)
        let standardized = url.standardizedFileURL.path
        guard standardized == path else { return false }

        let lower = path.lowercased()
        let matchesPrefix = allowedAdminPrefixesLower.contains { prefix in
            lower.hasPrefix(prefix) && lower.count > prefix.count && String(lower.dropFirst(prefix.count)) != "/"
        }
        guard matchesPrefix else { return false }

        // Resolve parent directory symlinks so root `rm -rf` can never follow a symlinked parent out of allowed prefixes.
        let parentURL = url.deletingLastPathComponent()
        let resolvedParent = parentURL.resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
        let resolvedParentWithSlash = resolvedParent.hasSuffix("/") ? resolvedParent : resolvedParent + "/"
        let parentSafe = allowedAdminPrefixesLower.contains { prefix in
            resolvedParentWithSlash.hasPrefix(prefix)
        }
        return parentSafe
    }

    static func isSafeAdminLaunchdPlistPath(_ path: String) -> Bool {
        guard isSafeAdminRemovalPath(path) else { return false }
        let lower = path.lowercased()
        return (lower.hasPrefix("/library/launchagents/") || lower.hasPrefix("/library/launchdaemons/")) &&
            lower.hasSuffix(".plist")
    }

    static func isSelfApp(_ app: InstalledAppInfo, env: UninstallerEnvironment) -> Bool {
        if let bid = app.bundleIdentifier, bid.lowercased() == env.selfBundleIdentifier.lowercased() {
            return true
        }
        if let selfPath = env.selfBundlePath {
            let selfReal = URL(fileURLWithPath: selfPath).resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
            let appReal = app.url.resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
            if appReal == selfReal {
                return true
            }
        }
        return false
    }

    /// Checks if a LaunchAgent/LaunchDaemon plist references an executable inside the app bundle.
    static func launchPlistReferencesApp(plistURL: URL, appBundlePath: String) -> Bool {
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            return false
        }
        let normalizedApp = (appBundlePath.hasSuffix("/") ? appBundlePath : appBundlePath + "/").lowercased()
        let exactApp = appBundlePath.lowercased()
        if let program = plist["Program"] as? String {
            let p = program.lowercased()
            if p == exactApp || p.hasPrefix(normalizedApp) {
                return true
            }
        }
        if let args = plist["ProgramArguments"] as? [String], let first = args.first {
            let p = first.lowercased()
            if p == exactApp || p.hasPrefix(normalizedApp) {
                return true
            }
        }
        return false
    }
}

// MARK: - App Inspector & Scanner

final class AppUninstallerScanner {
    let env: UninstallerEnvironment
    let fileManager: FileManager

    init(env: UninstallerEnvironment = .live(), fileManager: FileManager = .default) {
        self.env = env
        self.fileManager = fileManager
    }

    /// Lists installed non-symlink `.app` bundles under `/Applications` and `~/Applications` (plus 1-level subfolders).
    func listInstalledApps() -> [InstalledAppInfo] {
        var seenPaths = Set<String>()
        var results: [InstalledAppInfo] = []

        func consider(_ candidate: URL) {
            let std = candidate.standardizedFileURL
            guard std.pathExtension.lowercased() == "app" else { return }
            let vals = try? std.resourceValues(forKeys: [.isSymbolicLinkKey])
            if vals?.isSymbolicLink == true { return }
            let key = std.path.lowercased()
            guard seenPaths.insert(key).inserted else { return }
            if let info = inspectApp(at: std) {
                results.append(info)
            }
        }

        for root in env.applicationDirectories {
            guard let entries = try? fileManager.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for entry in entries {
                let std = entry.standardizedFileURL
                if std.pathExtension.lowercased() == "app" {
                    consider(std)
                } else {
                    let values = try? std.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    if values?.isDirectory == true && values?.isSymbolicLink != true {
                        if let subEntries = try? fileManager.contentsOfDirectory(
                            at: std,
                            includingPropertiesForKeys: [.isSymbolicLinkKey],
                            options: [.skipsHiddenFiles]
                        ) {
                            for sub in subEntries where sub.pathExtension.lowercased() == "app" {
                                consider(sub)
                            }
                        }
                    }
                }
            }
        }

        return results
            .filter { app in
                !app.isSystemProtected && !AppRemnantMatcher.isSelfApp(app, env: env)
            }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    func isSymlinkBundle(at url: URL) -> Bool {
        (try? url.standardizedFileURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) ?? false
    }

    /// Reads Info.plist metadata for a given `.app` bundle URL.
    func inspectApp(at url: URL) -> InstalledAppInfo? {
        let std = url.standardizedFileURL
        guard std.pathExtension.lowercased() == "app" else { return nil }
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: std.path, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }

        let infoPlistURL = std.appendingPathComponent("Contents/Info.plist")
        let plist = (try? Data(contentsOf: infoPlistURL))
            .flatMap { try? PropertyListSerialization.propertyList(from: $0, options: [], format: nil) as? [String: Any] } ?? [:]

        let fallbackName = std.deletingPathExtension().lastPathComponent
        let bundleName = (plist["CFBundleName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = (plist["CFBundleDisplayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedDisplay = (displayName?.isEmpty == false ? displayName! : (bundleName?.isEmpty == false ? bundleName! : fallbackName))
        let resolvedBundleName = (bundleName?.isEmpty == false ? bundleName! : fallbackName)
        let executable = (plist["CFBundleExecutable"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let bundleID = (plist["CFBundleIdentifier"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let shortVersion = (plist["CFBundleShortVersionString"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let buildVersion = (plist["CFBundleVersion"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let version = (shortVersion?.isEmpty == false ? shortVersion : buildVersion)

        var groups: [String] = []
        if let singleGroup = plist["NSApplicationGroupIdentifier"] as? String, !singleGroup.isEmpty {
            groups.append(singleGroup)
        }
        if let multiGroups = plist["com.apple.security.application-groups"] as? [String] {
            groups.append(contentsOf: multiGroups.filter { !$0.isEmpty })
        }

        let realPathLower = std.resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
        let stdPathLower = std.path.lowercased()
        let isAppleBundleID = bundleID?.lowercased().hasPrefix("com.apple.") == true
        let isSystemProtected = stdPathLower.hasPrefix("/system/") ||
            realPathLower.hasPrefix("/system/") ||
            isAppleBundleID

        return InstalledAppInfo(
            url: std,
            displayName: resolvedDisplay,
            bundleName: resolvedBundleName,
            executableName: executable?.isEmpty == false ? executable : nil,
            bundleIdentifier: bundleID?.isEmpty == false ? bundleID : nil,
            version: version,
            appGroupIdentifiers: Array(Set(groups)).sorted(),
            isSystemProtected: isSystemProtected
        )
    }

    /// Scans the app bundle and all user/system Library locations for remnants.
    func scan(
        app: InstalledAppInfo,
        otherInstalledApps: [InstalledAppInfo]? = nil,
        systemActions: UninstallerSystemActions = LiveUninstallerSystemActions(),
        isCancelled: () -> Bool = { false }
    ) -> UninstallerScanResult {
        let peers = otherInstalledApps ?? listInstalledApps()
        let profile = AppRemnantMatcher.buildProfile(for: app, otherInstalledApps: peers)
        let protectedContext = AppRemnantMatcher.ProtectedPathContext(env: env)
        var found: [UninstallerItem] = []
        var seenPaths = Set<String>()
        var skippedProtected: [String] = []

        func addItem(
            url: URL,
            category: UninstallerItemCategory,
            requiresAdmin: Bool,
            reason: String,
            forceUnchecked: Bool = false
        ) {
            let std = url.standardizedFileURL
            guard !AppRemnantMatcher.isProtectedPath(std, context: protectedContext) else { return }
            guard seenPaths.insert(std.path.lowercased()).inserted else { return }
            let isSym = isSymbolicLink(std)
            let size = isSym ? 0 : calculateSizeBytes(at: std, isCancelled: isCancelled)
            let defaultSelected = !requiresAdmin && !forceUnchecked
            found.append(UninstallerItem(
                id: std.path,
                url: std,
                category: category,
                sizeBytes: size,
                requiresAdmin: requiresAdmin,
                matchReason: reason,
                defaultSelected: defaultSelected,
                isSymlink: isSym
            ))
        }

        // 1. App bundle itself
        if fileManager.fileExists(atPath: app.url.path) {
            let parentWritable = fileManager.isWritableFile(atPath: app.url.deletingLastPathComponent().path)
            let appWritable = fileManager.isWritableFile(atPath: app.url.path)
            let homePrefix = env.homeDirectory.standardizedFileURL.path.lowercased() + "/"
            let needsAdminForApp = !(parentWritable && appWritable) && !app.url.path.lowercased().hasPrefix(homePrefix)
            addItem(
                url: app.url,
                category: .appBundle,
                requiresAdmin: needsAdminForApp,
                reason: "应用本体"
            )
        }

        if isCancelled() {
            return UninstallerScanResult(app: app, items: found, skippedProtectedDirs: skippedProtected, isCurrentlyRunning: false, runningPIDs: [])
        }

        let userLib = env.homeDirectory.appendingPathComponent("Library", isDirectory: true)
        let sysLib = env.systemLibraryDirectory

        struct ScanLocation {
            let directory: URL
            let category: UninstallerItemCategory
            let requiresAdmin: Bool
            let isGroupContainer: Bool
            let allowExactName: Bool
            let checkVendorSubdir: Bool
            let inspectLaunchPlist: Bool
        }

        let locations: [ScanLocation] = [
            ScanLocation(directory: userLib.appendingPathComponent("Application Support"), category: .appData, requiresAdmin: false, isGroupContainer: false, allowExactName: true, checkVendorSubdir: true, inspectLaunchPlist: false),
            ScanLocation(directory: userLib.appendingPathComponent("Preferences"), category: .appData, requiresAdmin: false, isGroupContainer: false, allowExactName: true, checkVendorSubdir: false, inspectLaunchPlist: false),
            ScanLocation(directory: userLib.appendingPathComponent("Preferences/ByHost"), category: .appData, requiresAdmin: false, isGroupContainer: false, allowExactName: false, checkVendorSubdir: false, inspectLaunchPlist: false),
            ScanLocation(directory: userLib.appendingPathComponent("Containers"), category: .appData, requiresAdmin: false, isGroupContainer: false, allowExactName: false, checkVendorSubdir: false, inspectLaunchPlist: false),
            ScanLocation(directory: userLib.appendingPathComponent("Group Containers"), category: .appData, requiresAdmin: false, isGroupContainer: true, allowExactName: false, checkVendorSubdir: false, inspectLaunchPlist: false),
            ScanLocation(directory: userLib.appendingPathComponent("Application Scripts"), category: .appData, requiresAdmin: false, isGroupContainer: false, allowExactName: false, checkVendorSubdir: false, inspectLaunchPlist: false),
            ScanLocation(directory: userLib.appendingPathComponent("Saved Application State"), category: .appData, requiresAdmin: false, isGroupContainer: false, allowExactName: false, checkVendorSubdir: false, inspectLaunchPlist: false),

            ScanLocation(directory: userLib.appendingPathComponent("Caches"), category: .cachesAndLogs, requiresAdmin: false, isGroupContainer: false, allowExactName: true, checkVendorSubdir: true, inspectLaunchPlist: false),
            ScanLocation(directory: userLib.appendingPathComponent("Logs"), category: .cachesAndLogs, requiresAdmin: false, isGroupContainer: false, allowExactName: true, checkVendorSubdir: true, inspectLaunchPlist: false),
            ScanLocation(directory: userLib.appendingPathComponent("HTTPStorages"), category: .cachesAndLogs, requiresAdmin: false, isGroupContainer: false, allowExactName: true, checkVendorSubdir: false, inspectLaunchPlist: false),
            ScanLocation(directory: userLib.appendingPathComponent("WebKit"), category: .cachesAndLogs, requiresAdmin: false, isGroupContainer: false, allowExactName: true, checkVendorSubdir: false, inspectLaunchPlist: false),
            ScanLocation(directory: userLib.appendingPathComponent("Cookies"), category: .cachesAndLogs, requiresAdmin: false, isGroupContainer: false, allowExactName: false, checkVendorSubdir: false, inspectLaunchPlist: false),

            ScanLocation(directory: userLib.appendingPathComponent("LaunchAgents"), category: .launchItems, requiresAdmin: false, isGroupContainer: false, allowExactName: false, checkVendorSubdir: false, inspectLaunchPlist: true),

            ScanLocation(directory: sysLib.appendingPathComponent("LaunchAgents"), category: .launchItems, requiresAdmin: true, isGroupContainer: false, allowExactName: false, checkVendorSubdir: false, inspectLaunchPlist: true),
            ScanLocation(directory: sysLib.appendingPathComponent("LaunchDaemons"), category: .launchItems, requiresAdmin: true, isGroupContainer: false, allowExactName: false, checkVendorSubdir: false, inspectLaunchPlist: true),
            ScanLocation(directory: sysLib.appendingPathComponent("PrivilegedHelperTools"), category: .launchItems, requiresAdmin: true, isGroupContainer: false, allowExactName: false, checkVendorSubdir: false, inspectLaunchPlist: false),

            ScanLocation(directory: sysLib.appendingPathComponent("Application Support"), category: .systemFiles, requiresAdmin: true, isGroupContainer: false, allowExactName: true, checkVendorSubdir: true, inspectLaunchPlist: false),
            ScanLocation(directory: sysLib.appendingPathComponent("Caches"), category: .systemFiles, requiresAdmin: true, isGroupContainer: false, allowExactName: true, checkVendorSubdir: true, inspectLaunchPlist: false),
            ScanLocation(directory: sysLib.appendingPathComponent("Preferences"), category: .systemFiles, requiresAdmin: true, isGroupContainer: false, allowExactName: false, checkVendorSubdir: false, inspectLaunchPlist: false),
            ScanLocation(directory: sysLib.appendingPathComponent("Logs"), category: .systemFiles, requiresAdmin: true, isGroupContainer: false, allowExactName: true, checkVendorSubdir: true, inspectLaunchPlist: false)
        ]

        for loc in locations {
            if isCancelled() { break }
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: loc.directory.path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }

            let entries: [URL]
            do {
                entries = try fileManager.contentsOfDirectory(
                    at: loc.directory,
                    includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                    options: []
                )
            } catch let err as NSError {
                if (err.domain == NSCocoaErrorDomain && err.code == NSFileReadNoPermissionError) ||
                    (err.domain == NSPOSIXErrorDomain && (err.code == Int(EPERM) || err.code == Int(EACCES))) {
                    skippedProtected.append(displayPath(loc.directory.path))
                }
                continue
            }

            for entry in entries {
                if isCancelled() { break }
                let entryName = entry.lastPathComponent
                if entryName == ".DS_Store" { continue }

                if let outcome = AppRemnantMatcher.match(
                    entryName: entryName,
                    profile: profile,
                    isGroupContainer: loc.isGroupContainer,
                    allowExactNameMatch: loc.allowExactName
                ) {
                    addItem(
                        url: entry,
                        category: loc.category,
                        requiresAdmin: loc.requiresAdmin,
                        reason: outcome.reason,
                        forceUnchecked: outcome.isPotentiallyShared
                    )
                    continue
                }

                if loc.inspectLaunchPlist && entry.pathExtension.lowercased() == "plist" {
                    if AppRemnantMatcher.launchPlistReferencesApp(plistURL: entry, appBundlePath: app.url.path) {
                        addItem(url: entry, category: loc.category, requiresAdmin: loc.requiresAdmin, reason: "启动项指向该应用")
                        continue
                    }
                }

                if loc.checkVendorSubdir,
                   let vendor = profile.vendorSegmentLower,
                   entryName.lowercased() == vendor {
                    let vals = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    if vals?.isDirectory == true && vals?.isSymbolicLink != true,
                       let subEntries = try? fileManager.contentsOfDirectory(at: entry, includingPropertiesForKeys: nil, options: []) {
                        for sub in subEntries {
                            let subName = sub.lastPathComponent
                            if let subOutcome = AppRemnantMatcher.match(
                                entryName: subName,
                                profile: profile,
                                isGroupContainer: false,
                                allowExactNameMatch: true
                            ) {
                                addItem(
                                    url: sub,
                                    category: loc.category,
                                    requiresAdmin: loc.requiresAdmin,
                                    reason: "\(subOutcome.reason)（厂商目录内）",
                                    forceUnchecked: subOutcome.isPotentiallyShared
                                )
                            }
                        }
                    }
                }
            }
        }

        let sortedItems = found.sorted { lhs, rhs in
            if lhs.category != rhs.category {
                return lhs.category < rhs.category
            }
            if lhs.sizeBytes != rhs.sizeBytes {
                return lhs.sizeBytes > rhs.sizeBytes
            }
            return lhs.url.path.localizedCaseInsensitiveCompare(rhs.url.path) == .orderedAscending
        }

        let pids = systemActions.runningPIDs(for: app)
        return UninstallerScanResult(
            app: app,
            items: sortedItems,
            skippedProtectedDirs: Array(Set(skippedProtected)).sorted(),
            isCurrentlyRunning: !pids.isEmpty,
            runningPIDs: pids
        )
    }

    func displayPath(_ path: String) -> String {
        let home = env.homeDirectory.standardizedFileURL.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + String(path.dropFirst(home.count))
        }
        return path
    }

    private func isSymbolicLink(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) ?? false
    }

    func calculateSizeBytes(at url: URL, isCancelled: () -> Bool = { false }) -> UInt64 {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return 0 }
        if values.isSymbolicLink == true { return 0 }
        if values.isRegularFile == true {
            return UInt64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? values.fileSize ?? 0)
        }
        guard values.isDirectory == true else { return 0 }

        var total: UInt64 = 0
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: Array(keys),
            options: [],
            errorHandler: { _, _ in true }
        ) else {
            return 0
        }

        var count = 0
        for case let fileURL as URL in enumerator {
            count += 1
            if count % 256 == 0 && isCancelled() {
                return total
            }
            guard let rv = try? fileURL.resourceValues(forKeys: keys) else { continue }
            if rv.isSymbolicLink == true {
                enumerator.skipDescendants()
                continue
            }
            if rv.isRegularFile == true {
                total &+= UInt64(rv.totalFileAllocatedSize ?? rv.fileAllocatedSize ?? rv.fileSize ?? 0)
            }
        }
        return total
    }
}

// MARK: - Executor

final class AppUninstallerExecutor {
    let env: UninstallerEnvironment
    let systemActions: UninstallerSystemActions

    init(
        env: UninstallerEnvironment = .live(),
        systemActions: UninstallerSystemActions = LiveUninstallerSystemActions()
    ) {
        self.env = env
        self.systemActions = systemActions
    }

    func execute(
        app: InstalledAppInfo,
        selectedItems: [UninstallerItem]
    ) throws -> UninstallerExecutionReport {
        if app.isSystemProtected {
            throw UninstallerError.protectedSystemApp(app.displayName)
        }
        if AppRemnantMatcher.isSelfApp(app, env: env) {
            throw UninstallerError.selfUninstallForbidden
        }
        if (try? app.url.standardizedFileURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            throw UninstallerError.symlinkAppUnsupported(app.displayName)
        }

        let protectedContext = AppRemnantMatcher.ProtectedPathContext(env: env)
        let safeItems = selectedItems.filter { !AppRemnantMatcher.isProtectedPath($0.url, context: protectedContext) }
        let userItems = safeItems.filter { !$0.requiresAdmin }
        let adminItems = safeItems.filter { $0.requiresAdmin }

        // Pre-validate all admin paths before touching anything on disk
        let adminPaths = adminItems.map { $0.url.path }
        let adminLaunchdPlists = adminItems
            .filter { $0.category == .launchItems && $0.url.pathExtension.lowercased() == "plist" }
            .map { $0.url.path }
        for path in adminPaths {
            guard AppRemnantMatcher.isSafeAdminRemovalPath(path) else {
                throw UninstallerError.invalidAdminPath(path)
            }
        }
        for plist in adminLaunchdPlists {
            guard AppRemnantMatcher.isSafeAdminLaunchdPlistPath(plist) else {
                throw UninstallerError.invalidAdminPath(plist)
            }
        }

        var trashedPaths: [String] = []
        var adminRemovedPaths: [String] = []
        var unloadedLaunchAgents: [String] = []
        var failedItems: [(path: String, reason: String)] = []
        var freedBytes: UInt64 = 0

        // 1. Quit running app cleanly for ALL selected items (including admin-only / root-owned .app)
        //    BEFORE calling irreversible removeAdminItems, so a running app that refuses to quit throws
        //    .appStillRunning before any system files are deleted.
        //    (If the app is not running, runningPIDs is empty and zero side effects occur before the admin prompt.)
        if !safeItems.isEmpty {
            let running = systemActions.runningPIDs(for: app)
            if !running.isEmpty {
                let terminated = systemActions.terminateRunningApp(app, timeout: 3.0)
                if !terminated {
                    throw UninstallerError.appStillRunning(app.displayName)
                }
            }
        }

        // 2. Run admin-authorized items BEFORE mutating user items so canceling the password prompt
        //    leaves zero user files trashed and zero user LaunchAgents unloaded.
        if !adminItems.isEmpty {
            let adminResult = try systemActions.removeAdminItems(paths: adminPaths, launchdPlists: adminLaunchdPlists)
            let removedSet = Set(adminResult.removedPaths)
            adminRemovedPaths.append(contentsOf: adminResult.removedPaths)
            failedItems.append(contentsOf: adminResult.failedItems)
            for item in adminItems where removedSet.contains(item.url.path) {
                freedBytes &+= item.sizeBytes
            }
        }

        // 3. Unload user-level LaunchAgents before trashing them
        for item in userItems where item.category == .launchItems && item.url.pathExtension.lowercased() == "plist" {
            if systemActions.bootoutUserLaunchAgent(plistPath: item.url.path) {
                unloadedLaunchAgents.append(item.url.path)
            }
        }

        // 4. Move user-level items to Trash (never silently escalate failed trashItem to admin rm -rf)
        for item in userItems {
            do {
                try systemActions.trashItem(at: item.url)
                trashedPaths.append(item.url.path)
                freedBytes &+= item.sizeBytes
            } catch {
                failedItems.append((item.url.path, error.localizedDescription))
            }
        }

        return UninstallerExecutionReport(
            trashedPaths: trashedPaths,
            adminRemovedPaths: adminRemovedPaths,
            unloadedLaunchAgents: unloadedLaunchAgents,
            failedItems: failedItems,
            freedBytes: freedBytes
        )
    }
}

// MARK: - Live macOS System Actions

final class LiveUninstallerSystemActions: UninstallerSystemActions {
    private func onMainSync<T>(_ work: () -> T) -> T {
        if Thread.isMainThread {
            return work()
        }
        return DispatchQueue.main.sync(execute: work)
    }

    func runningPIDs(for app: InstalledAppInfo) -> [pid_t] {
        onMainSync {
            var pids = Set<pid_t>()
            if let bid = app.bundleIdentifier, !bid.isEmpty {
                for running in NSRunningApplication.runningApplications(withBundleIdentifier: bid) {
                    if !running.isTerminated {
                        pids.insert(running.processIdentifier)
                    }
                }
            }
            let targetPath = app.url.resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
            for running in NSWorkspace.shared.runningApplications {
                if !running.isTerminated,
                   let bPath = running.bundleURL?.resolvingSymlinksInPath().standardizedFileURL.path.lowercased(),
                   bPath == targetPath {
                    pids.insert(running.processIdentifier)
                }
            }
            return Array(pids).sorted()
        }
    }

    func terminateRunningApp(_ app: InstalledAppInfo, timeout: TimeInterval) -> Bool {
        let pids: [pid_t] = onMainSync {
            let current = Set(self.runningPIDs(for: app))
            guard !current.isEmpty else { return [] }
            for running in NSWorkspace.shared.runningApplications where current.contains(running.processIdentifier) {
                _ = running.terminate()
            }
            return Array(current)
        }
        guard !pids.isEmpty else { return true }

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let anyAlive = pids.contains { pid in
                kill(pid, 0) == 0 || errno == EPERM
            }
            if !anyAlive {
                return true
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return !pids.contains { pid in
            kill(pid, 0) == 0 || errno == EPERM
        }
    }

    @discardableResult
    func bootoutUserLaunchAgent(plistPath: String) -> Bool {
        let uid = getuid()
        let result = SafeProcessRunner.run(
            "/bin/launchctl",
            arguments: ["bootout", "gui/\(uid)", plistPath],
            timeout: 10.0
        )
        return result.exitCode == 0
    }

    func trashItem(at url: URL) throws {
        var resulting: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &resulting)
    }

    func removeAdminItems(paths: [String], launchdPlists: [String]) throws -> AdminRemovalResult {
        guard !paths.isEmpty else {
            return AdminRemovalResult(removedPaths: [], failedItems: [])
        }
        for p in paths {
            guard AppRemnantMatcher.isSafeAdminRemovalPath(p) else {
                throw UninstallerError.invalidAdminPath(p)
            }
        }
        for plist in launchdPlists {
            guard AppRemnantMatcher.isSafeAdminLaunchdPlistPath(plist) else {
                throw UninstallerError.invalidAdminPath(plist)
            }
        }

        var commands: [String] = []
        let uid = getuid()
        for plist in launchdPlists {
            let escaped = shellSingleQuote(plist)
            if plist.lowercased().hasPrefix("/library/launchagents/") {
                commands.append("/bin/launchctl bootout gui/\(uid) \(escaped) >/dev/null 2>&1 || true")
            }
            commands.append("/bin/launchctl bootout system \(escaped) >/dev/null 2>&1 || true")
        }

        // Remove each path independently without && short-circuiting so we can report exact per-item outcomes.
        for (idx, path) in paths.enumerated() {
            let escaped = shellSingleQuote(path)
            commands.append("if /bin/rm -rf -- \(escaped) 2>/dev/null; then echo \"OK:\(idx)\"; else echo \"FAIL:\(idx)\"; fi")
        }

        let shellCmd = commands.joined(separator: "; ")
        let result = SafeProcessRunner.runAdminShellScript(shellCmd, timeout: 180.0)

        if result.timedOut {
            throw UninstallerError.adminExecutionFailed("管理员授权或清理超时")
        }
        if result.exitCode != 0 {
            if SafeProcessRunner.isUserCancelled(result) {
                throw UninstallerError.adminCancelled
            }
            let errText = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw UninstallerError.adminExecutionFailed(errText.isEmpty ? "exit \(result.exitCode)" : errText)
        }

        var removed: [String] = []
        var failed: [(path: String, reason: String)] = []
        let lines = result.stdout.components(separatedBy: .newlines)
        var okIndices = Set<Int>()
        for line in lines {
            if line.hasPrefix("OK:"), let idx = Int(line.dropFirst(3)) {
                okIndices.insert(idx)
            }
        }
        for (idx, path) in paths.enumerated() {
            if okIndices.contains(idx) {
                removed.append(path)
            } else {
                failed.append((path, "管理员权限删除失败"))
            }
        }
        return AdminRemovalResult(removedPaths: removed, failedItems: failed)
    }

    private func shellSingleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
