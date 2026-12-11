import AVFoundation
import Combine
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#endif

enum MusicMode: String, CaseIterable, Identifiable {
    case stop, track, directory, shuffle

    var id: Self { self }
    var title: String {
        switch self {
        case .stop: String(localized: "听完暂停")
        case .track: String(localized: "单曲循环")
        case .directory: String(localized: "目录循环")
        case .shuffle: String(localized: "目录随机")
        }
    }

    var icon: String {
        switch self {
        case .stop: "stop.circle"
        case .track: "repeat.1"
        case .directory: "repeat"
        case .shuffle: "shuffle"
        }
    }
}

enum MusicQueue {
    static func next(after current: Location, in items: [RemoteFile], step: Int, mode: MusicMode) -> RemoteFile? {
        guard step != 0, let folder = current.parent else { return nil }
        let tracks = items.filter { $0.location.parent == folder && !$0.isDirectory }
        guard tracks.count > 1, let index = tracks.firstIndex(where: { $0.id == current }) else { return nil }
        if step > 0, mode == .shuffle { return tracks.filter { $0.id != current }.randomElement() }
        let next = index + (step > 0 ? 1 : -1)
        if tracks.indices.contains(next) { return tracks[next] }
        return mode == .directory ? tracks[(next + tracks.count) % tracks.count] : nil
    }
}

struct MusicLibraryFile {
    let item: RemoteFile
    let source: PreviewSource

    func read(_ range: Range<Int64>) async throws -> Data {
        if let size = item.size, range.lowerBound >= size { return Data() }
        let end = min(range.upperBound, item.size ?? range.upperBound)
        guard range.lowerBound < end else { return Data() }
        switch source {
        case .remote(let service, _):
            return try await service.read(item, range: range.lowerBound..<end)
        case .local(let url):
            return try await Task.detached(priority: .utility) {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                try handle.seek(toOffset: UInt64(range.lowerBound))
                return try handle.read(upToCount: Int(end - range.lowerBound)) ?? Data()
            }.value
        }
    }
}

struct MusicSelection {
    let file: MusicLibraryFile
    let sidecars: [MusicLibraryFile]
}

private final class MusicCaptionOutput: NSObject, AVPlayerItemLegibleOutputPushDelegate {
    let update: @MainActor (String) -> Void

    init(update: @escaping @MainActor (String) -> Void) {
        self.update = update
    }

    func legibleOutput(_ output: AVPlayerItemLegibleOutput, didOutputAttributedStrings strings: [NSAttributedString],
                       nativeSampleBuffers: [Any], forItemTime itemTime: CMTime) {
        let text = strings.map(\.string).joined(separator: "\n")
        Task { @MainActor in update(text) }
    }

    func outputSequenceWasFlushed(_ output: AVPlayerItemOutput) {
        Task { @MainActor in update("") }
    }
}

@MainActor @Observable
final class MusicPlayback {
    private static let modeKey = "ShareShelf.MusicMode"
    static let rates: [Float] = [0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.75, 0.8, 0.85, 0.9, 0.95,
                                 1, 1.05, 1.1, 1.15, 1.2, 1.25, 1.35, 1.5, 1.75, 2, 2.25, 2.5, 2.75, 3]

    enum Caption: Hashable { case off, lyrics, embedded(Int) }

    private(set) var tags = MusicTags()
    private(set) var time: Double = 0
    private(set) var duration: Double = 0
    #if os(macOS)
    private(set) var volume = 100
    #endif
    private(set) var wantsPlayback = false
    private(set) var buffering = false
    private(set) var downloadProgress: Double?
    private(set) var cacheProgress: Double?
    private(set) var cacheVersion: RemoteFile?
    private(set) var error: String?
    private(set) var caption: Caption = .off
    private(set) var subtitleNames: [String] = []
    private(set) var captionText = ""
    private(set) var speed: Float = 1
    private(set) var mode = UserDefaults.standard.string(forKey: modeKey).flatMap(MusicMode.init(rawValue:)) ?? .stop

    @ObservationIgnored private let player = AVPlayer()
    @ObservationIgnored private var loader: SMBMediaLoader?
    @ObservationIgnored private var cacheLease: (PreviewCache, URL)?
    @ObservationIgnored private var observations: Set<AnyCancellable> = []
    @ObservationIgnored private var clockObserver: Any?
    @ObservationIgnored private var metadataTask: Task<Void, Never>?
    @ObservationIgnored private var stallIndicatorTask: Task<Void, Never>?
    @ObservationIgnored private var lastPlaybackProgress: ContinuousClock.Instant?
    @ObservationIgnored private var fallbackTask: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var subtitleGroup: AVMediaSelectionGroup?
    @ObservationIgnored private var captionOutput: MusicCaptionOutput?
    @ObservationIgnored private var reachedEnd = false
    @ObservationIgnored private var seeking = false
    @ObservationIgnored private var seekVersion = 0
    @ObservationIgnored private var onFinish: ((MusicMode) -> Bool)?
    @ObservationIgnored private var connectionFailure: ((Error, SMBService) -> Void)?

