import QuartzCore
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import UIKit
import AVFAudio
#endif

private func videoTime(_ value: Double) -> String {
    let seconds = Int(min(max(value.isFinite ? value : 0, 0), 359_999_999))
    return seconds >= 3600 ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
        : String(format: "%02d:%02d", seconds / 60, seconds % 60)
}

struct VideoInformationPane: View {
    let item: RemoteFile
    let source: PreviewSource
    let connectionFailure: (Error, SMBService) -> Void

    @State private var details: VideoDetails?
    @State private var message: String?
    @State private var attempt = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 17) {
                Label(String(localized: "视频信息"), systemImage: "film")
                    .font(.headline)
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 9) {
                    if !item.fileExtension.isEmpty { row(String(localized: "格式"), item.fileExtension.uppercased()) }
                    if let size = item.sizeLabel { row(String(localized: "文件大小"), size) }
                    if let details {
                        if details.duration > 0 { row(String(localized: "时长"), videoTime(details.duration)) }
                        if let track = details.tracks.first(where: { $0.kind == .video }) {
                            if let resolution = track.resolution { row(String(localized: "分辨率"), resolution) }
                            if let codec = track.codec { row(String(localized: "视频编码"), codec.uppercased()) }
                            if let profile = track.dolbyVisionProfile, profile > 0 {
                                row(String(localized: "杜比视界"), String(localized: "配置 \(profile)"))
                            }
                            if let fps = track.fps, fps > 0 {
                                row(String(localized: "帧率"), fps.formatted(.number.precision(.fractionLength(0...2))) + " fps")
                            }
                        }
                        if let audio = details.tracks.first(where: { $0.kind == .audio })?.codec {
                            row(String(localized: "音频编码"), audio.uppercased())
                        }
                        ForEach(VideoTrackKind.allCases) { kind in
                            let count = details.tracks.filter { $0.kind == kind }.count
                            if count > 0 { row(kind.title, String(localized: "\(count) 条")) }
                        }
                    }
                }
                .font(.callout)
                if details == nil {
                    if let message {
                        Text(message).foregroundStyle(.secondary).font(.callout)
                        Button(String(localized: "重试")) { self.message = nil; attempt += 1 }
                    } else {
                        ProgressView(String(localized: "读取媒体信息…")).controlSize(.small)
                    }
                }
                #if os(macOS)
                Label(String(localized: "双击文件，在独立窗口播放"), systemImage: "macwindow")
                    .font(.caption).foregroundStyle(.secondary)
                #endif
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
        }
        .task(id: attempt) { await probe() }
    }

    private func row(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(value).fontWeight(.medium).textSelection(.enabled)
        }
    }

    private func probe() async {
        do {
            let input = try await VideoInput.prepare(item, source: source, probe: true) { _ in }
            try Task.checkCancellation()
            let engine = VideoEngine(input: input, layer: nil)
            defer { engine.stop() }
            for await event in engine.events {
                try Task.checkCancellation()
                switch event {
                case .details(let result): details = result
                case .failure(let error): throw error
                case .playback: break
                }
            }
        } catch {
            guard !Task.isCancelled else { return }
            message = VideoEngineError.message(error, local: item.id.isLocal)
            if case .remote(let service, _) = source { connectionFailure(error, service) }
        }
    }
}

struct ShelfVideoPlayer: View {
    let item: RemoteFile
    let source: PreviewSource?
    let episodes: [RemoteFile]
    let cacheStatus: CacheStatus
    let manualProgress: Double?
    let select: (RemoteFile) -> Void
    let connectionFailure: (Error, SMBService) -> Void
    var subtitleFiles: [RemoteFile] = []
    var subtitleSource: (RemoteFile) -> PreviewSource? = { _ in nil }

    @Environment(\.dismiss) private var dismiss
    @AppStorage("ShareShelf.Video.AutoAdvance") private var autoAdvance = false
    @State private var queueOpen = false
    @State private var retry = 0
    @State private var volume = 100
    @State private var muted = false

    private struct SessionID: Hashable {
        let item: RemoteFile
        let source: PreviewSource.Identity
        let retry: Int
    }

