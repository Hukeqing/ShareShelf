import CryptoKit
import Foundation
import Observation

enum FileSort: String, Identifiable, CaseIterable {
    case name, modified, size

    var title: String {
        switch self {
        case .name: String(localized: "名称")
        case .modified: String(localized: "修改时间")
        case .size: String(localized: "大小")
        }
    }
    var id: Self { self }

    func compare(_ first: RemoteFile, _ second: RemoteFile) -> Bool {
        if first.isDirectory != second.isDirectory { return first.isDirectory }
        switch self {
        case .modified:
            let left = first.modified ?? .distantPast
            let right = second.modified ?? .distantPast
            if left != right { return left > right }
        case .size:
            if first.size != second.size { return (first.size ?? -1) > (second.size ?? -1) }
        case .name: break
        }
        return first.name.localizedStandardCompare(second.name) == .orderedAscending
    }
}

struct Notice: Identifiable {
    let id = UUID()
    let title: String
    let detail: String
}

@MainActor @Observable
final class BrowserModel {
    private static let preferredShareKey = "ShareShelfPreferredShare"
    static let cacheLimitKey = "ShareShelf.CacheLimitMiB"

    struct Snapshot {
        let items: [RemoteFile]
        let timestamp: Date
        private let positions: [Location: Int]

        init(items: [RemoteFile], timestamp: Date) {
            self.items = items
            self.timestamp = timestamp
            positions = Dictionary(items.indices.map { (items[$0].id, $0) },
                                   uniquingKeysWith: { first, _ in first })
        }

        func files(for ids: Set<Location>) -> [RemoteFile] {
            ids.compactMap { positions[$0] }.sorted().map { items[$0] }
        }
    }

    enum Connection {
        case signedOut, unlocking, signingIn, online, reconnecting, signingOut, offline
    }

    var connection: Connection = .signedOut
    var loginError: String?
    var current: Location?
    private(set) var server: ServerProfile
    private(set) var shares: [Share]
    var selectedShare: Share?
    var notice: Notice?
    var isLoading = false
    var isWriting = false
    var directoryError: String?

    private(set) var service: SMBService?
    private(set) var cache: PreviewCache?
    private(set) var cacheStatus = CacheStatus()
    private(set) var cacheLimitMiB = PreviewCache.defaultLimitMiB
    private(set) var cachingManually: Location?
    private(set) var manualCacheProgress: Double?
    private(set) var copiedItems: [RemoteFile] = []
    private(set) var draggedFiles: FileDrag?
    private var cacheObserver: Task<Void, Never>?
    private var manualCacheRequest: Task<Void, Never>?
    private var credentials: Credentials?
    private var snapshots: [Location: Snapshot] = [:]
    private var request: Task<Void, Never>?
    private(set) var savedLogin: LoginKeychain.Reference?
    #if os(macOS)
    let localHome = LocalHomeAccess()
    private(set) var localHomeAuthorized = false
    private(set) var isRequestingLocalHome = false
    private(set) var favorites: [Location] = []
    private var favoritesPreferenceKey: String?
    private var favoriteNames: [Location: String] = [:]
    #endif

    var activeEndpointIndex: Int? {
        guard let endpoint = service?.endpoint else { return nil }
        return server.endpoints.firstIndex(of: endpoint).map { $0 + 1 }
    }

    var isOnline: Bool { connection == .online }
    var isSignedIn: Bool {
        connection == .online || connection == .offline || connection == .reconnecting
    }

    init(server: ServerProfile) {
        self.server = server
        self.shares = server.shares
        self.selectedShare = server.shares.first
        self.savedLogin = LoginKeychain.savedReference(for: server.profileKey)
        if UserDefaults.standard.object(forKey: Self.cacheLimitKey) != nil {
            let limit = UserDefaults.standard.integer(forKey: Self.cacheLimitKey)
            cacheLimitMiB = PreviewCache.clampedLimit(limit)
        }
        if let preferred = UserDefaults.standard.string(forKey: Self.preferredShareKey),
           let share = server.shares.first(where: { $0.id == preferred }) {
            selectedShare = share
        }
    }

