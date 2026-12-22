import CleanerCore
import SwiftUI

/// The bar under a list of files: what's selected, and the button to remove it.
struct TrashBar: View {
    let count: Int, size: Int64
    let action: () async -> Void
    @State private var confirming = false
    var body: some View {
        HStack {
            Button("Open Trash") { NSWorkspace.shared.open(FileManager.default.homeDirectoryForCurrentUser.appending(path: ".Trash")) }
            Spacer()
            Text("Selected \(sizeText(size))").foregroundStyle(.secondary)
            Button("Move to Trash…", role: .destructive) { confirming = true }.disabled(count == 0)
        }
        .padding()
        .confirmationDialog("Move \(count) selected to the Trash?", isPresented: $confirming) {
            Button("Move to Trash", role: .destructive) { Task { await action() } }
        } message: { Text("\(sizeText(size)) in total. The space is freed once you empty the Trash.") }
    }
}

struct Intro: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding()
        Divider()
    }
}

struct JunkView: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        VStack(spacing: 0) {
            Intro("Nothing is selected for you. Select All skips items marked with a warning, because they may be in use or hold something you want.")
            List(model.visibleJunk) { group in
                SwiftUI.Section {
                    ForEach(group.items) { item in
                        HStack {
                            LeftoverRow(item: item, checked: $model.checkedJunk)
                            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                                .opacity(item.confidence == .possible ? 1 : 0).accessibilityLabel("Needs a closer look")
                                .accessibilityHidden(item.confidence == .confident)
                        }
                    }
                } header: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text("\(group.title) · \(sizeText(model.totalSize(group.items)))")
                            Text(group.help).font(.caption).fontWeight(.regular)
                        }
                        Spacer()
                        let safe = Set(group.items.filter { $0.confidence == .confident }.map(\.id))
                        let all = !safe.isEmpty && safe.isSubset(of: model.checkedJunk)
                        Button(all ? "Select None" : "Select All") {
                            if all { model.checkedJunk.subtract(group.items.map(\.id)) } else { model.checkedJunk.formUnion(safe) }
                        }.buttonStyle(.link)
                    }
                }
            }
            .overlay {
                if model.scanningJunk, model.junk.isEmpty { ProgressView("Scanning…") }
                else if model.junkScanned, model.visibleJunk.isEmpty { Text("No junk files found").foregroundStyle(.secondary) }
            }
            Divider()
            TrashBar(count: model.selectedJunk.count, size: model.totalSize(model.selectedJunk)) { await model.removeJunk() }
        }
        .task { if !model.junkScanned { await model.scanJunk() } }
    }
}

struct LargeFilesView: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        VStack(spacing: 0) {
            Intro("Looks through your own folders. Apps, photo and music libraries, hidden folders and Library are left out.")
            HStack {
                Picker("At least", selection: $model.minimumSize) {
                    Text("50 MB").tag(Int64(50_000_000))
                    Text("100 MB").tag(Int64(100_000_000))
                    Text("500 MB").tag(Int64(500_000_000))
                    Text("1 GB").tag(Int64(1_000_000_000))
                }.fixedSize()
                Picker("Not used for", selection: $model.unusedMonths) {
                    Text("Any time").tag(0)
                    Text("6 months").tag(6)
                    Text("1 year").tag(12)
                    Text("2 years").tag(24)
                }.fixedSize()
                Spacer()
                if model.largeScanned {
                    Text("\(model.visibleLarge.count) files, \(sizeText(model.visibleLarge.reduce(0) { $0 + $1.size }))").foregroundStyle(.secondary)
                }
            }.padding(10)
            Divider()
            List(model.visibleLarge) { LeftoverRow(item: $0.item, checked: $model.checkedLarge) }
                .overlay {
                    if model.scanningLarge { ProgressView("Scanning your folders…") }
                    else if !model.largeScanned { Button("Scan") { Task { await model.scanLarge() } }.controlSize(.large) }
                    else if model.visibleLarge.isEmpty { Text("No files match").foregroundStyle(.secondary) }
                }
            Divider()
            TrashBar(count: model.selectedLarge.count, size: model.selectedLarge.reduce(0) { $0 + $1.size }) { await model.removeLarge() }
        }
    }
}

