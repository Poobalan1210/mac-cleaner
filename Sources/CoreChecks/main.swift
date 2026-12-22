import CleanerCore
import Foundation

// Usage: checks          fake folders only
//        checks survey   read-only look at this Mac
//        checks real     trashes and restores a dummy app in ~/Applications
let fm = FileManager.default
var failures = 0
func check(_ ok: Bool, _ what: String) { print(ok ? "  ok   \(what)" : "  FAIL \(what)"); if !ok { failures += 1 } }

func makeApp(_ dir: URL, _ name: String, _ id: String) {
    let contents = dir.appending(path: "\(name).app/Contents")
    try! fm.createDirectory(at: contents, withIntermediateDirectories: true)
    try! (["CFBundleIdentifier": id, "CFBundleName": name] as NSDictionary).write(to: contents.appending(path: "Info.plist"))
}
func exists(_ u: URL) -> Bool { (try? fm.attributesOfItem(atPath: u.path)) != nil }

func survey() {
    let env = CleanerEnvironment.live
    let brew = PackageManagers.brew(env), npm = PackageManagers.npm(env)
    let apps = PackageManagers.linkCasks(AppScanner.scan(env), brew.packages)
    print("apps \(apps.count), brew \(brew.packages.count), npm \(npm.packages.count), errors \(brew.errors + npm.errors)")
    for app in apps {
        print("\n\(app.name) [\(app.bundleID ?? "-")] cask=\(app.caskToken ?? "-") \(app.protectedReason ?? "")")
        for l in LeftoverFinder.find(for: app, installed: apps, env: env) {
            print("   \(l.confidence == .confident ? "[x]" : "[ ]") \(l.url.path.replacingOccurrences(of: env.home.path, with: "~")) (\(l.reason))")
        }
    }
    print("\nORPHANS")
    for g in OrphanScanner.scan(installed: apps, knownIDs: OrphanScanner.spotlightIDs(env), env: env) {
        print("\(g.owner)\(g.note == nil ? "" : " *related*")"); g.items.forEach { print("   \($0.url.path) (\($0.reason))") }
    }
    print("\nPACKAGES"); (brew.packages + npm.packages).forEach { print("\($0.manager.rawValue) \($0.name) \($0.version) \($0.blockedReason ?? "")") }
}

func real() {
    let env = CleanerEnvironment.live
    let id = "test.maccleaner.dummy", apps = env.home.appending(path: "Applications")
    let app = apps.appending(path: "MacCleaner Dummy.app")
    let cache = env.userLibrary.appending(path: "Caches/\(id)"), pref = env.userLibrary.appending(path: "Preferences/\(id).plist")
    for u in [app, cache, pref] where exists(u) { print("already exists: \(u.path)"); exit(1) }
    makeApp(apps, "MacCleaner Dummy", id)
    try! fm.createDirectory(at: cache, withIntermediateDirectories: true)
    try! Data("x".utf8).write(to: pref)
    let scanned = AppScanner.scan(env), found = scanned.first { $0.bundleID == id }!
    let left = LeftoverFinder.find(for: found, installed: scanned, env: env)
    check(Set(left.map(\.url.path)) == [cache.path, pref.path], "finds exactly the dummy's two files")
    let results = Remover.uninstall(found, leftovers: left, brew: nil, env: env)
    results.forEach { print("   ", $0.title, $0.outcome) }
    check(!exists(app) && !exists(cache) && !exists(pref), "all moved to the real Trash")
    for r in results { do { try Remover.restore(r) } catch { check(false, "restore \(r.title): \(error)") } }
    check(exists(app) && exists(cache) && exists(pref), "all restored from the Trash")
    for u in [app, cache, pref] { try? fm.removeItem(at: u) } // dummies made above
}

