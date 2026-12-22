import Foundation

public struct JunkGroup: Identifiable {
    public var id: String { title }
    public let title: String
    public let help: String
    /// Items marked `.possible` need a closer look and are skipped by Select All.
    public let items: [Leftover]
    public init(title: String, help: String, items: [Leftover]) { self.title = title; self.help = help; self.items = items }
}

public enum JunkScanner {
    /// Rebuilt or downloaded again when needed. Paths are inside the home folder.
    static let developerFolders: [(path: String, what: String, careful: Bool)] = [
        ("Library/Developer/Xcode/DerivedData", "Xcode build files", false),
        ("Library/Developer/Xcode/iOS DeviceSupport", "Xcode device files, copied again when you connect a device", false),
        ("Library/Developer/CoreSimulator/Caches", "iOS Simulator cache", false),
        (".npm/_cacache", "npm downloads", false),
        (".yarn/cache", "Yarn downloads", false),
        (".yarn/berry/cache", "Yarn downloads", false),
        (".pnpm-store", "pnpm downloads", false),
        ("Library/pnpm/store", "pnpm downloads", false),
        (".bun/install/cache", "Bun downloads", false),
        (".gradle/caches", "Gradle downloads and build files", false),
        (".cargo/registry", "Rust downloads", false),
        ("go/pkg/mod", "Go module downloads", false),
        (".m2/repository", "Maven downloads. Packages you built and installed locally are here too", true),
    ]

    /// Names Apple uses without its usual "com.apple." prefix.
    private static let appleNames: Set<String> = [
        "animoji", "arfilecache", "amsdatamigratortool", "cloudkit", "familycircle", "familycircled", "gamekit", "geoservices",
        "lsmimagecache", "minilauncher", "passkit", "siritts", "sirittsservice", "trickplay", "askpermissiond", "icloudmailagent",
        "mbuseragent", "ssu", "tvapp_bag", "sharedimagecache", "jetpackcache", "features_config", "installation", "appanalytics",
        "assistant", "baseband", "discrecording.log", "privacypreservingmeasurement", "diagnosticreports", "fsck_hfs.log",
        "photossearch.aapbz", "photosupgrade.aapbz", ".ds_store", ".localized",
    ]

    private static let careful: [String: String] = [
        "jetbrains": "Includes Local History, which can recover code you haven't committed",
        "huggingface": "Downloaded AI models, which can take long to download again",
        "ollama": "May include downloaded AI models",
        "dockersecretsengine": "May include sign-in data",
        "msplaywright": "Browsers used for testing. Playwright has to install them again",
        "msplaywrightgo": "Browsers used for testing. Playwright has to install them again",
    ]

    public static func scan(_ env: CleanerEnvironment) -> [JunkGroup] {
        let running = env.runningApps()

        func item(_ url: URL, _ reason: String) -> Leftover? {
            let name = url.lastPathComponent, stem = Match.stem(name), plain = Match.normalize(stem)
            guard !name.lowercased().hasPrefix("com.apple."), !appleNames.contains(name.lowercased()), !name.hasPrefix("AAProfilePicture"),
                  !stem.lowercased().hasPrefix("local.mac-cleaner"), !Disk.isSymlink(url) else { return nil }
            if let warning = careful[plain] { return Leftover(url: url, confidence: .possible, reason: warning, isBackground: false) }
            if let app = running.first(where: { uses($0, stem: stem, plain: plain) }) {
                return Leftover(url: url, confidence: .possible, reason: "\(app.name) is open and may be using this", isBackground: false)
            }
            return Leftover(url: url, confidence: .confident, reason: reason, isBackground: false)
        }

        let library = env.userLibrary
        let caches = Disk.children(of: library.appending(path: "Caches")).compactMap { item($0, "App cache") }
            + Disk.children(of: env.home.appending(path: ".cache")).compactMap { item($0, "Command-line tool cache") }
        let logs = Disk.children(of: library.appending(path: "Logs")).compactMap { item($0, "Log") }
            + Disk.children(of: library.appending(path: "Logs/DiagnosticReports"))
                .filter { ["ips", "crash", "diag", "hang", "spin"].contains($0.pathExtension) }
                .compactMap { item($0, "Crash report") }
        let developer = developerFolders.compactMap { folder -> Leftover? in
            let url = env.home.appending(path: folder.path)
            guard Disk.exists(url), !Disk.isSymlink(url) else { return nil }
            return Leftover(url: url, confidence: folder.careful ? .possible : .confident, reason: folder.what, isBackground: false)
        }
        return [
            JunkGroup(title: "Caches", help: "Apps rebuild these. An app may start slower the first time.", items: caches),
            JunkGroup(title: "Developer files", help: "Your next build or install will take longer.", items: developer),
            JunkGroup(title: "Logs and crash reports", help: "Only useful when tracking down a problem.", items: logs),
        ].filter { !$0.items.isEmpty }
    }

