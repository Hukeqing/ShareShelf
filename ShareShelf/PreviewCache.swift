import Darwin
import Foundation

struct ManualCacheFile: Identifiable, Sendable {
    let id: UUID
    let file: RemoteFile
    let bytes: Int64
}

enum CacheBadge {
    case automatic, manual

    var title: String {
        switch self {
        case .automatic: String(localized: "已自动缓存")
        case .manual: String(localized: "已手动缓存")
        }
    }

    var icon: String {
        switch self {
        case .automatic: "arrow.down.circle.fill"
        case .manual: "pin.circle.fill"
        }
    }
}

struct CacheStatus: Sendable {
    var automatic: [Location: RemoteFile] = [:]
    var manualByLocation: [Location: [ManualCacheFile]] = [:]
    var manualFiles: [ManualCacheFile] = []
    var automaticBytes: Int64 = 0
    var manualBytes: Int64 = 0
    var pendingRemovalBytes: Int64 = 0
    var totalBytes: Int64 { automaticBytes + manualBytes + pendingRemovalBytes }

    func badge(for file: RemoteFile) -> CacheBadge? {
        if manualByLocation[file.location]?.contains(where: { file.canReuseCache($0.file) }) == true {
            return .manual
        }
        if let cached = automatic[file.location], file.canReuseCache(cached) { return .automatic }
        return nil
    }
}

extension RemoteFile {
    func matchesCacheVersion(_ version: RemoteFile) -> Bool {
        !isDirectory && location == version.location &&
            (size == nil || size == version.size) &&
            (modified == nil || modified == version.modified)
    }

    fileprivate func canReuseCache(_ version: RemoteFile) -> Bool {
        let kind = PreviewKind(self)
        return matchesCacheVersion(version) && ((kind != .audio && kind != .video) || (size != nil && modified != nil))
    }
}