func fake() {
    let base = fm.temporaryDirectory.appending(path: "cleaner-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: base) }
    let home = base.appending(path: "home"), apps = base.appending(path: "Applications"), sys = base.appending(path: "SysLibrary")
    let trash = base.appending(path: "trash"), lib = home.appending(path: "Library")
    try! fm.createDirectory(at: trash, withIntermediateDirectories: true)
    @discardableResult func touch(_ root: URL, _ path: String, _ plist: NSDictionary? = nil) -> URL {
        let u = root.appending(path: path)
        try! fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let plist { try! plist.write(to: u) } else { try! Data("x".utf8).write(to: u) }
        return u
    }
    var running = false, stopped: [String] = [], commands: [[String]] = [], brewStatus: Int32 = 0
    var env = CleanerEnvironment(home: home, appDirectories: [apps], systemLibrary: sys,
        trash: { u in let t = trash.appending(path: UUID().uuidString); try fm.moveItem(at: u, to: t); return t },
        adminTrash: { _ in throw CleanerError("no admin") }, stopAgent: { stopped.append($0.lastPathComponent) },
        isRunning: { _ in running },
        run: { commands.append([$0] + $1); return .init(status: brewStatus, stdout: Data(), stderr: "brew said no") })

    makeApp(apps, "Kiro", "com.acme.kiro"); makeApp(apps, "Kiro CLI", "com.acme.kiro.cli"); makeApp(apps, "Shorty", "shorty.id")
    touch(apps, "Kiro.app/Contents/MacOS/h")
    let mine = [
        touch(lib, "Preferences/com.acme.kiro.plist"), touch(lib, "Caches/com.acme.kiro/f").deletingLastPathComponent(),
        touch(lib, "Preferences/ByHost/com.acme.kiro.ABC-123.plist"), touch(lib, "Saved Application State/com.acme.kiro.savedState"),
        touch(lib, "LaunchAgents/odd.name.plist", ["ProgramArguments": [apps.appending(path: "Kiro.app/Contents/MacOS/h").path]]),
        touch(sys, "PrivilegedHelperTools/com.acme.kiro.helper"),
    ]
    let maybe = [touch(lib, "Application Support/Kiro/f").deletingLastPathComponent(), touch(home, ".kiro/f").deletingLastPathComponent(),
                 touch(lib, "Group Containers/ABCDE12345.com.acme.kiro/f").deletingLastPathComponent()]
    let notMine = [
        touch(lib, "Preferences/com.acme.kiro.cli.plist"), touch(lib, "Application Support/Kiro CLI/f"),
        touch(lib, "Preferences/com.acme.kirogami.plist"), touch(lib, "Application Support/acme/f"),
        touch(home, "Documents/Kiro/f"), touch(home, ".ssh/id"), touch(lib, "Preferences/com.apple.dock.plist"),
    ]
    let all = AppScanner.scan(env), kiro = all.first { $0.name == "Kiro" }!
    let left = LeftoverFinder.find(for: kiro, installed: all, env: env)
    print("matching")
    check(Set(left.filter { $0.confidence == .confident }.map(\.url.path)) == Set(mine.map(\.path)), "confident matches are exactly the ID matches")
    check(Set(left.filter { $0.confidence == .possible }.map(\.url.path)) == Set(maybe.map(\.path)), "possible matches are exactly the name matches")
    touch(lib, "Caches/shorty.id.extra")
    let shorty = LeftoverFinder.find(for: all.first { $0.name == "Shorty" }!, installed: all, env: env)
    check(shorty.count == 1 && shorty[0].confidence == .possible, "short app IDs aren't trusted as a prefix")
    let twin = InstalledApp(url: apps.appending(path: "Old/Kiro.app"), name: "Kiro", names: ["Kiro"], bundleID: "com.acme.kiro", version: nil)
    check(LeftoverFinder.find(for: kiro, installed: all + [twin], env: env).allSatisfy { $0.confidence == .possible }, "nothing is preselected when a second copy exists")

    print("safeguards")
    running = true
    check(Remover.uninstall(kiro, leftovers: left, brew: nil, env: env)[0].failure != nil && exists(kiro.url), "refuses a running app")
    running = false
    let safari = InstalledApp(url: URL(filePath: "/Applications/Safari.app"), name: "Safari", names: [], bundleID: nil, version: nil)
    check(Remover.uninstall(safari, leftovers: [], brew: nil, env: env)[0].failure != nil, "refuses apps outside allowed folders")
    for bad in [home.appending(path: "Documents"), home.appending(path: "Documents/Kiro"), home.appending(path: ".ssh"), lib,
                lib.appending(path: "Preferences"), lib.appending(path: "Preferences/ByHost"), lib.appending(path: "Caches/../../Documents")] {
        let r = Remover.remove([Leftover(url: bad, confidence: .confident, reason: "", isBackground: false)], env: env)
        check(r.first?.failure != nil && exists(bad), "refuses \(bad.path.replacingOccurrences(of: home.path, with: "~"))")
    }
    let goodTrash = env.trash
    env.trash = { _ in throw CleanerError("denied") }
    let stuck = Remover.uninstall(kiro, leftovers: left, brew: nil, env: env)
    check(stuck.count == 1 && (mine + maybe).allSatisfy(exists), "keeps all data when the app can't be removed")
    env.trash = goodTrash
    var caskApp = kiro; caskApp.caskToken = "kiro"; brewStatus = 1
    check(Remover.uninstall(caskApp, leftovers: left, brew: "/b/brew", env: env).count == 1 && mine.allSatisfy(exists), "keeps all data when Homebrew fails")
    check(commands.last == ["/b/brew", "uninstall", "--cask", "kiro"], "Homebrew apps go through Homebrew")

    print("orphans")
    touch(lib, "Preferences/com.gone.tool.plist"); touch(sys, "Preferences/org.cups.printers.plist"); touch(lib, "LaunchAgents/x.plist", ["Program": "/nope/gone"])
    let groups = OrphanScanner.scan(installed: all, knownIDs: ["com.elsewhere.app"], env: env)
    check(Set(groups.map(\.owner)) == ["com.gone.tool", "com.acme.kirogami", "x"], "finds only files with no owner: \(groups.map(\.owner))")
    check(groups.first { $0.owner == "com.acme.kirogami" }?.note != nil, "warns when the developer has another app")

    print("removal")
    let results = Remover.uninstall(kiro, leftovers: left.filter { $0.confidence == .confident }, brew: nil, env: env)
    check(results.allSatisfy { $0.failure == nil } && !exists(kiro.url) && !mine.contains(where: exists), "removes the app and selected files")
    check((maybe + notMine).allSatisfy(exists), "leaves everything else alone")
    check(stopped == ["odd.name.plist"], "stops the background agent")
    for r in results { try! Remover.restore(r) }
    check(exists(kiro.url) && mine.allSatisfy(exists), "undo puts everything back")

    print("packages")
    let json = """
    {"formulae":[{"name":"a","full_name":"a","desc":"A","installed":[{"version":"1","installed_on_request":true,"runtime_dependencies":[{"full_name":"b"}]}]},
    {"name":"b","full_name":"b","desc":null,"installed":[{"version":"2","installed_on_request":false,"runtime_dependencies":[]}]}],
    "casks":[{"token":"kiro","desc":"K","installed":"3","artifacts":[{"app":["Kiro.app"]},{"zap":[]}]}]}
    """
    let pk = PackageManagers.parseBrew(Data(json.utf8), tool: "/b/brew", prefix: URL(filePath: "/b"))!
    check(pk.first { $0.name == "b" }?.dependents == ["a"], "knows what depends on a formula")
    let before = commands.count
    check(Remover.uninstall(pk.first { $0.name == "b" }!, env: env).failure != nil && commands.count == before, "won't remove a needed formula")
    check(PackageManagers.linkCasks(all, pk).first { $0.name == "Kiro" }?.caskToken == "kiro", "links apps to casks")
}

func fakeInstaller() {
    print("installer packages")
    let made = fm.temporaryDirectory.appending(path: "cleaner-pkg-\(UUID().uuidString)")
    try! fm.createDirectory(at: made, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: made) }
    let base = URL(filePath: String(cString: realpath(made.path, nil))), disk = base.appending(path: "disk"), trash = base.appending(path: "trash")
    try! fm.createDirectory(at: trash, withIntermediateDirectories: true)
    @discardableResult func put(_ path: String, _ plist: NSDictionary? = nil) -> URL {
        let u = disk.appending(path: path)
        try! fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let plist { try! plist.write(to: u) } else { try! Data("x".utf8).write(to: u) }
        return u
    }
    let files = [
        "com.t.one": ["usr", "usr/local", "usr/local/bin", "usr/local/bin/one", "usr/local/tool's dir", "usr/local/tool's dir/a", "usr/local/tool's dir/b",
                      "usr/local/lib", "usr/local/lib/mixed", "usr/local/lib/mixed/mine", "usr/local/lib/shared.txt", "usr/local/gone",
                      "Applications", "Applications/One.app", "Applications/One.app/Contents", "Applications/One.app/Icon\r", "private/etc/one.conf"],
        "com.t.two": ["usr/local/lib/shared.txt", "usr/local/bin", "usr/local/bin/two"],
        "com.t.driver": ["Library/D", "Library/D/x.dext"],
    ]
    for f in ["usr/local/bin/one", "usr/local/bin/two", "usr/local/tool's dir/a", "usr/local/tool's dir/b", "usr/local/tool's dir/__pycache__/c", "usr/local/lib/mixed/mine",
              "usr/local/lib/mixed/yours", "usr/local/lib/shared.txt", "Applications/One.app/Contents/new", "Applications/One.app/Icon\r", "private/etc/one.conf",
              "Library/D/x.dext/f", "private/var/db/receipts/com.t.one.bom", "private/var/db/receipts/com.t.one.plist"] { put(f) }
    put("Library/LaunchDaemons/one.plist", ["Program": "/usr/local/tool's dir/a"])
    try! fm.createSymbolicLink(atPath: disk.appending(path: "usr/local/bin/link").path, withDestinationPath: "../tool's dir/b")
    var running: [String] = [], scripts = 0, deny = false
    var env = CleanerEnvironment(home: base.appending(path: "home"), appDirectories: [], systemLibrary: disk.appending(path: "Library"),
        trash: { u in let t = trash.appending(path: u.lastPathComponent); try fm.moveItem(at: u, to: t); return t },
        adminTrash: { _ in }, stopAgent: { _ in }, isRunning: { _ in false }, run: { _, a in
            var text = ""
            switch a[0] {
            case "--pkgs": text = (files.keys + ["com.apple.pkg.X"]).joined(separator: "\n")
            case "--files": text = files[a[1]]!.joined(separator: "\n")
            default: return .init(status: 0, stdout: try! PropertyListSerialization.data(fromPropertyList:
                ["install-location": "/", "pkg-version": "1", "volume": "/", "install-time": 1], format: .xml, options: 0), stderr: "")
            }
            return .init(status: 0, stdout: Data(text.utf8), stderr: "")
        })
    env.root = disk
    env.runningPaths = { running }
    env.runAsAdmin = { script, _ in
        scripts += 1
        // The real script, unprivileged and on the fake disk. launchctl must not see it.
        return deny ? .init(status: 1, stdout: Data(), stderr: "User canceled. (-128)")
            : Shell.run("/bin/sh", ["-c", script.split(separator: "\n", omittingEmptySubsequences: false).filter { !$0.hasPrefix("/bin/launchctl") }.joined(separator: "\n")])
    }
    func tree() -> [String] { (fm.enumerator(atPath: disk.path)!.allObjects as! [String]).sorted() }
    let before = tree(), found = InstallerPackages.scan(env)
    check(found.map(\.id) == ["com.t.driver", "com.t.one", "com.t.two"], "lists third-party receipts only")
    let one = found[1]
    let expected = ["Applications/One.app", "Library/LaunchDaemons/one.plist", "usr/local/bin/link", "usr/local/bin/one",
                    "usr/local/lib/mixed/mine", "usr/local/tool's dir"]
    check(one.items.map { String($0.path.dropFirst(disk.path.count + 1)) } == expected, "picks only what the package owns: \(one.items.map(\.path))")
    check(one.sharedFolders.map(\.lastPathComponent) == ["mixed"], "reports the folder it keeps")
    check(found[0].blockedReason != nil && InstallerPackages.uninstall(found[0], env: env).failure != nil && scripts == 0, "refuses packages with drivers")
    // "one" owns the tool's folder and a link to it. "two" owns neither.
    let pip = PackageManagers.parsePip(Data(#"{"python":"3.12","packages":{"a":{"name":"a","installer":"pip"},"b":{"name":"b","installer":"pip"}}}"#.utf8),
                                       tool: disk.appending(path: "usr/local/bin/link").path)!
    check(InstallerPackages.warning(for: one, packages: pip) == "This removes Python 3.12 itself. 2 pip packages installed with it will stop working.", "warns when packages would break")
    check(InstallerPackages.warning(for: found[2], packages: pip) == nil, "no warning for unrelated packages")
    let linkOnly = InstallerPackage(id: "l", version: "", installed: nil, items: [disk.appending(path: "usr/local/bin/link")], receipt: [], sharedFolders: [], blockedReason: nil)
    check(InstallerPackages.warning(for: linkOnly, packages: pip) == nil, "no warning when only a shortcut goes")
    running = [disk.appending(path: "Applications/One.app").path]
    check(InstallerPackages.uninstall(one, env: env).failure != nil && scripts == 0, "refuses while its app is running")
    running = []; deny = true
    check(InstallerPackages.uninstall(one, env: env).failure == "Cancelled. Nothing was changed." && tree() == before, "cancelling the password changes nothing")
    deny = false
    put("Library/Developer/x")
    for bad in ["usr/local", "usr/local/bin", "Library/LaunchDaemons", "private/etc/one.conf", "Library/Developer/x"] {
        let p = InstallerPackage(id: "x", version: "", installed: nil, items: [disk.appending(path: bad)], receipt: [], sharedFolders: [], blockedReason: nil)
        check(InstallerPackages.uninstall(p, env: env).failure != nil, "refuses /\(bad)")
    }
    let base2 = tree()
    let done = InstallerPackages.uninstall(one, env: env)
    check(done.failure == nil && done.canRestore, "uninstalls: \(done.outcome)")
    let after = Set(tree())
    check(expected.allSatisfy { !after.contains($0) } && !after.contains("private/var/db/receipts/com.t.one.bom"), "moves its files and the receipt")
    check(["usr/local/bin/two", "usr/local/lib/shared.txt", "usr/local/lib/mixed/yours", "private/etc/one.conf"].allSatisfy(after.contains), "keeps everyone else's files")
    do { try Remover.restore(done, package: one, env: env) } catch { check(false, "restore: \(error)") }
    check(tree() == base2, "Put Back restores every file")
    check(((try? fm.contentsOfDirectory(atPath: env.staging.path)) ?? ["?"]).isEmpty, "leaves no empty folders behind")
}

func fakePython() {
    print("python")
    let json = """
    {"python":"3.12","managed":true,"packages":{
    "a":{"name":"A","version":"1","installer":"pip","requested":true,"needs":["b"],"size":5},
    "b":{"name":"b","version":"1","installer":"pip","requested":false,"needs":[]},
    "x":{"name":"x","version":"1","installer":"pip","needs":["y"]},"y":{"name":"y","version":"1","installer":"uv","needs":["x"]},
    "c":{"name":"c","version":"1","installer":"brew","needs":[]},"pip":{"name":"pip","version":"1","installer":"pip","needs":[]}}}
    """
    let p = Dictionary(uniqueKeysWithValues: PackageManagers.parsePip(Data(json.utf8), tool: "/py")!.map { ($0.name, $0) })
    check(p["b"]?.dependents == ["A"] && p["b"]?.blockedReason != nil, "won't remove a package another one needs")
    check(p["x"]?.blockedReason == nil && p["y"]?.blockedReason == nil, "packages that need each other can still be removed")
    check(p["c"]?.blockedReason != nil && p["pip"]?.blockedReason != nil, "protects pip and Homebrew's packages")
    check(p["A"]?.uninstallArguments == ["-m", "pip", "uninstall", "--yes", "--break-system-packages", "A"], "uses the right pip command")
    let x = PackageManagers.parsePipx(Data(#"{"venvs":{"black":{"metadata":{"main_package":{"package":"black","package_version":"24","apps":["black","blackd"]}}}}}"#.utf8), tool: "/pipx", venvs: "/v")!
    check(x[0].version == "24" && x[0].location?.path == "/v/black" && x[0].uninstallArguments == ["uninstall", "black"], "reads pipx's list")
}

/// Removes one package from the given Python. Meant for a throwaway virtual environment.
func realPip(_ python: String, _ name: String) {
    let env = CleanerEnvironment.live
    let found = PackageManagers.pip(python: python, env)
    guard let p = found.packages.first(where: { $0.name == name }) else { return check(false, "finds \(name): \(found.errors)") }
    check(true, "finds \(name) \(p.version), \(p.knownSize ?? -1) bytes, \(p.origin ?? "")")
    check(Remover.uninstall(p, env: env).failure == nil, "uninstalls it")
    check(!PackageManagers.pip(python: python, env).packages.contains { $0.name == name }, "it's gone")
}

func surveyPackages() {
    let env = CleanerEnvironment.live
    print("pythons \(PackageManagers.pythonPaths(env))")
    for l in [PackageManagers.pip(env), PackageManagers.pipx(env)] {
        print("\(l.packages.count) packages, errors \(l.errors)")
        for p in l.packages { print("  \(p.origin ?? "") \(p.name) \(p.version) \((p.knownSize ?? 0) / 1024) KB \(p.requested ? "" : "dep") \(p.blockedReason ?? "")") }
    }
    for p in InstallerPackages.scan(env) {
        print("\n\(p.id) \(p.version) items \(p.items.count) \(p.blockedReason ?? "")")
        if let w = InstallerPackages.warning(for: p, packages: PackageManagers.pip(env).packages) { print("   WARNING \(w)") }
        p.items.prefix(25).forEach { print("   - \($0.path)") }
        p.sharedFolders.prefix(8).forEach { print("   kept \($0.path)") }
    }
}

func fakeCleanUp() {
    let made = fm.temporaryDirectory.appending(path: "cleaner-junk-\(UUID().uuidString)")
    try! fm.createDirectory(at: made, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: made) }
    let base = URL(filePath: String(cString: realpath(made.path, nil))), home = base.appending(path: "home"), trash = base.appending(path: "trash")
    try! fm.createDirectory(at: trash, withIntermediateDirectories: true)
    @discardableResult func put(_ path: String, bytes: Int = 1) -> URL {
        let u = home.appending(path: path)
        try! fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! Data(repeating: 1, count: bytes).write(to: u)
        return u
    }
    var commands: [[String]] = [], disabled: Set<String> = [], admin = 0
    var env = CleanerEnvironment(home: home, appDirectories: [], systemLibrary: base.appending(path: "SysLibrary"),
        trash: { u in let t = trash.appending(path: UUID().uuidString); try fm.moveItem(at: u, to: t); return t },
        adminTrash: { _ in throw CleanerError("no") }, stopAgent: { _ in }, isRunning: { _ in false }, run: { _, a in
            commands.append(a)
            if a[0] == "disable" { disabled.insert(a[1].components(separatedBy: "/").last!) }
            if a[0] == "enable" { disabled.remove(a[1].components(separatedBy: "/").last!) }
            let text = a[0] == "print-disabled" ? disabled.map { "\t\t\"\($0)\" => disabled" }.joined(separator: "\n") : ""
            return .init(status: a[0] == "bootout" ? 3 : 0, stdout: Data(text.utf8), stderr: "")
        })
    env.runningApps = { [RunningApp(name: "Busy App", bundleID: "com.busy.app")] }
    env.runAsAdmin = { _, _ in admin += 1; return .init(status: 1, stdout: Data(), stderr: "User canceled. (-128)") }

    print("junk")
    for f in ["Library/Caches/com.idle.app/f", "Library/Caches/com.busy.app/f", "Library/Caches/com.apple.Safari/f", "Library/Caches/CloudKit/f",
              "Library/Caches/JetBrains/IDEA/LocalHistory/f", "Library/Logs/idle.log", "Library/Logs/DiagnosticReports/idle.ips",
              ".cache/huggingface/f", ".cache/uv/f", ".npm/_cacache/f", ".npm/keep", ".m2/repository/f", "Documents/f"] { put(f) }
    let items = JunkScanner.scan(env).flatMap(\.items)
    func names(_ c: Confidence) -> Set<String> { Set(items.filter { $0.confidence == c }.map(\.url.lastPathComponent)) }
    check(names(.confident) == ["com.idle.app", "uv", "_cacache", "idle.log", "idle.ips"], "Select All covers only safe junk: \(names(.confident).sorted())")
    check(names(.possible) == ["com.busy.app", "JetBrains", "huggingface", "repository"], "warns about running apps, Local History and models")
    for bad in ["Library/Caches", "Library/Logs/DiagnosticReports", ".npm", ".npm/keep", "Documents", "Documents/f", ".cache"] {
        let r = JunkScanner.remove([Leftover(url: home.appending(path: bad), confidence: .confident, reason: "", isBackground: false)], env: env)
        check(r[0].failure != nil && exists(home.appending(path: bad)), "junk cleaner refuses ~/\(bad)")
    }
    let removed = JunkScanner.remove(items.filter { $0.confidence == .confident }, env: env)
    check(removed.allSatisfy { $0.failure == nil } && exists(home.appending(path: "Library/Caches/JetBrains/IDEA/LocalHistory/f")), "removes only what was selected")
    removed.forEach { try! Remover.restore($0) }
    check(items.allSatisfy { exists($0.url) }, "Put Back restores junk")

    print("large files")
    for f in ["Downloads/big.iso", "Projects/a/data.bin", "Projects/a/node_modules/x/big", ".hidden/big", "Library/big", "Projects/.git/big",
              "Pictures/P.photoslibrary/big", "Desktop/X.app/Contents/big"] { put(f, bytes: 200_000) }
    put("Downloads/small", bytes: 10)
    try! fm.createSymbolicLink(at: home.appending(path: "Downloads/link"), withDestinationURL: home.appending(path: "Library"))
    let large = LargeFileScanner.scan(env, minimum: 100_000)
    check(Set(large.map(\.item.url.lastPathComponent)) == ["big.iso", "data.bin"], "finds only your own large files: \(large.map(\.item.url.lastPathComponent))")
    for bad in ["Library/big", ".hidden/big", "Projects/.git/big", "Pictures/P.photoslibrary", "Pictures/P.photoslibrary/big", "Downloads", "Desktop/X.app", "Downloads/link/big"] {
        let u = home.appending(path: bad)
        let r = LargeFileScanner.remove([LargeFile(item: Leftover(url: u, confidence: .possible, reason: "", isBackground: false), size: 1, lastUsed: .now)], env: env)
        check(r[0].failure != nil && exists(u), "large files refuses ~/\(bad)")
    }
    let r = LargeFileScanner.remove(large, env: env)
    check(r.allSatisfy { $0.failure == nil && $0.canRestore } && !large.contains { exists($0.item.url) }, "removes selected large files")

    print("startup items")
    func agent(_ folder: URL, _ label: String, _ program: String) {
        try! fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try! (["Label": label, "ProgramArguments": [program]] as NSDictionary).write(to: folder.appending(path: "\(label.filter { $0 != "/" }).plist"))
    }
    agent(env.userLibrary.appending(path: "LaunchAgents"), "com.t.agent", "/bin/sleep")
    agent(env.userLibrary.appending(path: "LaunchAgents"), "com.t.gone", "/nope/x")
    agent(env.userLibrary.appending(path: "LaunchAgents"), "com.apple.thing", "/bin/sleep")
    agent(env.userLibrary.appending(path: "LaunchAgents"), "x'; rm /", "/bin/sleep")
    agent(env.systemLibrary.appending(path: "LaunchDaemons"), "com.t.daemon", "/bin/sleep")
    var startup = StartupItems.scan(env)
    check(startup.map(\.label) == ["com.t.agent", "com.t.daemon", "com.t.gone"], "skips Apple's items and unsafe labels: \(startup.map(\.label))")
    check(startup.allSatisfy(\.enabled) && startup[2].programMissing && !startup[0].programMissing, "shows state and missing programs")
    do { try StartupItems.set(startup[0], enabled: false, env: env) } catch { check(false, "turns off: \(error)") }
    startup = StartupItems.scan(env)
    check(!startup[0].enabled && exists(startup[0].plist) && commands.contains(["disable", "gui/\(getuid())/com.t.agent"]) && admin == 0, "turns off without deleting or a password")
    try? StartupItems.set(startup[0], enabled: true, env: env)
    check(StartupItems.scan(env)[0].enabled, "turns back on")
    do { try StartupItems.set(startup[1], enabled: false, env: env); check(false, "daemon needs a password") } catch {
        check(admin == 1 && error.localizedDescription == "Cancelled. Nothing was changed.", "daemon needs a password, and cancelling is safe")
    }
}

func fakeDuplicates() {
    print("duplicates")
    let made = fm.temporaryDirectory.appending(path: "cleaner-dup-\(UUID().uuidString)")
    try! fm.createDirectory(at: made, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: made) }
    let base = URL(filePath: String(cString: realpath(made.path, nil))), home = base.appending(path: "home"), trash = base.appending(path: "trash")
    try! fm.createDirectory(at: trash, withIntermediateDirectories: true)
    let same = Data(repeating: 7, count: 400_000)
    var middle = same; middle[200_000] = 8 // Same size, start and end, but not the same file.
    @discardableResult func put(_ path: String, _ data: Data) -> URL {
        let u = home.appending(path: path)
        try! fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! data.write(to: u)
        return u
    }
    let down = put("Downloads/a.bin", same), desk = put("Desktop/b.bin", same), docs = put("Documents/c.bin", same)
    put("Documents/almost.bin", middle)
    for p in ["Library/x.bin", ".hidden/x.bin", "Projects/app/x.bin", "Projects/node_modules/x.bin", "Pictures/P.photoslibrary/x.bin", "Work/venv/lib/x.bin", "Work/venv/pyvenv.cfg"] { put(p, same) }
    put("Projects/app/.git/HEAD", Data())
    put("Documents/tiny1", Data([1])); put("Documents/tiny2", Data([1]))
    try! fm.linkItem(at: docs, to: home.appending(path: "Documents/hardlink.bin"))
    let env = CleanerEnvironment(home: home, appDirectories: [], systemLibrary: base.appending(path: "Sys"),
        trash: { u in let t = trash.appending(path: UUID().uuidString); try fm.moveItem(at: u, to: t); return t },
        adminTrash: { _ in throw CleanerError("no") }, stopAgent: { _ in }, isRunning: { _ in false },
        run: { _, _ in .init(status: 0, stdout: Data(), stderr: "") })
    func scan() -> [DuplicateGroup] { DuplicateScanner.scan(env, minimum: 1000) }
    let groups = scan()
    check(groups.count == 1 && groups[0].copies.count == 3, "matches exact contents only: \(groups.map { $0.copies.map(\.url.lastPathComponent) })")
    guard let group = groups.first, group.copies.count == 3 else { return }
    check(group.copies[0].url.deletingLastPathComponent().lastPathComponent == "Documents" && group.copies[2].url == down, "suggests keeping the filed copy, not Downloads")
    let everything = DuplicateScanner.remove(Set(group.copies.map(\.id)), from: groups, env: env)
    check(everything.allSatisfy { $0.failure != nil } && group.copies.allSatisfy { exists($0.url) }, "refuses to remove every copy")
    try! middle.write(to: desk)
    let changed = DuplicateScanner.remove([desk.path], from: groups, env: env)
    check(changed[0].failure != nil && exists(desk), "refuses a file that changed since the scan")
    let onlyChangedLeft = DuplicateScanner.remove([group.copies[0].id, down.path], from: groups, env: env)
    check(onlyChangedLeft.allSatisfy { $0.failure != nil } && exists(down), "won't count a changed file as the copy that stays")
    let ok = DuplicateScanner.remove([down.path], from: groups, env: env)
    check(ok.count == 1 && ok[0].failure == nil && !exists(down) && exists(docs), "removes only the chosen copy")
    try! Remover.restore(ok[0])
    check(exists(down), "Put Back restores it")
    check(DuplicateScanner.scan(env, minimum: 1000, cancelled: { true }).isEmpty, "stops when asked")
}

func surveyDuplicates() {
    let start = Date(), groups = DuplicateScanner.scan(.live)
    print("\(groups.count) sets, \(groups.reduce(0) { $0 + $1.size * Int64($1.copies.count - 1) } / 1_000_000) MB extra, \(Int(Date().timeIntervalSince(start)))s")
    for g in groups.prefix(12) { print("  \(g.size / 1_000_000) MB"); g.copies.prefix(4).forEach { print("     \($0.url.path)") } }
}

/// Turns a throwaway agent of our own off and on with the real launchctl.
func realStartup() {
    let env = CleanerEnvironment.live, label = "test.maccleaner.agent"
    let plist = env.userLibrary.appending(path: "LaunchAgents/\(label).plist")
    guard !exists(plist) else { return check(false, "already exists: \(plist.path)") }
    try! (["Label": label, "ProgramArguments": ["/bin/sleep", "120"], "RunAtLoad": true] as NSDictionary).write(to: plist)
    let target = "gui/\(getuid())/\(label)"
    defer { _ = env.run("/bin/launchctl", ["bootout", target]); try? fm.removeItem(at: plist) }
    func loaded() -> Bool { env.run("/bin/launchctl", ["print", target]).status == 0 }
    func item() -> StartupItem { StartupItems.scan(env).first { $0.label == label }! }
    _ = env.run("/bin/launchctl", ["bootstrap", "gui/\(getuid())", plist.path])
    check(item().enabled && loaded(), "starts on and running")
    do {
        try StartupItems.set(item(), enabled: false, env: env); Thread.sleep(forTimeInterval: 1)
        check(!item().enabled && !loaded(), "turned off and stopped")
        try StartupItems.set(item(), enabled: true, env: env); Thread.sleep(forTimeInterval: 1)
        check(item().enabled && loaded(), "turned on and running again")
    } catch { check(false, "\(error)") }
}

func surveyCleanUp() {
    let env = CleanerEnvironment.live
    for g in JunkScanner.scan(env) {
        let rows = g.items.map { ($0, Disk.size(of: $0.url)) }.sorted { $0.1 > $1.1 }
        print("\n\(g.title): \(rows.reduce(0) { $0 + $1.1 } / 1_000_000) MB, \(rows.count) items")
        for (i, s) in rows { print("  \(i.confidence == .possible ? "!" : " ") \(s / 1_000_000) MB \(i.url.path.replacingOccurrences(of: env.home.path, with: "~")) (\(i.reason))") }
    }
    print("\nstartup"); for i in StartupItems.scan(env) { print("  \(i.enabled ? "on " : "off") \(i.name) [\(i.label)] \(i.scope) missing=\(i.programMissing)") }
}

func surveyLarge() {
    let start = Date(), files = LargeFileScanner.scan(.live, minimum: 50_000_000)
    print("\(files.count) files, \(files.reduce(0) { $0 + $1.size } / 1_000_000) MB, \(Int(Date().timeIntervalSince(start)))s")
    for f in files.prefix(25) { print("  \(f.size / 1_000_000) MB \(f.item.url.path) (\(f.item.reason))") }
}

switch CommandLine.arguments.dropFirst().first {
case "survey": survey()
case "real": real()
case "packages": surveyPackages()
case "cleanup": surveyCleanUp()
case "large": surveyLarge()
case "startup": realStartup()
case "duplicates": surveyDuplicates()
case "pip": realPip(CommandLine.arguments[2], CommandLine.arguments[3])
default: fake(); fakeInstaller(); fakePython(); fakeCleanUp(); fakeDuplicates()
}
if failures > 0 { print("\(failures) failed"); exit(1) }