    var body: some View {
        Group {
            if let source {
                VideoSessionView(item: item, source: source, cacheBadge: cacheStatus.badge(for: item),
                                 manualProgress: manualProgress, previous: neighbor(-1), next: neighbor(1),
                                 select: select, autoAdvance: autoAdvance, showQueue: { queueOpen = true },
                                 hasQueue: episodes.count > 1, retry: { retry += 1 }, close: { dismiss() },
                                 connectionFailure: connectionFailure, subtitleFiles: subtitleFiles,
                                 subtitleSource: subtitleSource, volume: $volume, muted: $muted)
                    .id(SessionID(item: item, source: source.identity, retry: retry))
            } else {
                ContentUnavailableView(String(localized: "无法访问视频"), systemImage: "lock", description: Text(item.name))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(.black)
        #if os(iOS)
        .onAppear {
            let audio = AVAudioSession.sharedInstance()
            try? audio.setCategory(.playback, mode: .moviePlayback)
            try? audio.setActive(true)
        }
        .onDisappear {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        #endif
        .sheet(isPresented: $queueOpen) {
            NavigationStack {
                List {
                    Section {
                        Toggle(String(localized: "自动播放下一集"), isOn: $autoAdvance)
                    }
                    Section(String(localized: "同目录视频")) {
                        ForEach(episodes) { entry in
                            Button {
                                queueOpen = false
                                if entry.id != item.id { select(entry) }
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: entry.id == item.id ? "play.fill" : "film")
                                        .foregroundStyle(entry.id == item.id ? Color.accentColor : Color.secondary)
                                        .frame(width: 18)
                                    Text(entry.name).frame(maxWidth: .infinity, alignment: .leading)
                                    if cacheStatus.badge(for: entry) != nil {
                                        Image(systemName: "checkmark.circle").foregroundStyle(.secondary)
                                            .accessibilityLabel(String(localized: "已缓存"))
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(entry.id == item.id ? .isSelected : [])
                        }
                    }
                }
                .navigationTitle(String(localized: "播放队列"))
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button(String(localized: "完成")) { queueOpen = false } } }
            }
            #if os(macOS)
            .frame(width: 460, height: 510)
            #endif
        }
    }

    private func neighbor(_ delta: Int) -> RemoteFile? {
        guard let index = episodes.firstIndex(where: { $0.id == item.id }),
              episodes.indices.contains(index + delta) else { return nil }
        return episodes[index + delta]
    }
}

private struct VideoSessionView: View {
    let item: RemoteFile
    let source: PreviewSource
    let cacheBadge: CacheBadge?
    let manualProgress: Double?
    let previous: RemoteFile?
    let next: RemoteFile?
    let select: (RemoteFile) -> Void
    let autoAdvance: Bool
    let showQueue: () -> Void
    let hasQueue: Bool
    let retry: () -> Void
    let close: () -> Void
    let connectionFailure: (Error, SMBService) -> Void
    let subtitleFiles: [RemoteFile]
    let subtitleSource: (RemoteFile) -> PreviewSource?
    @Binding var volume: Int
    @Binding var muted: Bool

    @AppStorage("ShareShelf.Video.Speed") private var speed = 1.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(iOS)
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var keyboardFocus: Bool
    @State private var holdWasPaused: Bool?
    @State private var gestureToast: VideoGestureToast?
    @State private var dismissGestureToast: Task<Void, Never>?
    #endif
    #if os(macOS)
    @State private var windowControl = VideoWindowControl()
    #endif
    @State private var layer = ShelfVideoLayer()
    @State private var engine: VideoEngine?
    @State private var playback = VideoPlaybackState()
    @State private var streamProgress: Double?
    @State private var scrub: Double?
    @State private var isReady = false
    @State private var isVisible = true
    @State private var message: String?
    @State private var hideTask: Task<Void, Never>?
    @State private var menu: MenuPanel?
    @State private var controlsHeight: CGFloat = 0
    @State private var subtitlePicker = false

    private enum MenuPanel: String, Identifiable {
        case tracks, speed, volume
        var id: Self { self }
    }

    private var showControls: Bool { isVisible || playback.paused || playback.ended || !isReady || menu != nil || subtitlePicker }
    private var playing: Bool { isReady && !playback.paused && !playback.ended && message == nil }

    var body: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 600
            let inset: CGFloat = compact ? 12 : 22
            let subtitleOffset = showControls && playback.tracks.contains { $0.kind == .sub && $0.selected }
                ? min(45, 100 * (controlsHeight + inset + 6) / max(1, geometry.size.height)) : 0
            let subtitlePosition = 100 - Int(subtitleOffset.rounded(.up))
            ZStack {
                Color.black
                VideoLayerSurface(layer: layer) { size in engine?.resizeOutput(to: size) }
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .allowsHitTesting(false)
                #if os(macOS)
                Color.clear.contentShape(Rectangle())
                    .gesture(
                        TapGesture(count: 2).onEnded { toggleFullScreen() }
                            .exclusively(before: TapGesture().onEnded { interact(hideIfVisible: true) })
                    )
                    .onContinuousHover { phase in
                        if case .active = phase { interact() }
                    }
                #else
                VideoTouchSurface(tap: { interact(hideIfVisible: true) },
                                  doubleTap: handleDoubleTap, hold: updateSpeedHold)
                    .frame(width: geometry.size.width, height: geometry.size.height)
                #endif

                if let message {
                    ContentUnavailableView {
                        Label(String(localized: "视频无法播放"), systemImage: "exclamationmark.circle")
                    } description: { Text(message) }
                    actions: { Button(String(localized: "重试"), action: retry).buttonStyle(.borderedProminent) }
                } else if !isReady || playback.buffering {
                    ProgressView(isReady ? String(localized: "正在缓冲…") : String(localized: "正在打开视频…"))
                        .padding(16)
                        .modifier(VideoGlass(shape: RoundedRectangle(cornerRadius: 18)))
                        .allowsHitTesting(false)
                }

                if showControls {
                    VStack {
                        topBar
                        Spacer(minLength: 8)
                        controls(compact: compact)
                            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { controlsHeight = $0 }
                    }
                    .padding(inset)
                    .transition(.opacity)
                }
            }
            #if os(iOS)
            .overlay(alignment: .top) {
                if let feedback = holdWasPaused != nil ? VideoGestureToast.hold : gestureToast {
                    HStack(spacing: 6) {
                        Image(systemName: feedback.icon)
                        if let text = feedback.text { Text(text).monospacedDigit() }
                    }
                    .font(.callout.weight(.semibold))
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .modifier(VideoGlass(shape: Capsule()))
                    .padding(.top, 58)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(feedback.accessibilityTitle)
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
            }
            #endif
            .onChange(of: subtitlePosition, initial: true) { _, position in
                engine?.command(["set", "sub-pos", String(position)])
            }
        }
        .background(.black)
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        #if os(macOS)
        .background {
            VideoWindowBridge(control: windowControl, key: handleKey)
        }
        #else
        .focusable()
        .focused($keyboardFocus)
        .focusEffectDisabled()
        .onAppear { keyboardFocus = true }
        .onKeyPress(.leftArrow) { handleKey(123) ? .handled : .ignored }
        .onKeyPress(.rightArrow) { handleKey(124) ? .handled : .ignored }
        .onKeyPress(.space) { handleKey(49) ? .handled : .ignored }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                updateSpeedHold(false)
                clearGestureToast()
            }
            if phase == .background { engine?.command(["set", "pause", "yes"]) }
        }
        #endif
        .onChange(of: volume) { _, level in engine?.command(["set", "volume", String(level)]) }
        .onChange(of: muted) { _, silent in engine?.command(["set", "mute", silent ? "yes" : "no"]) }
        .onChange(of: playback.paused) { _, _ in interact() }
        .onChange(of: playback.ended) { _, ended in
            guard ended else { return }
            #if os(iOS)
            updateSpeedHold(false)
            #endif
            if autoAdvance, let next { select(next) }
            else { interact() }
        }
        .sheet(isPresented: $subtitlePicker, onDismiss: { interact() }) {
            VideoSubtitlePicker(files: subtitleFiles) { selection in
                guard let engine else { throw CancellationError() }
                do {
                    let input: PreviewSource
                    if case .sibling(let file) = selection {
                        guard let scoped = subtitleSource(file) else { throw BrowserError.localAccess }
                        input = scoped
                    } else {
                        input = source
                    }
                    try await engine.addSubtitle(selection, source: input)
                } catch {
                    if case .sibling = selection, case .remote(let service, _) = source {
                        connectionFailure(error, service)
                    }
                    throw error
                }
            }
        }
        .task { await run() }
        .onDisappear {
            hideTask?.cancel()
            #if os(iOS)
            updateSpeedHold(false)
            dismissGestureToast?.cancel()
            #endif
            engine?.stop()
        }
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            #if os(iOS)
            button(String(localized: "关闭"), "xmark", action: close)
                .modifier(VideoGlass(shape: Circle()))
            #endif
            HStack(spacing: 8) {
                Image(systemName: "film").foregroundStyle(.secondary)
                Text(item.name).font(.subheadline.weight(.semibold)).lineLimit(1)
            }
            .padding(.horizontal, 14).padding(.vertical, 9)
            .modifier(VideoGlass(shape: Capsule()))
            .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 4)
            cacheIndicator
        }
    }

    @ViewBuilder private var cacheIndicator: some View {
        if item.id.isLocal || cacheBadge != nil {
            Label(item.id.isLocal ? String(localized: "本机") : String(localized: "已缓存"), systemImage: item.id.isLocal ? "internaldrive" : "checkmark.circle.fill")
                .font(.caption.weight(.semibold)).fixedSize()
                .padding(.horizontal, 10).padding(.vertical, 9)
                .modifier(VideoGlass(shape: Capsule()))
        } else if let received = manualProgress ?? streamProgress {
            let fraction = min(1, max(0, received))
            HStack(spacing: 7) {
                ZStack {
                    Circle().strokeBorder(.white.opacity(0.21), lineWidth: 2)
                    Circle().trim(from: 0, to: fraction).stroke(.white, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .frame(width: 14, height: 14)
                Text(fraction.formatted(.percent.precision(.fractionLength(0))))
                    .monospacedDigit()
            }
            .font(.caption.weight(.semibold)).fixedSize()
            .padding(.horizontal, 10).padding(.vertical, 9)
            .modifier(VideoGlass(shape: Capsule()))
            .accessibilityLabel(String(localized: "视频缓存进度"))
            .accessibilityValue(fraction.formatted(.percent.precision(.fractionLength(0))))
            .help(String(localized: "已写入本地缓存的文件比例"))
        } else if isReady {
            let seconds = max(0, playback.bufferedUntil - playback.position)
            Label(seconds >= 1 ? String(localized: "已缓冲 \(Int(min(seconds, 999_999))) 秒") : String(localized: "流式播放"), systemImage: "waveform")
                .font(.caption.weight(.semibold)).monospacedDigit().fixedSize()
                .padding(.horizontal, 10).padding(.vertical, 9)
                .modifier(VideoGlass(shape: Capsule()))
        }
    }

    private func controls(compact: Bool) -> some View {
        VStack(spacing: 5) {
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    seekBar
                    HStack {
                        Text(videoTime(scrub ?? playback.position))
                        Spacer()
                        Text(playback.duration > 0 ? videoTime(playback.duration) : "—:—")
                    }
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 3)

                if compact {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 0) {
                            transport
                            Spacer(minLength: 0)
                            settings
                        }
                        VStack(spacing: 4) {
                            transport
                            settings
                        }
                    }
                } else {
                    ZStack {
                        transport
                        HStack {
                            Spacer()
                            settings
                        }
                    }
                }
            }
            .padding(.horizontal, compact ? 10 : 16)
            .padding(.vertical, 9)
            .modifier(VideoGlass(shape: RoundedRectangle(cornerRadius: 24)))
        }
        .frame(maxWidth: 760)
        .frame(maxWidth: .infinity)
        .onHover { hovering in
            if hovering { hideTask?.cancel() }
            else { interact() }
        }
    }

    private var seekBar: some View {
        let total = max(1, playback.duration)
        return GeometryReader { geometry in
            let width = geometry.size.width
            let fraction = min(1, max(0, (scrub ?? playback.position) / total))
            let buffered = min(1, max(0, playback.bufferedUntil / total))
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.23)).frame(height: 4)
                Capsule().fill(.white.opacity(0.31)).frame(width: width * buffered, height: 4)
                Capsule().fill(.white).frame(width: width * fraction, height: 4)
                Circle().fill(.white).frame(width: 10, height: 10)
                    .offset(x: max(0, (width - 10) * fraction))
            }
            .frame(height: 26)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { value in
                    guard playback.duration > 0 else { return }
                    hideTask?.cancel()
                    #if os(iOS)
                    if scrub == nil, case .seek = gestureToast { clearGestureToast() }
                    #endif
                    scrub = max(0, min(1, value.location.x / max(1, width))) * playback.duration
                }
                .onEnded { value in
                    guard playback.duration > 0 else { return }
                    let target = max(0, min(1, value.location.x / max(1, width))) * playback.duration
                    seek(to: target)
                    scrub = nil
                    interact()
                })
        }
        .frame(height: 26)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(localized: "播放进度"))
        .accessibilityValue(videoTime(scrub ?? playback.position))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: jump(15)
            case .decrement: jump(-15)
            @unknown default: break
            }
        }
    }

    private var transport: some View {
        HStack(spacing: 0) {
            button(String(localized: "上一集"), "backward.end.fill") { if let previous { select(previous) } }
                .disabled(previous == nil)
            button(String(localized: "后退 15 秒"), "gobackward.15") { jump(-15) }.disabled(!isReady)
            button(playback.ended ? String(localized: "重新播放") : playing ? String(localized: "暂停") : String(localized: "播放"),
                   playback.ended ? "arrow.counterclockwise" : playing ? "pause.fill" : "play.fill",
                   emphasized: true, action: togglePlayback).disabled(!isReady)
            button(String(localized: "快进 15 秒"), "goforward.15") { jump(15) }.disabled(!isReady)
            button(String(localized: "下一集"), "forward.end.fill") { if let next { select(next) } }
                .disabled(next == nil)
        }
    }

    private var settings: some View {
        HStack(spacing: 0) {
            Button { menu = .speed; hideTask?.cancel() } label: {
                Text(speed.formatted(.number.precision(.fractionLength(0...2))) + "×")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .frame(minWidth: 34, minHeight: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "播放速度"))
            .accessibilityLabel(String(localized: "播放速度"))
            .popover(isPresented: Binding(get: { menu == .speed }, set: { if !$0 { dismissMenu(.speed) } })) {
                speedMenu.presentationCompactAdaptation(.popover)
            }

            button(String(localized: "音量"), volumeSymbol) { menu = .volume; hideTask?.cancel() }
                .accessibilityValue(muted ? String(localized: "已静音") : "\(volume)%")
                .popover(isPresented: Binding(get: { menu == .volume }, set: { if !$0 { dismissMenu(.volume) } })) {
                    volumeMenu.presentationCompactAdaptation(.popover)
                }

            button(String(localized: "媒体轨道"), "captions.bubble") { menu = .tracks; hideTask?.cancel() }
                .disabled(!isReady)
                .popover(isPresented: Binding(get: { menu == .tracks }, set: { if !$0 { dismissMenu(.tracks) } })) {
                    trackMenu.presentationCompactAdaptation(.popover)
                }
            if hasQueue { button(String(localized: "播放队列"), "list.bullet") { showQueue(); interact() } }
            #if os(macOS)
            button(windowControl.isFullScreen ? String(localized: "退出全屏") : String(localized: "进入全屏"),
                   windowControl.isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                   action: toggleFullScreen)
            #endif
        }
    }

    private var volumeSymbol: String {
        if muted || volume == 0 { return "speaker.slash" }
        if volume < 34 { return "speaker.wave.1" }
        if volume < 67 { return "speaker.wave.2" }
        return "speaker.wave.3"
    }

    private var volumeMenu: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "音量")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                button(muted ? String(localized: "取消静音") : String(localized: "静音"), muted ? "speaker.slash" : "speaker.wave.2") {
                    muted.toggle()
                }
                Slider(value: Binding(get: { Double(volume) }, set: {
                    volume = Int($0)
                    muted = false
                }), in: 0...100, step: 1)
                .accessibilityLabel(String(localized: "调整音量"))
                .accessibilityValue("\(volume)%")

                Text("\(volume)%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 38, alignment: .trailing)
                    .accessibilityHidden(true)
            }
        }
        .padding(14)
        .frame(width: 245)
    }

    private var trackMenu: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 13) {
                Button {
                    menu = nil
                    subtitlePicker = true
                } label: {
                    Label(String(localized: "加载外部字幕…"), systemImage: "plus")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Divider()
                ForEach(VideoTrackKind.allCases) { kind in
                    let tracks = playback.tracks.filter { $0.kind == kind }
                    if !tracks.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(kind.title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            if kind != .video {
                                trackOption(String(localized: "关闭"), selected: !tracks.contains(where: \.selected)) { setTrack(kind, nil) }
                            }
                            ForEach(tracks) { track in
                                trackOption(track.label, selected: track.selected) { setTrack(kind, track.number) }
                            }
                        }
                    }
                }
            }
            .padding(16)
        }
        .frame(width: 280)
        .frame(height: min(390, CGFloat(playback.tracks.count * 34 + 132)))
    }

    private var speedMenu: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(String(localized: "播放速度")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ForEach([0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 2.5, 3], id: \.self) { value in
                trackOption(value.formatted(.number.precision(.fractionLength(0...2))) + "×", selected: speed == value) {
                    speed = value
                    engine?.command(["set", "speed", String(value)])
                    dismissMenu(.speed)
                }
            }
        }
        .padding(14)
        .frame(minWidth: 135)
    }

    private func trackOption(_ name: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: "checkmark").opacity(selected ? 1 : 0).frame(width: 12)
                Text(name).multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .font(.callout)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func button(_ name: String, _ symbol: String, emphasized: Bool = false,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: emphasized ? 17 : 13, weight: .semibold))
                .frame(width: emphasized ? 42 : 32, height: 36)
                .background(emphasized ? .white.opacity(0.17) : .clear, in: Capsule())
                .contentShape(Rectangle())
        }
        .buttonStyle(VideoIconStyle())
        .help(name)
        .accessibilityLabel(name)
    }

    private func dismissMenu(_ panel: MenuPanel) {
        guard menu == panel else { return }
        menu = nil
        interact()
    }

    private func setTrack(_ kind: VideoTrackKind, _ track: Int64?) {
        engine?.command(["set", kind.property, track.map(String.init) ?? "no"])
        dismissMenu(.tracks)
    }

    private func interact(hideIfVisible: Bool = false) {
        hideTask?.cancel()
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
            isVisible = !(hideIfVisible && isVisible && playing)
        }
        guard playing, menu == nil, !subtitlePicker, isVisible else { return }
        hideTask = Task {
            try? await Task.sleep(for: .seconds(2.7))
            guard !Task.isCancelled, scrub == nil, menu == nil, !subtitlePicker, playing else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) { isVisible = false }
        }
    }

    private func togglePlayback() {
        #if os(iOS)
        if case .pause = gestureToast { clearGestureToast() }
        #endif
        if playback.ended {
            seek(to: 0)
            engine?.command(["set", "pause", "no"])
        } else {
            engine?.command(["cycle", "pause"])
        }
        interact()
    }

    private func seek(to target: Double) {
        guard playback.duration > 0 else { return }
        let clamped = max(0, min(playback.duration, target))
        engine?.command(["seek", String(clamped), "absolute+exact"])
        playback.position = clamped
    }

    private func jump(_ delta: Double) {
        guard isReady else { return }
        #if os(iOS)
        if case .seek = gestureToast { clearGestureToast() }
        #endif
        seek(to: playback.position + delta)
        interact()
    }

    #if os(macOS)
    private func toggleFullScreen() {
        interact()
        windowControl.window?.toggleFullScreen(nil)
    }
    #endif

    #if os(iOS)
    private func handleDoubleTap(_ fraction: CGFloat) {
        guard isReady, message == nil, menu == nil, !subtitlePicker, holdWasPaused == nil else { return }
        switch fraction {
        case ..<(1.0 / 3): gestureJump(-15)
        case (2.0 / 3)...: gestureJump(15)
        default:
            let lastPause: Bool
            if case .pause(let paused) = gestureToast { lastPause = paused }
            else { lastPause = playback.paused }
            let pause = !playback.ended && !lastPause
            if playback.ended { seek(to: 0) }
            engine?.command(["set", "pause", pause ? "yes" : "no"])
            showGestureToast(.pause(pause))
            interact()
        }
    }

    private func gestureJump(_ delta: Double) {
        guard playback.duration > 0 else { return }
        let position: Double
        let total: Double
        if case .seek(let previous, let target) = gestureToast {
            position = target
            total = previous.sign == delta.sign ? previous : 0
        } else {
            position = playback.position
            total = 0
        }
        let destination = min(playback.duration, max(0, position + delta))
        guard destination != position else { return }
        seek(to: destination)
        showGestureToast(.seek(seconds: total + destination - position, target: destination))
        interact()
    }

    private func showGestureToast(_ feedback: VideoGestureToast) {
        dismissGestureToast?.cancel()
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
            gestureToast = feedback
        }
        dismissGestureToast = Task {
            do { try await Task.sleep(for: .seconds(1.2)) }
            catch { return }
            guard !Task.isCancelled else { return }
            clearGestureToast()
        }
    }

    private func clearGestureToast() {
        dismissGestureToast?.cancel()
        dismissGestureToast = nil
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { gestureToast = nil }
    }

    private func updateSpeedHold(_ pressed: Bool) {
        if pressed {
            guard let engine, isReady, !playback.ended, message == nil,
                  menu == nil, !subtitlePicker, holdWasPaused == nil else { return }
            clearGestureToast()
            holdWasPaused = playback.paused
            engine.command(["set", "speed", "2"])
            if playback.paused { engine.command(["set", "pause", "no"]) }
        } else if let wasPaused = holdWasPaused {
            holdWasPaused = nil
            engine?.command(["set", "speed", String(speed)])
            if wasPaused { engine?.command(["set", "pause", "yes"]) }
        }
    }
    #endif

    private func handleKey(_ key: UInt16) -> Bool {
        #if os(macOS)
        if key == 53, windowControl.isFullScreen, menu == nil {
            toggleFullScreen()
            return true
        }
        #endif
        guard isReady, message == nil, menu == nil, !subtitlePicker else { return false }
        switch key {
        case 49: togglePlayback()
        case 123: jump(-15)
        case 124: jump(15)
        default: return false
        }
        return true
    }

    private func run() async {
        do {
            let input = try await VideoInput.prepare(item, source: source, probe: false) { progress in
                Task { @MainActor in streamProgress = progress }
            }
            try Task.checkCancellation()
            let session = VideoEngine(input: input, layer: layer, volume: volume, muted: muted)
            engine = session
            defer {
                session.stop()
                if engine === session { engine = nil }
            }
            for await event in session.events {
                try Task.checkCancellation()
                switch event {
                case .details(let details):
                    playback.duration = details.duration
                    playback.tracks = details.tracks
                    isReady = true
                    if speed != 1 { session.command(["set", "speed", String(speed)]) }
                    interact()
                case .playback(let state):
                    playback = state
                case .failure(let error): throw error
                }
            }
        } catch {
            guard !Task.isCancelled else { return }
            message = VideoEngineError.message(error, local: item.id.isLocal)
            isReady = false
            if case .remote(let service, _) = source { connectionFailure(error, service) }
        }
    }
}

