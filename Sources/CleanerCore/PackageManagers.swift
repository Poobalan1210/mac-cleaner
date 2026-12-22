import Foundation

public enum PackageManagers {
    public struct Listing {
        public var packages: [Package] = []
        public var errors: [String] = []
    }

    public static func brewPath() -> String? {
        ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public static func npmPaths(_ env: CleanerEnvironment) -> [String] {
        let nvm = Disk.children(of: env.home.appending(path: ".nvm/versions/node")).map { $0.path + "/bin/npm" }
        return (["/opt/homebrew/bin/npm", "/usr/local/bin/npm"] + nvm).filter { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public static func brew(_ env: CleanerEnvironment) -> Listing {
        guard let tool = brewPath() else { return Listing() }
        let out = env.run(tool, ["info", "--json=v2", "--installed"])
        guard out.status == 0 else { return Listing(errors: ["Homebrew: \(out.errorText)"]) }
        let prefix = URL(filePath: tool).deletingLastPathComponent().deletingLastPathComponent()
        guard let packages = parseBrew(out.stdout, tool: tool, prefix: prefix) else {
            return Listing(errors: ["Homebrew returned a package list that couldn't be read."])
        }
        return Listing(packages: packages)
    }

    public static func parseBrew(_ data: Data, tool: String, prefix: URL) -> [Package]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let formulae = root["formulae"] as? [[String: Any]], let casks = root["casks"] as? [[String: Any]] else { return nil }
        var dependents: [String: Set<String>] = [:]
        for f in formulae {
            guard let name = f["full_name"] as? String else { continue }
            for install in f["installed"] as? [[String: Any]] ?? [] {
                for dep in install["runtime_dependencies"] as? [[String: Any]] ?? [] {
                    if let d = dep["full_name"] as? String { dependents[d, default: []].insert(name) }
                }
            }
        }
        for c in casks {
            guard let token = c["token"] as? String, let on = c["depends_on"] as? [String: Any] else { continue }
            for d in on["formula"] as? [String] ?? [] { dependents[d, default: []].insert(token) }
        }
        let formulaPackages = formulae.compactMap { f -> Package? in
            guard let name = f["full_name"] as? String, let short = f["name"] as? String else { return nil }
            let installs = f["installed"] as? [[String: Any]] ?? []
            return Package(manager: .formula, name: name,
                           version: installs.compactMap { $0["version"] as? String }.joined(separator: ", "),
                           summary: f["desc"] as? String ?? "", toolPath: tool,
                           location: prefix.appending(path: "Cellar/\(short)"),
                           dependents: (dependents[name] ?? []).sorted(),
                           requested: installs.contains { $0["installed_on_request"] as? Bool == true },
                           appNames: [], protectedReason: nil)
        }
        let caskPackages = casks.compactMap { c -> Package? in
            guard let token = c["token"] as? String else { return nil }
            let apps = (c["artifacts"] as? [[String: Any]] ?? []).flatMap { artifact -> [String] in
                let entries = artifact["app"] as? [Any] ?? []
                // An entry can be followed by {"target": "Renamed.app"}.
                let renamed = entries.compactMap { ($0 as? [String: Any])?["target"] as? String }
                return renamed.isEmpty ? entries.compactMap { $0 as? String } : renamed
            }.map { URL(filePath: $0).lastPathComponent }
            return Package(manager: .cask, name: token, version: c["installed"] as? String ?? "",
                           summary: c["desc"] as? String ?? "", toolPath: tool,
                           location: prefix.appending(path: "Caskroom/\(token)"),
                           dependents: [], requested: true, appNames: apps, protectedReason: nil)
        }
        return formulaPackages + caskPackages
    }

    public static func npm(_ env: CleanerEnvironment) -> Listing {
        var listing = Listing()
        for tool in npmPaths(env) {
            // npm exits non-zero for harmless warnings, so go by whether the output parses.
            let out = env.run(tool, ["ls", "-g", "--depth=0", "--json"])
            let root = env.run(tool, ["root", "-g"]).text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let packages = parseNpm(out.stdout, tool: tool, root: URL(filePath: root)) else {
                listing.errors.append("npm: \(out.errorText)"); continue
            }
            listing.packages += packages
        }
        return listing
    }

    public static func parseNpm(_ data: Data, tool: String, root: URL) -> [Package]? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let deps = json["dependencies"] as? [String: [String: Any]] ?? [:]
        return deps.sorted { $0.key < $1.key }.map { name, info in
            let folder = root.appending(path: name)
            let manifest = (try? Data(contentsOf: folder.appending(path: "package.json")))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            return Package(manager: .npm, name: name, version: info["version"] as? String ?? "",
                           summary: manifest?["description"] as? String ?? "", toolPath: tool, location: folder,
                           dependents: [], requested: true, appNames: [],
                           protectedReason: ["npm", "corepack"].contains(name) ? "This comes with Node.js and is needed to manage packages." : nil)
        }
    }

    /// Marks apps that Homebrew installed.
    public static func linkCasks(_ apps: [InstalledApp], _ packages: [Package]) -> [InstalledApp] {
        let casks = packages.filter { $0.manager == .cask }
        return apps.map { app in
            var app = app
            app.caskToken = casks.first { $0.appNames.contains(app.url.lastPathComponent) }?.name
            return app
        }
    }
}
