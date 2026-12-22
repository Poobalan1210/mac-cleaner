import AppKit
import Foundation

public struct RunningApp {
    public let name: String
    public let bundleID: String?
    public init(name: String, bundleID: String?) { self.name = name; self.bundleID = bundleID }
}

public struct CleanerError: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// Everything that touches the real Mac goes through here, so checks can use fake folders.
public struct CleanerEnvironment {
    public var home: URL
    public var appDirectories: [URL]
    public var systemLibrary: URL
    /// Moves an item to the Trash and returns where it went.
    public var trash: (URL) throws -> URL?
    /// Same, through Finder, which asks for the admin password when needed.
    public var adminTrash: (URL) throws -> Void
    public var stopAgent: (URL) -> Void
    public var isRunning: (InstalledApp) -> Bool
    public var run: (_ tool: String, _ arguments: [String]) -> Shell.Output

    /// Runs a shell script as administrator, after macOS asks for the password.
    public var runAsAdmin: (_ script: String, _ prompt: String) -> Shell.Output = { _, _ in
        .init(status: 1, stdout: Data(), stderr: "Administrator access isn't available.")
    }
    /// Paths of all running apps.
    public var runningPaths: () -> [String] = { [] }
    public var runningApps: () -> [RunningApp] = { [] }
    /// Top of the disk. Only the checks change it.
    public var root = URL(filePath: "/")
    /// Where a removed installer package is gathered before it goes to the Trash.
    public var staging: URL { userLibrary.appending(path: "Application Support/Mac Cleaner/Removed") }

    var rootPrefix: String { root.path == "/" ? "" : root.path }
    func physical(_ path: String) -> URL { URL(filePath: rootPrefix + path) }
    func logical(_ url: URL) -> String {
        !rootPrefix.isEmpty && url.path.hasPrefix(rootPrefix + "/") ? String(url.path.dropFirst(rootPrefix.count)) : url.path
    }

    public init(home: URL, appDirectories: [URL], systemLibrary: URL,
                trash: @escaping (URL) throws -> URL?, adminTrash: @escaping (URL) throws -> Void,
                stopAgent: @escaping (URL) -> Void, isRunning: @escaping (InstalledApp) -> Bool,
                run: @escaping (String, [String]) -> Shell.Output) {
        self.home = home; self.appDirectories = appDirectories; self.systemLibrary = systemLibrary
        self.trash = trash; self.adminTrash = adminTrash; self.stopAgent = stopAgent
        self.isRunning = isRunning; self.run = run
    }

    public var userLibrary: URL { home.appending(path: "Library") }

    public static let live: CleanerEnvironment = {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var env = CleanerEnvironment(
            home: home,
            appDirectories: [URL(filePath: "/Applications"), home.appending(path: "Applications")],
            systemLibrary: URL(filePath: "/Library"),
            trash: { url in
                var result: NSURL?
                try FileManager.default.trashItem(at: url, resultingItemURL: &result)
                return result as URL?
            },
            adminTrash: { url in
                // The path is passed as an argument, never spliced into the script.
                let script = """
                on run argv
                tell application "Finder" to delete (POSIX file (item 1 of argv) as alias)
                end run
                """
                let out = Shell.run("/usr/bin/osascript", ["-e", script, url.path])
                guard out.status == 0 else { throw CleanerError(out.errorText) }
            },
            stopAgent: { plist in
                _ = Shell.run("/bin/launchctl", ["bootout", "gui/\(getuid())", plist.path])
            },
            isRunning: { app in !runningInstances(of: app).isEmpty },
            run: { Shell.run($0, $1) }
        )
        env.runAsAdmin = { script, prompt in
            // The script is passed as an argument, never spliced into AppleScript.
            let source = """
            on run argv
            do shell script (item 1 of argv) with prompt (item 2 of argv) with administrator privileges without altering line endings
            end run
            """
            return Shell.run("/usr/bin/osascript", ["-e", source, script, prompt])
        }
        env.runningPaths = { NSWorkspace.shared.runningApplications.compactMap { $0.bundleURL?.path } }
        env.runningApps = {
            NSWorkspace.shared.runningApplications.filter { $0.bundleIdentifier?.hasPrefix("com.apple.") != true }
                .map { RunningApp(name: $0.localizedName ?? "", bundleID: $0.bundleIdentifier) }
        }
        return env
    }()

    public static func runningInstances(of app: InstalledApp) -> [NSRunningApplication] {
        let path = app.url.resolvingSymlinksInPath().path
        return NSWorkspace.shared.runningApplications.filter {
            $0.bundleURL?.resolvingSymlinksInPath().path == path
        }
    }
}

public enum Shell {
    public struct Output {
        public let status: Int32
        public let stdout: Data
        public let stderr: String
        public init(status: Int32, stdout: Data, stderr: String) {
            self.status = status; self.stdout = stdout; self.stderr = stderr
        }
        public var text: String { String(decoding: stdout, as: UTF8.self) }
        /// Splits bytes, because Swift treats "\r\n" as one character and Mac file names can end in "\r".
        public var lines: [String] { stdout.split(separator: 10).map { String(decoding: $0, as: UTF8.self) } }
        public var errorText: String {
            let message = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return message.isEmpty ? "The command failed with status \(status)." : message
        }
    }

    public static func run(_ tool: String, _ arguments: [String]) -> Output {
        let process = Process()
        process.executableURL = URL(filePath: tool)
        process.arguments = arguments
        var env = ProcessInfo.processInfo.environment
        // Apps opened from Finder get a minimal PATH, but npm has to find node.
        let bin = URL(filePath: tool).deletingLastPathComponent().path
        env["PATH"] = "\(bin):/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        env["HOMEBREW_NO_AUTO_UPDATE"] = "1"
        // Otherwise brew also removes dependencies that weren't in the preview.
        env["HOMEBREW_NO_AUTOREMOVE"] = "1"
        env["HOMEBREW_NO_ENV_HINTS"] = "1"
        process.environment = env
        process.currentDirectoryURL = URL(filePath: "/")
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch {
            return Output(status: -1, stdout: Data(), stderr: error.localizedDescription)
        }
        // Drain both pipes at once, or a full one would block the command.
        var errData = Data()
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) { errData = err.fileHandleForReading.readDataToEndOfFile() }
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        process.waitUntilExit()
        return Output(status: process.terminationStatus, stdout: outData, stderr: String(decoding: errData, as: UTF8.self))
    }
}

public enum Disk {
    /// Space used on disk by a file or folder.
    public static func size(of url: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .isRegularFileKey]
        func allocated(_ u: URL) -> Int64 {
            guard let v = try? u.resourceValues(forKeys: keys), v.isRegularFile == true else { return 0 }
            return Int64(v.totalFileAllocatedSize ?? 0)
        }
        var total = allocated(url)
        guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys),
                                                          options: [], errorHandler: { _, _ in true }) else { return total }
        for case let file as URL in walker { total += allocated(file) }
        return total
    }

    static func children(of url: URL) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
        return names.sorted().map { url.appending(path: $0) }
    }

    static func isSymlink(_ url: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
    }

    /// True for a broken symlink too, unlike FileManager.fileExists.
    static func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }
}