private struct VideoSubtitlePicker: View {
    let files: [RemoteFile]
    let load: (VideoSubtitleSelection) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selection: VideoSubtitleSelection?
    @State private var showsImporter = false
    @State private var errorMessage: String?

    private static let importTypes = VideoSubtitleSelection.extensions
        .map { UTType(filenameExtension: $0) ?? .data }

    var body: some View {
        NavigationStack {
            List {
                if let selection {
                    ProgressView {
                        Text(String(localized: "正在读取 \(selection.name)…")).lineLimit(2)
                    }
                }
                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.secondary)
                }
                Section(String(localized: "当前视频目录")) {
                    if files.isEmpty {
                        Text(String(localized: "此目录没有支持的字幕文件。")).foregroundStyle(.secondary)
                    }
                    ForEach(files) { file in
                        Button {
                            choose(.sibling(file))
                        } label: {
                            Label(file.name, systemImage: "captions.bubble")
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(selection != nil)
                    }
                }
                Button(String(localized: "从其他位置选取…"), systemImage: "folder") { showsImporter = true }
                    .disabled(selection != nil)
            }
            .navigationTitle(String(localized: "加载字幕"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(String(localized: "关闭")) { dismiss() } }
            }
        }
        #if os(macOS)
        .frame(width: 460, height: 430)
        #endif
        .fileImporter(isPresented: $showsImporter, allowedContentTypes: Self.importTypes) { result in
            switch result {
            case .success(let url): choose(.imported(url))
            case .failure(let error): errorMessage = error.localizedDescription
            }
        }
        .task(id: selection) {
            guard let selection else { return }
            do {
                try await load(selection)
                try Task.checkCancellation()
                dismiss()
            } catch {
                guard !Task.isCancelled else { return }
                if let subtitleError = error as? VideoSubtitleError {
                    errorMessage = subtitleError.localizedDescription
                } else if case .sibling(let file) = selection {
                    errorMessage = BrowserError.description(error, local: file.id.isLocal)
                } else {
                    errorMessage = BrowserError.description(error, local: true)
                }
                self.selection = nil
            }
        }
    }

    private func choose(_ subtitle: VideoSubtitleSelection) {
        errorMessage = nil
        selection = subtitle
    }
}

