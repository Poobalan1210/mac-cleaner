import Foundation

public struct RemovalResult: Identifiable {
    public enum Outcome {
        case trashed(URL?)
        case uninstalled
        case archived(PackageArchive)
        /// Some paths couldn't be moved.
        case partlyArchived(PackageArchive, [String])
        case failed(String)
    }
    public let id = UUID()
    public let title: String
    public let original: URL?
    public let outcome: Outcome
    public init(title: String, original: URL?, outcome: Outcome) {
        self.title = title; self.original = original; self.outcome = outcome
    }
    public var failure: String? {
        switch outcome {
        case .failed(let message): return message
        case .partlyArchived(_, let paths): return "Some files couldn't be moved: \(paths.joined(separator: ", "))"
        default: return nil
        }
    }
    public var canRestore: Bool {
        switch outcome {
        case .trashed(let url): return url != nil
        case .archived, .partlyArchived: return true
        default: return false
        }
    }
}

public enum Remover {
    /// Removes the app first and stops if that fails, so a kept app never loses its data.
    public static func uninstall(_ app: InstalledApp, leftovers: [Leftover], brew: String?, env: CleanerEnvironment) -> [RemovalResult] {
        func fail(_ message: String) -> [RemovalResult] {
            [RemovalResult(title: app.name, original: app.url, outcome: .failed(message))]
        }
        if let reason = app.protectedReason { return fail(reason) }
        if env.isRunning(app) { return fail("\(app.name) is still running. Quit it, then try again.") }

        var results: [RemovalResult] = []
        if let cask = app.caskToken {
            guard let brew else { return fail("Homebrew installed this app, but Homebrew couldn't be found.") }
            let out = env.run(brew, ["uninstall", "--cask", cask])
            guard out.status == 0 else { return fail(out.errorText) }
            results.append(RemovalResult(title: app.name, original: nil, outcome: .uninstalled))
        } else {
            do { try checkApp(app.url, env) } catch { return fail(error.localizedDescription) }
            let result = moveToTrash(app.url, title: app.name, env)
            results.append(result)
            if result.failure != nil { return results }
        }
        return results + remove(leftovers, env: env)
    }

    public static func remove(_ leftovers: [Leftover], env: CleanerEnvironment) -> [RemovalResult] {
        leftovers.sorted { $0.isBackground && !$1.isBackground }.compactMap { item in
            // Homebrew may already have removed it.
            guard Disk.exists(item.url) else { return nil }
            do { try checkLeftover(item.url, env) } catch {
                return RemovalResult(title: item.url.lastPathComponent, original: item.url, outcome: .failed(error.localizedDescription))
            }
            if item.url.deletingLastPathComponent().lastPathComponent == "LaunchAgents" { env.stopAgent(item.url) }
            return moveToTrash(item.url, title: item.url.lastPathComponent, env)
        }
    }

    /// Moves items to the Trash after `check` accepts each one.
    static func moveAll(_ urls: [URL], _ env: CleanerEnvironment, check: (URL) throws -> Void) -> [RemovalResult] {
        urls.map { url in
            do {
                guard !url.pathComponents.contains("..") else { throw CleanerError("This path isn't allowed.") }
                try check(url)
                // A link in the middle of the path could lead somewhere else entirely.
                let folder = url.deletingLastPathComponent().path
                guard let real = realpath(folder, nil) else { throw CleanerError("This item is no longer there.") }
                defer { free(real) }
                guard String(cString: real) == folder else { throw CleanerError("This is reached through a link, so it was left alone.") }
            } catch {
                return RemovalResult(title: url.lastPathComponent, original: url, outcome: .failed(error.localizedDescription))
            }
            return moveToTrash(url, title: url.lastPathComponent, env)
        }
    }

    public static func uninstall(_ package: Package, env: CleanerEnvironment) -> RemovalResult {
        if let reason = package.blockedReason {
            return RemovalResult(title: package.name, original: nil, outcome: .failed(reason))
        }
        let out = env.run(package.toolPath, package.uninstallArguments)
        return RemovalResult(title: package.name, original: nil,
                             outcome: out.status == 0 ? .uninstalled : .failed(out.errorText))
    }

    /// Puts a trashed item back where it was. Never overwrites anything.
    public static func restore(_ result: RemovalResult) throws {
        guard case .trashed(let trashed?) = result.outcome, let original = result.original else {
            throw CleanerError("Open the Trash in Finder to put this item back.")
        }
        guard !Disk.exists(original) else { throw CleanerError("Something new already exists at \(original.path).") }
        try FileManager.default.moveItem(at: trashed, to: original)
    }

    public static func restore(_ result: RemovalResult, package: InstallerPackage, env: CleanerEnvironment) throws {
        switch result.outcome {
        case .archived(let archive), .partlyArchived(let archive, _): try InstallerPackages.restore(archive, package, env: env)
        default: throw CleanerError("There is nothing to put back.")
        }
    }

    private static func moveToTrash(_ url: URL, title: String, _ env: CleanerEnvironment) -> RemovalResult {
        do {
            return RemovalResult(title: title, original: url, outcome: .trashed(try env.trash(url)))
        } catch let first {
            // Finder would follow a link and delete its target instead.
            guard !Disk.isSymlink(url) else {
                return RemovalResult(title: title, original: url, outcome: .failed(first.localizedDescription))
            }
            do {
                try env.adminTrash(url)
                guard !Disk.exists(url) else { throw CleanerError("macOS didn't allow this item to be moved.") }
                return RemovalResult(title: title, original: url, outcome: .trashed(nil))
            } catch {
                return RemovalResult(title: title, original: url, outcome: .failed(error.localizedDescription))
            }
        }
    }

    // MARK: Last check before anything moves. Independent of how the item was found.

    static func checkApp(_ url: URL, _ env: CleanerEnvironment) throws {
        guard url.pathExtension == "app", !url.pathComponents.contains("..") else { throw CleanerError("This isn't an app.") }
        guard Disk.exists(url) else { throw CleanerError("This app is no longer there. Refresh the list.") }
        let parent = url.deletingLastPathComponent()
        let allowed = env.appDirectories.contains { samePlace(parent, $0) || samePlace(parent.deletingLastPathComponent(), $0) }
        guard allowed, AppScanner.protectedReason(url, bundleID: nil) == nil else {
            throw CleanerError("This app is outside the folders Mac Cleaner is allowed to change.")
        }
    }

    static func checkLeftover(_ url: URL, _ env: CleanerEnvironment) throws {
        let parent = url.deletingLastPathComponent(), name = url.lastPathComponent
        let refused = CleanerError("This item is outside the folders Mac Cleaner is allowed to change.")
        guard !url.pathComponents.contains(".."), !name.isEmpty else { throw refused }
        let locations = SearchLocation.all(env).map(\.url)
        if locations.contains(where: { samePlace(parent, $0) }) {
            // "Preferences/ByHost" is itself a search folder and must survive.
            guard !locations.contains(where: { samePlace(url, $0) }) else { throw refused }
            return
        }
        let dotFolder = samePlace(parent, env.home) && name.hasPrefix(".") || samePlace(parent, env.home.appending(path: ".config"))
        guard dotFolder, !Match.protectedDotFolders.contains(String(name.lowercased().drop { $0 == "." })) else { throw refused }
    }

    private static func samePlace(_ a: URL, _ b: URL) -> Bool {
        a.standardizedFileURL.path == b.standardizedFileURL.path
    }
}
