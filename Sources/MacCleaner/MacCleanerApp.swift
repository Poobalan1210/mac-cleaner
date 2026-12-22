import CleanerCore
import SwiftUI

@main
struct MacCleanerApp: App {
    @StateObject private var model = AppModel()
    var body: some Scene {
        Window("Mac Cleaner", id: "main") {
            ContentView().environmentObject(model).frame(minWidth: 900, minHeight: 540)
        }
        .defaultSize(width: 1080, height: 700)
        .commands {
            CommandGroup(after: .toolbar) {
                Button("Refresh") { Task { await model.refresh() } }.keyboardShortcut("r")
            }
        }
    }
}

func sizeText(_ bytes: Int64?) -> String {
    bytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "…"
}

func shortPath(_ url: URL) -> String { (url.path as NSString).abbreviatingWithTildeInPath }

struct ContentView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        NavigationSplitView {
            List(selection: Binding(get: { model.section }, set: { if let s = $0 { model.section = s } })) {
                SwiftUI.Section("Uninstall") { ForEach(Section.uninstall) { Label($0.rawValue, systemImage: $0.icon).tag($0) } }
                SwiftUI.Section("Clean up") { ForEach(Section.cleanUp) { Label($0.rawValue, systemImage: $0.icon).tag($0) } }
            }
            .navigationSplitViewColumnWidth(170)
        } detail: {
            VStack(spacing: 0) {
                if !model.hasFullDiskAccess { AccessBanner() }
                ForEach(model.errors, id: \.self) { Label($0, systemImage: "exclamationmark.triangle").padding(8) }
                switch model.section {
                case .orphans: OrphansView()
                case .junk: JunkView()
                case .large: LargeFilesView()
                case .duplicates: DuplicatesView()
                case .startup: StartupView()
                default:
                    HSplitView {
                        ItemList().frame(minWidth: 270, idealWidth: 320, maxWidth: 440)
                        DetailPane().frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
            .navigationTitle(model.section.rawValue)
            .searchable(text: $model.search, prompt: "Search")
            .toolbar {
                if Section.uninstall.contains(model.section) {
                    Picker("Sort", selection: $model.sortBySize) {
                        Text("Name").tag(false)
                        Text("Size").tag(true)
                    }.pickerStyle(.segmented)
                }
                Button { Task { await model.rescanSection() } } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }.disabled(model.loading || model.scanningOrphans || model.scanningJunk || model.scanningLarge || model.duplicateScan != nil)
            }
        }
        .disabled(model.working || model.report != nil)
        .overlay {
            if model.working {
                ProgressView("Removing…").padding(28).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        // Not a sheet: the confirmation dialog takes a sheet down with it as it closes.
        .overlay {
            if let report = model.report {
                ZStack {
                    Color.black.opacity(0.35)
                    ReportView(report: report)
                        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
                        .shadow(radius: 20)
                }.disabled(model.working)
            }
        }
        .task { await model.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in model.checkAccess() }
    }
}

struct AccessBanner: View {
    var body: some View {
        HStack {
            Image(systemName: "lock")
            Text("Without Full Disk Access, some leftovers can't be found or removed.")
            Spacer()
            Button("Open Settings") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
            }
        }
        .padding(10).background(.yellow.opacity(0.15))
    }
}

struct ItemList: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Group {
            if model.section == .apps {
                List(model.visibleApps, selection: $model.selectedApp) { app in
                    HStack {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: app.url.path)).resizable().frame(width: 28, height: 28)
                        ItemRow(title: app.name, subtitle: app.version ?? "", size: model.sizes[app.id])
                    }
                }
            } else if model.section == .installers {
                List(model.visibleInstallers, selection: $model.selectedInstaller) { p in
                    ItemRow(title: p.id, subtitle: p.items.isEmpty ? "files already gone" : p.version, size: model.sizes[p.id])
                }
            } else {
                List(model.visiblePackages, selection: $model.selectedPackage) { p in
                    ItemRow(title: p.name, subtitle: [p.version, p.origin ?? "", p.manager == .cask ? "cask" : p.manager == .pipx ? "pipx" : "", p.requested ? "" : "dependency"]
                        .filter { !$0.isEmpty }.joined(separator: " · "), size: model.sizes[p.id])
                }
            }
        }
        .overlay {
            let empty = switch model.section {
            case .apps: model.visibleApps.isEmpty
            case .installers: model.visibleInstallers.isEmpty
            default: model.visiblePackages.isEmpty
            }
            if empty {
                if model.loading { ProgressView() } else { Text(model.search.isEmpty ? "Nothing installed" : "No matches").foregroundStyle(.secondary) }
            }
        }
    }
}

