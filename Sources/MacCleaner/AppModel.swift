import AppKit
import CleanerCore
import SwiftUI

enum Section: String, CaseIterable, Identifiable {
    case apps = "Applications", homebrew = "Homebrew", npm = "npm", python = "Python", installers = "Installer packages", orphans = "Leftover files"
    case junk = "Junk files", large = "Large files", duplicates = "Duplicates", startup = "Startup items"
    static let uninstall: [Section] = [.apps, .homebrew, .npm, .python, .installers]
    static let cleanUp: [Section] = [.orphans, .junk, .large, .duplicates, .startup]
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .apps: return "square.grid.2x2"
        case .homebrew: return "mug"
        case .npm: return "shippingbox"
        case .python: return "chevron.left.forwardslash.chevron.right"
        case .installers: return "archivebox"
        case .orphans: return "doc.badge.clock"
        case .junk: return "trash"
        case .large: return "externaldrive"
        case .duplicates: return "doc.on.doc"
        case .startup: return "power"
        }
    }
    var managers: Set<Package.Manager> {
        switch self {
        case .homebrew: return [.formula, .cask]
        case .npm: return [.npm]
        case .python: return [.pip, .pipx]
        default: return []
        }
    }
}

struct Report: Identifiable {
    let id = UUID()
    var results: [RemovalResult]
    var command: String?
    var installer: InstallerPackage?
}

@MainActor
final class AppModel: ObservableObject {
    let env = CleanerEnvironment.live

    @Published var section: Section = .apps { didSet { search = "" } }
    @Published var search = ""
    @Published var sortBySize = false
    @Published var selectedApp: String?
    @Published var selectedPackage: String?
    @Published var selectedInstaller: String?

    @Published private(set) var apps: [InstalledApp] = []
    @Published private(set) var packages: [Package] = []
    @Published private(set) var installers: [InstallerPackage] = []
    @Published private(set) var orphans: [OrphanGroup] = []
    @Published private(set) var sizes: [String: Int64] = [:]
    @Published private(set) var errors: [String] = []
    @Published private(set) var loading = false
    @Published private(set) var scanningOrphans = false
    @Published private(set) var orphansScanned = false
    @Published private(set) var working = false
    @Published private(set) var hasFullDiskAccess = true

    @Published private(set) var leftovers: [Leftover] = []
    @Published private(set) var findingLeftovers = false
    @Published var checked: Set<String> = []
    @Published var checkedOrphans: Set<String> = []
    @Published var report: Report?

    @Published private(set) var junk: [JunkGroup] = []
    @Published private(set) var scanningJunk = false
    @Published private(set) var junkScanned = false
    @Published var checkedJunk: Set<String> = []

    @Published private(set) var largeFiles: [LargeFile] = []
    @Published private(set) var goneFiles: Set<String> = []
    @Published private(set) var scanningLarge = false
    @Published private(set) var largeScanned = false
    @Published var checkedLarge: Set<String> = []
    @Published var minimumSize: Int64 = 100_000_000
    @Published var unusedMonths = 0

    @Published private(set) var duplicates: [DuplicateGroup] = []
    @Published private(set) var goneCopies: Set<String> = []
    @Published private(set) var duplicatesScanned = false
    @Published private(set) var duplicateScan: Task<[DuplicateGroup], Never>?
    @Published var checkedCopies: Set<String> = []

    @Published private(set) var startupItems: [StartupItem] = []
    @Published private(set) var changingStartup: String?
    @Published var startupError: String?

    private var sizing: Task<Void, Never>?