    func unlockSavedLogin() async {
        guard connection == .signedOut, !server.endpoints.isEmpty, let savedLogin else { return }
        connection = .unlocking
        loginError = nil
        do {
            let input = try await LoginKeychain.shared.unlock(savedLogin)
            await connect(input, remember: savedLogin.shouldMigrateToSecureEnclave)
        } catch {
            connection = .signedOut
            if error is CancellationError { return }
            let failure = error as? LoginKeychain.LoginError ?? .verificationFailed
            loginError = failure.errorDescription
        }
    }

    func signIn(_ input: Credentials, remember: Bool) async {
        guard connection == .signedOut else { return }
        await connect(input, remember: remember)
    }

    private func connect(_ input: Credentials, remember: Bool) async {
        connection = .signingIn
        loginError = nil
        do {
            if let location = selectedShare?.location {
                let (next, entries) = try await SMBService.openFirst(credentials: input, endpoints: server.endpoints, at: location)
                service = next
                store(entries, at: location)
            } else {
                let (next, names) = try await SMBService.discoverShares(credentials: input, endpoints: server.endpoints)
                shares = server.shares(named: names)
                selectedShare = shares.first
                service = next
            }
            credentials = input
            await startCache(for: input.username)
            #if os(macOS)
            loadFavorites(for: input.username)
            #endif
            UserDefaults.standard.set(selectedShare?.id, forKey: Self.preferredShareKey)
            if remember {
                await saveLogin(input)
            }
            connection = .online
        } catch {
            if error is CancellationError {
                loginError = nil
            } else {
                let message = BrowserError.description(error, signingIn: true)
                loginError = server.shareNames.isEmpty
                    ? message + String(localized: " 如果服务器不允许列出共享，请右键编辑服务器并填写共享名称。")
                    : message
            }
            connection = .signedOut
        }
    }

    func reconnect() async {
        guard connection == .offline, !isWriting, let credentials else { return }
        connection = .reconnecting
        let old = service
        let location = (current?.isLocal == false ? current : nil) ?? selectedShare?.location
        do {
            if let location {
                let (next, items) = try await SMBService.openFirst(credentials: credentials, endpoints: server.endpoints, at: location)
                service = next
                store(items, at: location)
            } else {
                let (next, names) = try await SMBService.discoverShares(credentials: credentials, endpoints: server.endpoints)
                shares = server.shares(named: names)
                selectedShare = shares.first
                service = next
            }
            directoryError = nil
            connection = .online
            if let current, !current.isLocal && current != location { refresh() }
            if let old { Task { await old.close() } }
        } catch {
            connection = .offline
            if !(error is CancellationError) {
                notice = Notice(title: String(localized: "无法重新连接"), detail: BrowserError.description(error))
            }
        }
    }

    func updateServerDetails(_ updated: ServerProfile) {
        server = updated
    }

    func signOut() async {
        guard isSignedIn, connection != .reconnecting, !isWriting else { return }
        connection = .signingOut
        request?.cancel()
        let previous = service
        let oldCache = cache
        cacheObserver?.cancel()
        cacheObserver = nil
        manualCacheRequest?.cancel()
        manualCacheRequest = nil
        cachingManually = nil
        manualCacheProgress = nil
        copiedItems = []
        draggedFiles = nil
        service = nil
        cache = nil
        cacheStatus = CacheStatus()
        credentials = nil
        snapshots.removeAll()
        #if os(macOS)
        favorites = []
        favoriteNames = [:]
        favoritesPreferenceKey = nil
        #endif
        current = nil
        directoryError = nil
        isLoading = false
        shares = server.shares
        selectedShare = shares.first
        if let oldCache { await oldCache.endSession() }
        if let previous { await previous.close() }
        connection = .signedOut
    }

