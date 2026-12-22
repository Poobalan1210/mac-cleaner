import Foundation

public struct InstalledApp: Identifiable, Hashable {
    public var id: String { url.path }
    public let url: URL
    public let name: String
    /// Every name the app goes by (file name, bundle name, display name).
    public let names: [String]
    public let bundleID: String?
    public let version: String?
    /// Why the app can't be removed, or nil if it can.
    public let protectedReason: String?
    /// Set when Homebrew installed this app, so Homebrew has to remove it.
    public var caskToken: String?

    public init(url: URL, name: String, names: [String], bundleID: String?, version: String?,
                protectedReason: String? = nil, caskToken: String? = nil) {
        self.url = url; self.name = name; self.names = names; self.bundleID = bundleID
        self.version = version; self.protectedReason = protectedReason; self.caskToken = caskToken
    }
}

public enum Confidence: Int, Comparable {
    case confident, possible
    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

public struct Leftover: Identifiable, Hashable {
    public var id: String { url.path }
    public let url: URL
    public let confidence: Confidence
    public let reason: String
    /// Launch agents, daemons and helper tools, which can keep running.
    public let isBackground: Bool

    public init(url: URL, confidence: Confidence, reason: String, isBackground: Bool) {
        self.url = url; self.confidence = confidence; self.reason = reason; self.isBackground = isBackground
    }
}

public struct OrphanGroup: Identifiable, Hashable {
    public var id: String { owner }
    public let owner: String
    public let items: [Leftover]
    public let note: String?
}

public struct Package: Identifiable, Hashable {
    public enum Manager: String { case formula = "Homebrew formula", cask = "Homebrew cask", npm = "npm", pip = "pip", pipx = "pipx" }
    public var id: String { "\(manager.rawValue):\(toolPath):\(name)" }
    public let manager: Manager
    public let name: String
    public let version: String
    public let summary: String
    /// The brew or npm executable that owns this package.
    public let toolPath: String
    public let location: URL?
    /// Installed packages that need this one.
    public let dependents: [String]
    /// False when it was only pulled in by another package.
    public let requested: Bool
    /// App bundle file names a cask installs.
    public let appNames: [String]
    public let protectedReason: String?
    /// Which Python a pip package belongs to.
    public var origin: String?
    /// Set when the files are spread out and `location` alone can't be measured.
    public var knownSize: Int64?
    /// This Python asks for confirmation before pip changes it.
    var externallyManaged = false

    public var uninstallArguments: [String] {
        switch manager {
        case .formula: return ["uninstall", "--formula", name]
        case .cask: return ["uninstall", "--cask", name]
        case .npm: return ["uninstall", "-g", name]
        case .pip:
            return ["-m", "pip", "uninstall", "--yes"] + (externallyManaged ? ["--break-system-packages"] : []) + [name]
        case .pipx: return ["uninstall", name]
        }
    }
    public var command: String { ([toolPath] + uninstallArguments).joined(separator: " ") }
    public var blockedReason: String? {
        if let protectedReason { return protectedReason }
        guard !dependents.isEmpty else { return nil }
        return "Needed by \(dependents.joined(separator: ", ")). Remove those first."
    }
}
