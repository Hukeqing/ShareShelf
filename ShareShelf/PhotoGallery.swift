import ImageIO
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

enum PhotoPalette {
    static let sidebar = Color(red: 0.10, green: 0.12, blue: 0.15)
    static let canvas = Color(red: 0.055, green: 0.068, blue: 0.09)
    static let accent = Color(red: 0.61, green: 0.81, blue: 1)
}

enum PhotoListStyle: String, CaseIterable, Identifiable {
    case names, thumbnails
    case verticalWaterfall = "waterfall"
    case horizontalWaterfall

    var id: Self { self }

    var title: String {
        switch self {
        case .names: String(localized: "文件名")
        case .thumbnails: String(localized: "缩略图列表")
        case .verticalWaterfall: String(localized: "垂直瀑布流")
        case .horizontalWaterfall: String(localized: "水平瀑布流")
        }
    }

    var segmentTitle: String {
        switch self {
        case .names: title
        case .thumbnails: String(localized: "缩略图")
        case .verticalWaterfall: String(localized: "垂直瀑布")
        case .horizontalWaterfall: String(localized: "水平瀑布")
        }
    }

    var icon: String {
        switch self {
        case .names: "list.bullet"
        case .thumbnails: "list.bullet.rectangle"
        case .verticalWaterfall: "rectangle.split.2x1"
        case .horizontalWaterfall: "rectangle.split.1x2"
        }
    }
}

enum PhotoControls {
    case hidden, top, bottom, both

    var topVisible: Bool { self == .both || self == .top }
    var bottomVisible: Bool { self == .bottom || self == .both }
}

enum PhotoSizing {
    case fit, actualSize, fill

    func baseSize(pixels: CGSize, viewport: CGSize, displayScale: CGFloat) -> CGSize {
        let widthRatio = viewport.width / max(1, pixels.width)
        let heightRatio = viewport.height / max(1, pixels.height)
        let ratio = switch self {
        case .fit: min(widthRatio, heightRatio)
        case .actualSize: 1 / max(1, displayScale)
        case .fill: max(widthRatio, heightRatio)
        }
        return CGSize(width: pixels.width * ratio, height: pixels.height * ratio)
    }
}

struct ImageNavigation {
    let index: Int
    let count: Int
    let showsList: Bool
    let controls: Binding<PhotoControls>
    let sizing: Binding<PhotoSizing>
    let change: (Int) -> Void
    let toggleList: () -> Void
    let hideCanvas: () -> Void
    let close: (() -> Void)?
    var didDecode: ((Int, Int) -> Void)?
}

struct PhotoCanvas<Surface: View>: View {
    let item: RemoteFile
    let photo: DecodedPhoto?
    let navigation: ImageNavigation
    @Binding var zoom: Double
    @ViewBuilder var surface: () -> Surface

    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var topVisible: Bool { voiceOver || navigation.controls.wrappedValue.topVisible }
    private var bottomVisible: Bool { voiceOver || navigation.controls.wrappedValue.bottomVisible }

    var body: some View {
        GeometryReader { geometry in
            surface()
                .frame(width: geometry.size.width, height: geometry.size.height)
                .background(PhotoPalette.canvas)
                .clipped()
                #if os(iOS)
                .simultaneousGesture(TapGesture().onEnded {
                    changeControls(navigation.controls.wrappedValue == .hidden ? .both : .hidden)
                })
                #endif
                #if os(iOS)
                .overlay(alignment: .top) {
                    header
                        .padding(.horizontal, 12)
                        .padding(.top, 8)
                        .opacity(topVisible ? 1 : 0)
                        .allowsHitTesting(topVisible)
                        .accessibilityHidden(!topVisible)
                }
                #endif
                .overlay(alignment: .topTrailing) {
                    sizeControls
                        .padding(.trailing, 12)
                        #if os(iOS)
                        .padding(.top, 65)
                        #else
                        .padding(.top, 8)
                        #endif
                        .opacity(topVisible ? 1 : 0)
                        .allowsHitTesting(topVisible)
                        .accessibilityHidden(!topVisible)
                }
                .overlay(alignment: .bottom) {
                    footer
                        .padding(.bottom, 12)
                        .opacity(bottomVisible ? 1 : 0)
                        .allowsHitTesting(bottomVisible)
                        .accessibilityHidden(!bottomVisible)
                }
                #if os(macOS)
                .onContinuousHover { phase in
                    let next: PhotoControls
                    switch phase {
                    case .active(let position):
                        if position.y <= 64 && position.x >= geometry.size.width - 165 { next = .top }
                        else if position.y >= geometry.size.height - 76 { next = .bottom }
                        else { next = .hidden }
                    case .ended: next = .hidden
                    }
                    changeControls(next)
                }
                #endif
        }
        .environment(\.colorScheme, .dark)
        .tint(PhotoPalette.accent)
    }

