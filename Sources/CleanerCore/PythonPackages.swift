import Foundation

extension PackageManagers {
    /// Pythons whose packages can be managed. Apple's /usr/bin/python3 is left out on purpose.
    public static func pythonPaths(_ env: CleanerEnvironment) -> [String] {
        var folders = ["/opt/homebrew/bin", "/usr/local/bin"].map { URL(filePath: $0) }
        folders += Disk.children(of: URL(filePath: "/Library/Frameworks/Python.framework/Versions")).map { $0.appending(path: "bin") }
        folders += Disk.children(of: env.home.appending(path: ".pyenv/versions")).map { $0.appending(path: "bin") }
        var seen: Set<String> = [], result: [String] = []
        for file in folders.flatMap(Disk.children)
        where file.lastPathComponent.range(of: #"^python3(\.\d+)?$"#, options: .regularExpression) != nil {
            let real = file.resolvingSymlinksInPath().path
            guard FileManager.default.isExecutableFile(atPath: real), seen.insert(real).inserted else { continue }
            result.append(file.path)
        }
        return result
    }

    /// Asks Python itself, because it knows who installed each package and which markers apply.
    static let pipScript = #"""
    import importlib.metadata as M, json, os, re, sys, sysconfig
    try:
        from pip._vendor.packaging.requirements import Requirement
    except ImportError:
        Requirement = None
    norm = lambda n: re.sub(r"[-_.]+", "-", n).lower()
    def needs(d):
        for r in d.requires or []:
            try:
                q = Requirement(r)
                if q.marker is None or q.marker.evaluate({"extra": ""}): yield norm(q.name)
            except Exception:
                pass
    def size(d):
        n = 0
        for f in d.files or []:
            try: n += os.lstat(d.locate_file(f)).st_blocks * 512
            except OSError: pass
        return n
    out = {}
    for d in M.distributions():
        name = d.metadata["Name"]
        if not name or norm(name) in out: continue
        out[norm(name)] = {"name": name, "version": d.version, "summary": d.metadata["Summary"] or "",
            "installer": (d.read_text("INSTALLER") or "").strip(), "requested": d.read_text("REQUESTED") is not None,
            "folder": str(d.locate_file("")), "size": size(d), "needs": sorted(set(needs(d)))}
    managed = os.path.exists(os.path.join(sysconfig.get_path("stdlib"), "EXTERNALLY-MANAGED"))
    print(json.dumps({"python": "%d.%d" % sys.version_info[:2], "managed": managed, "packages": out}))
    """#

    public static func pip(_ env: CleanerEnvironment) -> Listing {
        var listing = Listing()
        for tool in pythonPaths(env) {
            let one = pip(python: tool, env)
            listing.packages += one.packages
            listing.errors += one.errors
        }
        return listing
    }

    public static func pip(python tool: String, _ env: CleanerEnvironment) -> Listing {
        let out = env.run(tool, ["-c", pipScript])
        guard out.status == 0, let packages = parsePip(out.stdout, tool: tool) else {
            return Listing(errors: ["\(tool): \(out.errorText)"])
        }
        return Listing(packages: packages)
    }

    public static func parsePip(_ data: Data, tool: String) -> [Package]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = root["packages"] as? [String: [String: Any]] else { return nil }
        let needs = entries.mapValues { Set($0["needs"] as? [String] ?? []) }
        let python = "Python \(root["python"] as? String ?? "")"
        return entries.sorted { $0.key < $1.key }.map { key, info in
            let name = info["name"] as? String ?? key
            let installer = info["installer"] as? String ?? ""
            // Two packages that need each other must not block each other forever.
            let dependents = needs.filter { $0.key != key && $0.value.contains(key) && !needs[key]!.contains($0.key) }
                .keys.compactMap { entries[$0]?["name"] as? String }.sorted()
            var reason: String?
            if key == "pip" { reason = "This is the tool that manages the other packages." }
            else if installer == "brew" { reason = "Homebrew installed this. Remove it in the Homebrew section." }
            else if !["pip", "uv"].contains(installer) { reason = "pip didn't install this, so pip may not remove it cleanly." }
            var package = Package(manager: .pip, name: name, version: info["version"] as? String ?? "",
                                  summary: info["summary"] as? String ?? "", toolPath: tool,
                                  location: (info["folder"] as? String).map { URL(filePath: $0) }, dependents: dependents,
                                  requested: info["requested"] as? Bool ?? true, appNames: [], protectedReason: reason)
            package.origin = python
            package.knownSize = (info["size"] as? NSNumber)?.int64Value
            package.externallyManaged = root["managed"] as? Bool ?? false
            return package
        }
    }

    public static func pipx(_ env: CleanerEnvironment) -> Listing {
        let candidates = ["/opt/homebrew/bin/pipx", "/usr/local/bin/pipx", env.home.appending(path: ".local/bin/pipx").path]
        guard let tool = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return Listing() }
        let out = env.run(tool, ["list", "--json"])
        let folder = env.run(tool, ["environment", "--value", "PIPX_LOCAL_VENVS"]).text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let packages = parsePipx(out.stdout, tool: tool, venvs: folder) else { return Listing(errors: ["pipx: \(out.errorText)"]) }
        return Listing(packages: packages)
    }

    public static func parsePipx(_ data: Data, tool: String, venvs: String) -> [Package]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = root["venvs"] as? [String: [String: Any]] else { return nil }
        return entries.sorted { $0.key < $1.key }.map { name, venv in
            let main = (venv["metadata"] as? [String: Any])?["main_package"] as? [String: Any] ?? [:]
            let commands = main["apps"] as? [String] ?? []
            return Package(manager: .pipx, name: name, version: main["package_version"] as? String ?? "",
                           summary: commands.isEmpty ? "" : "Commands: \(commands.joined(separator: ", "))", toolPath: tool,
                           location: venvs.isEmpty ? nil : URL(filePath: venvs).appending(path: name),
                           dependents: [], requested: true, appNames: [], protectedReason: nil)
        }
    }
}