actor PreviewCache {
    static let bytesPerMiB: Int64 = 1_048_576
    static let defaultLimitMiB = 512
    static let limitStops = [128, 192, 256, 384, 512, 768, 1024, 1280, 1536, 1792, 2048,
                             2560, 3072, 4096, 5120, 6144, 8192, 10_240]

    static func clampedLimit(_ limit: Int) -> Int {
        min(max(limit, limitStops[0]), limitStops[limitStops.count - 1])
    }

    private struct Entry {
        let file: RemoteFile
        let url: URL
        let bytes: Int64
        var lastUsed = Date.now
    }

    private final class MediaStream {
        let version: RemoteFile
        let size: Int64
        let blockSize: Int64
        let staging: URL
        let file: FileHandle
        let progress: @Sendable (Double?) -> Void
        var pending: [Int64: Task<Data, Error>] = [:]
        var blocks: Set<Int64> = []
        var received: Int64 = 0
        var committed: URL?

        init(version: RemoteFile, size: Int64, staging: URL, file: FileHandle,
             progress: @escaping @Sendable (Double?) -> Void) {
            self.version = version
            self.size = size
            blockSize = PreviewKind(version) == .video ? 1_048_576 : 262_144
            self.staging = staging
            self.file = file
            self.progress = progress
        }
    }

    private struct CacheRecord: Codable {
        let shareID: String
        let path: [String]
        let modified: Date?
        let bytes: Int64

        init(_ file: RemoteFile) {
            shareID = file.location.share.id
            path = file.location.components
            modified = file.modified
            bytes = file.size ?? 0
        }

        func file(shares: [Share]) -> RemoteFile? {
            guard bytes >= 0, let share = shares.first(where: { $0.id == shareID }),
                  path.count > share.root.count, path.starts(with: share.root),
                  path.allSatisfy(Location.validComponent) else { return nil }
            return RemoteFile(location: Location(share: share, components: path),
                              isDirectory: false, size: bytes, modified: modified)
        }
    }

    private static let automaticRoot = FileManager.default.temporaryDirectory
        .appending(path: "ShareShelf-PreviewSessions", directoryHint: .isDirectory)
    private static let cleanPreviousSessions: Void = {
        let folders = try? FileManager.default.contentsOfDirectory(at: automaticRoot, includingPropertiesForKeys: nil)
        for folder in folders ?? [] where isAbandoned(folder) {
            try? FileManager.default.removeItem(at: folder)
        }
    }()

    private let shares: [Share]
    private let fileManager = FileManager.default
    private var automaticDirectory: URL
    private var manualDirectory: URL
    private let updates: AsyncStream<CacheStatus>.Continuation
    private var automatic: [Location: Entry] = [:]
    private var manual: [UUID: ManualCacheFile] = [:]
    private var manualByLocation: [Location: [ManualCacheFile]] = [:]
    private var leases: [URL: Int] = [:]
    private var transient: Set<URL> = []
    private struct PendingRemoval {
        let target: URL
        let bytes: Int64
    }

    private var pendingRemoval: [URL: PendingRemoval] = [:]
    private var mediaStreams: [UUID: MediaStream] = [:]
    private var budget: Int64
    private var generation = 0
    private var ended = false

    init(manualDirectory: URL, automaticDirectory: URL, limitMiB: Int, shares: [Share], updates: AsyncStream<CacheStatus>.Continuation) {
        self.shares = shares
        self.manualDirectory = manualDirectory
        self.automaticDirectory = automaticDirectory
        budget = Int64(limitMiB) * Self.bytesPerMiB
        self.updates = updates
    }

    deinit {
        updates.finish()
    }

    func loadFiles() throws -> CacheStatus {
        _ = Self.cleanPreviousSessions
        manual = Dictionary(try readRecords(in: &manualDirectory).map { ($0.file.id, $0.file) },
                            uniquingKeysWith: { first, _ in first })
        rebuildManualIndex()
        let records = try readRecords(in: &automaticDirectory).sorted { $0.entry.lastUsed > $1.entry.lastUsed }
        for record in records {
            let location = record.entry.file.location
            if automatic[location] == nil {
                automatic[location] = record.entry
            } else {
                _ = retire(record.entry.url, bytes: record.entry.bytes)
            }
        }
        trimAutomatic(reserving: 0)
        return makeStatus()
    }

    private func readRecords(in directory: inout URL) throws -> [(file: ManualCacheFile, entry: Entry)] {
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try? directory.setResourceValues(flags)
        let folders = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        return folders.compactMap { folder in
            if folder.lastPathComponent.hasPrefix(".incoming-"), Self.isAbandoned(folder) {
                try? fileManager.removeItem(at: folder)
                return nil
            }
            guard let id = UUID(uuidString: folder.lastPathComponent) else { return nil }
            let metadata = folder.appending(path: "record.json")
            if !fileManager.fileExists(atPath: metadata.path),
               let children = try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil),
               children.contains(where: { $0.lastPathComponent.hasPrefix(".retired-") && Self.isAbandoned($0) }) {
                try? fileManager.removeItem(at: folder)
                return nil
            }
            guard let data = try? Data(contentsOf: metadata),
                  let record = try? JSONDecoder().decode(CacheRecord.self, from: data),
                  let file = record.file(shares: shares) else { return nil }
            let url = payload(in: folder, for: file)
            guard let bytes = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  Int64(bytes) == record.bytes else { return nil }
            let accessed = try? metadata.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            return (ManualCacheFile(id: id, file: file, bytes: Int64(bytes)),
                    Entry(file: file, url: url, bytes: Int64(bytes), lastUsed: accessed ?? .distantPast))
        }
    }

    func setLimit(_ limitMiB: Int) {
        budget = Int64(limitMiB) * Self.bytesPerMiB
        var available = budget
        for id in Array(mediaStreams.keys) {
            guard let stream = mediaStreams[id], stream.committed == nil else { continue }
            if stream.size > available { endMediaStream(id) }
            else { available -= stream.size }
        }
        trimAutomatic(reserving: 0)
        publish()
    }

    @discardableResult
    func clearAutomatic() -> Bool {
        generation += 1
        for id in Array(mediaStreams.keys) { endMediaStream(id) }
        for (file, entry) in automatic where retire(entry.url, bytes: entry.bytes) {
            automatic.removeValue(forKey: file)
        }
        for url in Array(pendingRemoval.keys) where leases[url] == nil {
            if let entry = pendingRemoval[url] { removeWhenReleased(url, entry) }
        }
        publish()
        return automatic.isEmpty && pendingRemoval.keys.allSatisfy { leases[$0] != nil }
    }

    func endSession() {
        ended = true
        for id in Array(mediaStreams.keys) { endMediaStream(id) }
        updates.finish()
    }

    func cachedFile(for file: RemoteFile) -> URL? {
        guard !ended else { return nil }
        for hit in manualByLocation[file.location] ?? [] where file.canReuseCache(hit.file) {
            let url = payload(in: manualFolder(hit.id), for: hit.file)
            if fileManager.fileExists(atPath: url.path) { return retain(url) }
            manual.removeValue(forKey: hit.id)
            rebuildManualIndex()
            publish()
        }
        if var entry = automatic[file.location], file.canReuseCache(entry.file) {
            if fileManager.fileExists(atPath: entry.url.path) {
                entry.lastUsed = .now
                automatic[file.location] = entry
                let metadata = entry.url.deletingLastPathComponent().appending(path: "record.json")
                try? fileManager.setAttributes([.modificationDate: entry.lastUsed], ofItemAtPath: metadata.path)
                return retain(entry.url)
            }
            automatic.removeValue(forKey: file.location)
            publish()
        }
        return nil
    }

    func beginMediaStream(for version: RemoteFile, progress: @escaping @Sendable (Double?) -> Void) -> UUID? {
        guard !ended, version.modified != nil, let size = version.size, size > 0 else { return nil }
        let reserved = mediaStreams.values.filter { $0.committed == nil }.reduce(Int64(0)) { $0 + $1.size }
        guard size <= budget - reserved else { return nil }
        let staging = automaticDirectory.appending(path: ".incoming-" + Self.sessionFileName(), directoryHint: .isDirectory)
        let destination = payload(in: staging, for: version)
        do {
            try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
            guard fileManager.createFile(atPath: destination.path, contents: nil) else { throw BrowserError.insufficientSpace }
            let file = try FileHandle(forUpdating: destination)
            let id = UUID()
            mediaStreams[id] = MediaStream(version: version, size: size, staging: staging, file: file, progress: progress)
            return id
        } catch {
            try? fileManager.removeItem(at: staging)
            return nil
        }
    }

    func mediaBytes(_ range: Range<Int64>, for item: RemoteFile, using service: SMBService, stream id: UUID) async throws -> Data {
        guard let stream = mediaStreams[id], stream.version == item else {
            return try await service.read(item, range: range)
        }
        let start = range.lowerBound - range.lowerBound % stream.blockSize
        let end = min(stream.size, start + stream.blockSize)
        let wantedEnd = min(end, range.upperBound)
        if stream.blocks.contains(start) {
            do {
                try stream.file.seek(toOffset: UInt64(range.lowerBound))
                let count = Int(wantedEnd - range.lowerBound)
                if let data = try stream.file.read(upToCount: count), data.count == count { return data }
            } catch {}
            endMediaStream(id)
            return try await service.read(item, range: range)
        }

        let fetch: Task<Data, Error>
        if let pending = stream.pending[start] {
            fetch = pending
        } else {
            fetch = Task { try await fetchMediaBlock(start..<end, in: stream, id: id, using: service) }
            stream.pending[start] = fetch
        }
        do {
            let block = try await fetch.value
            try Task.checkCancellation()
            return block.subdata(in: Int(range.lowerBound - start)..<Int(wantedEnd - start))
        } catch {
            try Task.checkCancellation()
            guard mediaStreams[id] == nil, !ended else { throw error }
            return try await service.read(item, range: range)
        }
    }

    func fillMediaStream(_ id: UUID, using service: SMBService) async {
        guard let stream = mediaStreams[id] else { return }
        var start: Int64 = 0
        while start < stream.size, !Task.isCancelled, mediaStreams[id] === stream, stream.committed == nil {
            let end = min(stream.size, start + stream.blockSize)
            if !stream.blocks.contains(start) {
                do { _ = try await mediaBytes(start..<end, for: stream.version, using: service, stream: id) }
                catch { return }
            }
            start = end
        }
    }

    func endMediaStream(_ id: UUID) {
        guard let stream = mediaStreams.removeValue(forKey: id) else { return }
        for task in stream.pending.values { task.cancel() }
        try? stream.file.close()
        if let url = stream.committed { release(url) }
        else { try? removeIfPresent(stream.staging) }
        stream.progress(nil)
    }

    private func fetchMediaBlock(_ range: Range<Int64>, in stream: MediaStream, id: UUID, using service: SMBService) async throws -> Data {
        defer { stream.pending.removeValue(forKey: range.lowerBound) }
        var data = Data()
        while Int64(data.count) < range.upperBound - range.lowerBound {
            let offset = range.lowerBound + Int64(data.count)
            let bytes = try await service.read(stream.version, range: offset..<range.upperBound)
            try Task.checkCancellation()
            guard !bytes.isEmpty, Int64(bytes.count) <= range.upperBound - offset else { throw BrowserError.emptyResponse }
            data.append(bytes)
        }
        guard mediaStreams[id] === stream else { return data }
        do {
            try stream.file.seek(toOffset: UInt64(range.lowerBound))
            try stream.file.write(contentsOf: data)
        } catch {
            endMediaStream(id)
            return data
        }
        stream.blocks.insert(range.lowerBound)
        stream.received += Int64(data.count)
        if stream.received == stream.size {
            await finishMediaStream(id, stream: stream, using: service)
        } else {
            stream.progress(Double(stream.received) / Double(stream.size))
        }
        return data
    }

    private func finishMediaStream(_ id: UUID, stream: MediaStream, using service: SMBService) async {
        do {
            let current = try await service.fileVersion(stream.version)
            guard mediaStreams[id] === stream else { return }
            guard current == stream.version else {
                endMediaStream(id)
                return
            }
            if let hit = cachedFile(for: current) {
                release(hit)
                endMediaStream(id)
                return
            }
            guard let url = storeAutomatic(current, staging: stream.staging, reserving: stream.size, inFlight: id) else {
                endMediaStream(id)
                return
            }
            stream.committed = retain(url)
            stream.progress(nil)
        } catch {
            endMediaStream(id)
        }
    }

    func localFile(
        for item: RemoteFile,
        using service: SMBService,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        if let hit = cachedFile(for: item) { return hit }
        let ticket = generation
        let staging = automaticDirectory.appending(path: ".incoming-" + Self.sessionFileName(), directoryHint: .isDirectory)
        let destination = payload(in: staging, for: item)
        let version: RemoteFile
        do {
            version = try await download(item, using: service, to: destination,
                                         limit: PreviewKind(item).downloadLimit, progress: progress)
        } catch {
            try? fileManager.removeItem(at: staging)
            throw error
        }
        if let hit = cachedFile(for: version) {
            try? fileManager.removeItem(at: staging)
            return hit
        }
        let size = version.size ?? 0
        if !ended, ticket == generation, PreviewKind(item) != .video, version.modified != nil,
           let url = storeAutomatic(version, staging: staging, reserving: size) {
            return retain(url)
        }
        transient.insert(destination)
        return retain(destination)
    }

    func cacheManually(
        _ item: RemoteFile,
        using service: SMBService,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        guard !ended else { throw CancellationError() }
        guard !item.isDirectory else { throw BrowserError.emptyResponse }
        let id = UUID()
        let folder = manualFolder(id)
        let staging = manualDirectory.appending(path: ".incoming-" + Self.sessionFileName(),
                                                directoryHint: .isDirectory)
        defer { try? fileManager.removeItem(at: staging) }
        let version: RemoteFile
        if let entry = automatic[item.location], item.canReuseCache(entry.file),
           fileManager.fileExists(atPath: entry.url.path) {
            try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
            try fileManager.copyItem(at: entry.url, to: payload(in: staging, for: item))
            version = entry.file
        } else {
            version = try await download(item, using: service, to: payload(in: staging, for: item),
                                         limit: nil, progress: progress)
        }
        try Task.checkCancellation()
        guard !ended else { throw CancellationError() }
        guard manualByLocation[version.location]?.contains(where: { $0.file == version }) != true else { return }
        try commit(version, from: staging, to: folder)
        manual[id] = ManualCacheFile(id: id, file: version, bytes: version.size ?? 0)
        rebuildManualIndex()
        if let entry = automatic[version.location], entry.file == version, retire(entry.url, bytes: entry.bytes) {
            automatic.removeValue(forKey: version.location)
        }
        publish()
    }

    func removeManual(_ id: UUID) throws {
        guard let entry = manual[id] else { return }
        let folder = manualFolder(id)
        let url = payload(in: folder, for: entry.file)
        guard retire(url, bytes: entry.bytes) else { throw CocoaError(.fileWriteUnknown) }
        manual.removeValue(forKey: id)
        rebuildManualIndex()
        publish()
    }

    func release(_ url: URL) {
        guard let count = leases[url] else { return }
        if count > 1 {
            leases[url] = count - 1
            return
        }
        leases.removeValue(forKey: url)
        if let entry = pendingRemoval[url] {
            removeWhenReleased(url, entry)
            publish()
        } else if transient.remove(url) != nil {
            try? removeIfPresent(url.deletingLastPathComponent())
        }
    }

    private func retain(_ url: URL) -> URL {
        leases[url, default: 0] += 1
        return url
    }

    private func rebuildManualIndex() {
        manualByLocation = Dictionary(grouping: manual.values, by: { $0.file.location }).mapValues { files in
            files.sorted { ($0.file.modified ?? .distantPast) > ($1.file.modified ?? .distantPast) }
        }
    }

    private func makeStatus() -> CacheStatus {
        let list = manual.values.sorted {
            let comparison = $0.file.location.breadcrumb.localizedStandardCompare($1.file.location.breadcrumb)
            if comparison != .orderedSame { return comparison == .orderedAscending }
            return ($0.file.modified ?? .distantPast) > ($1.file.modified ?? .distantPast)
        }
        return CacheStatus(
            automatic: automatic.mapValues(\.file), manualByLocation: manualByLocation, manualFiles: list,
            automaticBytes: automatic.values.reduce(0) { $0 + $1.bytes },
            manualBytes: list.reduce(0) { $0 + $1.bytes },
            pendingRemovalBytes: pendingRemoval.values.reduce(0) { $0 + $1.bytes }
        )
    }

    private func publish() { updates.yield(makeStatus()) }

    @discardableResult
    private func trimAutomatic(reserving bytes: Int64) -> Bool {
        var stored = automatic.values.reduce(Int64(0)) { $0 + $1.bytes }
        for (file, entry) in automatic.sorted(by: { $0.value.lastUsed < $1.value.lastUsed }) {
            guard budget == 0 || stored > budget - bytes else { break }
            if retire(entry.url, bytes: entry.bytes) {
                stored -= entry.bytes
                automatic.removeValue(forKey: file)
            }
        }
        return stored <= budget - bytes
    }

    private func storeAutomatic(_ version: RemoteFile, staging: URL, reserving bytes: Int64,
                                inFlight: UUID? = nil) -> URL? {
        let reserved = mediaStreams.filter { $0.key != inFlight && $0.value.committed == nil }
            .values.reduce(Int64(0)) { $0 + $1.size }
        guard budget > 0, bytes <= budget - reserved else { return nil }
        if let stale = automatic[version.location], !retire(stale.url, bytes: stale.bytes) { return nil }
        automatic.removeValue(forKey: version.location)
        defer { publish() }
        guard trimAutomatic(reserving: bytes + reserved) else { return nil }
        let folder = automaticDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        do {
            try commit(version, from: staging, to: folder)
            let url = payload(in: folder, for: version)
            automatic[version.location] = Entry(file: version, url: url, bytes: bytes)
            return url
        } catch {
            return nil
        }
    }

    private func commit(_ version: RemoteFile, from staging: URL, to folder: URL) throws {
        try JSONEncoder().encode(CacheRecord(version)).write(to: staging.appending(path: "record.json"), options: .atomic)
        try fileManager.moveItem(at: staging, to: folder)
    }

    private func retire(_ url: URL, bytes: Int64) -> Bool {
        let folder = url.deletingLastPathComponent()
        do {
            if leases[url] == nil {
                try removeIfPresent(folder)
            } else {
                let marker = folder.appending(path: ".retired-" + Self.sessionFileName())
                try fileManager.moveItem(at: folder.appending(path: "record.json"), to: marker)
                pendingRemoval[url] = PendingRemoval(target: folder, bytes: bytes)
            }
            return true
        } catch {
            return false
        }
    }

    private func removeWhenReleased(_ url: URL, _ entry: PendingRemoval) {
        if leases[url] == nil {
            do {
                try removeIfPresent(entry.target)
                pendingRemoval.removeValue(forKey: url)
                return
            } catch {
                // Keep failed removals in the usage total and retry on the next clear.
            }
        }
        pendingRemoval[url] = entry
    }

    private func removeIfPresent(_ url: URL) throws {
        do {
            try fileManager.removeItem(at: url)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain &&
            error.code == NSFileNoSuchFileError {
            return
        }
    }

    private static func sessionFileName() -> String {
        "\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)"
    }

    private static func isAbandoned(_ folder: URL) -> Bool {
        let name = folder.lastPathComponent
        let session = name.hasPrefix(".") ? name.split(separator: "-", maxSplits: 1).last ?? "" : name[...]
        let parts = session.split(separator: "-", maxSplits: 1)
        guard parts.count == 2, let pid = Int32(parts[0]), pid > 0,
              UUID(uuidString: String(parts[1])) != nil else { return false }
        return kill(pid, 0) == -1 && errno == ESRCH
    }

    private func manualFolder(_ id: UUID) -> URL {
        manualDirectory.appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    private func payload(in folder: URL, for file: RemoteFile, name: String = "file") -> URL {
        let url = folder.appending(path: name)
        return file.fileExtension.isEmpty ? url : url.appendingPathExtension(file.fileExtension)
    }

    private func download(
        _ item: RemoteFile,
        using service: SMBService,
        to destination: URL,
        limit: Int64?,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> RemoteFile {
        let version = try await service.fileVersion(item)
        guard let size = version.size, size >= 0 else { throw BrowserError.emptyResponse }
        if let limit, size > limit { throw BrowserError.tooLarge }
        guard item.matchesCacheVersion(version) else { throw BrowserError.changed }
        try checkTransfer()
        let folder = destination.deletingLastPathComponent()
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        if let capacity = try? folder.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey
        ]) {
            let free = max(capacity.volumeAvailableCapacityForImportantUsage ?? 0,
                           Int64(capacity.volumeAvailableCapacity ?? 0))
            if free - 32 * Self.bytesPerMiB < size { throw BrowserError.insufficientSpace }
        }
        let partial = folder.appending(path: "\(UUID().uuidString).partial")
        guard fileManager.createFile(atPath: partial.path, contents: nil) else { throw BrowserError.insufficientSpace }
        defer { try? fileManager.removeItem(at: partial) }
        let file = try FileHandle(forWritingTo: partial)
        defer { try? file.close() }
        var offset: Int64 = 0
        while offset < size {
            try checkTransfer()
            let end = offset + min(size - offset, Self.bytesPerMiB)
            let data = try await service.read(item, range: offset..<end)
            try checkTransfer()
            guard !data.isEmpty, Int64(data.count) <= end - offset else { throw BrowserError.emptyResponse }
            try file.write(contentsOf: data)
            offset += Int64(data.count)
            progress(Double(offset) / Double(size))
        }
        let finalVersion = try await service.fileVersion(item)
        try checkTransfer()
        guard finalVersion == version else { throw BrowserError.changed }
        try file.close()
        try fileManager.moveItem(at: partial, to: destination)
        return version
    }

    private func checkTransfer() throws {
        try Task.checkCancellation()
        if ended { throw CancellationError() }
    }
}
