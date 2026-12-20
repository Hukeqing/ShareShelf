#if os(macOS)
import SwiftUI
import CryptoKit

enum UpdateMode: String, CaseIterable {
    case automatic, check, off

    var label: String {
        switch self {
        case .automatic: String(localized: "自动更新")
        case .check: String(localized: "自动检查")
        case .off: String(localized: "不更新")
        }
    }
}

struct AppRelease: Codable, Equatable {
    let tag_name: String
    let assets: [Asset]

    struct Asset: Codable, Equatable {
        let name: String
        let digest: String?
        let size: Int64
    }

    var version: String { String(tag_name.dropFirst()) }
    var filename: String { "ShareShelf-\(tag_name)-macOS-arm64.dmg" }
    var asset: Asset? {
        assets.first { $0.name == filename && $0.size > 0 && $0.digest?.hasPrefix("sha256:") == true }
    }

    func newer(than current: String) -> Bool {
        guard tag_name.range(of: #"^v[0-9]+\.[0-9]+\.[0-9]+\z"#, options: .regularExpression) != nil,
              asset != nil else { return false }
        return current.split(separator: ".").compactMap { Int($0) }
            .lexicographicallyPrecedes(version.split(separator: ".").compactMap { Int($0) })
    }

    static let directory = URL.applicationSupportDirectory.appending(path: "ShareShelf/Updates")
    static let manifest = directory.appending(path: "ready.json")
    var file: URL { Self.directory.appending(path: filename) }

    func verify(_ url: URL) throws {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard let asset, data.count == asset.size,
              asset.digest == "sha256:" + SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined()
        else { throw URLError(.cannotDecodeContentData) }
    }

    func save(_ temporary: URL) throws {
        try verify(temporary)
        try Task.checkCancellation()
        let manager = FileManager.default
        try manager.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        if manager.fileExists(atPath: file.path) { try manager.removeItem(at: file) }
        try manager.moveItem(at: temporary, to: file)
        let previous = try? JSONDecoder().decode(AppRelease.self, from: Data(contentsOf: Self.manifest))
        try JSONEncoder().encode(self).write(to: Self.manifest, options: .atomic)
        if let previous, previous.newer(than: "0.0.0"), previous.file != file {
            try? manager.removeItem(at: previous.file)
        }
    }

    func prepareInstallation(target: URL) throws -> URL {
        try verify(file)
        let manager = FileManager.default
        let folder = target.deletingLastPathComponent().appending(path: ".ShareShelf-\(UUID())")
        let staged = folder.appending(path: "ShareShelf.app")
        let mount = manager.temporaryDirectory.appending(path: UUID().uuidString)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        do {
            try run("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-mountpoint", mount.path, file.path])
            defer { try? run("/usr/bin/hdiutil", ["detach", mount.path]) }
            try run("/usr/bin/ditto", [mount.appending(path: "ShareShelf.app").path, staged.path])
            try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", staged.path])
            guard let app = Bundle(url: staged), app.bundleIdentifier == Bundle.main.bundleIdentifier,
                  app.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == version
            else { throw CocoaError(.fileReadCorruptFile) }
            return staged
        } catch {
            try? manager.removeItem(at: folder)
            throw error
        }
    }

    private func run(_ path: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.fileReadCorruptFile) }
    }
}

@MainActor @Observable
final class AppUpdater {
    static let shared = AppUpdater()
    enum Phase: Equatable {
        case idle, available, downloading, ready, installing, failed
    }
    private(set) var phase = Phase.idle
    private(set) var release: AppRelease?
    private(set) var progress = 0.0
    private var work: Task<Void, Never>?
    private var started = false
    private let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    var mode = UpdateMode(rawValue: UserDefaults.standard.string(forKey: "updateMode") ?? "") ?? .automatic {
        didSet {
            UserDefaults.standard.set(mode.rawValue, forKey: "updateMode")
            if phase != .installing { check() }
        }
    }

    func start() {
        guard !started else { return }
        started = true
        check()
    }

