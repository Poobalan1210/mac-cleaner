import Foundation

/// The folders searched for leftovers. Only direct children of these can ever be removed.
public struct SearchLocation {
    public let url: URL
    public let isBackground: Bool

    public static func all(_ env: CleanerEnvironment) -> [SearchLocation] {
        let user = ["Application Support", "Caches", "Preferences", "Preferences/ByHost", "Logs",
                    "Logs/DiagnosticReports", "Saved Application State", "HTTPStorages", "WebKit", "Cookies",
                    "Containers", "Group Containers", "Application Scripts", "LaunchAgents",
                    "Internet Plug-Ins", "PreferencePanes", "Services"]
        let system = ["Application Support", "Caches", "Preferences", "Logs", "LaunchAgents", "LaunchDaemons",
                      "PrivilegedHelperTools", "Internet Plug-Ins", "PreferencePanes"]
        let background: Set = ["LaunchAgents", "LaunchDaemons", "PrivilegedHelperTools"]
        return user.map { .init(url: env.userLibrary.appending(path: $0), isBackground: background.contains($0)) }
            + system.map { .init(url: env.systemLibrary.appending(path: $0), isBackground: background.contains($0)) }
    }
}

enum Match {
    /// File name without the endings macOS adds to app IDs.
    static func stem(_ name: String) -> String {
        var s = name
        for ending in [".lockfile", ".plist", ".savedState", ".binarycookies", ".prefPane", ".plugin", ".workflow"]
        where s.lowercased().hasSuffix(ending.lowercased()) {
            s = String(s.dropLast(ending.count))
        }
        return s
    }

    /// Group folders are named "group.<id>" or "<TEAMID>.<id>".
    static func withoutGroupPrefix(_ s: String) -> String? {
        if s.lowercased().hasPrefix("group.") { return String(s.dropFirst(6)) }
        if let r = s.range(of: "^[A-Z0-9]{10}\\.", options: .regularExpression) { return String(s[r.upperBound...]) }
        return nil
    }

