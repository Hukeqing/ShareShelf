import SwiftUI

@main
struct ShareShelfApp: App {
    var body: some Scene {
        WindowGroup {
            ShelfBrowser()
                #if os(macOS)
                .task { AppUpdater.shared.start() }
                .frame(minWidth: 750, minHeight: 490)
                #endif
        }
        #if os(macOS)
        .defaultSize(width: 1050, height: 680)
        .commands { BrowserCommands() }
        #endif
    }
}

#if os(macOS)
private struct BrowserActions: FocusedValueKey {
    typealias Value = BrowserActions
    let settings: () -> Void
    let addServer: () -> Void
}

private extension FocusedValues {
    var browserActions: BrowserActions? {
        get { self[BrowserActions.self] }
        set { self[BrowserActions.self] = newValue }
    }
}

private struct BrowserCommands: Commands {
    @FocusedValue(\.browserActions) private var actions

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button(String(localized: "设置") + "…") { actions?.settings() }
                .keyboardShortcut(",", modifiers: .command)
                .disabled(actions == nil)
        }
        CommandGroup(replacing: .newItem) {
            Button(String(localized: "添加服务器") + "…") { actions?.addServer() }
                .keyboardShortcut("k", modifiers: .command)
                .disabled(actions == nil)
        }
    }
}
#endif

private struct ShelfBrowser: View {
    private static let storageKey = "ShareShelf.ServerProfiles.v1"
    @State private var profiles: [ServerProfile] = []
    @State private var sessions: [UUID: BrowserModel] = [:]
    private enum Destination: Hashable {
        case local
        case server(UUID)
        case folder(UUID, Location)

        var serverID: UUID? {
            switch self {
            case .local: nil
            case .server(let id), .folder(let id, _): id
            }
        }
    }

    @State private var selection: Destination?
    @State private var showingSettings = false
    #if os(macOS)
    @State private var localModel = BrowserModel(server: ServerProfile(title: String(localized: "本机"), addresses: "", shareNames: [String(localized: "本机")]))
    @State private var lastServerID: UUID?
    @State private var locations: [Destination: Location] = [:]
    @SceneStorage("ShareShelf.PreviewPaneVisible") private var showsPreview = false
    #endif
    private struct ServerEdit: Identifiable {
        let id = UUID()
        var profile: ServerProfile?
    }
    @State private var editor: ServerEdit?
    #if os(macOS)
    @State private var renamingFavorite: (BrowserModel, Location)?
    @State private var favoriteName = ""
    #endif
    @State private var deleting: ServerProfile?
    @State private var updatingServer = false
    @State private var settingsError: Notice?

