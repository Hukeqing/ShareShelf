import AVFoundation
import ImageIO
import PDFKit
import SwiftUI
#if os(macOS)
import AppKit
#endif

enum PreviewKind: Equatable {
    case pdf, text, image, video, audio, unsupported

    init(_ item: RemoteFile) {
        switch item.fileExtension {
        case "pdf": self = .pdf
        case "txt": self = .text
        case "jpg", "jpeg", "png", "heic": self = .image
        case "mp4", "m4v", "mov", "mkv", "webm", "avi", "ts", "m2ts", "mts", "mpg", "mpeg",
             "vob", "wmv", "asf", "flv", "f4v", "3gp", "3g2", "ogv", "rm", "rmvb", "mxf": self = .video
        case "mp3", "m4a", "aac", "flac", "wav", "wave", "aif", "aiff", "aifc", "caf", "m4b": self = .audio
        default: self = .unsupported
        }
    }

    var icon: String {
        switch self {
        case .pdf: "doc.richtext"
        case .text: "doc.plaintext"
        case .image: "photo"
        case .video: "play.rectangle"
        case .audio: "music.note"
        case .unsupported: "doc"
        }
    }

    var title: String {
        switch self {
        case .pdf: "PDF"
        case .text: String(localized: "文本")
        case .image: String(localized: "图片")
        case .video: String(localized: "视频")
        case .audio: String(localized: "音频")
        case .unsupported: String(localized: "文件")
        }
    }

    var downloadLimit: Int64 {
        switch self {
        case .text: 4 * 1_024 * 1_024
        case .video, .audio: 4 * 1_024 * 1_024 * 1_024
        default: 128 * 1_024 * 1_024
        }
    }

}

final class SMBMediaLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "ShareShelf.media-resources")
    private let item: RemoteFile
    private let service: SMBService
    private let byteCount: Int64
    private let contentType: String
    private let streamCache: (PreviewCache, UUID)?
    private var cacheFill: Task<Void, Never>?
    private var requests: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var stopped = false

    init(item: RemoteFile, service: SMBService, byteCount: Int64, contentType: String,
         streamCache: (PreviewCache, UUID)? = nil) {
        self.item = item
        self.service = service
        self.byteCount = byteCount
        self.contentType = contentType
        self.streamCache = streamCache
    }

    func asset(scheme: String) -> AVURLAsset {
        var url = URLComponents()
        url.scheme = scheme
        url.host = "preview"
        // Give every playback asset its own identity, including same-name files in different folders.
        url.path = "/\(UUID().uuidString).\(item.fileExtension)"
        let asset = AVURLAsset(url: url.url!)
        asset.resourceLoader.setDelegate(self, queue: queue)
        return asset
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard !stopped else { return false }
        let id = ObjectIdentifier(request)
        if let info = request.contentInformationRequest {
            info.contentType = contentType
            info.contentLength = byteCount
            info.isByteRangeAccessSupported = true
        }
        guard let dataRequest = request.dataRequest else {
            request.finishLoading()
            return true
        }
        let offset = max(dataRequest.requestedOffset, dataRequest.currentOffset)
        let sum = dataRequest.requestedOffset.addingReportingOverflow(Int64(dataRequest.requestedLength))
        let limit = dataRequest.requestsAllDataToEndOfResource || sum.overflow
            ? byteCount : min(byteCount, sum.partialValue)
        requests[id] = Task {
            do {
                var next = offset
                while next < limit {
                    try Task.checkCancellation()
                    let end = next + min(1_024 * 1_024, limit - next)
                    let bytes: Data
                    if let (cache, id) = streamCache {
                        bytes = try await cache.mediaBytes(next..<end, for: item, using: service, stream: id)
                    } else {
                        bytes = try await service.read(item, range: next..<end)
                    }
                    guard !bytes.isEmpty, Int64(bytes.count) <= end - next else { throw BrowserError.emptyResponse }
                    next += Int64(bytes.count)
                    queue.sync {
                        if requests[id] != nil { dataRequest.respond(with: bytes) }
                    }
                }
                complete(request, id: id, error: nil)
            } catch {
                complete(request, id: id, error: error)
            }
        }
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
        requests.removeValue(forKey: ObjectIdentifier(request))?.cancel()
    }

    private func complete(_ request: AVAssetResourceLoadingRequest, id: ObjectIdentifier, error: Error?) {
        queue.async {
            guard self.requests.removeValue(forKey: id) != nil else { return }
            if let error { request.finishLoading(with: error) }
            else { request.finishLoading() }
        }
    }

    func startCaching() {
        queue.async {
            guard !self.stopped, self.cacheFill == nil, let (cache, id) = self.streamCache else { return }
            self.cacheFill = Task(priority: .utility) { [service = self.service] in
                await cache.fillMediaStream(id, using: service)
            }
        }
    }

    func stop() {
        queue.async {
            self.stopped = true
            for request in self.requests.values { request.cancel() }
            self.requests.removeAll()
            self.cacheFill?.cancel()
            self.cacheFill = nil
            if let (cache, id) = self.streamCache { Task { await cache.endMediaStream(id) } }
        }
    }
}

