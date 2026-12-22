import Foundation

/// Something installed from a .pkg file, as recorded in macOS's receipts.
public struct InstallerPackage: Identifiable, Hashable {
    public let id: String
    public let version: String
    public let installed: Date?
    /// Files and folders that belong only to this package.
    public let items: [URL]
    /// The record itself. Moved last, so a partly removed package stays listed.
    public let receipt: [URL]
    /// Folders left in place because they also hold other files.
    public let sharedFolders: [URL]
    public let blockedReason: String?

    public init(id: String, version: String, installed: Date?, items: [URL], receipt: [URL], sharedFolders: [URL], blockedReason: String?) {
        self.id = id; self.version = version; self.installed = installed; self.items = items
        self.receipt = receipt; self.sharedFolders = sharedFolders; self.blockedReason = blockedReason
    }
}

public enum InstallerPackages {
    public static func scan(_ env: CleanerEnvironment) -> [InstallerPackage] {
        let ids = env.run("/usr/sbin/pkgutil", ["--pkgs"]).lines
            .filter { !$0.hasPrefix("com.apple.") }
        var payloads: [String: Set<String>] = [:], infos: [String: [String: Any]] = [:]
        for id in ids {
            guard let info = try? PropertyListSerialization.propertyList(
                from: env.run("/usr/sbin/pkgutil", ["--pkg-info-plist", id]).stdout, format: nil) as? [String: Any],
                info["volume"] as? String ?? "/" == "/" else { continue }
            let base = (info["install-location"] as? String ?? "").split(separator: "/").map(String.init)
            infos[id] = info
            payloads[id] = Set(env.run("/usr/sbin/pkgutil", ["--files", id]).lines.map {
                "/" + (base + $0.split(separator: "/").map(String.init).filter { $0 != "." }).joined(separator: "/")
            })
        }
        return payloads.map { id, payload in
            var others: Set<String> = []
            for (other, paths) in payloads where other != id { others.formUnion(paths) }
            return describe(id, info: infos[id]!, payload: payload, others: others, env)
        }.sorted { $0.id < $1.id }
    }

    static func describe(_ id: String, info: [String: Any], payload: Set<String>, others: Set<String>, _ env: CleanerEnvironment) -> InstallerPackage {
        var plan = Plan(payload: payload, others: others, env: env)
        for path in payload.sorted() where !payload.contains(parent(path)) { plan.collect(path) }
        var items = plan.items
        // Setup scripts often add these, and they aren't in the receipt.
        func belongs(_ path: String) -> Bool { items.contains { path == $0 || path.hasPrefix($0 + "/") } }
        var extras: [String] = []
        for link in Disk.children(of: env.root.appending(path: "usr/local/bin")) {
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path) else { continue }
            let path = env.logical(link)
            if belongs(resolve(target, from: parent(path))), !belongs(path), !others.contains(path) { extras.append(path) }
        }
        for folder in ["LaunchAgents", "LaunchDaemons"] {
            for plist in Disk.children(of: env.root.appending(path: "Library/\(folder)")) {
                let path = env.logical(plist)
                if let program = LeftoverFinder.launchProgram(plist), belongs(program), !belongs(path), !others.contains(path) { extras.append(path) }
            }
        }
        items = (items + extras).sorted()