    private func startCache(for username: String) async {
        let profile = server.profileKey
        let scope = Data("\(profile)\0\(username)".utf8)
        let digest = SHA256.hash(data: scope).map { String(format: "%02x", $0) }.joined()
        let directory = URL.applicationSupportDirectory
            .appending(path: "ShareShelf/ManualCache", directoryHint: .isDirectory)
            .appending(path: digest, directoryHint: .isDirectory)
        let automaticDirectory = URL.applicationSupportDirectory
            .appending(path: "ShareShelf/AutomaticCache", directoryHint: .isDirectory)
            .appending(path: digest, directoryHint: .isDirectory)
        let (stream, updates) = AsyncStream<CacheStatus>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let next = PreviewCache(manualDirectory: directory, automaticDirectory: automaticDirectory,
                                limitMiB: cacheLimitMiB, shares: shares, updates: updates)
        cache = next
        do {
            cacheStatus = try await next.loadFiles()
        } catch {
            notice = Notice(title: String(localized: "无法读取缓存"), detail: String(localized: "请检查应用的本地存储后重试。"))
        }
        cacheObserver = Task { [weak self] in
            for await status in stream {
                guard let self, cache === next else { return }
                cacheStatus = status
            }
        }
    }

    func setCacheLimit(_ limit: Int) async {
        guard PreviewCache.clampedLimit(limit) == limit else { return }
        cacheLimitMiB = limit
        UserDefaults.standard.set(limit, forKey: Self.cacheLimitKey)
        await cache?.setLimit(limit)
    }