    private static func uses(_ app: RunningApp, stem: String, plain: String) -> Bool {
        if let id = app.bundleID {
            if Match.covers(id, stem) { return true }
            if let vendor = Match.vendor(id), vendor.count >= 4, plain.hasPrefix(vendor) { return true }
        }
        let name = Match.normalize(app.name)
        return name.count >= 4 && plain.hasPrefix(name)
    }

    public static func remove(_ items: [Leftover], env: CleanerEnvironment) -> [RemovalResult] {
        Remover.moveAll(items.map(\.url), env) { url in
            let folder = url.deletingLastPathComponent().path
            let parents = ["Library/Caches", ".cache", "Library/Logs", "Library/Logs/DiagnosticReports"].map { env.home.appending(path: $0).path }
            let known = developerFolders.map { env.home.appending(path: $0.path).path }
            guard parents.contains(folder) && !parents.contains(url.path) || known.contains(url.path) else {
                throw CleanerError("This isn't in a folder the junk cleaner is allowed to change.")
            }
        }
    }
}

public struct LargeFile: Identifiable, Hashable {
    public var id: String { item.id }
    public let item: Leftover
    public let size: Int64
    public let lastUsed: Date
    public init(item: Leftover, size: Int64, lastUsed: Date) { self.item = item; self.size = size; self.lastUsed = lastUsed }
}

public enum LargeFileScanner {
    /// Apple libraries hold a lifetime of photos or music and must be managed in their own apps.
    static let libraries: Set<String> = ["photoslibrary", "musiclibrary", "tvlibrary", "imovielibrary", "fcpbundle", "theater", "aplibrary"]

    /// Looks through your own folders. Skips Library, hidden folders, apps and code dependencies.
    public static func scan(_ env: CleanerEnvironment, minimum: Int64, cancelled: () -> Bool = { false }) -> [LargeFile] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey,
                                         .contentModificationDateKey, .creationDateKey, .addedToDirectoryDateKey]
        guard let walker = FileManager.default.enumerator(at: env.home, includingPropertiesForKeys: Array(keys),
                                                          options: [.skipsHiddenFiles], errorHandler: { _, _ in true }) else { return [] }
        var found: [LargeFile] = []
        for case let url as URL in walker {
            if cancelled() { break }
            guard let v = try? url.resourceValues(forKeys: keys), v.isSymbolicLink != true else { continue }
            var size = Int64(v.totalFileAllocatedSize ?? 0)
            if v.isDirectory == true {
                if skips(url, env) { walker.skipDescendants(); continue }
                guard v.isPackage == true else { continue }
                walker.skipDescendants() // A package is one document to the person using it.
                size = Disk.size(of: url)
            }
            // Space actually used, so files that are only in iCloud don't count.
            guard size >= minimum else { continue }
            let used = [lastOpened(url), v.contentModificationDate, v.addedToDirectoryDate, v.creationDate].compactMap { $0 }.max() ?? .distantPast
            var reason = "Last used \(used.formatted(date: .abbreviated, time: .omitted))"
            if FileManager.default.isUbiquitousItem(at: url) { reason += " · in iCloud, so it's also removed from your other devices" }
            found.append(LargeFile(item: Leftover(url: url, confidence: .possible, reason: reason, isBackground: false), size: size, lastUsed: used))
        }
        return found.sorted { $0.size > $1.size }
    }

    static func skips(_ folder: URL, _ env: CleanerEnvironment) -> Bool {
        folder.path == env.userLibrary.path || ["node_modules", "Applications"].contains(folder.lastPathComponent)
            || Disk.exists(folder.appending(path: "pyvenv.cfg")) // A Python environment breaks if files go missing.
            || folder.pathExtension == "app" || libraries.contains(folder.pathExtension.lowercased())
    }

    /// Spotlight's record. The disk's own access time also changes when backups or scans read a file.
    private static func lastOpened(_ url: URL) -> Date? {
        guard let item = MDItemCreateWithURL(nil, url as CFURL) else { return nil }
        return MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date
    }

    public static func remove(_ files: [LargeFile], env: CleanerEnvironment) -> [RemovalResult] {
        Remover.moveAll(files.map(\.item.url), env) { try check($0, env) }
    }

    static func check(_ url: URL, _ env: CleanerEnvironment) throws {
        let refused = CleanerError("This item is outside your own folders, so it was left alone.")
        guard url.path.hasPrefix(env.home.path + "/") else { throw refused }
        let parts = url.path.dropFirst(env.home.path.count + 1).split(separator: "/").map(String.init)
        guard parts[0] != "Library", !parts.contains(where: { $0.hasPrefix(".") || libraries.contains(($0 as NSString).pathExtension.lowercased()) }) else { throw refused }
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw CleanerError("This file is no longer there.") }
        if info.st_mode & S_IFMT != S_IFREG {
            guard (try? url.resourceValues(forKeys: [.isPackageKey]))?.isPackage == true, url.pathExtension != "app" else { throw refused }
        }
    }
}