    private func check() {
        work?.cancel()
        phase = .idle
        release = nil
        guard mode != .off else { return }
        work = Task {
            guard !Task.isCancelled else { return }
            let cached = try? JSONDecoder().decode(AppRelease.self, from: Data(contentsOf: AppRelease.manifest))
            if let cached, cached.newer(than: current), FileManager.default.fileExists(atPath: cached.file.path) {
                release = cached
                phase = .ready
            } else if let cached, cached.newer(than: "0.0.0") {
                try? FileManager.default.removeItem(at: cached.file)
                try? FileManager.default.removeItem(at: AppRelease.manifest)
            }
            let url = URL(string: "https://api.github.com/repos/Hukeqing/ShareShelf/releases/latest")!
            guard let (data, response) = try? await URLSession.shared.data(for: URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)),
                  !Task.isCancelled, (response as? HTTPURLResponse)?.statusCode == 200,
                  let latest = try? JSONDecoder().decode(AppRelease.self, from: data),
                  latest.newer(than: release?.version ?? current), phase != .installing else { return }
            release = latest
            phase = .available
            if mode == .automatic { download() }
        }
    }

    func download() {
        guard let release, let asset = release.asset else { return }
        work?.cancel()
        phase = .downloading
        progress = 0
        work = Task { [self] in
            let url = URL(string: "https://github.com/Hukeqing/ShareShelf/releases/download/\(release.tag_name)/\(release.filename)")!
            let delegate = DownloadProgress { [weak self] bytes in
                guard let self, self.phase == .downloading, self.release == release else { return }
                self.progress = min(1, Double(bytes) / Double(asset.size))
            }
            do {
                let (temporary, response) = try await URLSession.shared.download(from: url, delegate: delegate)
                defer { try? FileManager.default.removeItem(at: temporary) }
                try Task.checkCancellation()
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                progress = 1
                let saving = Task.detached { try release.save(temporary) }
                try await withTaskCancellationHandler { try await saving.value } onCancel: { saving.cancel() }
                if !Task.isCancelled { phase = .ready }
            } catch {
                if !Task.isCancelled { phase = .failed }
            }
        }
    }

    var installError = false
    func install() {
        guard phase == .ready, let release else { return }
        work?.cancel()
        phase = .installing
        work = Task {
            let target = Bundle.main.bundleURL
            do {
                let staged = try await Task.detached { try release.prepareInstallation(target: target) }.value
                let helper = Process()
                helper.executableURL = URL(fileURLWithPath: "/bin/bash")
                helper.arguments = ["-c", """
                set -e
                export PATH=/usr/bin:/bin
                while kill -0 "$1" 2>/dev/null; do sleep 0.2; done
                backup="$(dirname "$2")/Previous.app"
                if ! mv "$3" "$backup"; then
                    open "$3"
                    exit 1
                fi
                if mv "$2" "$3" && open "$3"; then
                    rm -rf "$backup"
                else
                    if [ -e "$3" ]; then mv "$3" "$2"; fi
                    mv "$backup" "$3"
                    open "$3"
                    rm -rf "$2"
                fi
                rmdir "$(dirname "$2")"
                """, "ShareShelf", String(ProcessInfo.processInfo.processIdentifier), staged.path, target.path]
                try helper.run()
                NSApp.terminate(nil)
            } catch {
                phase = .ready
                installError = true
            }
        }
    }
}

private final class DownloadProgress: NSObject, URLSessionTaskDelegate {
    let report: @MainActor @Sendable (Int64) -> Void

    init(report: @escaping @MainActor @Sendable (Int64) -> Void) {
        self.report = report
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        Task { [weak task, report] in
            while let task, task.state != .completed && task.state != .canceling {
                await report(task.countOfBytesReceived)
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }
}

struct UpdateSettings: View {
    @Bindable var updater = AppUpdater.shared

    var body: some View {
        Section(String(localized: "软件更新")) {
            Picker(String(localized: "启动时"), selection: $updater.mode) {
                ForEach(UpdateMode.allCases, id: \.self) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .disabled(updater.phase == .installing)
            if updater.mode != .off {
                Text(updater.mode == .automatic
                     ? String(localized: "后台下载新版本，确认后重启安装。")
                     : String(localized: "发现新版本时，在侧栏提示下载。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct UpdateButton: View {
    @Bindable var updater = AppUpdater.shared
    @State private var confirming = false

    var body: some View {
        if let release = updater.release {
            let ready = updater.phase == .ready
            let action = ready ? String(localized: "更新并重启") :
                (updater.phase == .failed ? String(localized: "重试下载") : String(localized: "下载更新"))
            Group {
                switch updater.phase {
                case .idle: EmptyView()
                case .installing: ProgressView().controlSize(.small)
                case .downloading:
                    ZStack {
                        Circle().stroke(.secondary.opacity(0.25), lineWidth: 2)
                        Circle().trim(from: 0, to: updater.progress).stroke(.tint, lineWidth: 2)
                            .rotationEffect(.degrees(-90))
                    }
                    .frame(width: 16, height: 16)
                    .help(updater.progress.formatted(.percent))
                    .accessibilityElement()
                    .accessibilityLabel(String(localized: "下载更新"))
                    .accessibilityValue(updater.progress.formatted(.percent))
                default:
                    Button {
                        if ready { confirming = true } else { updater.download() }
                    } label: {
                        Image(systemName: ready ? "arrow.up.circle.fill" :
                                (updater.phase == .failed ? "arrow.clockwise.circle" : "arrow.down.circle.fill"))
                            .font(.system(size: 17)).foregroundStyle(.tint)
                            .frame(width: 24, height: 20).contentShape(Rectangle())
                    }
                    .help(action + " · " + release.tag_name)
                    .accessibilityLabel(action)
                }
            }
            .alert("ShareShelf " + release.tag_name, isPresented: $confirming) {
                Button(String(localized: "更新并重启")) { updater.install() }
                Button(String(localized: "取消"), role: .cancel) {}
            }
            .alert(String(localized: "安装失败，请检查应用目录写入权限或重新下载安装包。"), isPresented: $updater.installError) {
                Button(String(localized: "重试下载")) { updater.download() }
                Button(String(localized: "取消"), role: .cancel) {}
            }
        }
    }
}
#endif