    static func normalize(_ s: String) -> String {
        String(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    static func covers(_ id: String, _ stem: String) -> Bool {
        let id = id.lowercased(), stem = stem.lowercased()
        return stem == id || stem.hasPrefix(id + ".")
    }

    /// The most specific ID wins, so com.x.app.beta isn't claimed by com.x.app.
    static func owner<S: Sequence>(of stem: String, among ids: S) -> String? where S.Element == String {
        ids.filter { covers($0, stem) }.max { $0.count < $1.count }
    }

    static func looksLikeBundleID(_ s: String) -> Bool {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        let roots: Set = ["com", "org", "net", "io", "dev", "app", "co", "me", "ai", "ch", "de", "fr", "uk", "us",
                          "eu", "in", "jp", "cn", "ru", "nl", "se", "it", "edu", "tv", "xyz", "sh", "so", "im", "info"]
        return parts.count >= 3 && roots.contains(parts[0].lowercased()) && parts.allSatisfy { !$0.isEmpty }
    }

    static func vendor(_ id: String?) -> String? {
        guard let parts = id?.split(separator: "."), parts.count >= 3 else { return nil }
        let v = normalize(String(parts[1]))
        return ["apple", "github", "electron", "google"].contains(v) || v.count < 3 ? nil : v
    }

    /// macOS data that must never match a third-party app by name.
    static let systemNames: Set<String> = [
        "apple", "safari", "mail", "messages", "photos", "music", "tv", "news", "notes", "contacts", "calendars",
        "addressbook", "dock", "finder", "icloud", "clouddocs", "knowledge", "callhistorydb", "callhistorytransactions",
        "crashreporter", "diagnosticreports", "syncservices", "fileprovider", "mobilesync", "keychains", "accounts",
        "caches", "logs", "preferences", "byhost", "globalpreferences", "loginwindow", "systempreferences",
    ]
    static let protectedDotFolders: Set<String> = [
        "ssh", "gnupg", "aws", "kube", "config", "local", "cache", "trash", "zsh", "bash", "git", "gitconfig",
        "npm", "cups", "oracle", "password-store",
    ]
}

public enum LeftoverFinder {
    public static func find(for app: InstalledApp, installed: [InstalledApp], env: CleanerEnvironment) -> [Leftover] {
        let others = installed.filter { $0.url != app.url }
        let ids = installed.compactMap(\.bundleID) + (app.bundleID.map { [$0] } ?? [])
        let hasTwin = app.bundleID != nil && others.contains { $0.bundleID?.lowercased() == app.bundleID?.lowercased() }
        let ownNames = Set(app.names.map(Match.normalize))
        let allNames = ownNames.union(others.flatMap(\.names).map(Match.normalize))
        let vendor = Match.vendor(app.bundleID)
        let vendorShared = others.contains { Match.vendor($0.bundleID) == vendor }

        func classify(_ url: URL, background: Bool) -> (Confidence, String)? {
            let stem = Match.stem(url.lastPathComponent)
            if background, let r = launchPlistMatch(url, app: app) { return (.confident, r) }

            if let owner = Match.owner(of: stem, among: ids) {
                guard owner.lowercased() == app.bundleID?.lowercased() else { return nil }
                if stem.lowercased() == owner.lowercased() { return (.confident, "Exact app ID") }
                // A two-part ID such as "notion.id" is too broad to trust as a prefix.
                return owner.split(separator: ".").count >= 3
                    ? (.confident, "Starts with the app ID") : (.possible, "Starts with a short app ID")
            }
            let ungrouped = Match.withoutGroupPrefix(stem)
            if let rest = ungrouped, let owner = Match.owner(of: rest, among: ids) {
                return owner.lowercased() == app.bundleID?.lowercased()
                    ? (.possible, "Group folder, may be shared with other apps") : nil
            }
            if Match.looksLikeBundleID(stem) { return nil }

            let name = Match.normalize(ungrouped ?? stem)
            guard name.count >= 3, !Match.systemNames.contains(name) else { return nil }
            if allNames.contains(name) { return ownNames.contains(name) ? (.possible, "Same name as the app") : nil }
            // Again the longest name wins, so "Kiro CLI" data isn't offered for "Kiro".
            if let best = allNames.filter({ $0.count >= 5 && name.hasPrefix($0) }).max(by: { $0.count < $1.count }) {
                return ownNames.contains(best) ? (.possible, "Name starts with the app name") : nil
            }
            if name == vendor, !vendorShared { return (.possible, "Developer's folder") }
            return nil
        }

        var found: [Leftover] = []
        for location in SearchLocation.all(env) {
            for url in Disk.children(of: location.url) {
                guard var (confidence, reason) = classify(url, background: location.isBackground) else { continue }
                if hasTwin { confidence = .possible; reason = "Also used by another copy of this app" }
                found.append(Leftover(url: url, confidence: confidence, reason: reason, isBackground: location.isBackground))
            }
        }
        for url in dotFolders(env) {
            let raw = url.lastPathComponent.lowercased().drop { $0 == "." }
            guard !Match.protectedDotFolders.contains(String(raw)), ownNames.contains(Match.normalize(String(raw))),
                  Match.normalize(String(raw)).count >= 3 else { continue }
            found.append(Leftover(url: url, confidence: .possible, reason: "Settings folder with the same name", isBackground: false))
        }
        return found.sorted { ($0.confidence, $0.url.path) < ($1.confidence, $1.url.path) }
    }

    static func dotFolders(_ env: CleanerEnvironment) -> [URL] {
        Disk.children(of: env.home).filter { $0.lastPathComponent.hasPrefix(".") }
            + Disk.children(of: env.home.appending(path: ".config"))
    }

    static func launchProgram(_ plist: URL) -> String? {
        guard plist.pathExtension == "plist", let d = NSDictionary(contentsOf: plist) else { return nil }
        return d["Program"] as? String ?? (d["ProgramArguments"] as? [String])?.first
    }

    private static func launchPlistMatch(_ url: URL, app: InstalledApp) -> String? {
        if let program = launchProgram(url), program.hasPrefix(app.url.path + "/") { return "Runs a program inside this app" }
        guard url.pathExtension == "plist", let id = app.bundleID, let d = NSDictionary(contentsOf: url) else { return nil }
        let linked = d["AssociatedBundleIdentifiers"]
        let list = linked as? [String] ?? (linked as? String).map { [$0] } ?? []
        return list.count == 1 && list[0] == id ? "Background item registered to this app" : nil
    }
}

public enum OrphanScanner {
    /// Finds files whose app is no longer installed. `knownIDs` are IDs of apps outside the usual folders.
    public static func scan(installed: [InstalledApp], knownIDs: Set<String>, env: CleanerEnvironment) -> [OrphanGroup] {
        var ids = knownIDs.union(installed.compactMap(\.bundleID))
        for app in installed { ids.formUnion(nestedIDs(in: app.url)) }
        // com.vendor.product covers com.vendor.product.anything.
        let vendors = Set(ids.compactMap(vendorPrefix))
        var groups: [String: [Leftover]] = [:]

        for location in SearchLocation.all(env) {
            for url in Disk.children(of: location.url) {
                let full = Match.stem(url.lastPathComponent)
                let stem = Match.withoutGroupPrefix(full) ?? full
                if stem.lowercased().hasPrefix("com.apple.") || stem.lowercased().hasPrefix("org.cups.") || full.lowercased().contains(".com.apple.") { continue }

                if location.isBackground, let program = LeftoverFinder.launchProgram(url), program.hasPrefix("/") {
                    if !Disk.exists(URL(filePath: program)) {
                        groups[stem, default: []].append(Leftover(url: url, confidence: .possible,
                            reason: "Starts a program that no longer exists", isBackground: true))
                    }
                    continue // Its program is still there, so it's in use.
                }
                guard Match.looksLikeBundleID(stem), Match.owner(of: stem, among: ids) == nil else { continue }
                // Installed com.x.app.helper means com.x.app data is in use too.
                guard !ids.contains(where: { Match.covers(stem, $0) }) else { continue }
                let key = stem.split(separator: ".").prefix(3).joined(separator: ".").lowercased()
                groups[key, default: []].append(Leftover(url: url, confidence: .possible,
                    reason: "No installed app has this ID", isBackground: location.isBackground))
            }
        }
        return groups.map { owner, items in
            let related = vendorPrefix(owner).map(vendors.contains) ?? false
            return OrphanGroup(owner: owner, items: items,
                               note: related ? "You still have another app from this developer, which may use these files." : nil)
        }.sorted { $0.owner < $1.owner }
    }

    private static func vendorPrefix(_ id: String) -> String? {
        let p = id.lowercased().split(separator: ".")
        return p.count >= 3 ? p.prefix(2).joined(separator: ".") : nil
    }

    /// IDs of helpers and extensions packed inside an app.
    static func nestedIDs(in app: URL) -> Set<String> {
        var ids: Set<String> = []
        for folder in ["PlugIns", "Extensions", "XPCServices", "Library/LoginItems", "Library/SystemExtensions",
                       "Library/LaunchServices", "Helpers", "Frameworks", "MacOS", "Resources"] {
            for item in Disk.children(of: app.appending(path: "Contents/\(folder)")) {
                if ["app", "appex", "xpc", "systemextension"].contains(item.pathExtension) {
                    if let id = AppScanner.infoPlist(item)["CFBundleIdentifier"] as? String { ids.insert(id) }
                } else if folder == "Library/LaunchServices" {
                    ids.insert(item.lastPathComponent)
                }
            }
        }
        return ids
    }

    /// IDs of every app Spotlight knows about, wherever it is.
    public static func spotlightIDs(_ env: CleanerEnvironment) -> Set<String> {
        let out = env.run("/usr/bin/mdfind", ["kMDItemContentType == 'com.apple.application-bundle'"])
        let trash = env.home.appending(path: ".Trash").path
        return Set(out.text.split(separator: "\n").map(String.init).filter { !$0.hasPrefix(trash) }.compactMap {
            AppScanner.infoPlist(URL(filePath: $0))["CFBundleIdentifier"] as? String
        })
    }
}
