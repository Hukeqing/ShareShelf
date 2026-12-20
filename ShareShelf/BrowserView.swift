import SwiftUI
import UniformTypeIdentifiers

#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct LoginView: View {
    @Bindable var model: BrowserModel
    @State private var username = ""
    @State private var password = ""
    @State private var remember = false
    @State private var showPasswordForm = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Image(systemName: "externaldrive.connected.to.line.below")
                    .font(.system(size: 34, weight: .medium))
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                Text(String(localized: "连接服务器")).font(.largeTitle.bold())
                if !model.server.endpoints.isEmpty {
                    Text(String(localized: "已配置 \(model.server.endpoints.count) 个连接地址"))
                        .font(.callout).foregroundStyle(.secondary)
                }
                if model.server.endpoints.isEmpty {
                    Text(String(localized: "请返回服务器列表配置连接地址。"))
                        .font(.callout).foregroundStyle(.secondary)
                }
                if model.savedLogin != nil && !showPasswordForm {
                    savedLoginPanel
                } else {
                    passwordForm
                }
            }
            .textFieldStyle(.roundedBorder)
            .frame(maxWidth: 390)
            .padding(24)
            .padding(.top, 32)
            .frame(maxWidth: .infinity)
        }
    }

    private var savedLoginPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(String(localized: "已保存的登录")).font(.headline)
            Text(unlockHelp).font(.callout).foregroundStyle(.secondary)
            loginMessage
            Button {
                Task { await model.unlockSavedLogin() }
            } label: {
                let busy = model.connection == .unlocking || model.connection == .signingIn
                HStack {
                    if busy { ProgressView().controlSize(.small) }
                    else { Image(systemName: "lock.open") }
                    Text(model.connection == .unlocking ? String(localized: "正在验证…") :
                         model.connection == .signingIn ? String(localized: "正在连接…") : String(localized: "解锁并连接"))
                }
                .frame(maxWidth: .infinity, minHeight: 29)
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.server.endpoints.isEmpty || model.connection != .signedOut)
            Button(String(localized: "使用账号密码登录")) { switchLoginMode(showPassword: true) }
                .frame(maxWidth: .infinity)
                .disabled(model.connection != .signedOut)
        }
    }

    private var passwordForm: some View {
        VStack(alignment: .leading, spacing: 18) {
            #if os(iOS)
            TextField(String(localized: "用户名"), text: $username)
                .textContentType(.username)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            #else
            TextField(String(localized: "用户名"), text: $username)
            #endif
            SecureField(String(localized: "密码"), text: $password)
                .textContentType(.password)
                .onSubmit(signIn)
            if model.shares.count > 1 {
                Picker(String(localized: "连接后打开"), selection: $model.selectedShare) {
                    ForEach(model.shares) { Text($0.title).tag(Optional($0)) }
                }
            }
            Toggle(String(localized: "保存登录，下次用设备验证解锁"), isOn: $remember)
            loginMessage
            Button(action: signIn) {
                HStack {
                    if model.connection == .signingIn { ProgressView().controlSize(.small) }
                    Text(model.connection == .signingIn ? String(localized: "正在连接…") : String(localized: "连接"))
                }
                .frame(maxWidth: .infinity, minHeight: 29)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!canConnect)
            .keyboardShortcut(.defaultAction)
            if model.savedLogin != nil {
                Button(String(localized: "返回已保存的登录")) { switchLoginMode(showPassword: false) }
                    .frame(maxWidth: .infinity)
                    .disabled(model.connection != .signedOut)
            }
        }
    }

    @ViewBuilder private var loginMessage: some View {
        if let error = model.loginError {
            Label(error, systemImage: "exclamationmark.circle")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private func switchLoginMode(showPassword: Bool) {
        model.loginError = nil
        if !showPassword { password = "" }
        showPasswordForm = showPassword
    }

    private var unlockHelp: String {
        #if os(macOS)
        if model.savedLogin?.storage == .secureEnclave {
            String(localized: "用 Touch ID 或 Mac 登录密码解锁已保存的 SMB 登录信息。")
        } else {
            String(localized: "用 Touch ID、Apple Watch 或 Mac 登录密码解锁已保存的 SMB 登录信息。")
        }
        #else
        String(localized: "用 Face ID、Touch ID 或设备密码解锁已保存的 SMB 登录信息。")
        #endif
    }

    private var canConnect: Bool {
        !model.server.endpoints.isEmpty && model.connection == .signedOut &&
            !username.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private func signIn() {
        guard canConnect else { return }
        let input = Credentials(username: username.trimmingCharacters(in: .whitespaces), password: password)
        Task { await model.signIn(input, remember: remember) }
    }
}

private struct ConnectionStatus: View {
    let model: BrowserModel
    var body: some View {
        switch model.connection {
        case .online:
            Label(String(localized: "已连接"), systemImage: "checkmark.circle").font(.caption).foregroundStyle(.secondary)
        case .reconnecting:
            HStack {
                ProgressView().controlSize(.small)
                Text(String(localized: "正在重新连接…"))
            }.font(.caption)
        default:
            Button(String(localized: "重新连接"), systemImage: "arrow.clockwise") { Task { await model.reconnect() } }
                .font(.caption)
                .disabled(model.isWriting)
        }
    }
}

struct AppSettings: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(BrowserModel.cacheLimitKey) private var currentLimit = PreviewCache.defaultLimitMiB
    @State private var limitIndex: Double?
    let models: [BrowserModel]

    private let stops = PreviewCache.limitStops
    private var limit: Int {
        guard let limitIndex else { return currentLimit }
        return stops[Int(limitIndex.rounded())]
    }

    private var sliderPosition: Double {
        if let limitIndex { return limitIndex }
        guard let upper = stops.firstIndex(where: { $0 >= currentLimit }), upper > 0 else { return 0 }
        return Double(upper - 1) + Double(currentLimit - stops[upper - 1]) / Double(stops[upper] - stops[upper - 1])
    }

    private var capacityLabel: String {
        if limit < 1_024 { return "\(limit) MiB" }
        return (Double(limit) / 1_024).formatted(.number.precision(.fractionLength(0...2))) + " GiB"
    }

    var body: some View {
        NavigationStack {
            Form {
                #if os(macOS)
                UpdateSettings()
                #endif
                Section(String(localized: "自动缓存")) {
                    LabeledContent(String(localized: "每个服务器的缓存上限"), value: capacityLabel)
                    Slider(value: Binding(get: { sliderPosition }, set: { limitIndex = $0 }),
                           in: 0...Double(stops.count - 1), step: 1) {
                        Text(String(localized: "自动缓存上限"))
                    } minimumValueLabel: {
                        Text("128 MiB")
                    } maximumValueLabel: {
                        Text("10 GiB")
                    }
                    Button(String(localized: "应用")) {
                        let applied = limit
                        currentLimit = applied
                        Task {
                            for model in models { await model.setCacheLimit(applied) }
                        }
                    }
                    .disabled(limit == currentLimit)
                }
                Section(String(localized: "缓存管理")) {
                    ForEach(models.filter { $0.cache != nil }, id: \.server.id) { model in
                        if let cache = model.cache {
                            NavigationLink(model.server.title) {
                                Form { CacheSettings(model: model, cache: cache) }
                                    .formStyle(.grouped)
                                    .navigationTitle(String(localized: "缓存管理"))
                            }
                        }
                    }
                    if !models.contains(where: { $0.cache != nil }) {
                        Text(String(localized: "连接服务器后可管理其本地缓存。")).foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(String(localized: "设置"))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button(String(localized: "完成")) { dismiss() } }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 440)
        #endif
    }
}

private struct CacheSettings: View {
    let model: BrowserModel
    let cache: PreviewCache
    @State private var cacheMessage: String?
    @State private var selectedCopy: ManualCacheFile?
    @State private var confirmRemoval = false

    var body: some View {
        Section {
            LabeledContent(String(localized: "缓存总占用"), value: formatted(model.cacheStatus.totalBytes))
            LabeledContent(String(localized: "自动缓存"), value: formatted(model.cacheStatus.automaticBytes))
            LabeledContent(String(localized: "手动缓存"), value: formatted(model.cacheStatus.manualBytes))
            if model.cacheStatus.pendingRemovalBytes > 0 {
                LabeledContent(String(localized: "待释放"), value: formatted(model.cacheStatus.pendingRemovalBytes))
            }
            Button(String(localized: "清理自动缓存")) {
                Task {
                    let cleared = await cache.clearAutomatic()
                    cacheMessage = cleared ? String(localized: "已清理自动缓存。")
                        : String(localized: "部分副本暂时无法清理，请稍后重试。")
                }
            }
            .disabled(model.cacheStatus.automatic.isEmpty && model.cacheStatus.pendingRemovalBytes == 0)
            if let cacheMessage {
                Text(cacheMessage).font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text(String(localized: "缓存"))
        }

        Section {
            if model.cacheStatus.manualFiles.isEmpty {
                Text(String(localized: "暂无手动缓存文件")).foregroundStyle(.secondary)
            }
            ForEach(model.cacheStatus.manualFiles) { entry in
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.file.name).lineLimit(1).truncationMode(.middle)
                        if let parent = entry.file.location.parent {
                            Text(parent.breadcrumb).lineLimit(1).truncationMode(.middle)
                        }
                        if let modified = entry.file.modified {
                            Text(modified, format: .dateTime.year().month().day().hour().minute())
                        }
                    }
                    .font(.callout)
                    Spacer()
                    Text(formatted(entry.bytes)).monospacedDigit()
                    Button {
                        selectedCopy = entry
                        confirmRemoval = true
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .help(String(localized: "移除本地副本"))
                    .accessibilityLabel(String(localized: "移除 \(entry.file.name) 的本地副本"))
                }
            }
        } header: {
            Text(String(localized: "手动缓存文件"))
        } footer: {
            Text(String(localized: "手动缓存会保留到你主动移除。"))
        }
        .alert(String(localized: "移除手动缓存？"), isPresented: $confirmRemoval, presenting: selectedCopy) { entry in
            Button(String(localized: "移除本地副本"), role: .destructive) {
                Task {
                    do {
                        try await cache.removeManual(entry.id)
                        cacheMessage = nil
                    } catch {
                        cacheMessage = String(localized: "无法移除本地副本，请稍后重试。")
                    }
                }
            }
        } message: { entry in
            Text(entry.file.name)
        }
    }

    private func formatted(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

let showsHiddenFilesKey = "ShareShelf.ShowsHiddenFiles"

struct DirectoryView: View {
    let model: BrowserModel
    let location: Location
    let navigate: (Location) -> Void

    #if os(macOS)
    @Binding var showsPreview: Bool
    @State private var expanded: Set<Location> = []
    @State private var branchRequests: [Location: Task<Void, Never>] = [:]
    @State private var branchErrors: [Location: String] = [:]
    @State private var revealInTree: Location?
    @SceneStorage("ShareShelf.DirectoryColumns") private var columns = TableColumnCustomization<RemoteFile>()
    #endif
    @AppStorage(showsHiddenFilesKey) private var showsHiddenFiles = false
    @State private var order: FileSort = .name
    @State private var filter = ""
    @State private var selection: Set<Location> = []
    @State private var choosing = false
    @State private var showCreate = false
    @State private var createdFolder: Location?
    @State private var showDelete = false
    @State private var targets: [RemoteFile] = []
    @State private var move: MoveSelection?
    #if os(iOS)
    @State private var openedFile: FileOpening?
    #endif
    @State private var renameTarget: RemoteFile?

    private var snapshot: BrowserModel.Snapshot? { model.snapshot(for: location) }
    private var items: [RemoteFile] { snapshot?.items ?? [] }
    private var canRead: Bool { model.canRead(location) }
    private var canWrite: Bool { canRead && !model.isWriting }

    private var visible: [RemoteFile] {
        let matching = filter.isEmpty ? items : items.filter { $0.name.localizedCaseInsensitiveContains(filter) }
        #if os(macOS)
        if filter.isEmpty, !expanded.isEmpty {
            var rows: [RemoteFile] = []
            appendTree(items, to: &rows)
            return rows
        }
        #endif
        return visibleSorted(matching)
    }

    private func visibleSorted(_ rows: [RemoteFile]) -> [RemoteFile] {
        let visible = showsHiddenFiles ? rows : rows.filter { !$0.isDotFile }
        return order == .name ? visible : visible.sorted(by: order.compare)
    }

    private func isVisibleByName(_ item: Location) -> Bool {
        showsHiddenFiles || !item.components.dropFirst(location.components.count).contains { $0.hasPrefix(".") }
    }

    private var selected: [RemoteFile] {
        guard !selection.isEmpty else { return [] }
        #if os(macOS)
        return selection.compactMap { id in
            guard isVisibleByName(id), let parent = id.parent, location.contains(parent),
                  let item = model.snapshot(for: parent)?.files(for: [id]).first else { return nil }
            if !filter.isEmpty {
                return parent == location && item.name.localizedCaseInsensitiveContains(filter) ? item : nil
            }
            var branch = parent
            while branch != location {
                guard expanded.contains(branch), let ancestor = branch.parent else { return nil }
                branch = ancestor
            }
            return item
        }.sorted { $0.location.path.localizedStandardCompare($1.location.path) == .orderedAscending }
        #else
        return snapshot?.files(for: selection).filter { isVisibleByName($0.id) } ?? []
        #endif
    }

    #if os(macOS)
    private var previewedFile: RemoteFile? {
        guard selection.count == 1, let file = selected.first, !file.isDirectory else { return nil }
        return file
    }

    private func appendTree(_ files: [RemoteFile], to rows: inout [RemoteFile]) {
        for file in visibleSorted(files) {
            rows.append(file)
            if file.isDirectory, expanded.contains(file.id), let children = model.snapshot(for: file.id)?.items {
                appendTree(children, to: &rows)
            }
        }
    }
    #endif

    var body: some View {
        directoryContent
        .navigationTitle(location.title)
        .toolbar { directoryToolbar }
        .searchable(text: $filter, prompt: String(localized: "筛选当前目录"))
        .onChange(of: showsHiddenFiles) { _, _ in
            selection = selection.filter(isVisibleByName)
        }
        #if os(macOS)
        .onDisappear { branchRequests.values.forEach { $0.cancel() } }
        .onChange(of: canRead) { _, available in
            if available {
                for folder in expanded where branchErrors[folder] != nil || model.snapshot(for: folder) == nil {
                    loadBranch(folder)
                }
            }
        }
        #endif
        .sheet(isPresented: $showCreate) {
            ItemNameView(isLocal: location.isLocal) { name in
                try await model.create(name, in: location)
                if !name.localizedCaseInsensitiveContains(filter) { filter = "" }
                #if os(macOS)
                selection = [location.child(name)]
                #endif
                createdFolder = location.child(name)
            }
        }
        .sheet(item: $move) { move in
            MovePicker(model: model, source: move.items.first?.location.parent ?? location, items: move.items) { target in
                perform(.move(target), on: move.items)
            }
        }
        .sheet(item: $renameTarget) { item in
            ItemNameView(title: String(localized: "重命名"), action: String(localized: "保存"), initialName: item.name, isLocal: location.isLocal) { name in
                guard let parent = item.location.parent else { return }
                try await model.rename(item, to: name, in: parent)
                if selection.contains(item.id) { selection = [parent.child(name)] }
            }
        }
        #if os(iOS)
        .fullScreenCover(item: $openedFile) { opening in
            FileViewer(opening: opening, model: model)
        }
        #endif
        .alert(deleteTitle, isPresented: $showDelete) {
            Button(String(localized: "取消"), role: .cancel) {}
            Button(location.isLocal ? String(localized: "移到废纸篓") : String(localized: "永久删除"), role: .destructive) {
                perform(.delete, on: targets)
            }
        } message: {
            Text(deleteMessage)
        }
    }

    @ViewBuilder private var directoryContent: some View {
        #if os(macOS)
        HSplitView {
            header
                .frame(minWidth: 240)
                .overlay(alignment: .trailing) {
                    if showsPreview && canShowPreviewPane { previewDividerHitArea }
                }
            if showsPreview && canShowPreviewPane {
                previewPane
                    .frame(minWidth: 220, idealWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(alignment: .leading) { previewDividerHitArea }
                    .overlay(alignment: .topLeading) { collapsePreviewButton }
            }
        }
        #else
        header
        #endif
    }

    #if os(macOS)
    private var canShowPreviewPane: Bool {
        !location.isLocal || model.localHomeAuthorized
    }

    private var previewPane: some View {
        let file = previewedFile
        return VStack(spacing: 0) {
            Text(file?.name ?? String(localized: "预览"))
                .font(.headline)
                .lineLimit(1)
                .padding(.leading, 32)
                .padding(.trailing, 12)
                .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
            Divider()
            Group {
                if let file {
                    FileContent(item: file, model: model,
                                folderFiles: file.id.parent.flatMap { model.snapshot(for: $0)?.items } ?? [])
                } else {
                    ContentUnavailableView(String(localized: "选择一个文件以预览"), systemImage: "doc")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var collapsePreviewButton: some View {
        Button {
            showsPreview = false
        } label: {
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .frame(width: 24, height: 23)
                .background(.regularMaterial, in: Capsule())
                .overlay { Capsule().strokeBorder(.quaternary) }
        }
        .buttonStyle(.plain)
        .padding(.leading, 2)
        .padding(.top, 6)
        .help(String(localized: "向右收起预览"))
        .accessibilityLabel(String(localized: "收起预览"))
    }

    private var previewDividerHitArea: some View {
        PreviewDividerHitArea()
            .frame(width: 10)
            .frame(maxHeight: .infinity)
            .accessibilityHidden(true)
    }
    #endif

    private var header: some View {
        VStack(spacing: 0) {
            #if os(macOS)
            breadcrumbBar
            Divider()
            #endif
            if !location.isLocal && model.connection != .online {
                HStack {
                    if let timestamp = model.snapshot(for: location)?.timestamp {
                        Text(String(localized: "已断开 · 更新于 \(timestamp.formatted(.dateTime.hour().minute()))"))
                    } else {
                        Text(String(localized: "服务器未连接"))
                    }
                    Spacer()
                    ConnectionStatus(model: model)
                }
                .font(.caption)
                .padding(10)
                .background(.quaternary, ignoresSafeAreaEdges: [])
            }
            if let error = model.directoryError, model.current == location, !items.isEmpty {
                HStack {
                    Label(error, systemImage: "exclamationmark.circle")
                    Spacer()
                    Button(String(localized: "刷新")) { refreshDirectory() }.disabled(!canRead)
                }
                .font(.callout).padding(10)
            }
            if model.isWriting || (model.isLoading && !items.isEmpty && model.current == location) {
                ProgressView().progressViewStyle(.linear).accessibilityLabel(model.isWriting ? String(localized: "正在处理") : String(localized: "正在刷新"))
            }
            ScrollViewReader { scroller in
                listContent.onChange(of: createdFolder) { _, folder in
                    if let folder { scroller.scrollTo(folder, anchor: .center) }
                }
                #if os(macOS)
                .onChange(of: revealInTree) { _, item in
                    if let item { scroller.scrollTo(item) }
                }
                #endif
            }
            #if os(iOS)
            if choosing {
                HStack {
                    Text(String(localized: "已选 \(selected.count) 项")).font(.subheadline).foregroundStyle(.secondary)
                    Spacer()
                    Button(String(localized: "移动"), systemImage: "folder") { move = MoveSelection(items: selected) }
                    Button(String(localized: "删除"), systemImage: "trash", role: .destructive) { confirmDelete(selected) }
                }
                .buttonStyle(.bordered)
                .disabled(!canWrite || selected.isEmpty)
                .padding()
                .background(.bar)
            }
            #endif
        }
    }

    @ViewBuilder private var listContent: some View {
        let rows = visible
        #if os(macOS)
        if location.isLocal && !model.localHomeAuthorized {
            ContentUnavailableView {
                Label(String(localized: "个人目录 ~"), systemImage: "house")
            } description: {
                Text(String(localized: "允许访问后，这里会显示本机个人目录的内容。"))
            } actions: {
                Button(String(localized: "允许访问…")) { Task { await model.authorizeLocalHome() } }
                    .disabled(model.isRequestingLocalHome)
            }
        } else {
            populatedList(rows)
        }
        #else
        populatedList(rows)
        #endif
    }

    @ViewBuilder private func populatedList(_ rows: [RemoteFile]) -> some View {
        if rows.isEmpty {
            if model.isLoading && model.current == location && items.isEmpty {
                VStack { ProgressView(String(localized: "正在读取目录…")) }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = model.directoryError, model.current == location, items.isEmpty {
                ContentUnavailableView {
                    Label(String(localized: "无法读取目录"), systemImage: "exclamationmark.folder")
                } description: {
                    Text(error)
                } actions: {
                    Button(String(localized: "重试")) { refreshDirectory() }.disabled(!canRead)
                }
            } else {
                ContentUnavailableView {
                    Label(filter.isEmpty ? (canRead ? String(localized: "此文件夹为空") : String(localized: "无可用目录快照")) : String(localized: "没有匹配的文件"),
                          systemImage: filter.isEmpty ? "folder" : "magnifyingglass")
                } actions: {
                    if !filter.isEmpty { Button(String(localized: "清除筛选")) { filter = "" } }
                    else if canWrite { Button(String(localized: "新建文件夹")) { showCreate = true } }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .fileDrop(model: model, to: location)
                .contextMenu { directoryMenu }
            }
        } else {
            #if os(macOS)
            fileTable(rows)
            #else
            List(rows) { item in
                Button {
                    if choosing {
                        if selection.contains(item.id) { selection.remove(item.id) }
                        else { selection.insert(item.id) }
                    } else {
                        open(item)
                    }
                } label: {
                    HStack {
                        if choosing {
                            Image(systemName: selection.contains(item.id) ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(.tint)
                        }
                        FileRow(item: item, cacheBadge: model.cacheStatus.badge(for: item),
                                isCaching: model.cachingManually == item.location)
                        if item.isDirectory && !choosing {
                            Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
                        }
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .id(item.id)
                .accessibilityAddTraits(selection.contains(item.id) ? .isSelected : [])
                .contextMenu { itemMenu([item]) }
                .modifier(FileDragRow(model: model, origin: location, item: item, dragItems: { dragItems(for: item) }))
            }
            .listStyle(.plain)
            .refreshable { await model.refresh()?.value }
            #endif
        }
    }

    #if os(macOS)
    private var breadcrumbBar: some View {
        let ancestors = location.ancestors
        return HStack(spacing: 8) {
            if let parent = location.parent {
                Button(String(localized: "返回上级"), systemImage: "chevron.left") { navigate(parent) }
                    .labelStyle(.iconOnly)
                    .help(String(localized: "返回上级"))
                    .fileDrop(model: model, to: parent)
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    ForEach(ancestors) { ancestor in
                        Button(ancestor.title) { navigate(ancestor) }
                            .buttonStyle(.plain)
                            .foregroundStyle(.tint)
                            .help(ancestor.breadcrumb)
                            .accessibilityHint(String(localized: "打开此上层目录"))
                            .fileDrop(model: model, to: ancestor)
                        breadcrumbSeparator
                    }
                    currentBreadcrumb
                }
                .fixedSize(horizontal: true, vertical: false)

                HStack(spacing: 6) {
                    if !ancestors.isEmpty {
                        Menu(String(localized: "上层目录"), systemImage: "ellipsis") {
                            ForEach(ancestors) { ancestor in
                                Button(ancestor.breadcrumb) { navigate(ancestor) }
                            }
                        }
                        .labelStyle(.iconOnly)
                        .menuIndicator(.hidden)
                        .help(String(localized: "选择上层目录"))
                        breadcrumbSeparator
                    }
                    currentBreadcrumb
                }
            }
            Spacer(minLength: 0)
        }
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
    }

    private var currentBreadcrumb: some View {
        Text(location == Share.localHome.location ? "~" : location.title)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(location.title)
            .accessibilityLabel(String(localized: "当前目录：\(location.title)"))
            .fileDrop(model: model, to: location)
    }

    private var breadcrumbSeparator: some View {
        Image(systemName: "chevron.right")
            .font(.caption2)
            .foregroundStyle(.tertiary)
            .accessibilityHidden(true)
    }

    private func fileTable(_ rows: [RemoteFile]) -> some View {
        Table(rows, selection: $selection, columnCustomization: $columns) {
            TableColumn(String(localized: "名称")) { item in
                HStack(spacing: 3) {
                    disclosure(for: item)
                    FileRow(item: item, cacheBadge: model.cacheStatus.badge(for: item),
                            isCaching: model.cachingManually == item.location)
                }
                .padding(.leading, CGFloat(max(0, item.location.components.count - location.components.count - 1)) * 16)
                .modifier(FileDragRow(model: model, origin: location, item: item, dragItems: { dragItems(for: item) }))
            }
            .width(min: 140, ideal: 340)
            .customizationID("name")
            .disabledCustomizationBehavior([.reorder, .visibility])

            TableColumn(String(localized: "修改日期")) { item in
                let value = item.modified?.formatted(.dateTime.year().month(.twoDigits).day(.twoDigits)) ?? "—"
                metadataCell(value)
            }
            .width(min: 105, ideal: 144)
            .alignment(.trailing)
            .customizationID("modified")
            .disabledCustomizationBehavior([.reorder, .visibility])

            TableColumn(String(localized: "大小")) { item in
                metadataCell(item.sizeLabel ?? "—")
            }
            .width(min: 72, ideal: 110)
            .alignment(.trailing)
            .customizationID("size")
            .disabledCustomizationBehavior([.reorder, .visibility])
        }
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .contextMenu(forSelectionType: Location.self) { ids in
            itemMenu(rows.filter { ids.contains($0.id) })
        } primaryAction: { ids in
            if ids.count == 1, let item = rows.first(where: { ids.contains($0.id) }) { open(item) }
        }
        .background {
            DirectoryTableKeys(navigate: { right in
                guard selection.count == 1, let item = selected.first, filter.isEmpty else { return false }
                return navigateTree(from: item, right: right)
            }, togglePreview: {
                guard canShowPreviewPane, showsPreview || previewedFile != nil else { return false }
                showsPreview.toggle()
                return true
            })
        }
    }

    @ViewBuilder private func disclosure(for file: RemoteFile) -> some View {
        if file.isDirectory, filter.isEmpty {
            let isOpen = expanded.contains(file.id)
            Button {
                setExpanded(!isOpen, file: file)
            } label: {
                Group {
                    if branchRequests[file.id] != nil {
                        ProgressView().controlSize(.mini)
                    } else if isOpen, branchErrors[file.id] != nil {
                        Image(systemName: "exclamationmark.circle")
                    } else {
                        Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                    }
                }
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 16, height: 20)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(branchErrors[file.id] ?? (isOpen ? String(localized: "收起文件夹") : String(localized: "展开文件夹")))
            .accessibilityLabel(isOpen ? String(localized: "收起 \(file.name)") : String(localized: "展开 \(file.name)"))
        } else {
            Color.clear.frame(width: 16, height: 20).accessibilityHidden(true)
        }
    }

    private func navigateTree(from item: RemoteFile, right: Bool) -> Bool {
        if right {
            guard item.isDirectory else { return false }
            if !expanded.contains(item.id) || branchErrors[item.id] != nil {
                setExpanded(true, file: item)
            } else if let children = model.snapshot(for: item.id)?.items, let first = visibleSorted(children).first {
                selectInTree(first.id)
            }
        } else if expanded.contains(item.id) {
            setExpanded(false, file: item)
        } else if let parent = item.location.parent, parent != location {
            selectInTree(parent)
        } else {
            return false
        }
        return true
    }

    private func selectInTree(_ item: Location) {
        selection = [item]
        revealInTree = item
    }

    private func setExpanded(_ show: Bool, file: RemoteFile) {
        if show {
            expanded.insert(file.id)
            if model.canRead(file.id) {
                loadBranch(file.id)
            } else if model.snapshot(for: file.id) == nil {
                branchErrors[file.id] = BrowserError.disconnected.localizedDescription
            }
        } else {
            expanded.remove(file.id)
            if selection.contains(where: { $0 != file.id && file.id.contains($0) }) {
                selectInTree(file.id)
            }
        }
    }

    private func loadBranch(_ folder: Location) {
        guard branchRequests[folder] == nil else { return }
        branchErrors.removeValue(forKey: folder)
        branchRequests[folder] = Task {
            defer { branchRequests.removeValue(forKey: folder) }
            do {
                try await model.loadBranch(folder)
            } catch {
                if !Task.isCancelled { branchErrors[folder] = BrowserError.description(error, local: folder.isLocal) }
            }
        }
    }

    private func metadataCell(_ value: String) -> some View {
        Text(value)
            .lineLimit(1)
            .foregroundStyle(.secondary)
            .help(value)
    }
    #endif

    @ToolbarContentBuilder private var directoryToolbar: some ToolbarContent {
        #if os(macOS)
        ToolbarItemGroup {
            Button(String(localized: "新建文件夹"), systemImage: "folder.badge.plus") { showCreate = true }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(!canWrite)
            Button(String(localized: "刷新"), systemImage: "arrow.clockwise") { refreshDirectory() }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(!canRead)
            Button(showsPreview ? String(localized: "隐藏预览面板") : String(localized: "显示预览面板"), systemImage: "sidebar.right") {
                showsPreview.toggle()
            }
            .help(showsPreview ? String(localized: "隐藏预览面板") : String(localized: "显示预览面板"))
            .keyboardShortcut("p", modifiers: [.command, .option])
            .disabled(!canShowPreviewPane)
            hiddenFilesButton
                .keyboardShortcut(".", modifiers: [.command, .shift])
            Menu(String(localized: "操作"), systemImage: "ellipsis.circle") {
                sortPicker
                Divider()
                pasteMenu(to: location)
                Button(String(localized: "移动到…"), systemImage: "folder") { move = MoveSelection(items: selected) }
                    .disabled(!canWrite || selected.isEmpty)
                Button(String(localized: "删除"), systemImage: "trash", role: .destructive) { confirmDelete(selected) }
                    .disabled(!canWrite || selected.isEmpty)
            }
        }
        #else
        ToolbarItemGroup(placement: .topBarTrailing) {
            hiddenFilesButton
            Menu(String(localized: "操作"), systemImage: "ellipsis.circle") {
                Button(String(localized: "新建文件夹"), systemImage: "folder.badge.plus") { showCreate = true }
                    .disabled(!canWrite)
                sortPicker
                pasteMenu(to: location)
                Button(choosing ? String(localized: "结束选择") : String(localized: "选择"), systemImage: "checkmark.circle") {
                    choosing.toggle()
                    selection.removeAll()
                }
            }
        }
        #endif
    }

    private var hiddenFilesTitle: String { showsHiddenFiles ? String(localized: "隐藏隐藏文件") : String(localized: "显示隐藏文件") }
    private var hiddenFilesIcon: String { showsHiddenFiles ? "eye.slash" : "eye" }

    private var hiddenFilesButton: some View {
        Button(hiddenFilesTitle, systemImage: hiddenFilesIcon) { showsHiddenFiles.toggle() }
            .labelStyle(.iconOnly)
            .help(hiddenFilesTitle)
            .accessibilityValue(showsHiddenFiles ? String(localized: "已显示") : String(localized: "已隐藏"))
    }

    private var sortPicker: some View {
        Picker(String(localized: "排序方式"), selection: $order) {
            ForEach(FileSort.allCases) { Text($0.title).tag($0) }
        }
    }

    @ViewBuilder private func itemMenu(_ files: [RemoteFile]) -> some View {
        if let item = files.first {
            let single = files.count == 1
            let canModify = canWrite && !files.contains { Server.protects($0.location) }
            if single {
                ContextMenuAction(String(localized: "打开"), icon: item.isDirectory ? "folder" : "arrow.up.right.square") {
                    open(item)
                }
                #if os(macOS)
                if !item.isDirectory {
                    ContextMenuAction(String(localized: "预览"), icon: "eye") {
                        selection = [item.id]
                        showsPreview = true
                    }
                }
                #endif
                Divider()
            }

            ContextMenuAction(String(localized: "复制"), icon: "doc.on.doc") { model.copyToClipboard(files) }
            if single {
                if item.isDirectory { pasteMenu(to: item.location, title: String(localized: "粘贴到此文件夹")) }
                ContextMenuAction(item.location.isLocal ? String(localized: "复制本机路径") : String(localized: "复制共享内路径"), icon: "link") {
                    copyPath(item.location)
                }
            }

            Divider()

            ContextMenuAction(String(localized: "原地克隆"), icon: "plus.square.on.square") {
                Task {
                    for (parent, items) in Dictionary(grouping: files, by: { $0.location.parent }) {
                        if let parent { _ = await model.apply(.copy(parent), to: items, in: location) }
                    }
                }
            }
            .disabled(!canWrite)
            if single {
                ContextMenuAction(String(localized: "重命名…"), icon: "pencil") { renameTarget = item }
                    .disabled(!canModify)
            }
            ContextMenuAction(String(localized: "移动到…"), icon: "arrow.right.square") { move = MoveSelection(items: files) }
                .disabled(!canModify)

            if single, !item.location.isLocal { remoteQuickActions(for: item) }

            Divider()

            ContextMenuAction(item.location.isLocal ? String(localized: "移到废纸篓") : String(localized: "删除"), icon: "trash", role: .destructive) {
                confirmDelete(files)
            }
            .disabled(!canModify)
        } else {
            directoryMenu
        }
    }

    @ViewBuilder private func remoteQuickActions(for item: RemoteFile) -> some View {
        if !item.isDirectory {
            let cached = model.cacheStatus.badge(for: item) == .manual
            Divider()
            ContextMenuAction(cached ? String(localized: "已手动缓存") : String(localized: "手动缓存到此设备"), icon: cached ? "pin.circle.fill" : "pin") {
                model.manuallyCache(item)
            }
            .disabled(!model.isOnline || cached || model.cachingManually != nil)
        }
        #if os(macOS)
        if item.isDirectory {
            let favorite = model.favorites.contains(item.location)
            Divider()
            ContextMenuAction(favorite ? String(localized: "从收藏移除") : String(localized: "添加到收藏"), icon: favorite ? "star.slash" : "star") {
                model.toggleFavorite(item.location)
            }
        }
        #endif
    }

    @ViewBuilder private var directoryMenu: some View {
        ContextMenuAction(String(localized: "新建文件夹"), icon: "folder.badge.plus") { showCreate = true }
            .disabled(!canWrite)
        pasteMenu(to: location)
        Divider()
        ContextMenuAction(String(localized: "刷新"), icon: "arrow.clockwise") { refreshDirectory() }
            .disabled(!canRead)
        ContextMenuAction(hiddenFilesTitle, icon: hiddenFilesIcon) { showsHiddenFiles.toggle() }
    }

    private func pasteMenu(to target: Location, title: String = String(localized: "粘贴")) -> some View {
        ContextMenuAction(title, icon: "doc.on.clipboard") {
            perform(.copy(target), on: model.copiedItems)
        }
        .disabled(!canWrite || model.copiedItems.isEmpty ||
                    model.copiedItems.contains { $0.location.isLocal != target.isLocal })
    }

    private func copyPath(_ location: Location) {
        let path: String
        #if os(macOS)
        if location.isLocal {
            guard let url = try? model.localHome.url(for: location, followLeaf: false) else { return }
            path = url.path
        } else {
            path = "/" + location.share.name + location.path
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
        #else
        path = "/" + location.share.name + location.path
        UIPasteboard.general.string = path
        #endif
    }

    private func dragItems(for item: RemoteFile) -> [RemoteFile] {
        guard selection.contains(item.id) else { return [item] }
        let files = selected
        return files.isEmpty ? [item] : files
    }

    private func open(_ item: RemoteFile) {
        if item.isDirectory { navigate(item.location); return }
        let files = item.id.parent.flatMap { model.snapshot(for: $0)?.items } ?? []
        let opening = FileOpening(item: item, folderFiles: files, order: order, cache: model.cache)
        #if os(macOS)
        FileWindows.shared.open(opening, model: model)
        #else
        openedFile = opening
        #endif
    }

    private var deleteTitle: String {
        if location.isLocal { return String(localized: "移到废纸篓？") }
        if targets.count == 1 { return String(localized: "永久删除此项目？") }
        return String(localized: "永久删除这 \(targets.count) 项？")
    }

    private var deleteMessage: String {
        if location.isLocal { return String(localized: "所选项目将移到废纸篓。") }
        let name = targets.count == 1 ? targets.first.map { "「\($0.name)」" } : nil
        if targets.contains(where: \.isDirectory) {
            return String(localized: "\(name ?? String(localized: "所选项目"))及其中的全部文件和子文件夹（包括隐藏项目）将从服务器永久删除。")
        }
        return String(localized: "\(name ?? String(localized: "所选项目"))将从服务器永久删除。")
    }

    private func confirmDelete(_ items: [RemoteFile]) {
        guard !items.isEmpty, canWrite, !items.contains(where: { Server.protects($0.location) }) else { return }
        let folders = Set(items.filter(\.isDirectory).map(\.location))
        targets = items.filter { item in !item.location.ancestors.contains(where: folders.contains) }
        showDelete = true
    }

    private func perform(_ operation: FileOperation, on items: [RemoteFile]) {
        Task {
            let completed = await model.apply(operation, to: items, in: location)
            if case .delete = operation {
                selection = selection.filter { item in !completed.contains(where: { $0.contains(item) }) }
            } else if operation.copyTarget == nil {
                selection.subtract(completed)
            }
        }
    }

    private func refreshDirectory() {
        model.refresh()
        #if os(macOS)
        for folder in expanded { loadBranch(folder) }
        #endif
    }
}

private struct ContextMenuAction: View {
    let title: String
    let icon: String
    let role: ButtonRole?
    let action: () -> Void

    init(_ title: String, icon: String, role: ButtonRole? = nil, action: @escaping () -> Void) {
        self.title = title
        self.icon = icon
        self.role = role
        self.action = action
    }

    var body: some View {
        Button(role: role, action: action) {
            Label(title, systemImage: icon)
                .labelStyle(.titleAndIcon)
        }
    }
}

private let fileDragType = UTType(exportedAs: "local.shareshelf.client.drag", conformingTo: .data)

private struct FileDragRow: ViewModifier {
    let model: BrowserModel
    let origin: Location
    let item: RemoteFile
    let dragItems: () -> [RemoteFile]

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .onDrag {
                let provider = NSItemProvider()
                if let id = model.beginFileDrag(dragItems(), from: origin) {
                    provider.registerDataRepresentation(forTypeIdentifier: fileDragType.identifier,
                                                        visibility: .ownProcess) { completion in
                        completion(Data(id.uuidString.utf8), nil)
                        return nil
                    }
                }
                return provider
            }
            .fileDrop(model: model, to: item.isDirectory ? item.location : nil)
    }
}

extension View {
    func fileDrop(model: BrowserModel, to location: Location?) -> some View {
        modifier(FileDropTarget(model: model, location: location))
    }
}

private struct FileDropTarget: ViewModifier {
    let model: BrowserModel
    let location: Location?
    @State private var highlighted = false

    @ViewBuilder func body(content: Content) -> some View {
        if let location {
            content
                .background {
                    RoundedRectangle(cornerRadius: 5)
                        .fill(Color.accentColor.opacity(highlighted ? 0.18 : 0))
                }
                .contentShape(Rectangle())
                .onDrop(of: [fileDragType], delegate: FileDropDelegate(model: model, location: location,
                                                                      highlighted: $highlighted))
        } else {
            content
        }
    }
}

private struct FileDropDelegate: DropDelegate {
    let model: BrowserModel
    let location: Location
    @Binding var highlighted: Bool

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [fileDragType]) && model.dropOperation(to: location) != nil
    }

    func dropEntered(info: DropInfo) {
        highlighted = validateDrop(info: info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard validateDrop(info: info), let operation = model.dropOperation(to: location) else {
            highlighted = false
            return DropProposal(operation: .forbidden)
        }
        highlighted = true
        return DropProposal(operation: operation.copyTarget == nil ? .move : .copy)
    }

    func dropExited(info: DropInfo) {
        highlighted = false
    }

    func performDrop(info: DropInfo) -> Bool {
        highlighted = false
        guard validateDrop(info: info),
              let batch = model.draggedFiles,
              let provider = info.itemProviders(for: [fileDragType]).first else { return false }
        provider.loadDataRepresentation(forTypeIdentifier: fileDragType.identifier) { data, _ in
            guard let data, data == Data(batch.id.uuidString.utf8) else { return }
            Task { @MainActor in await model.finishFileDrop(batch.id, to: location) }
        }
        return true
    }
}

#if os(macOS)
private struct DirectoryTableKeys: NSViewRepresentable {
    let navigate: (Bool) -> Bool
    let togglePreview: () -> Bool

    func makeNSView(context: Context) -> KeyRegion { KeyRegion() }
    func updateNSView(_ view: KeyRegion, context: Context) {
        view.navigate = navigate
        view.togglePreview = togglePreview
    }

    final class KeyRegion: NSView {
        var navigate: ((Bool) -> Bool)?
        var togglePreview: (() -> Bool)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window, event.window === window,
                      let table = window.firstResponder as? NSTableView,
                      let scrollView = table.enclosingScrollView,
                      convert(bounds, to: nil).intersects(scrollView.convert(scrollView.bounds, to: nil)),
                      event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty,
                      let key = event.charactersIgnoringModifiers?.utf16.first
                else { return event }
                switch Int(key) {
                case 0x20:
                    if event.isARepeat { return nil }
                    return togglePreview?() == true ? nil : event
                case NSLeftArrowFunctionKey, NSRightArrowFunctionKey:
                    return navigate?(key == NSRightArrowFunctionKey) == true ? nil : event
                default:
                    return event
                }
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }
}

private struct PreviewDividerHitArea: NSViewRepresentable {
    func makeNSView(context: Context) -> DragRegion { DragRegion() }

    func updateNSView(_ view: DragRegion, context: Context) {}

    final class DragRegion: NSView {
        private weak var activeSplit: NSSplitView?
        private var dragStart: (pointer: CGFloat, divider: CGFloat)?

        override func resetCursorRects() {
            addCursorRect(visibleRect, cursor: .resizeLeftRight)
        }

        override func mouseDown(with event: NSEvent) {
            guard let split = enclosingSplit else {
                super.mouseDown(with: event)
                return
            }
            activeSplit = split
            dragStart = (
                pointer: split.convert(event.locationInWindow, from: nil).x,
                divider: split.arrangedSubviews[0].frame.maxX
            )
        }

        override func mouseDragged(with event: NSEvent) {
            guard let split = activeSplit, let dragStart, split.arrangedSubviews.count == 2 else { return }
            let pointer = split.convert(event.locationInWindow, from: nil).x
            let position = dragStart.divider + pointer - dragStart.pointer
            let minimum = split.minPossiblePositionOfDivider(at: 0)
            let maximum = split.maxPossiblePositionOfDivider(at: 0)
            split.setPosition(min(maximum, max(minimum, position)), ofDividerAt: 0)
        }

        override func mouseUp(with event: NSEvent) {
            activeSplit = nil
            dragStart = nil
        }

        private var enclosingSplit: NSSplitView? {
            var ancestor = superview
            while let view = ancestor {
                if let split = view as? NSSplitView, split.isVertical, split.arrangedSubviews.count == 2 {
                    return split
                }
                ancestor = view.superview
            }
            return nil
        }
    }
}
#endif

private struct FileRow: View {
    let item: RemoteFile
    let cacheBadge: CacheBadge?
    let isCaching: Bool
    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: item.isDirectory ? "folder.fill" : PreviewKind(item).icon)
                .foregroundStyle(item.isDirectory ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .frame(width: 23)
                .accessibilityHidden(true)
            #if os(macOS)
            Text(item.name)
                .foregroundStyle(item.isDotFile ? Color.secondary : Color.primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(item.name)
            #else
            VStack(alignment: .leading, spacing: 3) {
                Text(item.name)
                    .foregroundStyle(item.isDotFile ? Color.secondary : Color.primary)
                    .lineLimit(2).truncationMode(.middle)
                if let details { Text(details).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 4)
            #endif
            if isCaching {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(String(localized: "正在手动缓存"))
            } else if let cacheBadge {
                Image(systemName: cacheBadge.icon)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help(cacheBadge.title)
                    .accessibilityLabel(cacheBadge.title)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint(item.isDirectory ? String(localized: "文件夹") : PreviewKind(item).title)
    }

    #if os(iOS)
    private var details: String? {
        let parts = [item.modified?.formatted(.dateTime.year().month().day()), item.sizeLabel].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
    #endif
}

extension RemoteFile {
    var sizeLabel: String? {
        guard !isDirectory, let size else { return nil }
        return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
}

private struct ItemNameView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var error: String?
    @State private var saving = false
    let title: String
    let action: String
    let saveName: (String) async throws -> Void
    let isLocal: Bool

    init(title: String = String(localized: "新建文件夹"), action: String = String(localized: "创建"), initialName: String = "", isLocal: Bool = false,
         saveName: @escaping (String) async throws -> Void) {
        self.title = title
        self.action = action
        self.saveName = saveName
        self.isLocal = isLocal
        _name = State(initialValue: initialName)
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField(String(localized: "名称"), text: $name).onSubmit(save)
                if let error { Text(error).foregroundStyle(.secondary) }
                if saving { ProgressView(String(localized: "正在保存…")) }
            }
            .formStyle(.grouped)
            .navigationTitle(title)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(String(localized: "取消")) { dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(action, action: save).disabled(!Location.validComponent(cleanName, local: isLocal) || saving)
                }
            }
        }
        .interactiveDismissDisabled(saving)
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 185)
        #endif
    }

    private var cleanName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func save() {
        guard Location.validComponent(cleanName, local: isLocal), !saving else { return }
        let submitted = cleanName
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                try await saveName(submitted)
                dismiss()
            } catch let failure {
                error = BrowserError.description(failure, local: isLocal)
            }
        }
    }
}

private struct MoveSelection: Identifiable {
    let id = UUID()
    let items: [RemoteFile]
}

private struct MovePicker: View {
    @Environment(\.dismiss) private var dismiss
    @State private var destination: Location?
    @State private var directories: [RemoteFile] = []
    @AppStorage(showsHiddenFilesKey) private var showsHiddenFiles = false
    @State private var isLoading = true
    @State private var error: String?
    let model: BrowserModel
    let source: Location
    let items: [RemoteFile]
    let submit: (Location) -> Void

    private var current: Location { destination ?? source.share.location }
    private var canSelect: Bool {
        model.canRead(current) && !isLoading && error == nil &&
            items.allSatisfy { $0.location.parent != current && !$0.location.contains(current) }
    }

    private var visibleDirectories: [RemoteFile] {
        showsHiddenFiles ? directories : directories.filter { !$0.isDotFile }
    }

    private var availableLocations: [Share] { model.shares.filter { $0.name == source.share.name } }

    var body: some View {
        NavigationStack {
            List {
                if availableLocations.count > 1 {
                    Section(String(localized: "同一共享中的位置")) {
                        ForEach(availableLocations) { share in
                            Button(share.title, systemImage: share.icon) { destination = share.location }
                        }
                    }
                }
                Section {
                    if let parent = current.parent {
                        Button(String(localized: "返回上级"), systemImage: "chevron.up") { destination = parent }
                    }
                    if isLoading { ProgressView(String(localized: "正在读取目录…")) }
                    else if let error { Text(error).foregroundStyle(.secondary) }
                    else if visibleDirectories.isEmpty { Text(String(localized: "此处没有可进入的文件夹")).foregroundStyle(.secondary) }
                    ForEach(visibleDirectories) { item in
                        Button {
                            destination = item.location
                        } label: {
                            Label(item.name, systemImage: "folder")
                                .foregroundStyle(item.isDotFile ? Color.secondary : Color.primary)
                        }
                    }
                } header: {
                    Text(current.breadcrumb)
                } footer: {
                    Text(String(localized: "已选择 \(items.count) 项"))
                }
            }
            .navigationTitle(String(localized: "移动到…"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(String(localized: "取消")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "移动到此文件夹")) {
                        dismiss()
                        submit(current)
                    }.disabled(!canSelect)
                }
            }
            .task(id: current) { await load(current) }
        }
        #if os(macOS)
        .frame(minWidth: 430, minHeight: 420)
        #endif
    }

    private func load(_ location: Location) async {
        isLoading = true
        directories = []
        error = nil
        do {
            let entries = try await model.readDirectory(location)
            try Task.checkCancellation()
            directories = entries.filter { candidate in
                candidate.isDirectory && !items.contains { $0.location.contains(candidate.location) }
            }
        } catch {
            if Task.isCancelled { return }
            self.error = BrowserError.description(error, local: location.isLocal)
        }
        isLoading = false
    }
}