    private var selectedModel: BrowserModel? {
        selection?.serverID.flatMap { sessions[$0] }
    }

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            detail
        }
        .disabled(updatingServer)
        #if os(macOS)
        .focusedSceneValue(\.browserActions, updatingServer || showingSettings || editor != nil ? nil : BrowserActions(
            settings: { showingSettings = true },
            addServer: { editor = ServerEdit(profile: nil) }
        ))
        #endif
        .tint(Color(red: 0.23, green: 0.33, blue: 0.83))
        .onChange(of: selection) { _, next in
            if let id = next?.serverID, let profile = profiles.first(where: { $0.id == id }) {
                session(for: profile)
                #if os(macOS)
                lastServerID = id
                #endif
            }
        }
        .sheet(isPresented: $showingSettings) {
            AppSettings(models: profiles.compactMap { sessions[$0.id] })
        }
        .onAppear {
            if let data = UserDefaults.standard.data(forKey: Self.storageKey),
               let saved = try? JSONDecoder().decode([ServerProfile].self, from: data) {
                profiles = saved.filter { !$0.endpoints.isEmpty }
            }
        }
        .sheet(item: $editor) { edit in
            ServerForm(existing: profiles, original: edit.profile) { profile in
                Task { await saveProfile(profile, replacing: edit.profile) }
            }
        }
        #if os(macOS)
        .alert(String(localized: "重命名收藏"), isPresented: Binding(get: { renamingFavorite != nil }, set: { if !$0 { renamingFavorite = nil } })) {
            TextField(String(localized: "收藏名称"), text: $favoriteName)
            Button(String(localized: "取消"), role: .cancel) { renamingFavorite = nil }
            Button(String(localized: "保存")) {
                if let (model, location) = renamingFavorite { model.renameFavorite(location, to: favoriteName) }
                renamingFavorite = nil
            }
        } message: {
            Text(String(localized: "只修改侧栏名称。留空可恢复文件夹名称。"))
        }
        #endif
        .alert(String(localized: "删除服务器？"), isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button(String(localized: "取消"), role: .cancel) { deleting = nil }
            Button(String(localized: "删除服务器"), role: .destructive) {
                guard let profile = deleting else { return }
                deleting = nil
                Task { await deleteProfile(profile) }
            }
        } message: { Text(String(localized: "将从 ShareShelf 删除「\(deleting?.title ?? "")」及其保存的登录信息。服务器上的文件不会被删除。")) }
        .alert(item: $settingsError) { notice in
            Alert(title: Text(notice.title), message: Text(notice.detail))
        }
    }

    private var sidebar: some View {
        List(selection: $selection) {
            #if os(macOS)
            Section(String(localized: "本机")) {
                NavigationLink(value: Destination.local) {
                    Label(String(localized: "本机个人目录"), systemImage: "house")
                }
                .fileDrop(model: localBrowserModel, to: Share.localHome.location)
            }
            #endif
            Section(String(localized: "服务器")) {
                ForEach(profiles) { profile in
                    let model = sessions[profile.id]
                    NavigationLink(value: Destination.server(profile.id)) {
                        serverRow(profile, model: model)
                            #if os(macOS)
                            .simultaneousGesture(TapGesture(count: 2).onEnded {
                                let model = session(for: profile)
                                selection = .server(profile.id)
                                if !updatingServer, model.connection == .signedOut {
                                    Task { await model.unlockSavedLogin() }
                                }
                            })
                            #endif
                    }
                    .contextMenu {
                        Button(String(localized: "编辑服务器"), systemImage: "pencil") {
                            editor = ServerEdit(profile: profile)
                        }
                        .disabled(model?.isWriting == true || isConnecting(model))
                        if let model, model.isSignedIn {
                            Button(String(localized: "退出登录"), systemImage: "rectangle.portrait.and.arrow.right") {
                                if selection?.serverID == profile.id { selection = .server(profile.id) }
                                Task { await model.signOut() }
                            }
                            .disabled(model.isWriting || isConnecting(model))
                        }
                        Divider()
                        Button(String(localized: "删除服务器"), systemImage: "trash", role: .destructive) { deleting = profile }
                            .foregroundStyle(.red)
                            .disabled(model?.isWriting == true || isConnecting(model))
                    }
                    if let model, model.isSignedIn {
                        ForEach(model.shares) { share in
                            folderRow(share.location, icon: share.icon, model: model)
                        }
                        #if os(macOS)
                        ForEach(model.favorites) { favorite in
                            folderRow(favorite, title: model.favoriteTitle(favorite), icon: "star", model: model)
                                .help(favorite.breadcrumb)
                                .contextMenu {
                                    Button(String(localized: "重命名收藏"), systemImage: "pencil") {
                                        favoriteName = model.favoriteTitle(favorite)
                                        renamingFavorite = (model, favorite)
                                    }
                                    Divider()
                                    Button(String(localized: "从收藏移除"), systemImage: "star.slash") {
                                        if selection == .folder(profile.id, favorite) { selection = .server(profile.id) }
                                        model.removeFavorite(favorite)
                                    }
                                }
                        }
                        #endif
                    }
                }
                if profiles.isEmpty {
                    Text(String(localized: "尚未添加服务器")).foregroundStyle(.secondary)
                }
            }
        }
        .listStyle(.sidebar)
        .navigationTitle("ShareShelf")
        .safeAreaInset(edge: .bottom) {
            HStack(spacing: 16) {
                Button(String(localized: "添加服务器"), systemImage: "plus") { editor = ServerEdit(profile: nil) }
                    .help(String(localized: "添加服务器"))
                Button(String(localized: "设置"), systemImage: "gearshape") { showingSettings = true }
                .help(String(localized: "设置"))
                Spacer()
                #if os(macOS)
                UpdateButton()
                #endif
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.bar)
        }
        #if os(macOS)
        .navigationSplitViewColumnWidth(min: 180, ideal: 220, max: 320)
        #endif
    }

    private func folderRow(_ location: Location, title: String? = nil, icon: String, model: BrowserModel) -> some View {
        NavigationLink(value: Destination.folder(model.server.id, location)) {
            Label(title ?? location.title, systemImage: icon)
                .lineLimit(1)
                .padding(.leading, 16)
        }
        .fileDrop(model: model, to: location)
    }

    private func serverRow(_ profile: ServerProfile, model: BrowserModel?) -> some View {
        let status: (icon: String, title: String, color: Color) = switch model?.connection {
        case .online: ("checkmark.circle.fill", String(localized: "已连接"), .green)
        case .offline: ("exclamationmark.circle", String(localized: "连接已断开"), .orange)
        case .unlocking, .signingIn, .reconnecting, .signingOut: ("ellipsis.circle", String(localized: "正在连接"), .accentColor)
        default: ("circle", String(localized: "未连接"), .secondary)
        }
        return HStack {
            Label(profile.title, systemImage: "server.rack").lineLimit(1)
            Spacer()
            Image(systemName: status.icon)
                .foregroundStyle(status.color)
                .help(status.title)
                .accessibilityLabel(status.title)
        }
        .accessibilityElement(children: .combine)
    }

    private func isConnecting(_ model: BrowserModel?) -> Bool {
        switch model?.connection {
        case .unlocking, .signingIn, .reconnecting, .signingOut: true
        default: false
        }
    }

    #if os(macOS)
    private var localBrowserModel: BrowserModel {
        if let lastServerID, let model = sessions[lastServerID], model.isSignedIn { return model }
        return localModel
    }
    #endif

    @ViewBuilder private var detail: some View {
        if let selection {
            switch selection {
            case .local:
                #if os(macOS)
                directory(model: localBrowserModel, root: Share.localHome.location, destination: selection)
                #endif
            case .server, .folder:
                if let model = selectedModel {
                    if model.isSignedIn {
                        let root: Location? = {
                            if case .folder(_, let location) = selection { return location }
                            return model.selectedShare?.location
                        }()
                        if let root {
                            directory(model: model, root: root, destination: selection)
                                .id(selection)
                        } else {
                            ContentUnavailableView(String(localized: "未发现共享位置"), systemImage: "externaldrive",
                                                   description: Text(String(localized: "可右键编辑服务器，手动填写共享名称。")))
                        }
                    } else {
                        LoginView(model: model).id(ObjectIdentifier(model))
                            .navigationTitle(model.server.title)
                            .alert(item: Bindable(model).notice) { notice in
                                Alert(title: Text(notice.title), message: Text(notice.detail))
                            }
                    }
                }
            }
        } else {
            ContentUnavailableView(String(localized: "选择一个位置"), systemImage: "folder",
                                   description: Text(String(localized: "从侧边栏选择要浏览的位置，或添加 SMB 服务器。")))
        }
    }

    @ViewBuilder private func directory(model: BrowserModel, root: Location, destination: Destination) -> some View {
        #if os(macOS)
        let opened = locations[destination] ?? root
        DirectoryView(model: model, location: opened, navigate: { locations[destination] = $0 },
                      showsPreview: $showsPreview)
            .id(opened)
            .onChange(of: opened, initial: true) {
                model.restoreLocalHome()
                model.show(opened)
            }
            .alert(item: Bindable(model).notice) { notice in
                Alert(title: Text(notice.title), message: Text(notice.detail))
            }
        #else
        MobileDirectory(model: model, root: root)
        #endif
    }

    @discardableResult
    private func session(for profile: ServerProfile) -> BrowserModel {
        if let model = sessions[profile.id] { return model }
        let model = BrowserModel(server: profile)
        sessions[profile.id] = model
        return model
    }

    private func deleteProfile(_ profile: ServerProfile) async {
        guard !updatingServer else { return }
        updatingServer = true
        defer { updatingServer = false }
        guard await forgetLogin(for: profile) else { return }
        if let model = sessions[profile.id], model.isSignedIn { await model.signOut() }
        sessions.removeValue(forKey: profile.id)
        if selection?.serverID == profile.id { selection = nil }
        #if os(macOS)
        locations = locations.filter { $0.key.serverID != profile.id }
        if lastServerID == profile.id { lastServerID = nil }
        #endif
        profiles.removeAll { $0.id == profile.id }
        persist()
    }

    private func saveProfile(_ profile: ServerProfile, replacing original: ServerProfile?) async {
        guard !updatingServer else { return }
        updatingServer = true
        defer { updatingServer = false }
        editor = nil
        guard let original, let index = profiles.firstIndex(where: { $0.id == original.id }) else {
            profiles.append(profile)
            persist()
            session(for: profile)
            selection = .server(profile.id)
            return
        }

        let reconnect = original.addresses != profile.addresses || original.shareNames != profile.shareNames
        if original.profileKey != profile.profileKey {
            guard await forgetLogin(for: original) else { return }
        }
        if reconnect, let old = sessions[profile.id], old.isSignedIn { await old.signOut() }
        profiles[index] = profile
        persist()
        guard reconnect else {
            sessions[profile.id]?.updateServerDetails(profile)
            return
        }

        #if os(macOS)
        locations = locations.filter { $0.key.serverID != profile.id }
        #endif
        sessions[profile.id] = BrowserModel(server: profile)
        if selection?.serverID == profile.id { selection = .server(profile.id) }
    }

    private func forgetLogin(for profile: ServerProfile) async -> Bool {
        do {
            try await LoginKeychain.shared.forgetSavedLogin(for: profile.profileKey)
            return true
        } catch {
            settingsError = Notice(title: String(localized: "无法删除已保存的登录"),
                                   detail: String(localized: "系统钥匙串未能完成清理。服务器设置已保留，请在解锁钥匙串后重试。"))
            return false
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(profiles) { UserDefaults.standard.set(data, forKey: Self.storageKey) }
    }
}