    func load(_ input: MusicSelection, onFinish: @escaping (MusicMode) -> Bool,
              connectionFailure: @escaping (Error, SMBService) -> Void) async {
        guard !Task.isCancelled else { return }
        stop(endsAudioSession: false)
        let token = generation
        self.onFinish = onFinish
        self.connectionFailure = connectionFailure
        tags = MusicTags()
        time = 0
        duration = 0
        caption = .off
        subtitleNames = []
        captionText = ""
        error = nil
        downloadProgress = nil
        cacheProgress = nil
        cacheVersion = nil
        wantsPlayback = true
        buffering = true
        let file = input.file
        do {
            let asset: AVURLAsset
            switch file.source {
            case .local(let url):
                asset = AVURLAsset(url: url)
            case .remote(let service, let cache):
                let needsVersion = file.item.size == nil || file.item.modified == nil
                let request = needsVersion ? try await service.fileVersion(file.item) : file.item
                try Task.checkCancellation()
                guard generation == token else { return }
                guard file.item.matchesCacheVersion(request) else { throw BrowserError.changed }
                if let url = await cache.cachedFile(for: request) {
                    guard !Task.isCancelled, generation == token else {
                        await cache.release(url)
                        return
                    }
                    cacheLease = (cache, url)
                    cacheVersion = request
                    asset = AVURLAsset(url: url)
                } else {
                    let version = needsVersion ? request : try await service.fileVersion(file.item)
                    try Task.checkCancellation()
                    guard generation == token else { return }
                    guard let bytes = version.size, bytes > 0 else { throw BrowserError.emptyResponse }
                    guard file.item.matchesCacheVersion(version) else { throw BrowserError.changed }
                    let type = UTType(filenameExtension: file.item.fileExtension)?.identifier ?? UTType.audio.identifier
                    let cacheID = await cache.beginMediaStream(for: version) { [weak self] progress in
                        Task { @MainActor in
                            guard let self, self.generation == token, self.loader != nil else { return }
                            if let progress {
                                guard let previous = self.cacheProgress else { return }
                                self.cacheProgress = max(previous, progress)
                            } else {
                                self.cacheProgress = nil
                            }
                        }
                    }
                    guard !Task.isCancelled, generation == token else {
                        if let cacheID { await cache.endMediaStream(cacheID) }
                        return
                    }
                    cacheVersion = version
                    cacheProgress = cacheID.map { _ in 0 }
                    let stream = SMBMediaLoader(item: version, service: service, byteCount: bytes, contentType: type,
                                                streamCache: cacheID.map { (cache, $0) })
                    loader = stream
                    asset = stream.asset(scheme: "shareshelf-audio")
                }
            }
            guard !Task.isCancelled, generation == token else { return }
            install(asset, input: input, token: token)
        } catch {
            if !Task.isCancelled, generation == token { fail(error, file: file) }
        }
    }

    private func install(_ asset: AVURLAsset, input: MusicSelection, token: UUID, resumeAt: Double = 0) {
        #if os(iOS)
        let audioSession = AVAudioSession.sharedInstance()
        try? audioSession.setCategory(.playback)
        try? audioSession.setActive(true)
        #endif
        let item = AVPlayerItem(asset: asset)
        item.audioTimePitchAlgorithm = .spectral
        player.replaceCurrentItem(with: item)
        player.actionAtItemEnd = .pause

        item.publisher(for: \.status).receive(on: DispatchQueue.main).sink { [weak self, weak item] status in
            guard let self, let item, player.currentItem === item else { return }
            if status == .failed {
                attemptFallback(item.error, input: input, token: token)
            } else if status == .readyToPlay {
                loader?.startCaching()
                updateDuration(item)
                if resumeAt > 0 { seek(to: resumeAt) }
            }
        }.store(in: &observations)
        player.publisher(for: \.timeControlStatus).receive(on: DispatchQueue.main).sink { [weak self, weak item] _ in
            guard let self, let item, player.currentItem === item else { return }
            updateBuffering(for: item)
        }.store(in: &observations)
        NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime, object: item)
            .receive(on: DispatchQueue.main).sink { [weak self, weak item] _ in
                guard let self, let item, player.currentItem === item else { return }
                updateDuration(item)
                finished()
            }.store(in: &observations)
        NotificationCenter.default.publisher(for: .AVPlayerItemFailedToPlayToEndTime, object: item)
            .receive(on: DispatchQueue.main).sink { [weak self, weak item] event in
                guard let self, let item, player.currentItem === item else { return }
                let error = event.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
                attemptFallback(error, input: input, token: token)
            }.store(in: &observations)

        clockObserver = player.addPeriodicTimeObserver(forInterval: .init(seconds: 0.2, preferredTimescale: 600),
                                                       queue: .main) { [weak self, weak item] tick in
            Task { @MainActor in
                guard let self, let item, self.player.currentItem === item else { return }
                self.updateDuration(item)
                if !self.reachedEnd, !self.seeking, tick.seconds.isFinite {
                    let position = max(0, tick.seconds)
                    if position > self.time {
                        self.lastPlaybackProgress = .now
                        self.buffering = false
                    }
                    self.time = position
                }
            }
        }
        if wantsPlayback, resumeAt == 0 { player.playImmediately(atRate: speed) }

