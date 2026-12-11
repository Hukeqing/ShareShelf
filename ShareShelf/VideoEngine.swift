import Foundation
import Libmpv
import QuartzCore

enum VideoTrackKind: String, CaseIterable, Identifiable, Sendable {
    case video, audio, sub

    var id: Self { self }
    var title: String {
        switch self {
        case .video: String(localized: "视频轨道")
        case .audio: String(localized: "音轨")
        case .sub: String(localized: "字幕")
        }
    }
    var property: String {
        switch self {
        case .video: "vid"
        case .audio: "aid"
        case .sub: "sid"
        }
    }
}

struct VideoTrack: Equatable, Identifiable, Sendable {
    let kind: VideoTrackKind
    let number: Int64
    let title: String?
    let language: String?
    let codec: String?
    let width: Int64?
    let height: Int64?
    let fps: Double?
    let dolbyVisionProfile: Int64?
    let channels: String?
    let selected: Bool

    var id: String { "\(kind.rawValue)-\(number)" }
    var resolution: String? {
        guard let width, let height, width > 0, height > 0 else { return nil }
        return "\(width) × \(height)"
    }
    var label: String {
        let name = title?.isEmpty == false ? title : language.flatMap { code -> String? in
            guard code != "und", !code.isEmpty else { return nil }
            return Locale.current.localizedString(forLanguageCode: code) ?? code
        }
        return [name ?? "\(kind.title) \(number)", resolution, codec?.uppercased(), channels]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

struct VideoDetails: Equatable, Sendable {
    let duration: Double
    let tracks: [VideoTrack]
}

struct VideoPlaybackState: Equatable, Sendable {
    var position = 0.0
    var duration = 0.0
    var bufferedUntil = 0.0
    var paused = false
    var buffering = false
    var ended = false
    var tracks: [VideoTrack] = []
}

enum VideoEngineError: LocalizedError {
    case initialization, unreadable, noVideo, timedOut, probeLimit

    var errorDescription: String? {
        switch self {
        case .initialization: String(localized: "无法启动 libmpv。")
        case .unreadable: String(localized: "libmpv 无法打开此视频。")
        case .noVideo: String(localized: "文件中没有可播放的视频轨道。")
        case .timedOut: String(localized: "读取视频超时。")
        case .probeLimit: String(localized: "未能在预览读取范围内取得视频信息。")
        }
    }
}

extension VideoEngineError {
    static func message(_ error: Error, local: Bool) -> String {
        (error as? Self)?.localizedDescription ?? BrowserError.description(error, local: local)
    }
}

private final class VideoRead: @unchecked Sendable {
    private let lock = NSLock()
    private let ready = DispatchSemaphore(value: 0)
    private var result: Result<Data, Error>?
    private var task: Task<Void, Never>?

    func start(_ operation: @escaping @Sendable () async throws -> Data) {
        lock.withLock {
            guard result == nil else { return }
            task = Task.detached(priority: .userInitiated) {
                do { self.complete(.success(try await operation())) }
                catch { self.complete(.failure(error)) }
            }
        }
    }

    private func complete(_ value: Result<Data, Error>) {
        lock.withLock {
            guard result == nil else { return }
            result = value
            task = nil
            ready.signal()
        }
    }

    func cancel(_ error: Error = CancellationError()) {
        lock.withLock {
            guard result == nil else { return }
            result = .failure(error)
            task?.cancel()
            task = nil
            ready.signal()
        }
    }

    func value() throws -> Data {
        if ready.wait(timeout: .now() + 12) == .timedOut { cancel(VideoEngineError.timedOut) }
        return try lock.withLock { try result!.get() }
    }
}

final class VideoByteSource: @unchecked Sendable {
    let size: Int64
    let uri = "shareshelf-video://\(UUID().uuidString)"
    private let readRange: @Sendable (Range<Int64>) async throws -> Data
    private let lock = NSLock()
    private var current: [UUID: VideoRead] = [:]
    private var remaining: Int64?
    private var stopped = false
    private var error: Error?

    init(size: Int64, limit: Int64? = nil, read: @escaping @Sendable (Range<Int64>) async throws -> Data) {
        self.size = size
        remaining = limit
        readRange = read
    }

    var failure: Error? { lock.withLock { error } }

    func stop() {
        lock.withLock {
            stopped = true
            for read in current.values { read.cancel() }
        }
    }

    fileprivate func begin(_ request: VideoRead, id: UUID, range: Range<Int64>) throws {
        try lock.withLock {
            guard !stopped else { throw CancellationError() }
            let length = range.upperBound - range.lowerBound
            if let remaining {
                guard remaining >= length else {
                    error = VideoEngineError.probeLimit
                    throw VideoEngineError.probeLimit
                }
                self.remaining = remaining - length
            }
            current[id] = request
            request.start { [readRange] in try await readRange(range) }
        }
    }

    fileprivate func end(_ id: UUID, error: Error?) {
        lock.withLock {
            current[id] = nil
            if let error, !(error is CancellationError), self.error == nil { self.error = error }
        }
    }
}

private final class VideoStreamCursor {
    let source: VideoByteSource
    private let lock = NSLock()
    private var cancelled = false
    private var activeRead: VideoRead?
    // libmpv serializes read and seek. Only cancellation can arrive from another thread.
    private var offset: Int64 = 0
    private var blockStart: Int64 = 0
    private var block = Data()

    init(source: VideoByteSource) { self.source = source }

    func read(into buffer: UnsafeMutablePointer<CChar>, count: UInt64) -> Int64 {
        guard !lock.withLock({ cancelled }) else { return -1 }
        guard count > 0, offset < source.size else { return 0 }
        if offset < blockStart || offset >= blockStart + Int64(block.count) {
            let read = VideoRead()
            let id = UUID()
            lock.withLock {
                activeRead = read
                if cancelled { read.cancel() }
            }
            defer { lock.withLock { activeRead = nil } }
            let aligned = offset - offset % 1_048_576
            let end = aligned + min(1_048_576, source.size - aligned)
            do {
                try source.begin(read, id: id, range: aligned..<end)
                let data = try read.value()
                guard Int64(data.count) == end - aligned else { throw BrowserError.emptyResponse }
                blockStart = aligned
                block = data
                source.end(id, error: nil)
            } catch {
                source.end(id, error: error)
                return -1
            }
        }

        let start = Int(offset - blockStart)
        let length = Int(min(count, UInt64(block.count - start)))
        let destination = UnsafeMutableRawBufferPointer(start: buffer, count: length)
        _ = block.copyBytes(to: destination, from: start..<(start + length))
        offset += Int64(length)
        return Int64(length)
    }

    func seek(to position: Int64) -> Int64 {
        guard !lock.withLock({ cancelled }), position >= 0, position <= source.size else { return -1 }
        offset = position
        return position
    }

    func cancel() {
        lock.withLock {
            cancelled = true
            activeRead?.cancel()
        }
    }
}

private func openVideoStream(_ context: UnsafeMutableRawPointer?, _ uri: UnsafeMutablePointer<CChar>?,
                             _ info: UnsafeMutablePointer<mpv_stream_cb_info>?) -> Int32 {
    guard let context, let uri, let info else { return MPV_ERROR_LOADING_FAILED.rawValue }
    let source = Unmanaged<VideoByteSource>.fromOpaque(context).takeUnretainedValue()
    guard String(cString: uri) == source.uri else { return MPV_ERROR_LOADING_FAILED.rawValue }
    info.pointee.cookie = Unmanaged.passRetained(VideoStreamCursor(source: source)).toOpaque()
    info.pointee.read_fn = { cookie, buffer, count in
        guard let cookie, let buffer else { return -1 }
        return Unmanaged<VideoStreamCursor>.fromOpaque(cookie).takeUnretainedValue().read(into: buffer, count: count)
    }
    info.pointee.seek_fn = { cookie, offset in
        guard let cookie else { return -1 }
        return Unmanaged<VideoStreamCursor>.fromOpaque(cookie).takeUnretainedValue().seek(to: offset)
    }
    info.pointee.size_fn = { cookie in
        guard let cookie else { return -1 }
        return Unmanaged<VideoStreamCursor>.fromOpaque(cookie).takeUnretainedValue().source.size
    }
    info.pointee.cancel_fn = { cookie in
        guard let cookie else { return }
        Unmanaged<VideoStreamCursor>.fromOpaque(cookie).takeUnretainedValue().cancel()
    }
    info.pointee.close_fn = { cookie in
        guard let cookie else { return }
        Unmanaged<VideoStreamCursor>.fromOpaque(cookie).release()
    }
    return 0
}

final class VideoInput: Sendable {
    let path: String
    let stream: VideoByteSource?
    private let cleanup: @Sendable () async -> Void

    init(path: String, stream: VideoByteSource? = nil, cleanup: @escaping @Sendable () async -> Void = {}) {
        self.path = path
        self.stream = stream
        self.cleanup = cleanup
    }

    deinit {
        let release = cleanup
        Task { await release() }
    }

    static func prepare(_ item: RemoteFile, source: PreviewSource, probe: Bool,
                        progress: @escaping @Sendable (Double?) -> Void) async throws -> VideoInput {
        switch source {
        case .local(let url):
            return VideoInput(path: url.path)
        case .remote(let service, let cache):
            if let url = await cache.cachedFile(for: item) {
                return VideoInput(path: url.path) { await cache.release(url) }
            }

            let version = try await service.fileVersion(item)
            try Task.checkCancellation()
            guard let size = version.size, size > 0 else { throw BrowserError.emptyResponse }
            if let url = await cache.cachedFile(for: version) {
                return VideoInput(path: url.path) { await cache.release(url) }
            }
            let streamID = if probe { nil as UUID? } else {
                await cache.beginMediaStream(for: version, progress: progress)
            }
            if streamID != nil { progress(0) }
            let stream = VideoByteSource(size: size, limit: probe ? 24 * 1_048_576 : nil) { range in
                var bytes = Data()
                while Int64(bytes.count) < range.upperBound - range.lowerBound {
                    try Task.checkCancellation()
                    let start = range.lowerBound + Int64(bytes.count)
                    let wanted = start..<range.upperBound
                    let next = if let streamID {
                        try await cache.mediaBytes(wanted, for: version, using: service, stream: streamID)
                    } else {
                        try await service.read(version, range: wanted)
                    }
                    guard !next.isEmpty, Int64(next.count) <= range.upperBound - start else {
                        throw BrowserError.emptyResponse
                    }
                    bytes.append(next)
                }
                return bytes
            }
            return VideoInput(path: stream.uri, stream: stream) {
                if let streamID { await cache.endMediaStream(streamID) }
            }
        }
    }
}

enum VideoSubtitleSelection: Hashable, Identifiable, Sendable {
    case sibling(RemoteFile)
    case imported(URL)

    static let extensions = ["srt", "ass", "ssa", "vtt", "smi", "sami", "sub", "sup"]
    private static let maximumSize: Int64 = 64 * 1_048_576

    var id: Self { self }
    var name: String {
        switch self {
        case .sibling(let file): file.name
        case .imported(let url): url.lastPathComponent
        }
    }

    static func supports(_ name: String) -> Bool {
        extensions.contains((name as NSString).pathExtension.lowercased())
    }

    func prepare(using source: PreviewSource) async throws -> VideoSubtitleAsset {
        guard Self.supports(name) else { throw VideoSubtitleError.unsupported }
        let asset = try VideoSubtitleAsset(name: name)
        switch (self, source) {
        case (.sibling(let file), .remote(let service, _)):
            let version = try await service.fileVersion(file)
            guard let size = version.size, size > 0 else { throw VideoSubtitleError.unreadable }
            guard size <= Self.maximumSize else { throw VideoSubtitleError.tooLarge }
            guard FileManager.default.createFile(atPath: asset.url.path, contents: nil) else {
                throw BrowserError.insufficientSpace
            }
            let handle = try FileHandle(forWritingTo: asset.url)
            defer { try? handle.close() }
            var offset: Int64 = 0
            while offset < size {
                try Task.checkCancellation()
                let end = offset + min(size - offset, 1_048_576)
                let bytes = try await service.read(version, range: offset..<end)
                guard !bytes.isEmpty, Int64(bytes.count) <= end - offset else { throw VideoSubtitleError.unreadable }
                try handle.write(contentsOf: bytes)
                offset += Int64(bytes.count)
            }
            guard try await service.fileVersion(file) == version else { throw BrowserError.changed }
        case (.sibling, .local(let url)):
            try await Self.copy(from: url, to: asset.url)
        case (.imported(let url), _):
            try await Self.copy(from: url, to: asset.url)
        }
        try Task.checkCancellation()
        return asset
    }

    private static func copy(from source: URL, to destination: URL) async throws {
        let work = Task.detached {
            let securityScope = source.startAccessingSecurityScopedResource()
            defer { if securityScope { source.stopAccessingSecurityScopedResource() } }
            let info = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard info.isRegularFile == true, let size = info.fileSize, size > 0 else {
                throw VideoSubtitleError.unreadable
            }
            guard size <= maximumSize else { throw VideoSubtitleError.tooLarge }

            let file = try FileHandle(forReadingFrom: source)
            defer { try? file.close() }
            let bytes = try file.read(upToCount: Int(maximumSize) + 1) ?? Data()
            guard !bytes.isEmpty else { throw VideoSubtitleError.unreadable }
            guard bytes.count <= maximumSize else { throw VideoSubtitleError.tooLarge }
            try Task.checkCancellation()
            try bytes.write(to: destination, options: .atomic)
        }
        try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }
}

enum VideoSubtitleError: LocalizedError {
    case unsupported, tooLarge, unreadable

    var errorDescription: String? {
        switch self {
        case .unsupported: String(localized: "此字幕文件格式暂不支持。")
        case .tooLarge: String(localized: "字幕文件超过 64 MiB。")
        case .unreadable: String(localized: "无法读取此字幕。请检查文件内容和格式。")
        }
    }
}

final class VideoSubtitleAsset: Sendable {
    let name: String
    let url: URL
    private let directory: URL

    init(name: String) throws {
        self.name = name
        directory = FileManager.default.temporaryDirectory.appending(path: "ShareShelf-Subtitle-" + UUID().uuidString,
                                                                   directoryHint: .isDirectory)
        url = directory.appending(path: "subtitle." + (name as NSString).pathExtension.lowercased())
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}

enum VideoEvent: Sendable {
    case details(VideoDetails)
    case playback(VideoPlaybackState)
    case failure(Error)
}

final class VideoEngine: @unchecked Sendable {
    let events: AsyncStream<VideoEvent>
    private let output: AsyncStream<VideoEvent>.Continuation
    private let queue = DispatchQueue(label: "ShareShelf.video-engine", qos: .userInitiated)
    private let input: VideoInput
    private let layer: CAMetalLayer?
    private let lock = NSLock()
    private var stopped = false

    // The libmpv client, timer and snapshots belong to the engine queue.
    private var client: OpaquePointer?
    private var timer: DispatchSourceTimer?
    private var outputResize: DispatchWorkItem?
    private var subtitles: [VideoSubtitleSelection: VideoSubtitleAsset] = [:]
    private struct SubtitleRequest {
        let selection: VideoSubtitleSelection
        let asset: VideoSubtitleAsset
        let reply: CheckedContinuation<Void, Error>
    }
    private var subtitleRequest: SubtitleRequest?
    private static let subtitleCommandID: UInt64 = 2
    private var videoOutput = "gpu-next"
    private var latest = VideoPlaybackState()
    private var tracksDirty = true
    private var hasSnapshot = false
    private var loaded = false
    private let loadDeadline = DispatchTime.now() + 20
    private static let configureGPU: Void = {
        // Preserve an explicit setting supplied to the app, and keep dependency logs at error level by default.
        setenv("MVK_CONFIG_LOG_LEVEL", "1", 0)
    }()

    init(input: VideoInput, layer: CAMetalLayer?, volume: Int = 100, muted: Bool = false) {
        self.input = input
        self.layer = layer
        (events, output) = AsyncStream.makeStream(of: VideoEvent.self)
        queue.async { self.start(volume: volume, muted: muted) }
    }

    func stop() {
        let shouldStop = lock.withLock {
            guard !stopped else { return false }
            stopped = true
            return true
        }
        guard shouldStop else { return }
        input.stream?.stop()
        queue.async { self.shutdown() }
    }

    func command(_ arguments: [String]) {
        queue.async {
            guard let client = self.client, !self.isStopped else { return }
            _ = Self.send(arguments, to: client)
        }
    }

    func addSubtitle(_ selection: VideoSubtitleSelection, source: PreviewSource) async throws {
        let existing = await withCheckedContinuation { reply in
            queue.async { reply.resume(returning: self.subtitles[selection]) }
        }
        let asset: VideoSubtitleAsset
        if let existing { asset = existing }
        else { asset = try await selection.prepare(using: source) }
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
            queue.async {
                guard let client = self.client, !self.isStopped, self.subtitleRequest == nil else {
                    reply.resume(throwing: CancellationError())
                    return
                }
                self.subtitleRequest = SubtitleRequest(selection: selection, asset: asset, reply: reply)
                let arguments = ["sub-add", asset.url.path, "cached", asset.name]
                if Self.send(arguments, to: client, replyID: Self.subtitleCommandID) < 0 {
                    self.completeSubtitle(success: false)
                }
            }
        }
    }

    private func completeSubtitle(success: Bool) {
        guard let request = subtitleRequest else { return }
        subtitleRequest = nil
        if success {
            subtitles[request.selection] = request.asset
            tracksDirty = true
            request.reply.resume()
        } else {
            request.reply.resume(throwing: VideoSubtitleError.unreadable)
        }
    }

    func resizeOutput(to size: CGSize?) {
        queue.async {
            guard !self.isStopped else { return }
            self.outputResize?.cancel()
            self.outputResize = nil
            guard let size else { return }
            let refresh = DispatchWorkItem { [weak self] in self?.refreshOutput(for: size) }
            self.outputResize = refresh
            self.queue.asyncAfter(deadline: .now() + .milliseconds(180), execute: refresh)
        }
    }

    private func refreshOutput(for size: CGSize) {
        outputResize = nil
        guard let client, layer != nil, loaded, !isStopped else { return }
        let current = CGSize(width: Self.number(client, "osd-width"), height: Self.number(client, "osd-height"))
        guard current.width > 0, current.height > 0, current != size else { return }

        // MPVKit 1.0.0's MoltenVK context does not signal external resizes to libmpv.
        // Changing the output list asks libmpv to reconfigure the same driver on the existing session.
        let next = videoOutput == "gpu-next" ? "gpu-next," : "gpu-next"
        if Self.send(["set", "vo", next], to: client) >= 0 { videoOutput = next }
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    private func start(volume: Int, muted: Bool) {
        guard !isStopped else { return }
        guard let handle = mpv_create() else { fail(VideoEngineError.initialization); return }
        client = handle
        var options = [
            "config": "no", "load-scripts": "no", "osc": "no", "input-default-bindings": "no",
            "input-vo-keyboard": "no", "input-media-keys": "no", "terminal": "no", "ytdl": "no",
            "access-references": "no", "autoload-files": "no", "idle": "yes",
            "msg-level": "all=no", "sub-auto": "no", "audio-file-auto": "no",
        ]
        if let layer {
            _ = Self.configureGPU
            // MPVKit's Apple Vulkan context accepts an externally owned CAMetalLayer.
            var windowID = Int64(Int(bitPattern: Unmanaged.passUnretained(layer).toOpaque()))
            guard mpv_set_option(handle, "wid", MPV_FORMAT_INT64, &windowID) >= 0 else {
                fail(VideoEngineError.initialization)
                return
            }
            options["vo"] = videoOutput
            options["gpu-api"] = "vulkan"
            options["gpu-context"] = "moltenvk"
            options["hwdec"] = "videotoolbox"
            #if os(macOS)
            // mpv 0.41.0's CoreAudio hotplug callback can outlive a failed audio output
            // (mpv #18274). Use its AVFoundation output to avoid that callback.
            options["ao"] = "avfoundation"
            #endif
            options["volume"] = String(volume)
            options["mute"] = muted ? "yes" : "no"
            options["keep-open"] = "yes"
            options["cache"] = input.stream == nil ? "auto" : "yes"
            options["demuxer-max-bytes"] = "48MiB"
            options["demuxer-max-back-bytes"] = "16MiB"
            options["cache-secs"] = "18"
            options["subs-with-matching-audio"] = "yes"
            options["sub-use-margins"] = "no"
            options["sub-ass-force-margins"] = "no"
        } else {
            options["vo"] = "null"
            options["ao"] = "null"
            options["aid"] = "no"
            options["sid"] = "no"
            options["pause"] = "yes"
            options["cache"] = "no"
        }
        let required: Set<String> = ["access-references", "autoload-files", "vo", "gpu-api", "gpu-context"]
        for (name, value) in options {
            if mpv_set_option_string(handle, name, value) < 0, required.contains(name) {
                fail(VideoEngineError.initialization)
                return
            }
        }
        if let source = input.stream {
            let context = Unmanaged.passUnretained(source).toOpaque()
            guard mpv_stream_cb_add_ro(handle, "shareshelf-video", context, openVideoStream) >= 0 else {
                fail(VideoEngineError.initialization)
                return
            }
        }
        guard mpv_initialize(handle) >= 0, Self.send(["loadfile", input.path, "replace"], to: handle) >= 0 else {
            fail(VideoEngineError.initialization)
            return
        }
        mpv_observe_property(handle, 1, "track-list", MPV_FORMAT_NONE)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(layer == nil ? 70 : 170), leeway: .milliseconds(20))
        timer.setEventHandler { [weak self] in self?.tick() }
        self.timer = timer
        timer.resume()
    }

    private func tick() {
        guard let client, !isStopped else { return }
        while let event = mpv_wait_event(client, 0)?.pointee, event.event_id != MPV_EVENT_NONE {
            switch event.event_id {
            case MPV_EVENT_FILE_LOADED:
                loaded = true
                let tracks = Self.readTracks(client)
                guard tracks.contains(where: { $0.kind == .video }) else { fail(VideoEngineError.noVideo); return }
                latest.tracks = tracks
                latest.duration = Self.number(client, "duration")
                output.yield(.details(VideoDetails(duration: latest.duration, tracks: tracks)))
                if layer == nil { shutdown(); return }
            case MPV_EVENT_PROPERTY_CHANGE:
                tracksDirty = true
            case MPV_EVENT_COMMAND_REPLY where event.reply_userdata == Self.subtitleCommandID:
                completeSubtitle(success: event.error >= 0)
            case MPV_EVENT_END_FILE:
                if let data = event.data?.assumingMemoryBound(to: mpv_event_end_file.self).pointee,
                   data.reason == MPV_END_FILE_REASON_ERROR || data.reason == MPV_END_FILE_REASON_EOF {
                    fail(input.stream?.failure ?? VideoEngineError.unreadable)
                    return
                }
            case MPV_EVENT_SHUTDOWN:
                fail(VideoEngineError.unreadable)
                return
            default: break
            }
        }
        guard loaded else {
            if DispatchTime.now() > loadDeadline { fail(input.stream?.failure ?? VideoEngineError.timedOut) }
            return
        }
        var state = latest
        if tracksDirty {
            state.tracks = Self.readTracks(client)
            tracksDirty = false
        }
        state.position = Self.number(client, "time-pos")
        state.duration = Self.number(client, "duration")
        state.bufferedUntil = Self.number(client, "demuxer-cache-time")
        state.paused = Self.flag(client, "pause")
        state.buffering = Self.flag(client, "paused-for-cache") || Self.flag(client, "seeking")
        state.ended = Self.flag(client, "eof-reached")
        if !hasSnapshot || state != latest {
            hasSnapshot = true
            latest = state
            output.yield(.playback(state))
        }
    }

    private func fail(_ error: Error) {
        output.yield(.failure(error))
        shutdown()
    }

    private func shutdown() {
        outputResize?.cancel()
        outputResize = nil
        timer?.cancel()
        timer = nil
        input.stream?.stop()
        if let client { mpv_terminate_destroy(client) }
        client = nil
        subtitleRequest?.reply.resume(throwing: CancellationError())
        subtitleRequest = nil
        subtitles.removeAll()
        output.finish()
    }

    private static func send(_ arguments: [String], to client: OpaquePointer, replyID: UInt64 = 0) -> Int32 {
        let strings = arguments.map { strdup($0) }
        defer { strings.forEach { free($0) } }
        var pointers = strings.map { $0.map { UnsafePointer($0) } }
        pointers.append(nil)
        return pointers.withUnsafeMutableBufferPointer { mpv_command_async(client, replyID, $0.baseAddress) }
    }

    private static func number(_ client: OpaquePointer, _ name: String) -> Double {
        var value = 0.0
        guard mpv_get_property(client, name, MPV_FORMAT_DOUBLE, &value) >= 0, value.isFinite else { return 0 }
        return value
    }

    private static func flag(_ client: OpaquePointer, _ name: String) -> Bool {
        var value: Int32 = 0
        return mpv_get_property(client, name, MPV_FORMAT_FLAG, &value) >= 0 && value != 0
    }

    private static func readTracks(_ client: OpaquePointer) -> [VideoTrack] {
        var root = mpv_node()
        guard mpv_get_property(client, "track-list", MPV_FORMAT_NODE, &root) >= 0 else { return [] }
        defer { mpv_free_node_contents(&root) }
        guard root.format == MPV_FORMAT_NODE_ARRAY, let list = root.u.list?.pointee else { return [] }
        return (0..<Int(list.num)).compactMap { index in
            let node = list.values[index]
            guard node.format == MPV_FORMAT_NODE_MAP, let map = node.u.list?.pointee else { return nil }
            var entries: [String: mpv_node] = [:]
            for field in 0..<Int(map.num) { entries[String(cString: map.keys[field]!)] = map.values[field] }
            func text(_ key: String) -> String? {
                guard let value = entries[key], value.format == MPV_FORMAT_STRING, let string = value.u.string else { return nil }
                return String(validatingCString: string)
            }
            func integer(_ key: String) -> Int64? {
                guard let value = entries[key], value.format == MPV_FORMAT_INT64 else { return nil }
                return value.u.int64
            }
            func flag(_ key: String) -> Bool {
                guard let value = entries[key], value.format == MPV_FORMAT_FLAG else { return false }
                return value.u.flag != 0
            }
            guard let type = text("type"), let kind = VideoTrackKind(rawValue: type), let number = integer("id"),
                  !flag("albumart") else { return nil }
            let fps = entries["demux-fps"].flatMap { $0.format == MPV_FORMAT_DOUBLE ? $0.u.double_ : nil }
            return VideoTrack(kind: kind, number: number, title: text("title"), language: text("lang"), codec: text("codec"),
                              width: integer("demux-w"), height: integer("demux-h"), fps: fps,
                              dolbyVisionProfile: integer("dolby-vision-profile"), channels: text("demux-channels"), selected: flag("selected"))
        }
    }
}
