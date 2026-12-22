import Foundation

public enum AppScanner {
    public static func scan(_ env: CleanerEnvironment) -> [InstalledApp] {
        var apps: [InstalledApp] = []
        for directory in env.appDirectories {
            for item in Disk.children(of: directory) {
                if item.pathExtension == "app" {
                    apps.append(read(item))
                } else if !item.lastPathComponent.hasPrefix("."), !Disk.isSymlink(item) {
                    // One level down covers Utilities and vendor folders.
                    apps += Disk.children(of: item).filter { $0.pathExtension == "app" }.map(read)
                }
            }
        }
        return apps.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func read(_ url: URL) -> InstalledApp {
        let info = infoPlist(url)
        let fileName = url.deletingPathExtension().lastPathComponent
        var names = [fileName]
        for key in ["CFBundleDisplayName", "CFBundleName"] {
            if let n = info[key] as? String, !n.isEmpty, !names.contains(n) { names.append(n) }
        }
        let bundleID = (info["CFBundleIdentifier"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return InstalledApp(url: url, name: fileName, names: names, bundleID: bundleID,
                            version: info["CFBundleShortVersionString"] as? String,
                            protectedReason: protectedReason(url, bundleID: bundleID))
    }

    static func infoPlist(_ bundle: URL) -> [String: Any] {
        // iPhone and iPad apps keep their Info.plist inside a Wrapper folder.
        for path in ["Contents/Info.plist", "Wrapper/Info.plist", "WrappedBundle/Info.plist"] {
            if let d = NSDictionary(contentsOf: bundle.appending(path: path)) as? [String: Any] { return d }
        }
        return [:]
    }

    static func protectedReason(_ url: URL, bundleID: String?) -> String? {
        let builtIn = "This app is part of macOS and can't be removed."
        if url.resolvingSymlinksInPath().path.hasPrefix("/System/") || bundleID == "com.apple.Safari" { return builtIn }
        var info = stat()
        if lstat(url.path, &info) == 0, info.st_flags & UInt32(SF_RESTRICTED) != 0 { return builtIn }
        if let own = Bundle.main.bundleIdentifier, own == bundleID { return "Mac Cleaner can't remove itself." }
        return nil
    }
}