        var reason: String?
        if plan.hasSystemExtension {
            reason = "This installed a system extension or driver. Use the developer's own uninstaller so macOS can unload it safely."
        }
        let receipt = ["bom", "plist"].map { "/private/var/db/receipts/\(id).\($0)" }.filter { Disk.exists(env.physical($0)) }
        return InstallerPackage(id: id, version: info["pkg-version"] as? String ?? "",
                                installed: (info["install-time"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) },
                                items: items.map(env.physical), receipt: receipt.map(env.physical),
                                sharedFolders: plan.shared.sorted().map(env.physical), blockedReason: reason)
    }

    /// Follows ".." by name only. URL's own version also rewrites "/private".
    static func resolve(_ target: String, from folder: String) -> String {
        var parts: [Substring] = target.hasPrefix("/") ? [] : folder.split(separator: "/")
        for part in target.split(separator: "/") where part != "." {
            if part == ".." { _ = parts.popLast() } else { parts.append(part) }
        }
        return "/" + parts.joined(separator: "/")
    }

    static func parent(_ path: String) -> String { (path as NSString).deletingLastPathComponent }

    /// Folders that belong to macOS or to several apps at once, even when only one package lists them.
    static func isStandardFolder(_ path: String) -> Bool {
        let parts = path.split(separator: "/").map(String.init)
        if parts.count <= 1 { return true }
        if parts.count == 2 {
            if parts[0] == "Library" { return true }
            if parts[0] == "usr" || path == "/Applications/Utilities" || path == "/opt/homebrew" || path == "/opt/local" { return true }
        }
        if parts.count >= 3, parts[0] == "usr", parts[1] == "local" {
            let tail = parts.dropFirst(2).joined(separator: "/")
            return ["bin", "sbin", "lib", "share", "include", "etc", "var", "opt", "man", "libexec", "src", "games", "Cellar",
                    "Caskroom", "Homebrew", "Frameworks", "lib/node_modules", "lib/pkgconfig", "share/man", "share/doc"].contains(tail)
                || tail.range(of: #"^(share/)?man/man\d$"#, options: .regularExpression) != nil
        }
        return false
    }

    static func isAllowedArea(_ path: String) -> Bool {
        ["/Applications/", "/Library/", "/usr/local/", "/opt/"].contains { path.hasPrefix($0) }
            && !["/Library/Apple", "/Library/Developer", "/Library/Updates", "/Library/Keychains", "/opt/homebrew"]
                .contains { path == $0 || path.hasPrefix($0 + "/") }
            && !path.split(separator: "/").contains("..")
    }

    /// Finds the fewest items to move without touching anything the package didn't install.
    struct Plan {
        let payload: Set<String>, others: Set<String>, env: CleanerEnvironment
        var items: [String] = [], shared: [String] = [], hasSystemExtension = false

        mutating func collect(_ path: String) {
            let (whole, found, mixed) = visit(path)
            items += whole ? (found.isEmpty ? [] : [path]) : found
            shared += mixed
        }

        /// whole: everything at this path is the package's own. found: the items to move.
        private mutating func visit(_ path: String) -> (whole: Bool, found: [String], shared: [String]) {
            let url = env.physical(path)
            var info = stat()
            guard lstat(url.path, &info) == 0 else { return (true, [], []) } // Already gone.
            if ["kext", "dext", "systemextension"].contains(url.pathExtension) { hasSystemExtension = true }
            guard info.st_flags & UInt32(SF_RESTRICTED) == 0 else { return (false, [], []) }
            let usable = InstallerPackages.isAllowedArea(path) && !InstallerPackages.isStandardFolder(path)

            guard info.st_mode & S_IFMT == S_IFDIR else {
                return usable && !others.contains(path) ? (true, [path], []) : (false, [], [])
            }
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: url.path) else { return (false, [], []) }
            // An app may have updated itself, so its contents can differ from the receipt.
            // It moves in one piece or not at all.
            if url.pathExtension == "app" {
                let extensions = Disk.children(of: url.appending(path: "Contents/Library/SystemExtensions"))
                if !extensions.isEmpty { hasSystemExtension = true }
                let claimed = others.contains { $0 == path || $0.hasPrefix(path + "/") }
                return usable && !claimed ? (true, [path], []) : (false, [], [])
            }
            var whole = usable, found: [String] = [], mixed: [String] = []
            for name in names {
                let child = path == "/" ? "/" + name : path + "/" + name
                if payload.contains(child) {
                    let r = visit(child)
                    if !r.whole { whole = false }
                    found += r.found; mixed += r.shared
                } else if name != ".DS_Store", name != "__pycache__", !name.hasPrefix("._") {
                    whole = false
                }
            }
            if whole { return (true, [path], []) }
            if usable, !found.isEmpty { mixed.append(path) }
            return (false, found, mixed.count > 1 && usable ? [path] : mixed)
        }
    }

    /// Explains which pip or npm packages stop working once this package is gone.
    public static func warning(for package: InstallerPackage, packages: [Package]) -> String? {
        let broken = packages.filter { p in
            // Follow links: removing only a shortcut to Python doesn't break Python.
            let tool = URL(filePath: p.toolPath).resolvingSymlinksInPath().path
            return package.items.contains { item in
                let path = item.resolvingSymlinksInPath().path
                return !Disk.isSymlink(item) && (tool == path || tool.hasPrefix(path + "/"))
            }
        }
        guard let first = broken.first else { return nil }
        let runtime = first.origin ?? (first.manager == .npm ? "Node.js" : "the tool")
        let count = broken.count == 1 ? "1 \(first.manager.rawValue) package" : "\(broken.count) \(first.manager.rawValue) packages"
        return "This removes \(runtime) itself. \(count) installed with it will stop working."
    }

    // MARK: Removal

    public static func uninstall(_ package: InstallerPackage, env: CleanerEnvironment) -> RemovalResult {
        func fail(_ message: String) -> RemovalResult { RemovalResult(title: package.id, original: nil, outcome: .failed(message)) }
        if let reason = package.blockedReason { return fail(reason) }
        let items = package.items.filter(Disk.exists)
        if let busy = env.runningPaths().first(where: { p in items.contains { p == $0.path || p.hasPrefix($0.path + "/") } }) {
            return fail("\(URL(filePath: busy).deletingPathExtension().lastPathComponent) is still running. Quit it, then try again.")
        }
        for item in items { do { try check(item, env) } catch { return fail(error.localizedDescription) } }
        let receipts = package.receipt.filter { env.logical($0).hasPrefix("/private/var/db/receipts/\(package.id).") && Disk.exists($0) }
        guard !items.isEmpty || !receipts.isEmpty else { return fail("Nothing is left to remove. Refresh the list.") }

        let stamp = Date().formatted(.iso8601.year().month().day().timeSeparator(.omitted).time(includingFractionalSeconds: false))
            .replacingOccurrences(of: ":", with: "")
        let staging = env.staging.appending(path: "\(package.id) \(stamp)")
        do { try FileManager.default.createDirectory(at: env.staging, withIntermediateDirectories: true) } catch { return fail(error.localizedDescription) }
        let script = moveScript(items: items, receipts: receipts, staging: staging, env)
        guard script.utf8.count < 700_000 else { return fail("This package is spread over too many separate files to remove safely.") }

        let out = env.runAsAdmin(script, "Mac Cleaner wants to uninstall \(package.id).")
        guard out.status == 0 else {
            return fail(out.stderr.contains("-128") ? "Cancelled. Nothing was changed." : out.errorText)
        }
        let trashed = (try? env.trash(staging)) ?? nil
        let failed = out.lines.filter { $0.hasPrefix("FAILED ") }.map { String($0.dropFirst(7)) }
        let archive = PackageArchive(location: trashed ?? staging, staging: staging)
        return RemovalResult(title: package.id, original: nil,
                             outcome: failed.isEmpty ? .archived(archive) : .partlyArchived(archive, failed))
    }

    static func check(_ url: URL, _ env: CleanerEnvironment) throws {
        let path = env.logical(url), folder = url.deletingLastPathComponent()
        guard isAllowedArea(path), !isStandardFolder(path) else {
            throw CleanerError("\(path) is outside the folders Mac Cleaner is allowed to change.")
        }
        // A link in the middle of the path could lead somewhere else entirely.
        guard let real = realpath(folder.path, nil) else { throw CleanerError("\(path) can't be read.") }
        defer { free(real) }
        guard String(cString: real) == folder.path else { throw CleanerError("\(path) is reached through a link, so it was left alone.") }
    }

    static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: #"'\''"#) + "'" }

    /// Runs as administrator. Creates its own folder and works from inside it, so
    /// another program can't swap the destination while files are moving.
    static func moveScript(items: [URL], receipts: [URL], staging: URL, _ env: CleanerEnvironment) -> String {
        func list(_ urls: [URL]) -> String { urls.map { quote(String(env.logical($0).dropFirst())) }.joined(separator: " ") }
        let plists = items.filter { $0.pathExtension == "plist" }
        let stop = plists.compactMap { url -> String? in
            switch url.deletingLastPathComponent().lastPathComponent {
            case "LaunchDaemons": return "/bin/launchctl bootout system \(quote(url.path)) >/dev/null 2>&1"
            case "LaunchAgents": return "/bin/launchctl bootout gui/\(getuid()) \(quote(url.path)) >/dev/null 2>&1"
            default: return nil
            }
        }.joined(separator: "\n")
        return """
        PATH=/usr/bin:/bin:/usr/sbin:/sbin; R=\(quote(env.rootPrefix)); umask 022
        mkdir -m 700 \(quote(staging.path)) && cd \(quote(staging.path)) || exit 1
        [ "$(stat -f %u .)" = "$(id -u)" ] || exit 1
        bad=0
        take() { mkdir -p "./${1%/*}" && mv "$R/$1" "./$1" 2>/dev/null || { bad=1; echo "FAILED /$1"; }; }
        \(stop)
        for p in \(list(items)); do take "$p"; done
        [ $bad = 0 ] && for p in \(list(receipts)); do take "$p"; done
        chown \(getuid()) .
        exit 0
        """
    }

    /// Runs as administrator. Never replaces anything that exists.
    static func restoreScript(_ archive: PackageArchive, _ paths: [String], _ env: CleanerEnvironment) -> String {
        """
        PATH=/usr/bin:/bin:/usr/sbin:/sbin; R=\(quote(env.rootPrefix)); umask 022
        cd \(quote(archive.staging.path)) || exit 1
        for p in \(paths.map(quote).joined(separator: " ")); do
          if [ -e "$R/$p" ] || [ -L "$R/$p" ]; then echo "FAILED /$p"; continue; fi
          mkdir -p "$R/${p%/*}" && mv "./$p" "$R/$p" 2>/dev/null || echo "FAILED /$p"
        done
        find . -mindepth 1 -depth -type d -empty -delete
        exit 0
        """
    }

    static func restore(_ archive: PackageArchive, _ package: InstallerPackage, env: CleanerEnvironment) throws {
        if archive.location != archive.staging { try FileManager.default.moveItem(at: archive.location, to: archive.staging) }
        let paths = (package.items + package.receipt).map { String(env.logical($0).dropFirst()) }
            .filter { Disk.exists(archive.staging.appending(path: $0)) }
        let out = env.runAsAdmin(restoreScript(archive, paths, env), "Mac Cleaner wants to put \(package.id) back.")
        let failed = out.lines.filter { $0.hasPrefix("FAILED ") }.map { String($0.dropFirst(7)) }
        guard out.status == 0, failed.isEmpty else {
            throw CleanerError("Not everything could be put back. The rest is in \(archive.staging.path). \(failed.joined(separator: ", "))")
        }
        rmdir(archive.staging.path) // Does nothing if anything is still inside.
    }
}

/// Where a removed package's files are, laid out the way they were on disk.
public struct PackageArchive {
    public let location: URL
    let staging: URL
}
