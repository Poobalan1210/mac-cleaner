import CryptoKit
import Foundation

public struct DuplicateGroup: Identifiable, Hashable {
    /// Hash of the contents.
    public let id: String
    public let size: Int64
    /// The suggested one to keep comes first.
    public let copies: [Copy]

    public init(id: String, size: Int64, copies: [Copy]) { self.id = id; self.size = size; self.copies = copies }

    public struct Copy: Identifiable, Hashable {
        public var id: String { url.path }
        public let url: URL
        public let modified: Date
        public let note: String
    }
}

public enum DuplicateScanner {
    /// Compares full contents, never just names. Skips the same places as the large file finder, plus code projects.
    public static func scan(_ env: CleanerEnvironment, minimum: Int64 = 1_000_000, cancelled: () -> Bool = { false }) -> [DuplicateGroup] {
        struct Found { let url: URL, info: stat }
        var bySize: [Int64: [Found]] = [:]
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey]
        guard let walker = FileManager.default.enumerator(at: env.home, includingPropertiesForKeys: keys,
                                                          options: [.skipsHiddenFiles], errorHandler: { _, _ in true }) else { return [] }
        for case let url as URL in walker {
            if cancelled() { return [] }
            guard let v = try? url.resourceValues(forKeys: Set(keys)), v.isSymbolicLink != true else { continue }
            if v.isDirectory == true {
                // Code projects often need identical files in several places.
                if v.isPackage == true || LargeFileScanner.skips(url, env) || Disk.exists(url.appending(path: ".git")) { walker.skipDescendants() }
                continue
            }
            // Files that are only in iCloud would have to be downloaded to compare them.
            guard let info = status(url), info.st_size >= minimum, info.st_flags & UInt32(SF_DATALESS) == 0 else { continue }
            bySize[info.st_size, default: []].append(Found(url: url, info: info))
        }

        var groups: [DuplicateGroup] = []
        for (size, sameSize) in bySize where sameSize.count > 1 {
            // Hard links are one file with several names, so removing one frees nothing.
            var seen: Set<UInt64> = []
            let files = sameSize.filter { seen.insert($0.info.st_ino).inserted }
            for (_, sameEdges) in Dictionary(grouping: files, by: { hash($0.url, size: size, whole: false, cancelled) ?? "" }) where sameEdges.count > 1 {
                for (key, same) in Dictionary(grouping: sameEdges, by: { hash($0.url, size: size, whole: true, cancelled) ?? "" })
                where same.count > 1 && !key.isEmpty {
                    let copies = same.map { file in
                        DuplicateGroup.Copy(url: file.url, modified: modified(file.info),
                            note: FileManager.default.isUbiquitousItem(at: file.url) ? "In iCloud, so it's also removed from your other devices" : "")
                    }.sorted { rank($0, env) < rank($1, env) }
                    groups.append(DuplicateGroup(id: key, size: size, copies: copies))
                }
                if cancelled() { return [] }
            }
        }
        return groups.sorted { ($0.size * Int64($0.copies.count - 1), $0.id) > ($1.size * Int64($1.copies.count - 1), $1.id) }
    }

    /// Prefers copies you've filed away over Downloads and Desktop, then the oldest.
    private static func rank(_ copy: DuplicateGroup.Copy, _ env: CleanerEnvironment) -> (Int, Date, String) {
        let top = copy.url.path.dropFirst(env.home.path.count + 1).split(separator: "/").first ?? ""
        return (top == "Downloads" ? 2 : top == "Desktop" ? 1 : 0, copy.modified, copy.url.path)
    }

    static func status(_ url: URL) -> stat? {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG ? info : nil
    }

    static func modified(_ info: stat) -> Date {
        Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
    }

    /// Hashes the first and last part for a quick comparison, or the whole file.
    private static func hash(_ url: URL, size: Int64, whole: Bool, _ cancelled: () -> Bool) -> String? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        _ = fcntl(file.fileDescriptor, F_NOCACHE, 1) // Don't push other apps' files out of memory.
        var sha = SHA256()
        do {
            if whole {
                var read: Int64 = 0
                while !cancelled(), let data = try autoreleasepool(invoking: { try file.read(upToCount: 4 << 20) }), !data.isEmpty {
                    sha.update(data: data); read += Int64(data.count)
                }
                guard read == size else { return nil } // Stopped, or the file is changing.
            } else {
                sha.update(data: try file.read(upToCount: 64 << 10) ?? Data())
                try file.seek(toOffset: UInt64(max(0, size - 64 << 10)))
                sha.update(data: try file.read(upToCount: 64 << 10) ?? Data())
            }
        } catch { return nil }
        return sha.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Removes the chosen copies. Refuses a group unless an unchanged copy stays behind.
    public static func remove(_ chosen: Set<String>, from groups: [DuplicateGroup], env: CleanerEnvironment) -> [RemovalResult] {
        groups.flatMap { group -> [RemovalResult] in
            func unchanged(_ copy: DuplicateGroup.Copy) -> Bool {
                guard let info = status(copy.url) else { return false }
                return info.st_size == group.size && modified(info) == copy.modified
            }
            let going = group.copies.filter { chosen.contains($0.id) }
            let keeps = group.copies.contains { !chosen.contains($0.id) && unchanged($0) }
            return Remover.moveAll(going.map(\.url), env) { url in
                guard keeps else { throw CleanerError("No other unchanged copy would be left, so this one was kept.") }
                guard let copy = going.first(where: { $0.url == url }), unchanged(copy) else {
                    throw CleanerError("This file changed since the scan. Scan again.")
                }
                try LargeFileScanner.check(url, env)
            }
        }
    }
}
