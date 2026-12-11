#if os(macOS)
import AppKit
import Darwin
import Foundation

final class LocalHomeAccess {
    private static let bookmarkKey = "ShareShelf.LocalHomeBookmark"

    private final class Grant {
        let root: URL
        init?(_ root: URL) {
            guard root.startAccessingSecurityScopedResource() else { return nil }
            self.root = root
        }
        deinit { root.stopAccessingSecurityScopedResource() }
    }

    private var grant: Grant?
    var isAuthorized: Bool { grant != nil }

    private var home: URL? {
        guard let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir else { return nil }
        return URL(filePath: String(cString: directory), directoryHint: .isDirectory)
    }

    func restore() {
        guard !isAuthorized, let data = UserDefaults.standard.data(forKey: Self.bookmarkKey) else { return }
        var stale = false
        guard let root = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI],
                                  relativeTo: nil, bookmarkDataIsStale: &stale),
              let access = Grant(root), root.resolvingSymlinksInPath().path == home?.resolvingSymlinksInPath().path
        else { return }
        grant = access
        if stale, let renewed = try? root.bookmarkData(options: .withSecurityScope) {
            UserDefaults.standard.set(renewed, forKey: Self.bookmarkKey)
        }
    }

    @MainActor func authorize() async throws -> Bool {
        guard let home else { throw BrowserError.localAccess }
        let panel = NSOpenPanel()
        panel.title = String(localized: "授权访问本机个人目录")
        panel.message = String(localized: "已打开你的个人目录（~）。点「允许访问」即可确认。")
        panel.prompt = String(localized: "允许访问")
        panel.directoryURL = home
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        let result = await withCheckedContinuation { continuation in
            if let window = NSApp.keyWindow, window.attachedSheet == nil, !window.isSheet {
                panel.beginSheetModal(for: window) { continuation.resume(returning: $0) }
            } else {
                panel.begin { continuation.resume(returning: $0) }
            }
        }
        guard result == .OK, let root = panel.url else { return false }
        defer { root.stopAccessingSecurityScopedResource() }
        guard root.resolvingSymlinksInPath().path == home.resolvingSymlinksInPath().path else {
            throw BrowserError.localAccess
        }
        let data = try root.bookmarkData(options: .withSecurityScope)
        var stale = false
        let scoped = try URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI],
                             relativeTo: nil, bookmarkDataIsStale: &stale)
        guard let access = Grant(scoped) else { throw BrowserError.localAccess }
        UserDefaults.standard.set(data, forKey: Self.bookmarkKey)
        grant = access
        return true
    }

    func url(for location: Location, followLeaf: Bool = true) throws -> URL {
        guard location.isLocal, location.components.allSatisfy({ Location.validComponent($0, local: true) }),
              let root = grant?.root else { throw BrowserError.localAccess }
        let original = location.components.reduce(root) { $0.appending(path: $1) }
        let check = followLeaf || location.components.isEmpty ? original : original.deletingLastPathComponent()
        let realRoot = root.resolvingSymlinksInPath().pathComponents
        guard check.resolvingSymlinksInPath().pathComponents.starts(with: realRoot) else {
            throw BrowserError.localAccess
        }
        return original
    }
}

enum LocalFiles {
    static func list(_ directory: URL, at location: Location) async throws -> [RemoteFile] {
        try await Task.detached(priority: .userInitiated) {
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
            let children = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
            return children.compactMap { child in
                let name = child.lastPathComponent
                guard Location.validComponent(name, local: true) else { return nil }
                let values = try? child.resourceValues(forKeys: keys)
                return RemoteFile(
                    location: location.child(name), isDirectory: values?.isDirectory == true && values?.isSymbolicLink != true,
                    size: values?.fileSize.map(Int64.init), modified: values?.contentModificationDate
                )
            }.sorted(by: FileSort.name.compare)
        }.value
    }

    static func copy(_ source: URL, into folder: URL, item: RemoteFile, inPlace: Bool) async throws {
        try await Task.detached(priority: .userInitiated) {
            let files = FileManager.default
            guard !folder.resolvingSymlinksInPath().pathComponents.starts(with: source.resolvingSymlinksInPath().pathComponents)
            else { throw BrowserError.invalidCopy }
            let staging = folder.appending(path: ".shareshelf-copy-" + UUID().uuidString, directoryHint: .isDirectory)
            try files.createDirectory(at: staging, withIntermediateDirectories: false)
            defer { try? files.removeItem(at: staging) }
            let working = staging.appending(path: "payload")
            try files.copyItem(at: source, to: working)
            for number in 1...10_000 {
                let name = inPlace ? item.duplicateName(number: number) : item.name
                do {
                    try files.moveItem(at: working, to: folder.appending(path: name))
                    return
                } catch let error as CocoaError where error.code == .fileWriteFileExists {
                    if !inPlace { throw BrowserError.conflict }
                }
            }
            throw BrowserError.conflict
        }.value
    }
}
#endif