    func refresh() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        checkAccess()
        let env = env
        async let scanned = Task.detached { AppScanner.scan(env) }.value
        async let brew = Task.detached { PackageManagers.brew(env) }.value
        async let npm = Task.detached { PackageManagers.npm(env) }.value
        async let pip = Task.detached { PackageManagers.pip(env) }.value
        async let pipx = Task.detached { PackageManagers.pipx(env) }.value
        async let receipts = Task.detached { InstallerPackages.scan(env) }.value
        let (a, b, n, p, x) = await (scanned, brew, npm, pip, pipx)
        installers = await receipts
        apps = PackageManagers.linkCasks(a, b.packages)
        packages = b.packages + n.packages + p.packages + x.packages
        errors = b.errors + n.errors + p.errors + x.errors
        if let s = selectedApp, !apps.contains(where: { $0.id == s }) { selectedApp = nil }
        if let s = selectedPackage, !packages.contains(where: { $0.id == s }) { selectedPackage = nil }
        if let s = selectedInstaller, !installers.contains(where: { $0.id == s }) { selectedInstaller = nil }
        measureAll()
    }

    func checkAccess() {
        let probe = open(env.home.appending(path: "Library/Application Support/com.apple.TCC/TCC.db").path, O_RDONLY)
        hasFullDiskAccess = probe >= 0
        if probe >= 0 { close(probe) }
    }

    private func measureAll() {
        sizing?.cancel()
        let work = apps.map { ($0.id, $0.url) } + packages.compactMap { p in
            p.knownSize == nil ? p.location.map { (p.id, $0) } : nil
        }
        for p in packages { if let size = p.knownSize { sizes[p.id] = size } }
        let installers = installers
        sizing = Task {
            await measure(work)
            for package in installers where !Task.isCancelled {
                let size = await Task.detached(priority: .utility) { package.items.reduce(0) { $0 + Disk.size(of: $1) } }.value
                sizes[package.id] = size
            }
        }
    }

    /// Sizes four items at a time so the disk stays responsive.
    private func measure(_ work: [(String, URL)]) async {
        await withTaskGroup(of: (String, Int64).self) { group in
            var next = work.makeIterator()
            func add() { if let (id, url) = next.next(), !Task.isCancelled { group.addTask(priority: .utility) { (id, Disk.size(of: url)) } } }
            for _ in 0..<4 { add() }
            for await (id, size) in group { sizes[id] = size; add() }
        }
    }

    // MARK: Lists

    var currentApp: InstalledApp? { apps.first { $0.id == selectedApp } }
    var currentPackage: Package? { packages.first { $0.id == selectedPackage } }

    var currentInstaller: InstallerPackage? { installers.first { $0.id == selectedInstaller } }

    var visibleApps: [InstalledApp] {
        order(apps.filter { $0.protectedReason == nil && matches([$0.name, $0.bundleID ?? ""]) })
    }
    var visiblePackages: [Package] {
        order(packages.filter { section.managers.contains($0.manager) && matches([$0.name, $0.summary]) })
    }
    var visibleInstallers: [InstallerPackage] { order(installers.filter { matches([$0.id] + $0.items.map(\.path)) }) }
    var visibleOrphans: [OrphanGroup] {
        orphans.filter { matches([$0.owner] + $0.items.map(\.url.lastPathComponent)) }
    }
    private func matches(_ texts: [String]) -> Bool {
        search.isEmpty || texts.contains { $0.localizedCaseInsensitiveContains(search) }
    }
    private func order<T: Identifiable>(_ items: [T]) -> [T] where T.ID == String {
        sortBySize ? items.sorted { (sizes[$0.id] ?? 0) > (sizes[$1.id] ?? 0) } : items
    }

    // MARK: App removal

    func findLeftovers() async {
        leftovers = []; checked = []
        guard let app = currentApp else { return }
        findingLeftovers = true
        let env = env, apps = apps
        let found = await Task.detached { LeftoverFinder.find(for: app, installed: apps, env: env) }.value
        guard selectedApp == app.id, !Task.isCancelled else { return }
        leftovers = found
        checked = Set(found.filter { $0.confidence == .confident }.map(\.id))
        findingLeftovers = false
        await measure(found.map { ($0.id, $0.url) })
    }

    var selectedSize: Int64 {
        (selectedApp.flatMap { sizes[$0] } ?? 0) + checked.reduce(0) { $0 + (sizes[$1] ?? 0) }
    }

    func quit(_ app: InstalledApp) {
        CleanerEnvironment.runningInstances(of: app).forEach { $0.terminate() }
    }

    func uninstallCurrentApp() async {
        guard let app = currentApp else { return }
        let items = leftovers.filter { checked.contains($0.id) }
        let command = app.caskToken.map { "brew uninstall --cask \($0)" }
        await perform(command: command) { env in
            Remover.uninstall(app, leftovers: items, brew: PackageManagers.brewPath(), env: env)
        }
    }

    func uninstallCurrentPackage() async {
        guard let package = currentPackage else { return }
        await perform(command: package.command) { env in [Remover.uninstall(package, env: env)] }
    }

    func uninstallCurrentInstaller() async {
        guard let package = currentInstaller else { return }
        await perform(command: nil, installer: package) { env in [InstallerPackages.uninstall(package, env: env)] }
    }

    // MARK: Orphans

    func scanOrphans() async {
        guard !scanningOrphans else { return }
        scanningOrphans = true
        checkedOrphans = []
        let env = env
        orphans = await Task.detached {
            OrphanScanner.scan(installed: AppScanner.scan(env), knownIDs: OrphanScanner.spotlightIDs(env), env: env)
        }.value
        scanningOrphans = false
        orphansScanned = true
        await measure(orphans.flatMap(\.items).map { ($0.id, $0.url) })
    }

    // Only what's on screen is ever removed, so a search can't hide a selected file.
    var selectedOrphans: [Leftover] { visibleOrphans.flatMap(\.items).filter { checkedOrphans.contains($0.id) } }
    var selectedJunk: [Leftover] { visibleJunk.flatMap(\.items).filter { checkedJunk.contains($0.id) } }
    var selectedLarge: [LargeFile] { visibleLarge.filter { checkedLarge.contains($0.id) } }

    var visibleJunk: [JunkGroup] {
        junk.compactMap { group in
            let items = group.items.filter { matches([$0.url.lastPathComponent, $0.reason]) }
                .sorted { (sizes[$0.id] ?? 0) > (sizes[$1.id] ?? 0) }
            return items.isEmpty ? nil : JunkGroup(title: group.title, help: group.help, items: items)
        }
    }
    var visibleLarge: [LargeFile] {
        let cutoff = unusedMonths == 0 ? Date.distantFuture : Calendar.current.date(byAdding: .month, value: -unusedMonths, to: .now)!
        return largeFiles.filter { $0.size >= minimumSize && $0.lastUsed < cutoff && !goneFiles.contains($0.id) && matches([$0.item.url.path]) }
    }
    var visibleStartup: [StartupItem] { startupItems.filter { matches([$0.name, $0.label]) } }

    func totalSize(_ items: [Leftover]) -> Int64 { items.reduce(0) { $0 + (sizes[$1.id] ?? 0) } }

    func scanJunk() async {
        guard !scanningJunk else { return }
        scanningJunk = true
        checkedJunk = []
        let env = env
        junk = await Task.detached { JunkScanner.scan(env) }.value
        junkScanned = true
        await measure(junk.flatMap(\.items).map { ($0.id, $0.url) })
        scanningJunk = false
    }

    func removeJunk() async {
        let items = selectedJunk
        await perform(command: nil) { env in JunkScanner.remove(items, env: env) }
    }

    func scanLarge() async {
        guard !scanningLarge else { return }
        scanningLarge = true
        checkedLarge = []
        let env = env
        largeFiles = await Task.detached(priority: .utility) { LargeFileScanner.scan(env, minimum: 50_000_000) }.value
        goneFiles = []
        for file in largeFiles { sizes[file.id] = file.size }
        largeScanned = true
        scanningLarge = false
    }

    func removeLarge() async {
        let files = selectedLarge
        await perform(command: nil) { env in LargeFileScanner.remove(files, env: env) }
    }

    // MARK: Duplicates

    /// Groups that still have at least two copies. A search shows whole groups, so every copy stays in view.
    var visibleDuplicates: [DuplicateGroup] {
        duplicates.compactMap { group in
            let left = group.copies.filter { !goneCopies.contains($0.id) }
            guard left.count > 1, matches(left.map(\.url.path)) else { return nil }
            return DuplicateGroup(id: group.id, size: group.size, copies: left)
        }
    }
    var selectedCopies: Set<String> { checkedCopies.intersection(visibleDuplicates.flatMap(\.copies).map(\.id)) }
    var selectedCopiesSize: Int64 {
        visibleDuplicates.reduce(0) { $0 + $1.size * Int64($1.copies.filter { checkedCopies.contains($0.id) }.count) }
    }
    /// True for the last copy that isn't selected, which has to stay.
    func mustKeep(_ copy: DuplicateGroup.Copy, in group: DuplicateGroup) -> Bool {
        !checkedCopies.contains(copy.id) && group.copies.filter { !checkedCopies.contains($0.id) }.count == 1
    }
    func selectExtras(_ groups: [DuplicateGroup]) {
        for group in groups {
            checkedCopies.subtract(group.copies.map(\.id))
            checkedCopies.formUnion(group.copies.dropFirst().map(\.id))
        }
    }

    func scanDuplicates() async {
        guard duplicateScan == nil else { return }
        checkedCopies = []
        let env = env
        let task = Task.detached(priority: .utility) { DuplicateScanner.scan(env, cancelled: { Task.isCancelled }) }
        duplicateScan = task
        let found = await task.value
        if !task.isCancelled { duplicates = found; goneCopies = []; duplicatesScanned = true }
        duplicateScan = nil
    }

    func removeDuplicates() async {
        let chosen = selectedCopies, groups = visibleDuplicates
        await perform(command: nil) { env in DuplicateScanner.remove(chosen, from: groups, env: env) }
    }

    func loadStartup() async {
        let env = env
        startupItems = await Task.detached { StartupItems.scan(env) }.value
    }

    func setStartup(_ item: StartupItem, _ enabled: Bool) async {
        guard changingStartup == nil else { return }
        changingStartup = item.id
        let env = env
        do { try await Task.detached { try StartupItems.set(item, enabled: enabled, env: env) }.value } catch {
            startupError = error.localizedDescription
        }
        await loadStartup()
        changingStartup = nil
    }

    func rescanSection() async {
        switch section {
        case .orphans: await scanOrphans()
        case .junk: await scanJunk()
        case .large: await scanLarge()
        case .duplicates: await scanDuplicates()
        case .startup: await loadStartup()
        default: await refresh()
        }
    }

    func removeOrphans() async {
        let items = selectedOrphans
        await perform(command: nil) { env in Remover.remove(items, env: env) }
    }

    private func perform(command: String?, installer: InstallerPackage? = nil, _ work: @escaping (CleanerEnvironment) -> [RemovalResult]) async {
        working = true
        let env = env
        let results = await Task.detached { work(env) }.value
        working = false
        report = Report(results: results, command: results.contains { $0.failure != nil } ? command : nil, installer: installer)
    }

    func closeReport() async {
        report = nil
        await refresh()
        goneFiles = Set(largeFiles.map(\.id).filter { !FileManager.default.fileExists(atPath: $0) })
        checkedLarge.subtract(goneFiles)
        goneCopies = Set(duplicates.flatMap(\.copies).map(\.id).filter { !FileManager.default.fileExists(atPath: $0) })
        checkedCopies.subtract(goneCopies)
        if orphansScanned { await scanOrphans() }
        if junkScanned { await scanJunk() }
    }

    func undo(_ report: Report) async {
        var kept: [RemovalResult] = []
        for result in report.results {
            guard result.canRestore else { continue }
            do {
                if let package = report.installer {
                    let env = env
                    working = true
                    defer { working = false }
                    try await Task.detached { try Remover.restore(result, package: package, env: env) }.value
                } else {
                    try Remover.restore(result)
                }
            } catch {
                kept.append(RemovalResult(title: result.title, original: result.original, outcome: .failed(error.localizedDescription)))
            }
        }
        if kept.isEmpty { await closeReport() } else { self.report = Report(results: kept) }
    }
}