private struct VideoIconStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(!enabled ? 0.35 : configuration.isPressed ? 0.67 : 1)
    }
}

private struct VideoGlass<Outline: Shape>: ViewModifier {
    let shape: Outline

    func body(content: Content) -> some View {
        if #available(macOS 26, iOS 26, *) {
            content.glassEffect(.regular.tint(.black.opacity(0.34)).interactive(), in: shape)
        } else {
            content.background(.ultraThinMaterial, in: shape)
                .overlay { shape.stroke(.white.opacity(0.12), lineWidth: 1).allowsHitTesting(false) }
        }
    }
}

private final class ShelfVideoLayer: CAMetalLayer {
    override var drawableSize: CGSize {
        get { super.drawableSize }
        set {
            if newValue.width > 1, newValue.height > 1 { super.drawableSize = newValue }
        }
    }

    override var wantsExtendedDynamicRangeContent: Bool {
        get { super.wantsExtendedDynamicRangeContent }
        set {
            if Thread.isMainThread { super.wantsExtendedDynamicRangeContent = newValue }
            else { DispatchQueue.main.sync { self.wantsExtendedDynamicRangeContent = newValue } }
        }
    }

    func resize(in bounds: CGRect, pixels: CGSize, scale: CGFloat) -> CGSize? {
        let size = CGSize(width: pixels.width.rounded(), height: pixels.height.rounded())
        guard size.width > 1, size.height > 1 else { return nil }
        let dimensionsChanged = drawableSize != size
        guard frame != bounds || dimensionsChanged || contentsScale != scale else { return nil }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        frame = bounds
        contentsScale = scale
        drawableSize = size
        CATransaction.commit()
        return dimensionsChanged ? size : nil
    }
}