enum PreviewSource {
    case remote(SMBService, PreviewCache)
    case local(URL)

    enum Identity: Hashable { case local(URL), remote(ObjectIdentifier) }

    var identity: Identity {
        switch self {
        case .local(let url): .local(url)
        case .remote(let service, _): .remote(ObjectIdentifier(service))
        }
    }
}

struct FileOpening: Identifiable {
    let id = UUID()
    let item: RemoteFile
    let folderFiles: [RemoteFile]
    let cache: PreviewCache?

    init(item: RemoteFile, folderFiles: [RemoteFile], order: FileSort, cache: PreviewCache?) {
        self.item = item
        let neighbors = folderFiles.filter { $0.id.parent == item.id.parent && $0.id != item.id && !$0.isDirectory }
        self.folderFiles = (neighbors + [item]).sorted(by: order.compare)
        self.cache = cache
    }

    func siblings(showHidden: Bool) -> [RemoteFile] {
        let kind = PreviewKind(item)
        guard kind == .audio || kind == .image || kind == .video else { return [] }
        return folderFiles.filter { (showHidden || !$0.isDotFile || $0.id == item.id) && PreviewKind($0) == kind }
    }
}

struct FileViewer: View {
    let opening: FileOpening
    let model: BrowserModel
    var titleChanged: (String) -> Void = { _ in }

    @State private var selected: Location?
    @State private var showsPhotoList = true
    @State private var showsPhotoCanvas = true
    @State private var photoSizing = PhotoSizing.fit
    #if os(macOS)
    @State private var photoControls = PhotoControls.hidden
    @State private var photoDimensions: (id: Location, text: String)?
    #else
    @State private var photoControls = PhotoControls.both
    #endif
    @AppStorage("ShareShelf.PhotoListStyle") private var photoListStyle = PhotoListStyle.names
    @AppStorage(showsHiddenFilesKey) private var showsHiddenFiles = false
    #if os(iOS)
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var showsFiles = false
    #endif

    private var siblings: [RemoteFile] {
        opening.siblings(showHidden: showsHiddenFiles)
    }

    private var active: RemoteFile {
        siblings.first { $0.id == selected } ?? opening.item
    }

    private var isMusic: Bool { PreviewKind(opening.item) == .audio }
    private var isImage: Bool { PreviewKind(opening.item) == .image }
    private var isVideo: Bool { PreviewKind(opening.item) == .video }

    var body: some View {
        Group {
            if isImage { photoPresentation }
            else if isVideo { videoPresentation }
            else { regularPresentation }
        }
        #if os(macOS)
        .onChange(of: windowTitle) { _, title in titleChanged(title) }
        #endif
    }

    #if os(macOS)
    private var windowTitle: String {
        let item = active
        guard isImage else { return item.name }
        let dimensions = photoDimensions.flatMap { $0.id == item.id ? $0.text : nil }
        return item.photoWindowTitle(dimensions: dimensions)
    }
    #endif