        metadataTask = Task { [weak self, weak item] in
            let file = asset.url.isFileURL
                ? MusicLibraryFile(item: input.file.item, source: .local(asset.url))
                : input.file
            let embedded = try? await asset.loadMediaSelectionGroup(for: .legible)
            if let self, let item, player.currentItem === item, !Task.isCancelled {
                setSubtitleGroup(embedded, for: item)
            }
            var supplemental = MusicTags()
            switch file.item.fileExtension {
            case "flac": supplemental = await FLACTags.read(using: file.read)
            case "mp3": supplemental.lyrics = await ID3Lyrics.read(using: file.read)
            default: break
            }
            var tags = await MusicTags.load(from: asset, supplemental: supplemental, fileName: file.item.name)
            for sidecar in input.sidecars {
                guard !Task.isCancelled else { return }
                if let data = try? await sidecar.read(0..<Int64(MusicLyrics.maxTextBytes + 1)),
                   let lyrics = MusicLyrics.sidecar(data, extension: sidecar.item.fileExtension) {
                    tags.lyrics = lyrics
                    break
                }
            }
            guard let self, let item, player.currentItem === item, !Task.isCancelled else { return }
            self.tags = tags
        }
    }

    private func updateBuffering(for item: AVPlayerItem) {
        stallIndicatorTask?.cancel()
        guard wantsPlayback, !reachedEnd, player.timeControlStatus != .playing else {
            buffering = false
            return
        }
        if item.status == .unknown, lastPlaybackProgress == nil { return }
        guard player.timeControlStatus == .waitingToPlayAtSpecifiedRate else {
            buffering = false
            return
        }
        stallIndicatorTask = Task { [weak self, weak item] in
            try? await Task.sleep(for: .milliseconds(650))
            guard !Task.isCancelled, let self, let item, player.currentItem === item,
                  wantsPlayback, !reachedEnd, player.timeControlStatus == .waitingToPlayAtSpecifiedRate else { return }
            if lastPlaybackProgress.map({ $0.duration(to: .now) >= .milliseconds(600) }) ?? true {
                buffering = true
            }
        }
    }

    private func updateDuration(_ item: AVPlayerItem) {
        let total = item.duration.seconds
        if total.isFinite, total > 0, duration != total { duration = total }
    }

    private func setSubtitleGroup(_ group: AVMediaSelectionGroup?, for item: AVPlayerItem) {
        guard let group, !group.options.isEmpty else { return }
        subtitleGroup = group
        subtitleNames = group.options.map(\.displayName)
        let captions = AVPlayerItemLegibleOutput()
        captions.suppressesPlayerRendering = true
        let delegate = MusicCaptionOutput { [weak self, weak item] text in
            guard let self, let item, player.currentItem === item, case .embedded = caption else { return }
            captionText = text
        }
        captionOutput = delegate
        captions.setDelegate(delegate, queue: .main)
        item.add(captions)
        item.select(nil, in: group)
    }

    func selectCaption(_ option: Caption) {
        caption = option
        captionText = ""
        guard let group = subtitleGroup else { return }
        if case .embedded(let index) = option, group.options.indices.contains(index) {
            player.currentItem?.select(group.options[index], in: group)
        } else {
            player.currentItem?.select(nil, in: group)
        }
    }

    private func attemptFallback(_ failure: Error?, input: MusicSelection, token: UUID) {
        guard generation == token else { return }
        if fallbackTask != nil { return }
        guard loader != nil, case .remote(let service, let cache) = input.file.source else {
            fail(failure, file: input.file)
            return
        }
        let resumeAt = time
        teardownPlayer()
        buffering = true
        downloadProgress = 0
        fallbackTask = Task { [weak self] in
            do {
                let url = try await cache.localFile(for: input.file.item, using: service) { [weak self] progress in
                    Task { @MainActor in
                        guard let self, self.generation == token, self.fallbackTask != nil else { return }
                        self.downloadProgress = progress
                    }
                }
                guard let self, generation == token, !Task.isCancelled else {
                    await cache.release(url)
                    return
                }
                fallbackTask = nil
                cacheLease = (cache, url)
                downloadProgress = nil
                install(AVURLAsset(url: url), input: input, token: token, resumeAt: resumeAt)
            } catch {
                guard let self, generation == token, !Task.isCancelled else { return }
                fallbackTask = nil
                fail(error, file: input.file)
            }
        }
    }

    private func fail(_ failure: Error?, file: MusicLibraryFile) {
        if let failure, case .remote(let service, _) = file.source {
            connectionFailure?(failure, service)
        }
        if let failure, failure is BrowserError || BrowserError.isConnectionError(failure) {
            error = BrowserError.description(failure, local: file.item.location.isLocal)
        } else {
            error = String(localized: "无法播放此音频。请检查文件是否完整，或尝试其他编码。")
        }
        wantsPlayback = false
        buffering = false
        downloadProgress = nil
        teardownPlayer()
    }

    func toggle() {
        if wantsPlayback {
            wantsPlayback = false
            buffering = false
            player.pause()
        } else {
            guard player.currentItem != nil || fallbackTask != nil else { return }
            wantsPlayback = true
            if reachedEnd { seek(to: 0) }
            else { player.playImmediately(atRate: speed) }
        }
    }

    #if os(macOS)
    func setVolume(_ percent: Int) {
        volume = min(max(percent, 0), 100)
        player.volume = Float(volume) / 100
    }
    #endif

    func setSpeed(_ rate: Float) {
        speed = rate
        if wantsPlayback, !reachedEnd { player.playImmediately(atRate: rate) }
    }

    func setMode(_ value: MusicMode, persist: Bool = true) {
        mode = value
        if persist { UserDefaults.standard.set(value.rawValue, forKey: Self.modeKey) }
    }

    func seek(to position: Double) {
        guard let item = player.currentItem, duration > 0, position.isFinite else { return }
        let position = min(max(0, position), duration)
        time = position
        reachedEnd = false
        seeking = true
        seekVersion += 1
        let revision = seekVersion
        captionText = ""
        player.seek(to: CMTime(seconds: position, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) {
            [weak self, weak item] done in
            Task { @MainActor in
                guard let self, let item, self.player.currentItem === item, self.seekVersion == revision else { return }
                self.seeking = false
                if done, self.wantsPlayback { self.player.playImmediately(atRate: self.speed) }
            }
        }
    }

    private func finished() {
        guard !reachedEnd, !seeking else { return }
        reachedEnd = true
        time = duration
        buffering = false
        switch mode {
        case .stop:
            wantsPlayback = false
        case .track:
            seek(to: 0)
        case .directory, .shuffle:
            if onFinish?(mode) == true { wantsPlayback = false }
            else { seek(to: 0) }
        }
    }

    private func teardownPlayer() {
        metadataTask?.cancel()
        metadataTask = nil
        stallIndicatorTask?.cancel()
        stallIndicatorTask = nil
        lastPlaybackProgress = nil
        observations.removeAll()
        if let clockObserver { player.removeTimeObserver(clockObserver); self.clockObserver = nil }
        player.pause()
        player.replaceCurrentItem(with: nil)
        loader?.stop()
        loader = nil
        cacheProgress = nil
        subtitleGroup = nil
        captionOutput = nil
        subtitleNames = []
        if let (cache, url) = cacheLease {
            cacheLease = nil
            Task { await cache.release(url) }
        }
    }

    func stop(endsAudioSession: Bool = true) {
        generation = UUID()
        fallbackTask?.cancel()
        fallbackTask = nil
        wantsPlayback = false
        reachedEnd = false
        seeking = false
        teardownPlayer()
        onFinish = nil
        connectionFailure = nil
        #if os(iOS)
        if endsAudioSession { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
        #endif
    }
}

enum MusicWindowPalette {
    static let sidebar = Color(red: 0.105, green: 0.112, blue: 0.118)
    static let stage = Color(red: 0.075, green: 0.083, blue: 0.088)
    static let accent = Color(red: 1, green: 0.77, blue: 0.53)
}

struct MusicPlayerPane: View {
    let selection: MusicSelection
    let hasOtherTracks: Bool
    let hasNext: Bool
    let advance: (MusicMode) -> Bool
    let skip: (Int, MusicMode) -> Bool
    let connectionFailure: (Error, SMBService) -> Void
    let cacheStatus: CacheStatus
    let manualDownloadProgress: Double?
    var isStandalone = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var playback = MusicPlayback()
    @State private var retry = UUID()
    @State private var dragPosition: Double?
    @State private var scrubbing = false
    private enum Adjustment { case mode, speed, volume }
    @State private var expandedAdjustment: Adjustment?

    private var mode: MusicMode {
        isStandalone || playback.mode == .track ? playback.mode : .stop
    }
    private var cacheBadge: CacheBadge? {
        let file = selection.file.item
        if let version = playback.cacheVersion, file.matchesCacheVersion(version) {
            return cacheStatus.badge(for: version)
        }
        return cacheStatus.badge(for: file)
    }

    private var position: Double { dragPosition ?? playback.time }
    private var hasCaptions: Bool { playback.tags.lyrics != nil || !playback.subtitleNames.isEmpty }
    private var title: String {
        playback.tags.title ?? (selection.file.item.name as NSString).deletingPathExtension
    }

    var body: some View {
        Group {
            if isStandalone {
                standalonePlayer
                    #if os(macOS)
                    .background { MusicPlayerKeys(perform: handleShortcut) }
                    #endif
            } else {
                previewPlayer
            }
        }
        .task(id: LoadID(file: selection.file, retry: retry)) {
            guard !Task.isCancelled else { return }
            scrubbing = false
            dragPosition = nil
            if !isStandalone { playback.setMode(mode, persist: false) }
            await playback.load(selection, onFinish: advance, connectionFailure: connectionFailure)
        }
        .onDisappear { playback.stop() }
    }

    #if os(macOS)
    private func handleShortcut(_ shortcut: MusicPlayerKeys.Shortcut) {
        switch shortcut {
        case .toggle:
            if playback.error == nil { playback.toggle() }
        case .seek(let direction):
            if !scrubbing { playback.seek(to: playback.time + Double(direction) * 5) }
        case .track(let direction):
            _ = skip(direction, mode)
        case .volume(let direction):
            playback.setVolume(playback.volume + direction * 5)
        }
    }
    #endif

    private var previewPlayer: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 18) {
                    artwork(maxWidth: 240)
                    trackDetails
                    timeline
                    controls
                    options(availableWidth: min(410, geometry.size.width - 36))
                    playbackStatus
                    captionContent
                }
                .frame(maxWidth: 410)
                .padding(.horizontal, 18)
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity)
            }
            .overlay(alignment: .topTrailing) {
                if case .remote = selection.file.source {
                    downloadIndicator.padding(12)
                }
            }
        }
    }

    private var standalonePlayer: some View {
        GeometryReader { geometry in
            let gutter: CGFloat = geometry.size.width < 400 ? 14 : 26
            let dockWidth = min(490, max(0, geometry.size.width - gutter * 2))
            VStack(spacing: 0) {
                if case .remote = selection.file.source {
                    downloadIndicator
                        .frame(height: 28)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .padding(.horizontal, gutter)
                        .padding(.top, 10)
                }
                GeometryReader { stage in
                    let textHeight: CGFloat = playback.caption == .off ? 112 : 170
                    let coverWidth = max(0, min(325, stage.size.width - 2 * gutter,
                                                max(72, stage.size.height - textHeight)))
                    ScrollView {
                        VStack(spacing: 15) {
                            artwork(maxWidth: coverWidth)
                            trackDetails
                            captionContent
                        }
                        .frame(maxWidth: 455)
                        .padding(.horizontal, gutter)
                        .padding(.vertical, 14)
                        .frame(minHeight: stage.size.height)
                        .frame(maxWidth: .infinity)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
                VStack(spacing: 5) {
                    timeline
                    controls
                    options(availableWidth: dockWidth - 24)
                    playbackStatus
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(width: dockWidth)
                .background(.white.opacity(0.065), in: .rect(cornerRadius: 19))
                .overlay {
                    RoundedRectangle(cornerRadius: 19).strokeBorder(.white.opacity(0.11))
                        .allowsHitTesting(false)
                }
                .padding(.bottom, 12)
            }
        }
        .background {
            ZStack {
                MusicWindowPalette.stage
                RadialGradient(colors: [Color(red: 0.38, green: 0.22, blue: 0.14).opacity(0.64), .clear],
                               center: .top, startRadius: 0, endRadius: 510)
                RadialGradient(colors: [Color(red: 0.12, green: 0.30, blue: 0.29).opacity(0.35), .clear],
                               center: .bottomTrailing, startRadius: 10, endRadius: 480)
            }
        }
        .foregroundStyle(.white)
        .tint(MusicWindowPalette.accent)
        .environment(\.colorScheme, .dark)
    }

    #if os(macOS)
    private var volumeSlider: some View {
        Slider(value: Binding(get: { Double(playback.volume) }, set: { playback.setVolume(Int($0)) }),
               in: 0...100, step: 5)
            .accessibilityLabel(String(localized: "调整音量"))
            .accessibilityValue("\(playback.volume)%")
    }
    #endif

    @ViewBuilder private var playbackStatus: some View {
        if let error = playback.error {
            VStack(spacing: 5) {
                Text(error).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button(String(localized: "重试"), systemImage: "arrow.clockwise") { retry = UUID() }
            }
        } else if playback.buffering && playback.downloadProgress == nil {
            ProgressView(playback.time > 0 ? String(localized: "正在缓冲…") : String(localized: "正在打开音频…"))
                .controlSize(.small)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private struct LoadID: Hashable {
        let item: RemoteFile
        let origin: PreviewSource.Identity
        let retry: UUID

        init(file: MusicLibraryFile, retry: UUID) {
            item = file.item
            origin = file.source.identity
            self.retry = retry
        }
    }

    private func artwork(maxWidth: CGFloat) -> some View {
        let radius: CGFloat = isStandalone ? 14 : 18
        return GeometryReader { area in
            ZStack {
                if let image = playback.tags.artwork {
                    Image(decorative: image, scale: 1).resizable().scaledToFill()
                } else if isStandalone {
                    recordArtwork
                } else {
                    LinearGradient(colors: [.indigo.opacity(0.82), Color(red: 0.11, green: 0.18, blue: 0.34)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                    Image(systemName: "music.note")
                        .font(.system(size: max(24, area.size.width * 0.27), weight: .medium))
                        .foregroundStyle(.white.opacity(0.86))
                }
            }
            .frame(width: area.size.width, height: area.size.height)
            .clipShape(.rect(cornerRadius: radius))
            .overlay {
                if isStandalone {
                    RoundedRectangle(cornerRadius: radius).strokeBorder(.white.opacity(0.15))
                }
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .frame(maxWidth: maxWidth)
        .shadow(color: .black.opacity(isStandalone ? 0.36 : 0.14),
                radius: isStandalone ? 22 : 12, y: isStandalone ? 12 : 6)
        .accessibilityHidden(true)
    }

    private var recordArtwork: some View {
        Canvas { context, size in
            let side = min(size.width, size.height)
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            func disc(_ radius: CGFloat) -> Path {
                Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius,
                                       width: radius * 2, height: radius * 2))
            }
            let rect = Path(CGRect(origin: .zero, size: size))
            context.fill(rect, with: .linearGradient(
                Gradient(colors: [Color(red: 0.47, green: 0.29, blue: 0.19),
                                  Color(red: 0.15, green: 0.17, blue: 0.17)]),
                startPoint: .zero, endPoint: CGPoint(x: size.width, y: size.height)
            ))
            let recordRadius = side * 0.36
            context.fill(disc(recordRadius), with: .color(Color(red: 0.105, green: 0.102, blue: 0.10)))
            for groove in 0..<20 {
                let radius = recordRadius * (0.47 + 0.026 * CGFloat(groove))
                context.stroke(disc(radius), with: .color(.white.opacity(groove.isMultiple(of: 4) ? 0.15 : 0.065)),
                               lineWidth: max(0.5, side / 500))
            }
            context.fill(disc(side * 0.152), with: .linearGradient(
                Gradient(colors: [MusicWindowPalette.accent, Color(red: 0.68, green: 0.36, blue: 0.22)]),
                startPoint: CGPoint(x: center.x, y: center.y - side * 0.15),
                endPoint: CGPoint(x: center.x, y: center.y + side * 0.15)
            ))
            context.stroke(disc(side * 0.127), with: .color(.black.opacity(0.28)))
            context.fill(disc(side * 0.017), with: .color(Color(red: 0.14, green: 0.11, blue: 0.09)))
        }
    }

    private var trackDetails: some View {
        let tags = playback.tags
        let subtitle = [tags.artist ?? tags.albumArtist, tags.album].compactMap { $0 }.joined(separator: " · ")
        let details = [tags.date, tags.genre, tags.track.map { String(localized: "曲目 \($0)") }, tags.disc.map { String(localized: "碟 \($0)") }]
            .compactMap { $0 }.joined(separator: " · ")
        return VStack(spacing: 5) {
            Text(title).font(isStandalone ? .title.weight(.semibold) : .title3.weight(.semibold))
                .lineLimit(2)
            if !subtitle.isEmpty {
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(isStandalone ? MusicWindowPalette.accent : .secondary)
                    .lineLimit(2)
            }
            if !details.isEmpty { Text(details).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
            if let composer = tags.composer, composer != tags.artist {
                Text(String(localized: "作曲 \(composer)")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity)
        .multilineTextAlignment(.center)
    }

    @ViewBuilder private var timeline: some View {
        if isStandalone {
            HStack(spacing: 8) {
                Text(clock(position))
                timelineSlider.controlSize(.small)
                Text(durationText)
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        } else {
            VStack(spacing: 5) {
                timelineSlider
                HStack {
                    Text(clock(position))
                    Spacer()
                    Text(durationText)
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
        }
    }

    private var durationText: String {
        playback.duration > 0 ? clock(playback.duration) : "–:––"
    }

    private var timelineSlider: some View {
        Slider(value: Binding(get: { min(position, max(playback.duration, 0.001)) }, set: { value in
            if scrubbing { dragPosition = value } else { playback.seek(to: value) }
        }), in: 0...max(playback.duration, 0.001), onEditingChanged: { editing in
            if editing { dragPosition = playback.time }
            else if let dragPosition { playback.seek(to: dragPosition); self.dragPosition = nil }
            scrubbing = editing
        })
        .disabled(playback.duration <= 0)
        .accessibilityLabel(String(localized: "播放进度"))
    }

    private var controls: some View {
        HStack(spacing: isStandalone ? 17 : 16) {
            if isStandalone {
                transportButton(String(localized: "上一首"), icon: "backward.end.fill") {
                    if playback.time > 3 || !skip(-1, mode) { playback.seek(to: 0) }
                }
                .disabled(playback.duration <= 0)
            }
            Button {
                playback.toggle()
            } label: {
                Image(systemName: playback.wantsPlayback ? "pause.fill" : "play.fill")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(isStandalone ? Color(white: 0.13) : .primary)
                    .frame(width: 52, height: isStandalone ? 44 : 42)
                    .background {
                        if isStandalone { Capsule().fill(MusicWindowPalette.accent) }
                        else { Capsule().fill(.tint.opacity(0.13)) }
                    }
                    .contentShape(Capsule())
            }
            .accessibilityLabel(playback.wantsPlayback ? String(localized: "暂停") : String(localized: "播放"))
            #if os(macOS)
            .help(isStandalone ? String(localized: "播放或暂停（空格）") : String(localized: "播放或暂停"))
            #endif
            .disabled(playback.error != nil)
            if isStandalone {
                transportButton(String(localized: "下一首"), icon: "forward.end.fill") { _ = skip(1, mode) }
                    .disabled(mode == .directory || mode == .shuffle ? !hasOtherTracks : !hasNext)
            }
        }
        .buttonStyle(.plain)
        .labelStyle(.iconOnly)
    }

    private func transportButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .frame(width: 40, height: 40)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
        .help(title)
    }

    private func options(availableWidth: CGFloat) -> some View {
        let compactMode = isStandalone && availableWidth < 325
        let otherControls = (compactMode ? 78.0 : 124.0) + (hasCaptions ? 38 : 0)
        #if os(macOS)
        let volumeWidth = isStandalone ? 68.0 : 0.0
        #else
        let volumeWidth = 0.0
        #endif
        let sliderWidth = min(154, max(40, availableWidth - otherControls - volumeWidth))
        return HStack(spacing: 6) {
            modeControl(compact: compactMode)
            if hasCaptions {
                Menu {
                    Picker(String(localized: "字幕与歌词"), selection: Binding(get: { playback.caption }, set: playback.selectCaption)) {
                        Text(String(localized: "关闭")).tag(MusicPlayback.Caption.off)
                        if playback.tags.lyrics != nil { Text(String(localized: "歌词")).tag(MusicPlayback.Caption.lyrics) }
                        ForEach(playback.subtitleNames.indices, id: \.self) { index in
                            Text(playback.subtitleNames[index]).tag(MusicPlayback.Caption.embedded(index))
                        }
                    }
                } label: {
                    optionLabel { Image(systemName: "captions.bubble") }
                }
                .accessibilityLabel(String(localized: "字幕与歌词"))
            }
            adjustmentControl(.speed, title: String(localized: "播放速度"), value: rate(playback.speed), width: sliderWidth) {
                Text(rate(playback.speed)).monospacedDigit()
            } slider: {
                speedSlider
            }
            #if os(macOS)
            if isStandalone {
                let percent = "\(playback.volume)%"
                adjustmentControl(.volume, title: String(localized: "音量"), value: percent, width: sliderWidth) {
                    Label(percent, systemImage: playback.volume == 0 ? "speaker.slash" : "speaker.wave.2")
                        .labelStyle(.titleAndIcon)
                        .monospacedDigit()
                } slider: {
                    volumeSlider
                }
            }
            #endif
        }
        .font(.caption)
        #if os(macOS)
        .menuStyle(.borderlessButton)
        #endif
        .menuIndicator(.hidden)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func modeControl(compact: Bool) -> some View {
        if expandedAdjustment == .mode {
            HStack(spacing: 0) {
                ForEach(MusicMode.allCases) { choice in
                    let selected = choice == mode
                    Button {
                        playback.setMode(choice)
                        setExpandedAdjustment(nil)
                    } label: {
                        Text(choice.title)
                            .fontWeight(selected ? .semibold : .medium)
                            .lineLimit(1)
                            .minimumScaleFactor(0.68)
                            .padding(.horizontal, 2)
                            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 20)
                            .foregroundStyle(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                            .background(.white.opacity(selected ? 0.12 : 0), in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .help(choice.title)
                }
            }
            .padding(2)
            .frame(maxWidth: 226)
            .background(.quaternary, in: Capsule())
            .accessibilityElement(children: .contain)
            .accessibilityLabel(String(localized: "播放模式"))
            .transition(.opacity)
        } else {
            Button {
                if isStandalone { setExpandedAdjustment(.mode) }
                else { playback.setMode(mode == .stop ? .track : .stop, persist: false) }
            } label: {
                optionLabel {
                    if compact { Image(systemName: mode.icon) }
                    else { Label(mode.title, systemImage: mode.icon) }
                }
                .fixedSize()
            }
            .buttonStyle(.plain)
            .help(isStandalone ? String(localized: "展开播放模式") : String(localized: "切换播放模式"))
            .accessibilityLabel(String(localized: "播放模式"))
            .accessibilityValue(mode.title)
            .transition(.opacity)
        }
    }

    private func setExpandedAdjustment(_ adjustment: Adjustment?) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.24)) {
            expandedAdjustment = adjustment
        }
    }

    private func adjustmentControl<Label: View, Slider: View>(
        _ adjustment: Adjustment, title: String, value: String, width: CGFloat,
        @ViewBuilder label: () -> Label, @ViewBuilder slider: () -> Slider
    ) -> some View {
        let expanded = expandedAdjustment == adjustment
        return HStack(spacing: 0) {
            Button {
                setExpandedAdjustment(expanded ? nil : adjustment)
            } label: {
                optionLabel {
                    label().fixedSize(horizontal: true, vertical: false)
                }
                .foregroundStyle(expanded ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
            }
            .buttonStyle(.plain)
            .help(expanded ? String(localized: "收起\(title)滑块") : String(localized: "调整\(title)"))
            .accessibilityLabel(title)
            .accessibilityValue(value)
            slider()
                .controlSize(isStandalone ? .small : .regular)
                .frame(width: width - 6)
                .padding(.leading, 6)
                .frame(width: expanded ? width : 0, alignment: .leading)
                .clipped()
                .opacity(expanded ? 1 : 0)
                .allowsHitTesting(expanded)
                .accessibilityHidden(!expanded)
        }
    }

    private var speedSlider: some View {
        let stops = MusicPlayback.rates
        let selected = stops.firstIndex(of: playback.speed) ?? stops.firstIndex(of: 1) ?? 0
        return Slider(value: Binding(get: { Double(selected) }, set: {
            let index = min(max(Int($0.rounded()), 0), stops.count - 1)
            playback.setSpeed(stops[index])
        }), in: 0...Double(stops.count - 1), step: 1)
        .accessibilityLabel(String(localized: "播放速度"))
        .accessibilityValue(rate(playback.speed))
        .accessibilityHint(String(localized: "范围从 0.2 倍到 3 倍"))
        .help("0.2×–3×")
    }

    @ViewBuilder private var downloadIndicator: some View {
        if let progress = manualDownloadProgress ?? playback.cacheProgress ?? playback.downloadProgress {
            let fraction = min(max(progress, 0), 1)
            let percentage = fraction.formatted(.percent.precision(.fractionLength(0)))
            cacheIndicatorLabel(String(localized: "正在缓存 \(percentage)")) {
                ZStack {
                    Circle().strokeBorder(.secondary.opacity(0.24), lineWidth: 2)
                    Circle()
                        .trim(from: 0, to: fraction)
                        .stroke(.tint, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .padding(1)
                    Image(systemName: "arrow.down").font(.system(size: 10, weight: .semibold))
                }
                .frame(width: isStandalone ? 18 : 26, height: isStandalone ? 18 : 26)
            }
            .help(String(localized: "正在缓存 \(percentage)"))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(String(localized: "音频缓存进度"))
            .accessibilityValue(percentage)
        } else if let cacheBadge {
            cacheIndicatorLabel(cacheBadge.title) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: isStandalone ? 16 : 24))
                    .foregroundStyle(.tint)
            }
            .help(cacheBadge == .manual ? String(localized: "手动缓存会保留，可在设置中管理") : String(localized: "自动缓存可由应用清理"))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(cacheBadge.title)
        }
    }

    @ViewBuilder private func cacheIndicatorLabel<Icon: View>(_ title: String, @ViewBuilder icon: () -> Icon) -> some View {
        if isStandalone {
            HStack(spacing: 6) {
                icon().frame(width: 18, height: 18)
                Text(title).monospacedDigit()
            }
            .font(.caption.weight(.medium))
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(.regularMaterial, in: Capsule())
            .contentShape(Capsule())
        } else {
            icon()
                .background(.regularMaterial, in: Circle())
                .contentShape(Circle())
        }
    }

    private func optionLabel<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(.quaternary, in: Capsule())
            .contentShape(Capsule())
    }

    @ViewBuilder private var captionContent: some View {
        switch playback.caption {
        case .off: EmptyView()
        case .embedded:
            if !playback.captionText.isEmpty {
                Text(playback.captionText).multilineTextAlignment(.center).textSelection(.enabled)
                    .frame(maxWidth: .infinity).padding(12)
                    .background(.quaternary, in: .rect(cornerRadius: 12))
            }
        case .lyrics:
            if let lyrics = playback.tags.lyrics {
                switch lyrics {
                case .plain(let text):
                    Text(text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                case .timed(let cues):
                    let active = lyrics.cue(at: position)
                    ScrollViewReader { reader in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 9) {
                                ForEach(cues.indices, id: \.self) { i in
                                    Button { playback.seek(to: cues[i].start) } label: {
                                        Text(cues[i].text)
                                            .fontWeight(active == i ? .semibold : .regular)
                                            .foregroundStyle(active == i ? .primary : .secondary)
                                            .multilineTextAlignment(.leading)
                                    }
                                    .buttonStyle(.plain)
                                    .id(i)
                                }
                            }
                        }
                        .frame(maxHeight: 150)
                        .onChange(of: active, initial: true) { _, cue in
                            if let cue { withAnimation(.easeInOut(duration: 0.18)) { reader.scrollTo(cue, anchor: .center) } }
                        }
                    }
                }
            }
        }
    }

    private func rate(_ speed: Float) -> String { speed.formatted(.number.precision(.fractionLength(0...2))) + "×" }

    private func clock(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < 100_000_000 else { return "–:––" }
        let value = Int(seconds)
        if value >= 3_600 { return String(format: "%d:%02d:%02d", value / 3_600, value / 60 % 60, value % 60) }
        return String(format: "%d:%02d", value / 60, value % 60)
    }
}

#if os(macOS)
private struct MusicPlayerKeys: NSViewRepresentable {
    enum Shortcut {
        case toggle, seek(Int), track(Int), volume(Int)
    }

    let perform: (Shortcut) -> Void

    func makeNSView(context: Context) -> KeyRegion { KeyRegion() }
    func updateNSView(_ view: KeyRegion, context: Context) { view.perform = perform }

    final class KeyRegion: NSView {
        var perform: ((Shortcut) -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window, window.isKeyWindow, event.window === window,
                      !(window.firstResponder is NSText),
                      let key = event.charactersIgnoringModifiers?.utf16.first
                else { return event }

                let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
                switch (Int(key), modifiers) {
                case (0x20, []):
                    if !event.isARepeat { perform?(.toggle) }
                case (NSLeftArrowFunctionKey, []), (NSRightArrowFunctionKey, []):
                    if window.firstResponder is NSSlider { return event }
                    perform?(.seek(Int(key) == NSLeftArrowFunctionKey ? -1 : 1))
                case (NSLeftArrowFunctionKey, .option), (NSRightArrowFunctionKey, .option):
                    if !event.isARepeat { perform?(.track(Int(key) == NSLeftArrowFunctionKey ? -1 : 1)) }
                case (NSUpArrowFunctionKey, []), (NSDownArrowFunctionKey, []):
                    perform?(.volume(Int(key) == NSUpArrowFunctionKey ? 1 : -1))
                default:
                    return event
                }
                return nil
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }
}
#endif