#if os(macOS)
private struct VideoLayerSurface: NSViewRepresentable {
    let layer: ShelfVideoLayer
    let didResize: (CGSize?) -> Void

    func makeNSView(context: Context) -> Host { Host(metal: layer, didResize: didResize) }
    func updateNSView(_ view: Host, context: Context) { view.didResize = didResize }

    final class Host: NSView {
        private let metal: ShelfVideoLayer
        var didResize: (CGSize?) -> Void
        private var fullScreenTransition = false
        private var transitionRecovery: DispatchWorkItem?

        init(metal: ShelfVideoLayer, didResize: @escaping (CGSize?) -> Void) {
            self.metal = metal
            self.didResize = didResize
            super.init(frame: .zero)
            wantsLayer = true
            layer?.masksToBounds = true
            layer?.addSublayer(metal)
        }
        required init?(coder: NSCoder) { nil }

        override func layout() {
            super.layout()
            resize()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            transitionRecovery?.cancel()
            fullScreenTransition = false
            if let window {
                for name in [NSWindow.willEnterFullScreenNotification, NSWindow.willExitFullScreenNotification] {
                    center.addObserver(self, selector: #selector(beginFullScreenTransition(_:)), name: name, object: window)
                }
                for name in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
                    center.addObserver(self, selector: #selector(endFullScreenTransition(_:)), name: name, object: window)
                }
            }
            resize()
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            resize()
        }

        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            resize()
        }

