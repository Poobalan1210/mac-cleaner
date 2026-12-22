import Foundation

public struct StartupItem: Identifiable, Hashable {
    public enum Scope: String { case user = "Runs when you log in", allUsers = "Runs when anyone logs in", system = "Runs when the Mac starts" }
    public var id: String { plist.path }
    public let plist: URL
    public let label: String
    public let name: String
    public let program: String
    public let scope: Scope
    public let enabled: Bool
    public let programMissing: Bool
    /// The app it belongs to, for its icon.
    public let app: URL?
}

public enum StartupItems {
    static func domain(_ scope: StartupItem.Scope) -> String { scope == .system ? "system" : "gui/\(getuid())" }

    public static func scan(_ env: CleanerEnvironment) -> [StartupItem] {
        let userStates = states("gui/\(getuid())", env), systemStates = states("system", env)
        let folders: [(URL, StartupItem.Scope)] = [
            (env.userLibrary.appending(path: "LaunchAgents"), .user),
            (env.systemLibrary.appending(path: "LaunchAgents"), .allUsers),
            (env.systemLibrary.appending(path: "LaunchDaemons"), .system),
        ]
        return folders.flatMap { folder, scope in
            Disk.children(of: folder).compactMap { plist -> StartupItem? in
                guard plist.pathExtension == "plist", let info = NSDictionary(contentsOf: plist),
                      let label = info["Label"] as? String, isSafe(label) else { return nil }
                let program = LeftoverFinder.launchProgram(plist) ?? ""
                let app = program.range(of: ".app/").map { URL(filePath: String(program[..<$0.lowerBound]) + ".app") }
                // A choice made with launchctl wins over the file's own setting.
                let state = (scope == .system ? systemStates : userStates)[label]
                return StartupItem(plist: plist, label: label, name: app?.deletingPathExtension().lastPathComponent ?? label,
                                   program: program, scope: scope, enabled: state ?? !(info["Disabled"] as? Bool ?? false),
                                   programMissing: program.hasPrefix("/") && !Disk.exists(URL(filePath: program)), app: app)
            }
        }.sorted { ($0.name.lowercased(), $0.label) < ($1.name.lowercased(), $1.label) }
    }

    /// Apple's own items are never offered, and odd labels never reach a command.
    static func isSafe(_ label: String) -> Bool {
        !label.lowercased().hasPrefix("com.apple.") && label.range(of: #"^[A-Za-z0-9._\- ]+$"#, options: .regularExpression) != nil
    }

    /// Reads lines such as: "com.example.agent" => disabled
    static func states(_ domain: String, _ env: CleanerEnvironment) -> [String: Bool] {
        var result: [String: Bool] = [:]
        for line in env.run("/bin/launchctl", ["print-disabled", domain]).lines {
            let parts = line.components(separatedBy: "\" => ")
            guard parts.count == 2, let quote = parts[0].firstIndex(of: "\"") else { continue }
            let state = parts[1].trimmingCharacters(in: .whitespaces)
            result[String(parts[0][parts[0].index(after: quote)...])] = !(state == "disabled" || state == "true")
        }
        return result
    }

    /// Turns an item on or off without deleting anything.
    public static func set(_ item: StartupItem, enabled: Bool, env: CleanerEnvironment) throws {
        guard isSafe(item.label) else { throw CleanerError("This item can't be changed.") }
        let domain = domain(item.scope), target = "\(domain)/\(item.label)"
        // Starting or stopping it now can fail harmlessly, for example when it's already stopped.
        let steps = enabled ? [["enable", target], ["bootstrap", domain, item.plist.path]] : [["disable", target], ["bootout", target]]
        if item.scope == .system {
            let q = InstallerPackages.quote
            let script = steps.map { "/bin/launchctl " + $0.map(q).joined(separator: " ") }
            let out = env.runAsAdmin("\(script[0]) || exit 1\n\(script[1]) >/dev/null 2>&1\nexit 0",
                                     "Mac Cleaner wants to turn \(enabled ? "on" : "off") \(item.name) at startup.")
            guard out.status == 0 else { throw CleanerError(out.stderr.contains("-128") ? "Cancelled. Nothing was changed." : out.errorText) }
        } else {
            let out = env.run("/bin/launchctl", steps[0])
            guard out.status == 0 else { throw CleanerError(out.errorText) }
            _ = env.run("/bin/launchctl", steps[1])
        }
        guard states(domain, env)[item.label] == enabled else { throw CleanerError("macOS didn't accept the change.") }
    }
}