struct DuplicatesView: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        VStack(spacing: 0) {
            Intro("Finds files over 1 MB with exactly the same contents, whatever their names. One copy always stays. Code projects, photo libraries, apps and hidden folders are left out.")
            if !model.visibleDuplicates.isEmpty {
                HStack {
                    let groups = model.visibleDuplicates
                    Text("\(groups.count) sets, \(sizeText(groups.reduce(0) { $0 + $1.size * Int64($1.copies.count - 1) })) in extra copies").foregroundStyle(.secondary)
                    Spacer()
                    Button("Select Extra Copies") { model.selectExtras(groups) }
                    Button("Select None") { model.checkedCopies = [] }.disabled(model.checkedCopies.isEmpty)
                }.padding(10)
                Divider()
            }
            List(model.visibleDuplicates) { group in
                SwiftUI.Section {
                    ForEach(group.copies) { copy in row(copy, in: group) }
                } header: {
                    HStack {
                        Text("\(group.copies.count) copies, \(sizeText(group.size)) each")
                        Spacer()
                        Button("Select Extras") { model.selectExtras([group]) }.buttonStyle(.link)
                    }
                }
            }
            .overlay {
                if let scan = model.duplicateScan {
                    VStack(spacing: 12) {
                        ProgressView("Comparing files. This can take a few minutes.")
                        Button("Stop") { scan.cancel() }
                    }.padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                } else if !model.duplicatesScanned {
                    Button("Scan") { Task { await model.scanDuplicates() } }.controlSize(.large)
                } else if model.visibleDuplicates.isEmpty {
                    Text(model.search.isEmpty ? "No duplicates found" : "No matches").foregroundStyle(.secondary)
                }
            }
            Divider()
            TrashBar(count: model.selectedCopies.count, size: model.selectedCopiesSize) { await model.removeDuplicates() }
                .disabled(model.duplicateScan != nil)
        }
    }

    private func row(_ copy: DuplicateGroup.Copy, in group: DuplicateGroup) -> some View {
        HStack {
            Toggle(isOn: Binding(get: { model.checkedCopies.contains(copy.id) },
                                 set: { if $0 { model.checkedCopies.insert(copy.id) } else { model.checkedCopies.remove(copy.id) } })) {
                VStack(alignment: .leading) {
                    Text(shortPath(copy.url)).lineLimit(1).truncationMode(.middle).help(copy.url.path)
                    Text(["Changed \(copy.modified.formatted(date: .abbreviated, time: .omitted))",
                          copy == group.copies.first ? "suggested to keep" : "", copy.note].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.checkbox).disabled(model.mustKeep(copy, in: group))
            .help(model.mustKeep(copy, in: group) ? "One copy has to stay" : copy.url.path)
            Spacer()
            Button { NSWorkspace.shared.activateFileViewerSelecting([copy.url]) } label: { Image(systemName: "magnifyingglass") }
                .buttonStyle(.borderless).help("Show in Finder").accessibilityLabel("Show in Finder")
        }
    }
}

struct StartupView: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        VStack(spacing: 0) {
            Intro("Turning an item off stops it now and at the next startup. Nothing is deleted, so you can turn it back on. Items that run for the whole Mac need your password.")
            List(model.visibleStartup) { item in
                HStack {
                    if let app = item.app, !item.programMissing {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: app.path)).resizable().frame(width: 28, height: 28)
                    } else {
                        Image(systemName: "gearshape").frame(width: 28, height: 28).foregroundStyle(.secondary)
                    }
                    VStack(alignment: .leading) {
                        Text(item.name)
                        Text("\(item.label) · \(item.scope.rawValue)").font(.caption).foregroundStyle(.secondary).help(item.program)
                        if item.programMissing {
                            Text("Its program no longer exists. You can remove it in Leftover files.").font(.caption).foregroundStyle(.orange)
                        }
                    }
                    Spacer()
                    if model.changingStartup == item.id { ProgressView().controlSize(.small) }
                    Toggle(item.name, isOn: Binding(get: { item.enabled }, set: { on in Task { await model.setStartup(item, on) } }))
                        .labelsHidden().toggleStyle(.switch).disabled(model.changingStartup != nil)
                    Button { NSWorkspace.shared.activateFileViewerSelecting([item.plist]) } label: { Image(systemName: "magnifyingglass") }
                        .buttonStyle(.borderless).help("Show in Finder").accessibilityLabel("Show in Finder")
                }.padding(.vertical, 3)
            }
            .overlay { if model.visibleStartup.isEmpty { Text("No startup items found").foregroundStyle(.secondary) } }
            Divider()
            HStack {
                Text("Some newer apps only appear in System Settings.").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Open Login Items") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")!)
                }
            }.padding()
        }
        .task { await model.loadStartup() }
        .alert("Couldn't change this item", isPresented: Binding(get: { model.startupError != nil }, set: { if !$0 { model.startupError = nil } })) {
            Button("OK") {}
        } message: { Text(model.startupError ?? "") }
    }
}