        @objc private func beginFullScreenTransition(_ notification: Notification) {
            fullScreenTransition = true
            didResize(nil)

            // AppKit only posts the completion notification for successful transitions.
            transitionRecovery?.cancel()
            let recovery = DispatchWorkItem { [weak self] in self?.endFullScreenTransition(nil) }
            transitionRecovery = recovery
            DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(2), execute: recovery)
        }

        @objc private func endFullScreenTransition(_ notification: Notification?) {
            transitionRecovery?.cancel()
            transitionRecovery = nil
            fullScreenTransition = false
            resize(commit: true)
        }

        private func resize(commit: Bool = false) {
            guard let window, bounds.width > 1, bounds.height > 1 else { return }

            if fullScreenTransition, metal.bounds.width > 1, metal.bounds.height > 1 {
                // Animate the existing drawable with Core Animation, without resizing the swapchain.
                let scale = min(bounds.width / metal.bounds.width, bounds.height / metal.bounds.height)
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                metal.position = CGPoint(x: bounds.midX, y: bounds.midY)
                metal.setAffineTransform(CGAffineTransform(scaleX: scale, y: scale))
                CATransaction.commit()
                return
            }

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if !CATransform3DIsIdentity(metal.transform) { metal.transform = CATransform3DIdentity }
            let pixels = convertToBacking(bounds).size
            let resized = metal.resize(in: bounds, pixels: pixels, scale: window.backingScaleFactor)
            CATransaction.commit()
            if let resized { didResize(resized) }
            else if commit { didResize(metal.drawableSize) }
        }
    }
}