    private func changeControls(_ next: PhotoControls) {
        guard navigation.controls.wrappedValue != next else { return }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
            navigation.controls.wrappedValue = next
        }
    }

    #if os(iOS)
    private var header: some View {
        HStack(spacing: 6) {
            if let close = navigation.close { photoButton(String(localized: "关闭"), icon: "xmark", action: close) }
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(item.name)
                if let photo {
                    Text(String(localized: "\(photo.width) × \(photo.height) 像素"))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.leading, 5)
            Spacer(minLength: 0)
            photoButton(navigation.showsList ? String(localized: "隐藏左侧列表") : String(localized: "显示左侧列表"),
                        icon: "sidebar.left", action: navigation.toggleList)
            photoButton(String(localized: "隐藏右侧图片"), icon: "sidebar.right", action: navigation.hideCanvas)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 15))
        .overlay {
            RoundedRectangle(cornerRadius: 15).strokeBorder(.white.opacity(0.16))
                .allowsHitTesting(false)
        }
    }

    #endif

    private var sizeControls: some View {
        HStack(spacing: 3) {
            sizeButton("1:1", help: String(localized: "按原始像素尺寸查看"), mode: .actualSize)
            sizeButton(String(localized: "平铺窗口"), help: String(localized: "按比例填满图片区域"), mode: .fill)
        }
        .buttonStyle(.plain)
        .padding(4)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay { Capsule().strokeBorder(.white.opacity(0.16)).allowsHitTesting(false) }
        .disabled(photo == nil)
    }

    private func sizeButton(_ title: String, help: String, mode: PhotoSizing) -> some View {
        let selected = navigation.sizing.wrappedValue == mode && zoom == 1
        return Button { selectSize(mode) } label: {
            Text(title)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 9)
                .frame(height: 28)
                .foregroundStyle(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                .background(.white.opacity(selected ? 0.13 : 0), in: Capsule())
                .contentShape(Capsule())
        }
        .help(help)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func selectSize(_ mode: PhotoSizing) {
        navigation.sizing.wrappedValue = mode
        zoom = 1
    }

    private var footer: some View {
        HStack(spacing: 12) {
            HStack(spacing: 2) {
                photoButton(String(localized: "上一张"), icon: "chevron.left") { navigation.change(-1) }
                    .disabled(navigation.index == 0)
                    #if os(iOS)
                    .keyboardShortcut(.leftArrow, modifiers: [])
                    #endif
                Text("\(navigation.index + 1) / \(navigation.count)")
                    .font(.caption.monospacedDigit())
                    .fixedSize()
                    .accessibilityLabel(String(localized: "第 \(navigation.index + 1) 张，共 \(navigation.count) 张"))
                photoButton(String(localized: "下一张"), icon: "chevron.right") { navigation.change(1) }
                    .disabled(navigation.index + 1 == navigation.count)
                    #if os(iOS)
                    .keyboardShortcut(.rightArrow, modifiers: [])
                    #endif
            }
            HStack(spacing: 2) {
                photoButton(String(localized: "缩小"), icon: "minus") { zoom = max(1, zoom / 1.25) }
                    .disabled(zoom <= 1)
                Button {
                    selectSize(.fit)
                } label: {
                    Text(zoom.formatted(.percent.precision(.fractionLength(0))))
                        .font(.caption.monospacedDigit())
                        .frame(minWidth: 42, minHeight: 32)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(String(localized: "适合窗口"))
                .accessibilityValue(zoom.formatted(.percent.precision(.fractionLength(0))))
                .help(String(localized: "适合窗口"))
                photoButton(String(localized: "放大"), icon: "plus") { zoom = min(4, zoom * 1.25) }
                    .disabled(zoom >= 4)

            }
            .disabled(photo == nil)
        }
        .buttonStyle(.plain)
        .padding(4)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay {
            Capsule().strokeBorder(.white.opacity(0.16))
                .allowsHitTesting(false)
        }
    }
}

struct PhotoSidebar: View {
    let title: String
    let files: [RemoteFile]
    @Binding var selection: Location
    @Binding var style: PhotoListStyle
    let cache: CacheStatus
    let source: (RemoteFile) -> PreviewSource?
    let downloadsThumbnails: Bool
    let showsCanvas: Bool
    let toggleCanvas: () -> Void
    let hideList: () -> Void
    let close: (() -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsListStyles = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            sidebarHeader
            Divider().padding(.horizontal, 12)
            ScrollViewReader { reader in
                Group {
                    switch style {
                    case .names, .thumbnails: rows
                    case .verticalWaterfall: verticalWaterfall
                    case .horizontalWaterfall: horizontalWaterfall
                    }
                }
                .onChange(of: selection, initial: true) { _, id in reader.scrollTo(id) }
            }
            .id(style)
        }
        .background(PhotoPalette.sidebar)
        .tint(PhotoPalette.accent)
        .environment(\.colorScheme, .dark)
    }

    private var sidebarHeader: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text(title).font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Text(String(localized: "\(files.count) 张图片"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize()
                if let close, !showsCanvas {
                    photoButton(String(localized: "关闭"), icon: "xmark", action: close)
                }
                #if os(iOS)
                photoButton(showsCanvas ? String(localized: "隐藏右侧图片") : String(localized: "显示右侧图片"), icon: "sidebar.right", action: toggleCanvas)
                photoButton(String(localized: "隐藏左侧列表"), icon: "sidebar.left", action: hideList)
                    .disabled(!showsCanvas)
                #endif
            }
            listStyleControl
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
        #if os(macOS)
        .padding(.top, 28)
        #else
        .padding(.top, 5)
        #endif
    }

    @ViewBuilder private var listStyleControl: some View {
        if showsListStyles {
            HStack(spacing: 0) {
                ForEach(PhotoListStyle.allCases) { layout in
                    let selected = style == layout
                    Button {
                        style = layout
                        setListStylesVisible(false)
                    } label: {
                        Text(layout.segmentTitle)
                            .fontWeight(selected ? .semibold : .medium)
                            .lineLimit(1)
                            .minimumScaleFactor(0.68)
                            .padding(.horizontal, 2)
                            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 22)
                            .foregroundStyle(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                            .background(.white.opacity(selected ? 0.12 : 0), in: Capsule())
                            .contentShape(Capsule())
                    }
                    .accessibilityLabel(layout.title)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .help(layout.title)
                }
            }
            .padding(2)
            .frame(maxWidth: 250)
            .background(.quaternary, in: Capsule())
            .accessibilityElement(children: .contain)
            .accessibilityLabel(String(localized: "列表显示方式"))
            .font(.caption)
            .transition(.opacity)
        } else {
            Button {
                setListStylesVisible(true)
            } label: {
                Label(style.title, systemImage: style.icon)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .frame(minHeight: 26)
                    .background(.quaternary, in: Capsule())
                    .contentShape(Capsule())
            }
            .help(String(localized: "展开列表显示方式"))
            .accessibilityLabel(String(localized: "列表显示方式"))
            .accessibilityValue(style.title)
            .transition(.opacity)
        }
    }

    private func setListStylesVisible(_ visible: Bool) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.24)) {
            showsListStyles = visible
        }
    }

    private var rows: some View {
        let current = selection
        return List(selection: Binding<Location?>(get: { current }, set: { if let id = $0 { selection = id } })) {
            ForEach(files) { item in
                HStack(spacing: 8) {
                    if style == .thumbnails {
                        thumbnail(item, smallOnly: true)
                            .frame(width: 40, height: 32)
                            .clipShape(.rect(cornerRadius: 5))
                    }
                    Text(item.name)
                        .font(.callout.weight(item.id == current ? .semibold : .regular))
                        .truncationMode(.middle)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    cacheIcon(item)
                }
                .padding(.vertical, 3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .simultaneousGesture(TapGesture().onEnded { selection = item.id })
                .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 12))
                .listRowSeparator(.hidden)
                .tag(item.id)
                .id(item.id)
                .help(item.name)
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
    }

    private var verticalWaterfall: some View {
        GeometryReader { geometry in
            let groups = lanes(min(5, max(2, Int(geometry.size.width / 120))))
            ScrollView {
                HStack(alignment: .top, spacing: 7) {
                    ForEach(groups.indices, id: \.self) { index in
                        LazyVStack(spacing: 7) {
                            ForEach(groups[index]) { item in tile(item) }
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
                .padding(8)
            }
        }
    }

    private var horizontalWaterfall: some View {
        GeometryReader { geometry in
            let rows = min(4, max(1, Int(geometry.size.height / 135)))
            let groups = lanes(rows)
            let height = max(1, (geometry.size.height - 16 - CGFloat(rows - 1) * 7) / CGFloat(rows))
            ScrollView(.horizontal) {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(groups.indices, id: \.self) { index in
                        LazyHStack(spacing: 7) {
                            ForEach(groups[index]) { item in tile(item, height: height) }
                        }
                        .frame(height: height)
                    }
                }
                .padding(8)
            }
        }
    }

    private func lanes(_ count: Int) -> [[RemoteFile]] {
        (0..<count).map { lane in
            stride(from: lane, to: files.count, by: count).map { files[$0] }
        }
    }

    private func tile(_ item: RemoteFile, height: CGFloat? = nil) -> some View {
        Button { selection = item.id } label: {
            thumbnail(item, smallOnly: false, height: height)
                .overlay(alignment: .topTrailing) { cacheIcon(item).padding(5) }
                .clipShape(.rect(cornerRadius: 7))
                .overlay {
                    if item.id == selection {
                        RoundedRectangle(cornerRadius: 7)
                            .strokeBorder(PhotoPalette.accent, lineWidth: 2)
                            .allowsHitTesting(false)
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.name)
        .accessibilityAddTraits(item.id == selection ? .isSelected : [])
        .help(item.name)
        .id(item.id)
    }

    private func thumbnail(_ item: RemoteFile, smallOnly: Bool, height: CGFloat? = nil) -> some View {
        PhotoThumbnail(item: item, source: source(item), smallOnly: smallOnly, tileHeight: height,
                       hasCache: cache.badge(for: item) != nil, mayDownload: downloadsThumbnails && item.id != selection)
    }

    @ViewBuilder private func cacheIcon(_ item: RemoteFile) -> some View {
        if let badge = cache.badge(for: item) {
            Image(systemName: "checkmark.circle.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(PhotoPalette.accent)
                .background(PhotoPalette.sidebar, in: Circle())
                .help(badge.title)
                .accessibilityLabel(badge.title)
        }
    }
}

private struct PhotoThumbnail: View {
    private static let smallLimit: Int64 = 2 * 1_024 * 1_024

    let item: RemoteFile
    let source: PreviewSource?
    let smallOnly: Bool
    let tileHeight: CGFloat?
    let hasCache: Bool
    let mayDownload: Bool
    @State private var photo: DecodedPhoto?

    private struct LoadID: Hashable {
        let origin: PreviewSource.Identity?
        let cached: Bool
        let mayDownload: Bool
    }

    var body: some View {
        let aspect = photo.map { CGFloat($0.width) / CGFloat(max(1, $0.height)) } ?? 1.2
        let ratio = smallOnly ? 1.25 : min(2.1, max(0.55, aspect))
        ZStack {
            Rectangle().fill(.white.opacity(0.08))
            if let photo {
                GeometryReader { geometry in
                    Image(decorative: photo.image, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .clipped()
                }
            } else {
                Image(systemName: "photo")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .aspectRatio(ratio, contentMode: .fit)
        .frame(width: tileHeight.map { $0 * ratio }, height: tileHeight)
        .accessibilityHidden(true)
        .task(id: LoadID(origin: source?.identity, cached: hasCache, mayDownload: mayDownload), priority: .utility) {
            guard photo == nil, let source else { return }
            do {
                let decoded = try await readThumbnail(source)
                try Task.checkCancellation()
                photo = decoded
            } catch { /* A missing thumbnail leaves the file available in the gallery. */ }
        }
    }

    private func readThumbnail(_ source: PreviewSource) async throws -> DecodedPhoto? {
        switch source {
        case .local(let url):
            if smallOnly {
                guard let bytes = item.size ?? (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init),
                      bytes <= Self.smallLimit else { return nil }
            }
            return try await PhotoDecoder.shared.load(url, maxPixels: smallOnly ? 120 : 300)
        case .remote(let service, let cache):
            let small = item.size.map { $0 <= Self.smallLimit } == true
            guard !smallOnly || small else { return nil }
            let url: URL
            if let hit = await cache.cachedFile(for: item) {
                url = hit
            } else if small && mayDownload {
                url = try await cache.localFile(for: item, using: service) { _ in }
            } else {
                return nil
            }
            defer { Task { await cache.release(url) } }
            try Task.checkCancellation()
            return try await PhotoDecoder.shared.load(url, maxPixels: smallOnly ? 120 : 300)
        }
    }
}

private func photoButton(_ label: String, icon: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
        Image(systemName: icon)
            .font(.system(size: 12, weight: .semibold))
            .frame(width: 30, height: 32)
            .contentShape(Rectangle())
    }
    .accessibilityLabel(label)
    .help(label)
}

#if os(macOS)
struct PhotoWindowControls: NSViewRepresentable {
    let showsList: Bool
    let showsCanvas: Bool
    let change: (Int) -> Void
    let toggleList: () -> Void
    let toggleCanvas: () -> Void

    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    func makeNSView(context: Context) -> TitlebarBridge { TitlebarBridge() }

    func updateNSView(_ view: TitlebarBridge, context: Context) {
        view.change = change
        view.toggleList = toggleList
        view.toggleCanvas = toggleCanvas
        view.update(showsList: showsList, showsCanvas: showsCanvas, voiceOver: voiceOver)
    }

    static func dismantleNSView(_ view: TitlebarBridge, coordinator: ()) { view.disconnect() }

    final class TitlebarBridge: NSView {
        var change: ((Int) -> Void)?
        var toggleList: (() -> Void)?
        var toggleCanvas: (() -> Void)?

        private weak var installedWindow: NSWindow?
        private var mouseTracker: NSTrackingArea?
        private var monitor: Any?
        private var hover = false
        private var voiceOver = false
        private lazy var leftButton = paneButton("sidebar.left", action: #selector(toggleLeft))
        private lazy var rightButton = paneButton("sidebar.right", action: #selector(toggleRight))
        private lazy var leftAccessory = accessory(.left, button: leftButton)
        private lazy var rightAccessory = accessory(.right, button: rightButton)

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            disconnect()
            guard let window, let content = window.contentView else { return }
            installedWindow = window
            window.addTitlebarAccessoryViewController(leftAccessory)
            window.addTitlebarAccessoryViewController(rightAccessory)
            let tracker = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeAlways, .mouseEnteredAndExited],
                                         owner: self, userInfo: nil)
            content.addTrackingArea(tracker)
            mouseTracker = tracker
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .mouseMoved, .mouseEntered, .mouseExited]) {
                [weak self] event in
                guard let self else { return event }
                return handle(event)
            }
            updateVisibility()
        }

        func update(showsList: Bool, showsCanvas: Bool, voiceOver: Bool) {
            self.voiceOver = voiceOver
            configure(leftButton, label: showsList ? String(localized: "隐藏左侧列表") : String(localized: "显示左侧列表"), enabled: !showsList || showsCanvas)
            configure(rightButton, label: showsCanvas ? String(localized: "隐藏右侧图片") : String(localized: "显示右侧图片"), enabled: !showsCanvas || showsList)
            updateVisibility()
        }

        func disconnect() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            if let window = installedWindow {
                if let mouseTracker { window.contentView?.removeTrackingArea(mouseTracker) }
                for accessory in [leftAccessory, rightAccessory] {
                    if let index = window.titlebarAccessoryViewControllers.firstIndex(of: accessory) {
                        window.removeTitlebarAccessoryViewController(at: index)
                    }
                }
                window.titlebarAppearsTransparent = true
                window.titleVisibility = .hidden
            }
            installedWindow = nil
            mouseTracker = nil
            hover = false
        }

        override func mouseExited(with event: NSEvent) { setHover(false) }

        private func handle(_ event: NSEvent) -> NSEvent? {
            guard let window = installedWindow else { return event }
            if event.type == .keyDown {
                guard event.window === window, window.isKeyWindow, !(window.firstResponder is NSText),
                      event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty,
                      let key = event.charactersIgnoringModifiers?.utf16.first,
                      key == NSLeftArrowFunctionKey || key == NSRightArrowFunctionKey else { return event }
                change?(key == NSRightArrowFunctionKey ? 1 : -1)
                return nil
            }
            let location = event.locationInWindow
            setHover(event.window === window && event.type != .mouseExited &&
                     location.y >= window.contentLayoutRect.maxY && location.y <= window.frame.height &&
                     location.x >= 0 && location.x <= window.frame.width)
            return event
        }

        private func setHover(_ value: Bool) {
            guard hover != value else { return }
            hover = value
            updateVisibility()
        }

        private func updateVisibility() {
            let visible = hover || voiceOver
            leftButton.isHidden = !visible
            rightButton.isHidden = !visible
            if let window = installedWindow {
                let titleVisibility: NSWindow.TitleVisibility = visible ? .visible : .hidden
                if window.titleVisibility != titleVisibility { window.titleVisibility = titleVisibility }
                if window.titlebarAppearsTransparent == visible { window.titlebarAppearsTransparent = !visible }
            }
        }

        private func paneButton(_ symbol: String, action: Selector) -> NSButton {
            let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage()
            let button = NSButton(image: image, target: self, action: action)
            button.isBordered = false
            button.imageScaling = .scaleProportionallyDown
            return button
        }

        private func accessory(_ side: NSLayoutConstraint.Attribute, button: NSButton) -> NSTitlebarAccessoryViewController {
            let container = NSView(frame: NSRect(x: 0, y: 0, width: 35, height: 26))
            button.frame = NSRect(x: 2, y: 1, width: 30, height: 24)
            container.addSubview(button)
            let controller = NSTitlebarAccessoryViewController()
            controller.view = container
            controller.layoutAttribute = side
            return controller
        }

        private func configure(_ button: NSButton, label: String, enabled: Bool) {
            button.toolTip = label
            button.setAccessibilityLabel(label)
            button.isEnabled = enabled
        }

        @objc private func toggleLeft() { toggleList?() }
        @objc private func toggleRight() { toggleCanvas?() }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }
}
#endif
#if os(macOS)
struct PhotoScrollPan: NSViewRepresentable {
    let enabled: Bool
    let move: (CGSize) -> Void

    func makeNSView(context: Context) -> Region { Region() }

    func updateNSView(_ view: Region, context: Context) {
        view.enabled = enabled
        view.move = move
    }

    final class Region: NSView {
        var enabled = false
        var move: ((CGSize) -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, enabled, let window, window.isKeyWindow,
                      event.window == nil || event.window === window,
                      event.modifierFlags.intersection([.command, .control]).isEmpty else { return event }
                let point = event.window == nil ? window.convertPoint(fromScreen: NSEvent.mouseLocation) : event.locationInWindow
                guard bounds.contains(convert(point, from: nil)) else { return event }
                let multiplier: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 8
                move?(CGSize(width: event.scrollingDeltaX * multiplier, height: event.scrollingDeltaY * multiplier))
                return nil
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }
}
#else
struct PhotoTouchPan: UIGestureRecognizerRepresentable {
    let enabled: Bool
    let move: (CGSize) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let gesture = UIPanGestureRecognizer()
        gesture.maximumNumberOfTouches = 2
        gesture.delegate = context.coordinator
        gesture.isEnabled = enabled
        return gesture
    }

    func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
        recognizer.isEnabled = enabled
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        guard recognizer.state == .changed else { return }
        let delta = recognizer.translation(in: recognizer.view)
        recognizer.setTranslation(.zero, in: recognizer.view)
        move(CGSize(width: delta.x, height: delta.y))
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
}
#endif

struct DecodedPhoto {
    let image: CGImage
    let width: Int
    let height: Int
}

actor PhotoDecoder {
    static let shared = PhotoDecoder()

    func load(_ url: URL, maxPixels: Int) throws -> DecodedPhoto {
        try Task.checkCancellation()
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        let thumbnailOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels
        ] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions) else {
            throw BrowserError.invalidImage
        }
        try Task.checkCancellation()
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue
        let height = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue
        let orientation = (properties?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        if let width, let height {
            return DecodedPhoto(image: image, width: (5...8).contains(orientation) ? height : width,
                                height: (5...8).contains(orientation) ? width : height)
        }
        return DecodedPhoto(image: image, width: image.width, height: image.height)
    }
}