struct ItemRow: View {
    let title: String, subtitle: String, size: Int64?
    var body: some View {
        HStack {
            VStack(alignment: .leading) {
                Text(title).lineLimit(1)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Text(sizeText(size)).font(.callout).monospacedDigit().foregroundStyle(.secondary)
        }.padding(.vertical, 2)
    }
}

struct DetailPane: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        if model.section == .apps, let app = model.currentApp {
            AppDetail(app: app).task(id: app) { await model.findLeftovers() }
        } else if model.section == .installers, let p = model.currentInstaller {
            InstallerDetail(package: p)
        } else if let p = model.currentPackage, model.section.managers.contains(p.manager) {
            PackageDetail(package: p)
        } else {
            Text("Select an item to see what will be removed").foregroundStyle(.secondary)
        }
    }
}

struct AppDetail: View {
    @EnvironmentObject var model: AppModel
    let app: InstalledApp
    @State private var confirming = false
    @State private var running = false
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: app.url.path)).resizable().frame(width: 56, height: 56)
                VStack(alignment: .leading, spacing: 3) {
                    Text(app.name).font(.title2.bold())
                    Text(shortPath(app.url)).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Spacer()
                Text(sizeText(model.sizes[app.id])).foregroundStyle(.secondary)
            }.padding()
            if let cask = app.caskToken {
                Text("Homebrew installed this app as “\(cask)” and will remove it permanently, not to the Trash. You can reinstall it with Homebrew.")
                    .font(.callout).foregroundStyle(.secondary).padding([.horizontal, .bottom])
            }
            Divider()
            List {
                if model.findingLeftovers {
                    ProgressView("Looking for leftovers…")
                } else {
                    group(.confident, "Confident matches", "These carry this app's ID.")
                    group(.possible, "Possible matches", "These match by name, or may be shared. Check them before selecting.")
                    if model.leftovers.isEmpty { Text("No leftover files found").foregroundStyle(.secondary) }
                }
            }
            Divider()
            HStack {
                if running {
                    Label("\(app.name) is running", systemImage: "exclamationmark.triangle")
                    Button("Quit It") { model.quit(app) }
                }
                Spacer()
                Text("Total \(sizeText(model.selectedSize))").foregroundStyle(.secondary)
                Button("Uninstall…", role: .destructive) { confirming = true }
                    .disabled(running || model.findingLeftovers)
            }.padding()
        }
        .onAppear { running = model.env.isRunning(app) }
        .onChange(of: app) { _, new in running = model.env.isRunning(new) }
        .onReceive(timer) { _ in running = model.env.isRunning(app) }
        .confirmationDialog("Uninstall \(app.name)?", isPresented: $confirming) {
            Button("Uninstall", role: .destructive) { Task { await model.uninstallCurrentApp() } }
        } message: {
            let files = model.checked.count == 1 ? "1 leftover item" : "\(model.checked.count) leftover items"
            Text(app.caskToken == nil ? "The app and \(files) will move to the Trash."
                 : "Homebrew will permanently remove the app. \(files.capitalizedFirst) will move to the Trash.")
        }
    }

    @ViewBuilder private func group(_ confidence: Confidence, _ title: String, _ help: String) -> some View {
        let items = model.leftovers.filter { $0.confidence == confidence }
        if !items.isEmpty {
            SwiftUI.Section {
                ForEach(items) { LeftoverRow(item: $0, checked: $model.checked) }
            } header: {
                HStack {
                    VStack(alignment: .leading) { Text(title); Text(help).font(.caption).fontWeight(.regular) }
                    Spacer()
                    let ids = Set(items.map(\.id)), all = ids.isSubset(of: model.checked)
                    Button(all ? "Select None" : "Select All") {
                        if all { model.checked.subtract(ids) } else { model.checked.formUnion(ids) }
                    }.buttonStyle(.link)
                }
            }
        }
    }
}

extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

struct LeftoverRow: View {
    @EnvironmentObject var model: AppModel
    let item: Leftover
    @Binding var checked: Set<String>
    var body: some View {
        HStack {
            Toggle(isOn: Binding(get: { checked.contains(item.id) }, set: { if $0 { checked.insert(item.id) } else { checked.remove(item.id) } })) {
                VStack(alignment: .leading) {
                    Text(shortPath(item.url)).lineLimit(1).truncationMode(.middle).help(item.url.path)
                    Text(item.reason + (item.isBackground ? " · background item" : "")).font(.caption).foregroundStyle(.secondary)
                }
            }.toggleStyle(.checkbox)
            Spacer()
            Text(sizeText(model.sizes[item.id])).monospacedDigit().foregroundStyle(.secondary)
            Button { NSWorkspace.shared.activateFileViewerSelecting([item.url]) } label: { Image(systemName: "magnifyingglass") }
                .buttonStyle(.borderless).help("Show in Finder").accessibilityLabel("Show in Finder")
        }
    }
}

struct PackageDetail: View {
    @EnvironmentObject var model: AppModel
    let package: Package
    @State private var confirming = false
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(package.name).font(.title2.bold()).textSelection(.enabled)
            if !package.summary.isEmpty { Text(package.summary) }
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                row("Type", package.manager.rawValue + (package.origin.map { " (\($0))" } ?? ""))
                row("Version", package.version)
                row("Size", sizeText(model.sizes[package.id]))
                if let l = package.location { row("Location", shortPath(l)) }
                row("Command", package.command)
            }
            if !package.appNames.isEmpty {
                Text("This removes \(package.appNames.joined(separator: ", ")). To clear its leftover files too, uninstall it from Applications instead.")
                    .foregroundStyle(.secondary)
            }
            if let reason = package.blockedReason { Label(reason, systemImage: "lock") }
            Spacer()
            HStack {
                Spacer()
                Button("Uninstall…", role: .destructive) { confirming = true }.disabled(package.blockedReason != nil)
            }
        }
        .padding()
        .confirmationDialog("Uninstall \(package.name)?", isPresented: $confirming) {
            Button("Uninstall", role: .destructive) { Task { await model.uninstallCurrentPackage() } }
        } message: { Text("This permanently removes the package. You would need to reinstall it to get it back.") }
    }
    private func row(_ label: String, _ value: String) -> some View {
        GridRow { Text(label).foregroundStyle(.secondary); Text(value).textSelection(.enabled) }
    }
}

struct InstallerDetail: View {
    @EnvironmentObject var model: AppModel
    let package: InstallerPackage
    @State private var confirming = false
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text(package.id).font(.title2.bold()).textSelection(.enabled)
                Text([package.version.isEmpty ? "" : "Version \(package.version)",
                      package.installed.map { "Installed \($0.formatted(date: .abbreviated, time: .omitted))" } ?? ""]
                    .filter { !$0.isEmpty }.joined(separator: " · ")).foregroundStyle(.secondary)
                Text(package.items.isEmpty
                     ? "Its files are already gone. Only macOS's record of the installation is left."
                     : "Files the installer created later may not be listed. If the developer offers an uninstaller, use that first.")
                    .font(.callout).foregroundStyle(.secondary)
                if let reason = package.blockedReason { Label(reason, systemImage: "lock") }
                if let warning { Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
            }.padding()
            Divider()
            List {
                if !package.items.isEmpty { paths("Will be removed", package.items) }
                if !package.sharedFolders.isEmpty { paths("Folders kept because they hold other files", package.sharedFolders) }
            }
            Divider()
            HStack {
                Spacer()
                Text("Total \(sizeText(model.sizes[package.id]))").foregroundStyle(.secondary)
                Button("Uninstall…", role: .destructive) { confirming = true }.disabled(package.blockedReason != nil)
            }.padding()
        }
        .confirmationDialog("Uninstall \(package.id)?", isPresented: $confirming) {
            Button("Uninstall", role: .destructive) { Task { await model.uninstallCurrentInstaller() } }
        } message: { Text((warning.map { $0 + "\n\n" } ?? "") + "macOS will ask for your password. The files will move to the Trash together, in one folder.") }
    }
    private var warning: String? { InstallerPackages.warning(for: package, packages: model.packages) }
    private func paths(_ title: String, _ urls: [URL]) -> some View {
        SwiftUI.Section(title) {
            ForEach(urls, id: \.path) { url in
                HStack {
                    Text(url.path).lineLimit(1).truncationMode(.middle).help(url.path)
                    Spacer()
                    Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: { Image(systemName: "magnifyingglass") }
                        .buttonStyle(.borderless).help("Show in Finder").accessibilityLabel("Show in Finder")
                }
            }
        }
    }
}