@Observable
private final class VideoWindowControl {
    @ObservationIgnored weak var window: NSWindow?
    var isFullScreen = false
}

private struct VideoWindowBridge: NSViewRepresentable {
    let control: VideoWindowControl
    let key: (UInt16) -> Bool

    func makeNSView(context: Context) -> Host { Host(control: control, key: key) }
    func updateNSView(_ view: Host, context: Context) { view.key = key }
    static func dismantleNSView(_ view: Host, coordinator: ()) { view.stop() }

    final class Host: NSView {
        var key: (UInt16) -> Bool
        private let control: VideoWindowControl
        private var monitor: Any?
        private var windowObservers: [NSObjectProtocol] = []

        init(control: VideoWindowControl, key: @escaping (UInt16) -> Bool) {
            self.control = control
            self.key = key
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            control.window = window
            guard let window else { return }
            let center = NotificationCenter.default
            for name in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
                let observer = center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.updateFullScreen() }
                }
                windowObservers.append(observer)
            }
            DispatchQueue.main.async { [weak self] in self?.updateFullScreen() }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, event.window === window, window.isKeyWindow,
                      !(window.firstResponder is NSTextView),
                      event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else { return event }
                if event.isARepeat, event.keyCode == 49 || event.keyCode == 53 { return nil }
                return self.key(event.keyCode) ? nil : event
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        private func updateFullScreen() {
            control.isFullScreen = window?.styleMask.contains(.fullScreen) == true
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            for observer in windowObservers { NotificationCenter.default.removeObserver(observer) }
            windowObservers.removeAll()
        }
    }
}
#else
private enum VideoGestureToast {
    case seek(seconds: Double, target: Double)
    case pause(Bool)
    case hold