    func manuallyCache(_ file: RemoteFile) {
        guard isOnline, let cache, let service, cachingManually == nil, !file.isDirectory,
              cacheStatus.badge(for: file) != .manual else { return }
        cachingManually = file.location
        manualCacheProgress = 0
        manualCacheRequest = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.cache === cache {
                    cachingManually = nil
                    manualCacheProgress = nil
                    manualCacheRequest = nil
                }
            }
            do {
                try await cache.cacheManually(file, using: service) { [weak self] progress in
                    Task { @MainActor in
                        guard let self, self.cache === cache, self.cachingManually == file.location else { return }
                        let previous = self.manualCacheProgress ?? 0
                        if progress - previous >= 0.01 || progress == 1 {
                            self.manualCacheProgress = max(previous, progress)
                        }
                    }
                }
            } catch {
                guard !Task.isCancelled, self.cache === cache else { return }
                let failure = error as NSError
                let detail = failure.domain == NSCocoaErrorDomain
                    ? String(localized: "无法写入本地缓存，请检查设备剩余空间后重试。")
                    : BrowserError.description(error)
                notice = Notice(title: String(localized: "无法缓存文件"), detail: detail)
                reportConnection(error, from: service)
            }
        }
    }

    private func saveLogin(_ input: Credentials) async {
        do {
            savedLogin = try await LoginKeychain.shared.replaceSavedLogin(input, for: server.profileKey)
        } catch {
            savedLogin = LoginKeychain.savedReference(for: server.profileKey)
            notice = Notice(title: String(localized: "本次登录未保存"),
                            detail: String(localized: "无法更新系统钥匙串。你可以继续使用当前连接，稍后重试。"))
        }
    }

    #if os(macOS)
    private struct FavoriteFolder: Codable {
        let shareID: String
        let path: [String]
        let name: String?

        init(_ location: Location, name: String?) {
            shareID = location.share.id
            path = location.components
            self.name = name
        }

        func location(shares: [Share]) -> Location? {
            guard let share = shares.first(where: { $0.id == shareID }),
                  path.count > share.root.count,
                  path.starts(with: share.root),
                  path.allSatisfy(Location.validComponent) else { return nil }
            return Location(share: share, components: path)
        }
    }

    private func loadFavorites(for username: String) {
        let profile = server.profileKey
        let scope = Data("\(profile)\0\(username)".utf8)
        let key = "ShareShelf.Favorites." + Data(SHA256.hash(data: scope)).base64EncodedString()
        favoritesPreferenceKey = key
        if let data = UserDefaults.standard.data(forKey: key),
           let stored = try? JSONDecoder().decode([FavoriteFolder].self, from: data) {
            favorites = stored.compactMap { item in
                guard let location = item.location(shares: shares) else { return nil }
                favoriteNames[location] = item.name
                return location
            }
        } else {
            favorites = []
        }
    }

    func toggleFavorite(_ folder: Location) {
        guard folder.parent != nil else { return }
        if favorites.contains(folder) {
            removeFavorite(folder)
        } else {
            saveFavorites(favorites + [folder])
        }
    }

    func removeFavorite(_ folder: Location) {
        saveFavorites(favorites.filter { $0 != folder })
    }

    func favoriteTitle(_ folder: Location) -> String {
        favoriteNames[folder] ?? folder.title
    }

    func renameFavorite(_ folder: Location, to name: String) {
        guard favorites.contains(folder) else { return }
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        favoriteNames[folder] = title.isEmpty ? nil : title
        saveFavorites(favorites)
    }

    private func remapFavorites(_ transform: (Location) -> Location?) {
        var names: [Location: String] = [:]
        let updated = favorites.compactMap { original -> Location? in
            guard let location = transform(original) else { return nil }
            if let name = favoriteNames[original] { names[location] = name }
            return location
        }
        favoriteNames = names
        saveFavorites(updated)
    }

    private func saveFavorites(_ folders: [Location]) {
        guard let key = favoritesPreferenceKey else { return }
        var seen: Set<Location> = []
        let unique = folders.filter { seen.insert($0).inserted }
        favoriteNames = favoriteNames.filter { seen.contains($0.key) }
        let records = unique.map { FavoriteFolder($0, name: favoriteNames[$0]) }
        guard let data = try? JSONEncoder().encode(records) else { return }
        UserDefaults.standard.set(data, forKey: key)
        favorites = unique
    }

    private func updateFavorites(after operation: FileOperation, folders: [Location]) {
        guard !favorites.isEmpty, !folders.isEmpty else { return }
        remapFavorites { favorite in
            guard let source = folders.first(where: { $0.contains(favorite) }) else { return favorite }
            guard case .move(let destination) = operation else { return nil }
            let suffix = favorite.components.dropFirst(source.components.count)
            let newPath = destination.child(source.title).components + suffix
            return Location(share: destination.share, components: newPath)
        }
    }
    #endif

    func snapshot(for location: Location) -> Snapshot? {
        snapshots[location]
    }

    private func store(_ items: [RemoteFile], at location: Location) {
        snapshots[location] = Snapshot(items: items, timestamp: .now)
        if snapshots.count > 32,
           let oldest = snapshots.filter({ !(current?.contains($0.key) ?? false) }).min(by: { $0.value.timestamp < $1.value.timestamp }) {
            snapshots.removeValue(forKey: oldest.key)
        }
    }

    func show(_ location: Location?) {
        guard current != location else { return }
        current = location
        refresh()
    }

    #if os(macOS)
    func restoreLocalHome() {
        localHome.restore()
        localHomeAuthorized = localHome.isAuthorized
    }

    func authorizeLocalHome() async {
        guard current?.isLocal == true, !localHomeAuthorized, !isRequestingLocalHome else { return }
        isRequestingLocalHome = true
        defer { isRequestingLocalHome = false }
        do {
            if try await localHome.authorize() {
                localHomeAuthorized = true
                if current?.isLocal == true { refresh() }
            }
        } catch {
            notice = Notice(title: String(localized: "无法授权个人目录"), detail: BrowserError.localAccess.localizedDescription)
        }
    }
    #endif

    func canRead(_ location: Location) -> Bool {
        #if os(macOS)
        if location.isLocal { return localHomeAuthorized }
        #endif
        return isOnline
    }

    func readDirectory(_ location: Location) async throws -> [RemoteFile] {
        #if os(macOS)
        if location.isLocal {
            return try await LocalFiles.list(localHome.url(for: location), at: location)
        }
        #endif
        guard isOnline, let service else { throw BrowserError.disconnected }
        do {
            return try await service.list(location)
        } catch {
            if !Task.isCancelled { reportConnection(error, from: service) }
            throw error
        }
    }

    func loadBranch(_ location: Location) async throws {
        let entries = try await readDirectory(location)
        try Task.checkCancellation()
        store(entries, at: location)
    }

    @discardableResult
    func refresh() -> Task<Void, Never>? {
        request?.cancel()
        directoryError = nil
        guard let location = current, canRead(location) else {
            isLoading = false
            return nil
        }
        isLoading = true
        let load = Task {
            do {
                let entries = try await readDirectory(location)
                guard !Task.isCancelled, current == location else { return }
                store(entries, at: location)
                isLoading = false
            } catch {
                guard !Task.isCancelled, current == location else { return }
                isLoading = false
                directoryError = BrowserError.description(error, local: location.isLocal)
            }
        }
        request = load
        return load
    }

    private func refreshLocations(_ locations: Set<Location>) async {
        for location in locations {
            if current == location {
                await refresh()?.value
            } else if snapshots[location] != nil {
                try? await loadBranch(location)
            }
        }
    }

    func reportConnection(_ error: Error, from failedService: SMBService) {
        guard service === failedService, isOnline, BrowserError.isConnectionError(error) else { return }
        failedService.logOffline(error)
        connection = .offline
        if current?.isLocal != true {
            request?.cancel()
            isLoading = false
        }
    }

    func create(_ name: String, in location: Location) async throws {
        guard canRead(location) else { throw BrowserError.disconnected }
        guard !isWriting else { throw BrowserError.operationInProgress }
        guard Location.validComponent(name, local: location.isLocal) else { throw BrowserError.invalidName }
        isWriting = true
        defer { isWriting = false }
        do {
            #if os(macOS)
            if location.isLocal {
                let url = try localHome.url(for: location.child(name), followLeaf: false)
                try await Task.detached { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false) }.value
                await refreshLocations([location])
                return
            }
            #endif
            guard let service else { throw BrowserError.disconnected }
            try await service.createFolder(name, in: location)
            await refreshLocations([location])
        } catch {
            if !location.isLocal, let service { reportConnection(error, from: service) }
            throw error
        }
    }

    func copyToClipboard(_ items: [RemoteFile]) {
        guard !items.isEmpty else { return }
        copiedItems = items
    }

    func rename(_ file: RemoteFile, to name: String, in parent: Location) async throws {
        guard canRead(parent) else { throw BrowserError.disconnected }
        guard !isWriting else { throw BrowserError.operationInProgress }
        guard file.location.parent == parent else { throw BrowserError.changed }
        guard Location.validComponent(name, local: parent.isLocal) else { throw BrowserError.invalidName }
        guard name != file.name else { return }
        isWriting = true
        defer { isWriting = false }
        do {
            #if os(macOS)
            if parent.isLocal {
                let from = try localHome.url(for: file.location, followLeaf: false)
                let to = try localHome.url(for: parent.child(name), followLeaf: false)
                try await Task.detached { try FileManager.default.moveItem(at: from, to: to) }.value
            } else if let service {
                try await service.rename(file, to: name)
            }
            #else
            guard let service else { throw BrowserError.disconnected }
            try await service.rename(file, to: name)
            #endif
            #if os(macOS)
            if file.isDirectory {
                remapFavorites { favorite in
                    guard file.location.contains(favorite) else { return favorite }
                    let suffix = favorite.components.dropFirst(file.location.components.count)
                    return Location(share: parent.share, components: parent.child(name).components + suffix)
                }
            }
            #endif
            snapshots = snapshots.filter { !file.location.contains($0.key) }
            await refreshLocations([parent])
        } catch {
            if !parent.isLocal, let service { reportConnection(error, from: service) }
            throw error
        }
    }

    func beginFileDrag(_ items: [RemoteFile], from origin: Location) -> UUID? {
        draggedFiles = nil
        guard canRead(origin), !isWriting else { return nil }
        let byLocation = Dictionary(items.map { ($0.location, $0) }, uniquingKeysWith: { first, _ in first })
        let roots = items.filter { file in
            file.location.share == origin.share && origin.contains(file.location) &&
                !file.location.ancestors.contains { byLocation[$0]?.isDirectory == true }
        }
        guard !roots.isEmpty else { return nil }
        let drag = FileDrag(origin: origin, items: roots)
        draggedFiles = drag
        return drag.id
    }

    func dropOperation(to target: Location) -> FileOperation? {
        guard let drag = draggedFiles, !isWriting, canRead(drag.origin), canRead(target) else { return nil }
        return FileOperation.drop(drag, to: target)
    }

    func finishFileDrop(_ id: UUID, to target: Location) async {
        guard let drag = draggedFiles, drag.id == id, let operation = dropOperation(to: target) else { return }
        draggedFiles = nil
        _ = await apply(operation, to: drag.items, in: drag.origin)
    }

    func apply(_ operation: FileOperation, to items: [RemoteFile], in source: Location) async -> Set<Location> {
        guard canRead(source), !isWriting, !items.isEmpty else { return [] }
        isWriting = true
        defer { isWriting = false }
        var completed: Set<Location> = []
        var skipped = 0
        var failures: [String] = []
        var uncertain: String?
        var pending = 0
        let copyTarget = operation.copyTarget
        if let copyTarget, !canRead(copyTarget) { return [] }
        let usesSMB = !source.isLocal || copyTarget?.isLocal == false
        var parents: [Location: Set<Location>] = [:]
        var failedFolderDeletes: [Location] = []

        for (index, item) in items.enumerated() {
            guard let parent = item.location.parent, item.location.isLocal == source.isLocal,
                  copyTarget != nil || source.contains(parent) else {
                failures.append(String(localized: "\(item.name) · 该项目已不在当前目录。"))
                continue
            }
            do {
                try await perform(operation, on: item)
                completed.insert(item.id)
                parents[parent, default: []].insert(item.id)
            } catch {
                if case .delete = operation, !source.isLocal, item.isDirectory, !Server.protects(item.location) {
                    failedFolderDeletes.append(item.location)
                }
                if usesSMB, BrowserError.isConnectionError(error) {
                    uncertain = item.name
                    pending = items.count - index - 1
                    if let service { reportConnection(error, from: service) }
                    break
                }
                if operation.skipsConflicts && BrowserError.isConflict(error) { skipped += 1 }
                else { failures.append("\(item.name) · \(BrowserError.description(error, local: (error as NSError).domain == NSCocoaErrorDomain || !usesSMB))") }
            }
        }

        if let copyTarget {
            await refreshLocations([copyTarget])
        } else {
            #if os(macOS)
            let affectedFolders = items.filter { $0.isDirectory && completed.contains($0.id) }
            updateFavorites(after: operation, folders: affectedFolders.map(\.location))
            #endif
            for item in items where item.isDirectory && completed.contains(item.id) {
                snapshots = snapshots.filter { !item.location.contains($0.key) }
            }
            for (parent, ids) in parents {
                if let snapshot = snapshots[parent] { store(snapshot.items.filter { !ids.contains($0.id) }, at: parent) }
            }
            var changed = Set(parents.keys)
            if case .move(let target) = operation { changed.insert(target) }
            if !failedFolderDeletes.isEmpty {
                let affected = snapshots.keys.filter { folder in failedFolderDeletes.contains { $0.contains(folder) } }
                if isOnline {
                    changed.formUnion(affected)
                    changed.formUnion(failedFolderDeletes.compactMap(\.parent))
                } else {
                    for folder in affected { snapshots.removeValue(forKey: folder) }
                }
            }
            await refreshLocations(changed)
        }
        if skipped > 0 || !failures.isEmpty || uncertain != nil {
            var parts = [String(localized: "成功 \(completed.count) 项")]
            if skipped > 0 { parts.append(String(localized: "同名跳过 \(skipped) 项")) }
            if !failures.isEmpty { parts.append(String(localized: "失败 \(failures.count) 项")) }
            if !failedFolderDeletes.isEmpty { parts.append(String(localized: "未完成的文件夹可能已删除部分内容。")) }
            if let uncertain {
                parts.append(String(localized: "「\(uncertain)」结果待确认。请重新连接并核对源目录和目标目录。"))
            }
            if pending > 0 { parts.append(String(localized: "\(pending) 项未执行")) }
            let details = parts.joined(separator: " · ") + failures.prefix(4).map { "\n" + $0 }.joined()
            notice = Notice(title: String(localized: "操作结果"), detail: details)
        }
        return completed
    }

    private func perform(_ operation: FileOperation, on item: RemoteFile) async throws {
        #if os(macOS)
        if case .copy(let target) = operation, item.location.isLocal != target.isLocal {
            guard let service else { throw BrowserError.disconnected }
            if item.location.isLocal {
                let source = try localHome.url(for: item.location, followLeaf: false)
                try await service.uploadCopy(item, from: source, into: target)
            } else {
                let folder = try localHome.url(for: target)
                try await service.downloadCopy(item, into: folder)
            }
            return
        }
        if item.location.isLocal {
            let source = try localHome.url(for: item.location, followLeaf: false)
            switch operation {
            case .copy(let target):
                let folder = try localHome.url(for: target)
                try await LocalFiles.copy(source, into: folder, item: item, inPlace: item.location.parent == target)
            case .move(let target):
                guard !item.location.contains(target) else { throw BrowserError.invalidMove }
                let destination = try localHome.url(for: target.child(item.name), followLeaf: false)
                try await Task.detached { try FileManager.default.moveItem(at: source, to: destination) }.value
            case .delete:
                try await Task.detached { try FileManager.default.trashItem(at: source, resultingItemURL: nil) }.value
            }
            return
        }
        #endif
        guard let service else { throw BrowserError.disconnected }
        switch operation {
        case .move(let target): try await service.move(item, to: target)
        case .delete: try await service.delete(item)
        case .copy(let target): try await service.copy(item, to: target)
        }
    }
}

struct FileDrag {
    let id = UUID()
    let origin: Location
    let items: [RemoteFile]
}

enum FileOperation {
    case move(Location)
    case delete
    case copy(Location)

    static func drop(_ drag: FileDrag, to target: Location) -> FileOperation? {
        let moves = drag.origin.share == target.share
        guard target.share.location.contains(target), !drag.items.isEmpty,
              drag.items.allSatisfy({ file in
                  guard let parent = file.location.parent else { return false }
                  return !parent.containsIgnoringCase(target) || parent.components.count != target.components.count
              }), drag.items.allSatisfy({ !$0.location.containsIgnoringCase(target) }),
              !moves || !drag.items.contains(where: { Server.protects($0.location) })
        else { return nil }
        return moves ? .move(target) : .copy(target)
    }

    var copyTarget: Location? {
        if case .copy(let target) = self { return target }
        return nil
    }

    var skipsConflicts: Bool {
        switch self {
        case .move, .copy: true
        case .delete: false
        }
    }
}