struct OrphansView: View {
    @EnvironmentObject var model: AppModel
    @State private var confirming = false
    var body: some View {
        VStack(spacing: 0) {
            Text("These files look like they belong to apps you no longer have. Command-line tools can use the same naming, so select only what you recognize.")
                .font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding()
            Divider()
            List(model.visibleOrphans) { group in
                SwiftUI.Section {
                    ForEach(group.items) { LeftoverRow(item: $0, checked: $model.checkedOrphans) }
                } header: {
                    VStack(alignment: .leading) {
                        Text(group.owner)
                        if let note = group.note { Text(note).font(.caption).fontWeight(.regular) }
                    }
                }
            }
            .overlay {
                if model.scanningOrphans { ProgressView("Scanning…") }
                else if model.orphansScanned, model.visibleOrphans.isEmpty { Text("No leftover files found").foregroundStyle(.secondary) }
            }
            Divider()
            HStack {
                Spacer()
                Text("Selected \(sizeText(model.totalSize(model.selectedOrphans)))").foregroundStyle(.secondary)
                Button("Move to Trash…", role: .destructive) { confirming = true }.disabled(model.selectedOrphans.isEmpty)
            }.padding()
        }
        .task { if !model.orphansScanned { await model.scanOrphans() } }
        .confirmationDialog("Move \(model.selectedOrphans.count) selected to the Trash?", isPresented: $confirming) {
            Button("Move to Trash", role: .destructive) { Task { await model.removeOrphans() } }
        }
    }
}

struct ReportView: View {
    @EnvironmentObject var model: AppModel
    let report: Report

    var body: some View {
        let failed = report.results.filter { $0.failure != nil }.count
        VStack(alignment: .leading, spacing: 12) {
            Text(failed == 0 ? "Removed" : failed == report.results.count ? "Nothing was changed" : "Removed, except \(failed)").font(.title2.bold())
            List(report.results) { r in
                HStack(alignment: .top) {
                    Image(systemName: r.failure == nil ? "checkmark.circle" : "xmark.octagon")
                        .foregroundStyle(r.failure == nil ? .green : .red)
                    VStack(alignment: .leading) {
                        Text(r.original.map(shortPath) ?? r.title)
                        Text(status(r)).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
            }
            if report.results.contains(where: { $0.failure == nil && $0.original?.path.contains("/LaunchDaemons/") == true })
                || report.installer?.items.contains(where: { $0.path.contains("/LaunchDaemons/") }) == true && failed == 0 {
                Text("A system background item was removed. Restart your Mac to stop it fully.").font(.callout)
            }
            if let command = report.command {
                Text("If it needs your password, you can run this in Terminal:").font(.callout)
                Text(command).font(.callout.monospaced()).textSelection(.enabled)
            }
            if [.junk, .large, .duplicates].contains(model.section), failed < report.results.count {
                Text("The space is freed once you empty the Trash.").font(.callout)
            }
            HStack {
                if report.results.contains(where: \.canRestore) {
                    Button("Put Back") { Task { await model.undo(report) } }
                }
                Spacer()
                Button("Done") { Task { await model.closeReport() } }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 560, height: 440)
    }

    private func status(_ r: RemovalResult) -> String {
        switch r.outcome {
        case .trashed: return "Moved to the Trash"
        case .uninstalled: return "Uninstalled"
        case .archived: return "Moved to one folder in the Trash"
        case .failed, .partlyArchived: return r.failure ?? ""
        }
    }
}