    var icon: String {
        switch self {
        case .seek(let seconds, _): seconds < 0 ? "backward.fill" : "forward.fill"
        case .pause(let paused): paused ? "pause.fill" : "play.fill"
        case .hold: "forward.fill"
        }
    }

    var text: String? {
        switch self {
        case .seek(let seconds, _):
            let sign = seconds < 0 ? "−" : "+"
            return "\(sign)\(max(1, Int(abs(seconds).rounded())))s"
        case .pause: return nil
        case .hold: return "2×"
        }
    }

    var accessibilityTitle: String {
        switch self {
        case .seek(let seconds, _):
            let direction = seconds < 0 ? String(localized: "快退") : String(localized: "快进")
            return String(localized: "\(direction) \(max(1, Int(abs(seconds).rounded()))) 秒")
        case .pause(let paused): return paused ? String(localized: "已暂停") : String(localized: "继续播放")
        case .hold: return String(localized: "两倍速播放")
        }
    }
}

private struct VideoTouchSurface: UIViewRepresentable {
    let tap: () -> Void
    let doubleTap: (CGFloat) -> Void
    let hold: (Bool) -> Void

    func makeUIView(context: Context) -> Host { Host() }

    func updateUIView(_ view: Host, context: Context) {
        view.tap = tap
        view.doubleTap = doubleTap
        view.hold = hold
    }

    final class Host: UIView {
        var tap: (() -> Void)?
        var doubleTap: ((CGFloat) -> Void)?
        var hold: ((Bool) -> Void)?

        init() {
            super.init(frame: .zero)
            backgroundColor = .clear

            let single = UITapGestureRecognizer(target: self, action: #selector(tapped))
            let double = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
            double.numberOfTapsRequired = 2
            single.require(toFail: double)

            let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
            press.minimumPressDuration = 0.45
            for recognizer in [single, double, press] { addGestureRecognizer(recognizer) }
        }

        required init?(coder: NSCoder) { nil }

        @objc private func tapped() { tap?() }

        @objc private func doubleTapped(_ gesture: UITapGestureRecognizer) {
            guard bounds.width > 0 else { return }
            let fraction = (gesture.location(in: self).x - bounds.minX) / bounds.width
            doubleTap?(fraction)
        }

        @objc private func pressed(_ gesture: UILongPressGestureRecognizer) {
            switch gesture.state {
            case .began: hold?(true)
            case .ended, .cancelled, .failed: hold?(false)
            default: break
            }
        }
    }
}

private struct VideoLayerSurface: UIViewRepresentable {
    let layer: ShelfVideoLayer
    let didResize: (CGSize?) -> Void

    func makeUIView(context: Context) -> Host { Host(metal: layer, didResize: didResize) }
    func updateUIView(_ view: Host, context: Context) { view.didResize = didResize }

    final class Host: UIView {
        private let metal: ShelfVideoLayer
        var didResize: (CGSize?) -> Void

        init(metal: ShelfVideoLayer, didResize: @escaping (CGSize?) -> Void) {
            self.metal = metal
            self.didResize = didResize
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            layer.addSublayer(metal)
        }
        required init?(coder: NSCoder) { nil }

        override func layoutSubviews() {
            super.layoutSubviews()
            let scale = traitCollection.displayScale
            let pixels = CGSize(width: bounds.width * scale, height: bounds.height * scale)
            if let size = metal.resize(in: bounds, pixels: pixels, scale: scale) { didResize(size) }
        }
    }
}
#endif