#if os(iOS)
private struct MobileDirectory: View {
    @Bindable var model: BrowserModel
    let root: Location
    @State private var path: [Location] = []

    var body: some View {
        NavigationStack(path: $path) {
            DirectoryView(model: model, location: root) { path.append($0) }
                .navigationDestination(for: Location.self) { location in
                    DirectoryView(model: model, location: location) { path.append($0) }
                }
        }
        .onChange(of: path, initial: true) { model.show(path.last ?? root) }
        .alert(item: $model.notice) { notice in
            Alert(title: Text(notice.title), message: Text(notice.detail))
        }
    }
}
#endif

private struct ServerForm: View {
    @Environment(\.dismiss) private var dismiss
    let existing: [ServerProfile]
    let original: ServerProfile?
    let save: (ServerProfile) -> Void
    @State private var title: String
    @State private var addresses: String
    @State private var shares: String

    init(existing: [ServerProfile], original: ServerProfile?, save: @escaping (ServerProfile) -> Void) {
        self.existing = existing
        self.original = original
        self.save = save
        _title = State(initialValue: original?.title ?? "")
        _addresses = State(initialValue: original?.addresses ?? "")
        _shares = State(initialValue: original?.shareNames.joined(separator: ", ") ?? "")
    }

    private var names: [String] {
        shares.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
    private var profile: ServerProfile {
        ServerProfile(id: original?.id ?? UUID(), title: title.trimmingCharacters(in: .whitespacesAndNewlines), addresses: addresses, shareNames: names)
    }
    private var valid: Bool {
        !profile.title.isEmpty && !profile.endpoints.isEmpty &&
        profile.endpoints.count == addresses.split(separator: ",").count &&
        names.allSatisfy(Location.validComponent) &&
        Set(names.map { $0.lowercased() }).count == names.count &&
        !existing.contains { $0.id != original?.id && $0.profileKey == profile.profileKey }
    }
    var body: some View {
        NavigationStack {
            Form {
                TextField(String(localized: "服务器名称"), text: $title)
                TextField(String(localized: "地址与端口（多个地址用逗号分隔）"), text: $addresses)
                    #if os(iOS)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    #endif
                TextField(String(localized: "共享名称（可选，用逗号分隔）"), text: $shares)
                if let original, original.addresses != addresses || original.shareNames != names {
                    Text(String(localized: "修改地址或共享后需要重新连接。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text(String(localized: "共享名称留空时，登录后自动发现。服务器禁止列出共享时，可填写具体共享名称。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            .formStyle(.grouped)
            .navigationTitle(original == nil ? String(localized: "添加服务器") : String(localized: "编辑服务器"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(String(localized: "取消")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button(String(localized: "保存")) { save(profile) }.disabled(!valid) }
            }
        }
        #if os(macOS)
        .frame(width: 500, height: 330)
        #endif
    }
}