    private var videoPresentation: some View {
        let sourceAllowed = active.id.isLocal || (opening.cache != nil && opening.cache === model.cache)
        return ShelfVideoPlayer(item: active, source: sourceAllowed ? model.previewSource(for: active) : nil,
                                episodes: siblings, cacheStatus: model.cacheStatus,
                                manualProgress: model.cachingManually == active.id ? model.manualCacheProgress : nil,
                                select: { selected = $0.id }, connectionFailure: model.reportConnection,
                                subtitleFiles: opening.folderFiles.filter {
                                    (showsHiddenFiles || !$0.isDotFile) && VideoSubtitleSelection.supports($0.name)
                                }, subtitleSource: { sourceAllowed ? model.previewSource(for: $0) : nil })
            .preferredColorScheme(.dark)
    }

    @ViewBuilder private var regularPresentation: some View {
        #if os(macOS)
        Group {
            if siblings.isEmpty {
                content
            } else {
                HSplitView {
                    fileList
                        .frame(minWidth: 185, idealWidth: 224, maxWidth: 264)
                    content.frame(minWidth: 335)
                }
                .background(MusicWindowPalette.sidebar)
            }
        }
        #else
        NavigationStack {
            Group {
                if !siblings.isEmpty && horizontalSizeClass == .regular {
                    HStack(spacing: 0) {
                        fileList.frame(width: 225)
                        Divider()
                        content
                    }
                } else {
                    content
                }
            }
            .navigationTitle(active.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(String(localized: "关闭")) { dismiss() } }
                if !siblings.isEmpty && horizontalSizeClass != .regular {
                    ToolbarItem(placement: .primaryAction) {
                        Button(String(localized: "目录曲目"), systemImage: "list.bullet") { showsFiles = true }
                    }
                }
            }
            .sheet(isPresented: $showsFiles) {
                NavigationStack {
                    directoryList {
                        let current = active.id
                        ForEach(siblings) { item in
                            Button {
                                selected = item.id
                                showsFiles = false
                            } label: {
                                HStack {
                                    trackLabel(item, current: current)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(item.id == current ? .isSelected : [])
                        }
                    }
                    .navigationTitle(String(localized: "目录曲目"))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button(String(localized: "完成")) { showsFiles = false } }
                    }
                }
            }
        }
        .preferredColorScheme(isMusic ? .dark : nil)
        #endif
    }

    private var content: some View {
        Group {
            if active.id.isLocal || (opening.cache != nil && opening.cache === model.cache) || PreviewKind(active) == .unsupported {
                let item = active
                FileContent(item: item, model: model, folderFiles: opening.folderFiles, tracks: siblings,
                            changeTrack: { next in
                    guard active.id == item.id else { return false }
                    selected = next.id
                    return true
                }, imageNavigation: imageNavigation(for: item))
            } else {
                inaccessiblePhoto(active, navigation: imageNavigation(for: active))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var photoPresentation: some View {
        #if os(macOS)
        HSplitView {
            if showsPhotoList {
                photoSidebar
                    .frame(minWidth: showsPhotoCanvas ? 188 : nil, idealWidth: 236, maxWidth: showsPhotoCanvas ? 270 : .infinity)
            }
            if showsPhotoCanvas { content.frame(minWidth: 315) }
        }
        .background(PhotoPalette.sidebar)
        .ignoresSafeArea(.container, edges: .top)
        .background {
            PhotoWindowControls(showsList: showsPhotoList, showsCanvas: showsPhotoCanvas, change: changePhoto,
                                toggleList: togglePhotoList, toggleCanvas: toggleCanvas)
        }
        #else
        NavigationStack {
            Group {
                if horizontalSizeClass == .regular && showsPhotoList && showsPhotoCanvas {
                    HStack(spacing: 0) {
                        photoSidebar.frame(width: 235)
                        Divider()
                        content
                    }
                } else if showsPhotoCanvas {
                    content
                } else {
                    photoSidebar
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .sheet(isPresented: $showsFiles) {
                NavigationStack {
                    photoSidebar
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) { Button(String(localized: "完成")) { showsFiles = false } }
                        }
                }
            }
        }
        .preferredColorScheme(.dark)
        #endif
    }

    private var photoSidebar: some View {
        let access = opening.item.id.isLocal || (opening.cache != nil && opening.cache === model.cache)
        return PhotoSidebar(
            title: opening.item.id.parent?.title ?? String(localized: "目录图片"),
            files: siblings,
            selection: Binding(get: { active.id }, set: { location in
                selected = location
                #if os(iOS)
                showsFiles = false
                #endif
            }),
            style: $photoListStyle,
            cache: access && !opening.item.id.isLocal ? model.cacheStatus : CacheStatus(),
            source: { access ? model.previewSource(for: $0) : nil },
            downloadsThumbnails: model.isOnline,
            showsCanvas: showsPhotoCanvas,
            toggleCanvas: toggleCanvas,
            hideList: {
                guard showsPhotoCanvas else { return }
                #if os(iOS)
                if horizontalSizeClass != .regular { showsFiles = false; return }
                #endif
                showsPhotoList = false
            },
            close: closePhotoWindow
        )
    }

    private func toggleCanvas() {
        if showsPhotoCanvas { showsPhotoList = true }
        showsPhotoCanvas.toggle()
        #if os(macOS)
        photoControls = .hidden
        #else
        showsFiles = false
        #endif
    }

    private func togglePhotoList() {
        #if os(iOS)
        if horizontalSizeClass != .regular {
            showsFiles = true
            return
        }
        #endif
        showsPhotoList.toggle()
    }

    private var closePhotoWindow: (() -> Void)? {
        #if os(iOS)
        return { dismiss() }
        #else
        return nil
        #endif
    }

    private func changePhoto(_ step: Int) {
        let files = siblings
        guard let index = files.firstIndex(where: { $0.id == active.id }), files.indices.contains(index + step) else { return }
        selected = files[index + step].id
    }

    private func imageNavigation(for item: RemoteFile) -> ImageNavigation? {
        guard isImage else { return nil }
        let images = siblings
        guard let index = images.firstIndex(where: { $0.id == item.id }) else { return nil }
        #if os(iOS)
        let listVisible = horizontalSizeClass == .regular && showsPhotoList
        #else
        let listVisible = showsPhotoList
        #endif
        let didDecode: ((Int, Int) -> Void)?
        #if os(macOS)
        didDecode = { width, height in
            guard active.id == item.id else { return }
            photoDimensions = (item.id, String(localized: "\(width) × \(height) 像素"))
        }
        #else
        didDecode = nil
        #endif
        return ImageNavigation(index: index, count: images.count, showsList: listVisible,
                               controls: $photoControls, sizing: $photoSizing, change: changePhoto,
                               toggleList: togglePhotoList, hideCanvas: toggleCanvas, close: closePhotoWindow,
                               didDecode: didDecode)
    }

    private var fileList: some View {
        let files = siblings
        let current = active.id
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                Text(opening.item.id.parent?.title ?? String(localized: "目录曲目"))
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(String(localized: "\(files.count) 首曲目"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 18)
            .padding(.top, 18)
            .padding(.bottom, 15)
            Divider().padding(.horizontal, 18)
            ScrollViewReader { reader in
                List(selection: Binding(get: { current }, set: { if let id = $0 { selected = id } })) {
                    ForEach(files) { item in
                        trackLabel(item, current: current)
                            .listRowInsets(EdgeInsets(top: 3, leading: 12, bottom: 3, trailing: 12))
                            .listRowSeparator(.hidden)
                            .tag(item.id)
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
                .onChange(of: current, initial: true) { _, id in reader.scrollTo(id) }
            }
            .padding(.top, 6)
        }
        .background(MusicWindowPalette.sidebar)
        .tint(MusicWindowPalette.accent)
        .environment(\.colorScheme, .dark)
    }

    private func trackLabel(_ item: RemoteFile, current: Location) -> some View {
        let isCurrent = item.id == current
        let filename = (item.name as NSString).deletingPathExtension
        return HStack(spacing: 9) {
            Image(systemName: isCurrent ? "waveform" : "music.note")
                .font(.system(size: 12, weight: .medium))
                .frame(width: 27, height: 27)
                .foregroundStyle(isCurrent ? MusicWindowPalette.accent : Color.secondary)
                .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 7))
                .accessibilityHidden(true)
            Text(filename)
                .font(.callout.weight(isCurrent ? .semibold : .regular))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .help(item.name)
    }

    private func directoryList<Rows: View>(selection: Binding<Location?>? = nil,
                                           @ViewBuilder rows: () -> Rows) -> some View {
        List(selection: selection, content: rows)
            .listStyle(.plain)
    }
}

#if os(macOS)
private extension RemoteFile {
    func photoWindowTitle(dimensions: String? = nil) -> String {
        [name, sizeLabel, dimensions].compactMap { $0 }.joined(separator: "  ·  ")
    }
}

@MainActor
final class FileWindows: NSObject, NSWindowDelegate {
    static let shared = FileWindows()

    private var windows: [ObjectIdentifier: NSWindow] = [:]

    func open(_ opening: FileOpening, model: BrowserModel) {
        let kind = PreviewKind(opening.item)
        let mediaWindow = kind == .audio || kind == .image || kind == .video
        let size = switch kind {
        case .audio: NSSize(width: 940, height: 665)
        case .image: NSSize(width: 1040, height: 710)
        case .video: NSSize(width: 1060, height: 650)
        default: NSSize(width: 850, height: 600)
        }
        var style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
        if kind == .image { style.insert(.fullSizeContentView) }
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: style,
                              backing: .buffered, defer: false)
        window.title = kind == .image ? opening.item.photoWindowTitle() : opening.item.name
        if kind == .image {
            window.titleVisibility = .hidden
            window.acceptsMouseMovedEvents = true
        }
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        if kind == .video { window.collectionBehavior.insert(.fullScreenPrimary) }
        window.delegate = self
        if mediaWindow {
            window.contentMinSize = NSSize(width: 540, height: 410)
            window.appearance = NSAppearance(named: .darkAqua)
            window.titlebarAppearsTransparent = true
            window.backgroundColor = kind == .video ? .black : NSColor(kind == .audio ? MusicWindowPalette.sidebar : PhotoPalette.sidebar)
        } else {
            window.minSize = NSSize(width: 500, height: 350)
        }
        let viewer = FileViewer(opening: opening, model: model) { [weak window] title in
            window?.title = title
        }
        let controller = NSHostingController(rootView: viewer)
        if mediaWindow { controller.sizingOptions = [] }
        if kind == .image { controller.safeAreaRegions = [] }
        window.contentViewController = controller
        if mediaWindow {
            let screen = NSApp.keyWindow?.screen ?? NSScreen.main
            let available = screen.map { window.contentRect(forFrameRect: $0.visibleFrame).size } ?? size
            window.setContentSize(NSSize(width: min(size.width, available.width), height: min(size.height, available.height)))
        }
        window.center()
        if let previous = NSApp.keyWindow, let screen = previous.screen {
            let visibleFrame = screen.visibleFrame
            let frame = previous.frame
            window.setFrameTopLeftPoint(NSPoint(
                x: max(visibleFrame.minX, min(frame.minX + 22, visibleFrame.maxX - window.frame.width)),
                y: min(visibleFrame.maxY, max(frame.maxY - 22, visibleFrame.minY + window.frame.height))
            ))
        }
        windows[ObjectIdentifier(window)] = window
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        window.contentViewController = nil
        windows.removeValue(forKey: ObjectIdentifier(window))
    }
}
#endif

struct FileContent: View {
    let item: RemoteFile
    let model: BrowserModel
    let folderFiles: [RemoteFile]
    var tracks: [RemoteFile] = []
    var changeTrack: ((RemoteFile) -> Bool)?
    var imageNavigation: ImageNavigation?

    private struct ContentID: Hashable {
        let item: RemoteFile
        let source: PreviewSource.Identity
    }

    var body: some View {
        if PreviewKind(item) == .unsupported {
            ContentUnavailableView {
                Label(String(localized: "暂无适用的查看器"), systemImage: "doc")
            } description: {
                Text([item.name, item.fileExtension.isEmpty ? nil : item.fileExtension.uppercased(), item.sizeLabel]
                    .compactMap { $0 }.joined(separator: " · "))
            }
        } else if let source = model.previewSource(for: item) {
            if PreviewKind(item) == .audio {
                musicPane(source)
            } else if PreviewKind(item) == .video {
                VideoInformationPane(item: item, source: source, connectionFailure: model.reportConnection)
                    .id(ContentID(item: item, source: source.identity))
            } else {
                FilePreview(item: item, source: source, connectionFailure: model.reportConnection,
                            imageNavigation: imageNavigation)
                    .id(ContentID(item: item, source: source.identity))
            }
        } else {
            inaccessiblePhoto(item, navigation: imageNavigation)
        }
    }

    private func musicPane(_ source: PreviewSource) -> MusicPlayerPane {
        let base = (item.name as NSString).deletingPathExtension
        let sidecars = MusicLyrics.sidecarExtensions.compactMap { pathExtension -> MusicLibraryFile? in
            guard let sidecar = folderFiles.first(where: {
                $0.id.parent == item.id.parent && !$0.isDirectory && $0.fileExtension == pathExtension &&
                    ($0.name as NSString).deletingPathExtension.caseInsensitiveCompare(base) == .orderedSame
            }), let source = model.previewSource(for: sidecar) else { return nil }
            return MusicLibraryFile(item: sidecar, source: source)
        }
        let input = MusicSelection(file: MusicLibraryFile(item: item, source: source), sidecars: sidecars)
        func skip(_ step: Int, _ mode: MusicMode) -> Bool {
            guard let next = MusicQueue.next(after: item.id, in: tracks, step: step, mode: mode) else { return false }
            return changeTrack?(next) == true
        }
        return MusicPlayerPane(selection: input, hasOtherTracks: tracks.contains { $0.id != item.id },
                               hasNext: MusicQueue.next(after: item.id, in: tracks, step: 1, mode: .stop) != nil,
                               advance: { skip(1, $0) }, skip: skip, connectionFailure: model.reportConnection,
                               cacheStatus: model.cacheStatus,
                               manualDownloadProgress: model.cachingManually == item.id ? model.manualCacheProgress : nil,
                               isStandalone: changeTrack != nil)
    }
}

private extension BrowserModel {
    func previewSource(for file: RemoteFile) -> PreviewSource? {
        #if os(macOS)
        if file.location.isLocal {
            return (try? localHome.url(for: file.location)).map(PreviewSource.local)
        }
        #endif
        guard let service, let cache else { return nil }
        return .remote(service, cache)
    }
}

@ViewBuilder private func inaccessiblePhoto(_ item: RemoteFile, navigation: ImageNavigation?) -> some View {
    let message = ContentUnavailableView(String(localized: "无法访问文件"), systemImage: "lock", description: Text(item.name))
    if let navigation { PhotoCanvas(item: item, photo: nil, navigation: navigation, zoom: .constant(1)) { message } }
    else { message }
}

struct FilePreview: View {
    private enum Content {
        case loading, pdf(PDFDocument), text(String), image(DecodedPhoto), failure(String)
    }

    let item: RemoteFile
    let source: PreviewSource
    let connectionFailure: (Error, SMBService) -> Void
    var imageNavigation: ImageNavigation?

    @State private var zoom = 1.0
    @State private var photoURL: URL?
    @State private var fullResolution: CGImage?
    @State private var content: Content = .loading
    @State private var cachedURL: URL?
    @State private var attempt = UUID()

    private var kind: PreviewKind { PreviewKind(item) }

    var body: some View {
        Group {
            if let imageNavigation {
                PhotoCanvas(item: item, photo: photo, navigation: imageNavigation, zoom: $zoom) { surface }
            } else { surface }
        }
        .task(id: attempt) { await load(attempt) }
        .task(id: originalRequest) { await loadOriginal() }
        .onDisappear { release() }
    }

    @ViewBuilder private var surface: some View {
        switch content {
        case .loading:
            ProgressView(String(localized: "正在读取文件…"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failure(let message):
            ContentUnavailableView {
                Label(String(localized: "无法读取文件"), systemImage: "exclamationmark.circle")
            } description: {
                Text(message)
            } actions: {
                Button(String(localized: "重试")) { attempt = UUID() }
            }
        case .pdf(let document):
            PDFSurface(document: document)
        case .text(let text):
            TextSurface(text: text)
        case .image(let photo):
            ImageSurface(image: fullResolution ?? photo.image, pixels: CGSize(width: photo.width, height: photo.height),
                         zoom: $zoom, sizing: imageNavigation?.sizing.wrappedValue ?? .fit)
                .accessibilityLabel(item.name)
        }
    }

    private var photo: DecodedPhoto? {
        if case .image(let value) = content { return value }
        return nil
    }

    private var originalRequest: URL? {
        guard imageNavigation?.sizing.wrappedValue == .actualSize,
              let photo, photo.image.width != photo.width || photo.image.height != photo.height else { return nil }
        #if os(macOS)
        let pixelBudget = 48_000_000
        #else
        let pixelBudget = 24_000_000
        #endif
        guard photo.width <= pixelBudget / max(1, photo.height) else { return nil }
        return photoURL
    }

    private func loadOriginal() async {
        guard let url = originalRequest, let photo else {
            fullResolution = nil
            return
        }
        do {
            let decoded = try await PhotoDecoder.shared.load(url, maxPixels: max(photo.width, photo.height))
            try Task.checkCancellation()
            fullResolution = decoded.image
        } catch {
            // Preserve the already decoded image if the original cannot be loaded.
        }
    }

    private func load(_ token: UUID) async {
        guard !Task.isCancelled, kind != .unsupported, kind != .audio, kind != .video else { return }
        release()
        content = .loading
        zoom = 1
        photoURL = nil
        fullResolution = nil
        var imageLease: (PreviewCache, URL)?
        defer {
            if let (cache, url) = imageLease { Task { await cache.release(url) } }
        }
        do {
            let url: URL
            switch source {
            case .local(let localURL):
                url = localURL
                if let size = item.size, size > kind.downloadLimit { throw BrowserError.tooLarge }
            case .remote(let service, let cache):
                url = try await cache.localFile(for: item, using: service) { _ in }
                if Task.isCancelled {
                    await cache.release(url)
                    return
                }
                if kind == .image && imageNavigation == nil { imageLease = (cache, url) }
                else { cachedURL = url }
            }
            switch kind {
            case .pdf:
                guard let document = PDFDocument(url: url) else { throw BrowserError.invalidPDF }
                guard !document.isLocked else { throw BrowserError.lockedPDF }
                content = .pdf(document)
            case .text:
                let text = try await Task.detached {
                    guard let text = String(data: try Data(contentsOf: url), encoding: .utf8) else {
                        throw BrowserError.invalidText
                    }
                    return text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
                }.value
                try Task.checkCancellation()
                content = .text(text)
            case .image:
                let photo = try await PhotoDecoder.shared.load(url, maxPixels: imageNavigation == nil ? 2_560 : 4_096)
                try Task.checkCancellation()
                photoURL = url
                content = .image(photo)
                imageNavigation?.didDecode?(photo.width, photo.height)
            case .unsupported, .audio, .video: break
            }
        } catch {
            guard !Task.isCancelled, attempt == token else { return }
            content = .failure(BrowserError.description(error, local: item.location.isLocal))
            if case .remote(let service, _) = source { connectionFailure(error, service) }
        }
    }

    private func release() {
        if let url = cachedURL, case .remote(_, let cache) = source {
            cachedURL = nil
            Task { await cache.release(url) }
        }
    }
}

private struct ImageSurface: View {
    let image: CGImage
    let pixels: CGSize
    @Binding var zoom: Double
    let sizing: PhotoSizing

    @Environment(\.displayScale) private var displayScale
    @State private var offset: CGSize = .zero
    @GestureState private var pinch = 1.0
    #if os(macOS)
    @GestureState private var drag: CGSize = .zero
    #endif

    var body: some View {
        GeometryReader { bounds in
            let size = bounds.size
            let base = sizing.baseSize(pixels: pixels, viewport: size, displayScale: displayScale)
            let drawnSize = scaledSize(base, by: min(4, max(1, zoom * pinch)))
            let canPan = drawnSize.width > size.width + 0.5 || drawnSize.height > size.height + 0.5
            #if os(macOS)
            let position = CGSize(width: offset.width + drag.width, height: offset.height + drag.height)
            #else
            let position = offset
            #endif
            let move: (CGSize) -> Void = { delta in
                let proposed = CGSize(width: offset.width + delta.width, height: offset.height + delta.height)
                offset = clamp(proposed, viewport: size, imageSize: drawnSize)
            }
            Image(decorative: image, scale: 1)
                .resizable()
                .frame(width: drawnSize.width, height: drawnSize.height)
                .offset(clamp(position, viewport: size, imageSize: drawnSize))
                .frame(width: size.width, height: size.height)
                .contentShape(Rectangle())
                .clipped()
                #if os(macOS)
                .gesture(DragGesture()
                    .updating($drag) { value, state, _ in state = value.translation }
                    .onEnded { move($0.translation) }, including: canPan ? .all : .none)
                .background { PhotoScrollPan(enabled: canPan, move: move) }
                #else
                .gesture(PhotoTouchPan(enabled: canPan, move: move))
                #endif
                .simultaneousGesture(MagnifyGesture()
                    .updating($pinch) { value, state, _ in state = value.magnification }
                    .onEnded { value in zoom = min(4, max(1, zoom * value.magnification)) })
                .onTapGesture(count: 2) { zoom = zoom > 1 ? 1 : 2 }
                .onChange(of: sizing) { _, _ in offset = .zero }
                .onChange(of: zoom) { _, scale in
                    offset = clamp(offset, viewport: size, imageSize: scaledSize(base, by: scale))
                }
                .onChange(of: size) { _, _ in offset = clamp(offset, viewport: size, imageSize: drawnSize) }
        }
    }

    private func scaledSize(_ size: CGSize, by scale: Double) -> CGSize {
        CGSize(width: size.width * scale, height: size.height * scale)
    }

    private func clamp(_ offset: CGSize, viewport: CGSize, imageSize: CGSize) -> CGSize {
        let x = max(0, (imageSize.width - viewport.width) / 2)
        let y = max(0, (imageSize.height - viewport.height) / 2)
        return CGSize(width: min(x, max(-x, offset.width)), height: min(y, max(-y, offset.height)))
    }
}

#if os(macOS)
private struct PDFSurface: NSViewRepresentable {
    let document: PDFDocument
    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.document = document
        view.autoScales = true
        return view
    }
    func updateNSView(_ view: PDFView, context: Context) {}
}

private struct TextSurface: NSViewRepresentable {
    let text: String
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        if let view = scroll.documentView as? NSTextView {
            view.string = text
            view.isEditable = false
            view.isSelectable = true
            view.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            view.textContainerInset = NSSize(width: 12, height: 12)
        }
        return scroll
    }
    func updateNSView(_ view: NSScrollView, context: Context) {}
}
#else
private struct PDFSurface: UIViewRepresentable {
    let document: PDFDocument
    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.document = document
        view.autoScales = true
        return view
    }
    func updateUIView(_ view: PDFView, context: Context) {}
}

private struct TextSurface: UIViewRepresentable {
    let text: String
    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.text = text
        view.isEditable = false
        view.isSelectable = true
        view.font = UIFontMetrics(forTextStyle: .body).scaledFont(
            for: .monospacedSystemFont(ofSize: 16, weight: .regular))
        view.adjustsFontForContentSizeCategory = true
        view.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        return view
    }
    func updateUIView(_ view: UITextView, context: Context) {}
}
#endif
