import AMSMB2
import CryptoKit
import Foundation
import LocalAuthentication
import Network
import OSLog
import Security

struct Share: Hashable, Identifiable, Sendable {
    let id: String
    let title: String
    let name: String
    let root: [String]
    let icon: String

    static let localHome = Share(id: "local-home", title: String(localized: "个人目录"), name: "", root: [], icon: "house")

    var location: Location { Location(share: self, components: root) }
}

struct Location: Hashable, Identifiable, Sendable {
    let share: Share
    let components: [String]

    var id: Self { self }
    var isLocal: Bool { share == .localHome }
    var path: String { "/" + components.joined(separator: "/") }
    var title: String { components.count == share.root.count ? share.title : components.last ?? share.title }
    var breadcrumb: String {
        ([share.title] + components.dropFirst(share.root.count)).joined(separator: " / ")
    }

    var ancestors: [Location] {
        guard components.count > share.root.count else { return [] }
        return (share.root.count..<components.count).map { depth in
            Location(share: share, components: Array(components.prefix(depth)))
        }
    }

    var parent: Location? {
        guard components.count > share.root.count else { return nil }
        return Location(share: share, components: Array(components.dropLast()))
    }

    func child(_ name: String) -> Location {
        Location(share: share, components: components + [name])
    }

    func containsIgnoringCase(_ other: Location) -> Bool {
        share.id == other.share.id &&
            components.count <= other.components.count &&
            zip(components, other.components).allSatisfy { $0.caseInsensitiveCompare($1) == .orderedSame }
    }

    func contains(_ other: Location) -> Bool {
        share.id == other.share.id && other.components.starts(with: components)
    }

    static func validComponent(_ name: String, local: Bool) -> Bool {
        !name.isEmpty && name != "." && name != ".." &&
            !name.contains("/") && (local || !name.contains("\\")) && !name.utf8.contains(0)
    }

    static func validComponent(_ name: String) -> Bool {
        validComponent(name, local: false)
    }
}

struct RemoteFile: Hashable, Identifiable, Sendable {
    let location: Location
    let isDirectory: Bool
    let size: Int64?
    let modified: Date?

    var id: Location { location }
    var name: String { location.components.last ?? location.title }
    var fileExtension: String { (name as NSString).pathExtension.lowercased() }
    var isDotFile: Bool { name.hasPrefix(".") }

    func duplicateName(number: Int) -> String {
        let suffix = number == 1 ? String(localized: " 副本") : String(localized: " 副本 \(number)")
        let base = name as NSString
        guard !isDirectory, !base.pathExtension.isEmpty else { return name + suffix }
        return base.deletingPathExtension + suffix + "." + base.pathExtension
    }

}

struct SMBEndpoint: Hashable, Sendable {
    let url: URL
    let host: String
    let port: UInt16

    init?(_ address: String) {
        let value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: "smb://" + value),
              parts.user == nil, parts.password == nil, parts.path.isEmpty,
              parts.query == nil, parts.fragment == nil,
              let literal = parts.host, let port = parts.port, let port = UInt16(exactly: port), port > 0,
              let url = parts.url else { return nil }

        let host = literal.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !host.isEmpty, host.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              !host.contains("/"), !host.contains("@") else { return nil }
        self.url = url
        self.host = host
        self.port = port
    }

    static func parseList(_ raw: String) -> [SMBEndpoint] {
        var seen: Set<String> = []
        return raw.split(separator: ",").compactMap { part in
            guard let endpoint = SMBEndpoint(String(part)),
                  seen.insert("\(endpoint.host.lowercased()):\(endpoint.port)").inserted else { return nil }
            return endpoint
        }
    }
}

struct ServerProfile: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var title: String
    var addresses: String
    var shareNames: [String]

    var endpoints: [SMBEndpoint] { SMBEndpoint.parseList(addresses) }
    var profileKey: String { endpoints.map { $0.url.absoluteString.lowercased() }.sorted().joined(separator: ",") }
    var shares: [Share] { shares(named: shareNames) }

    func shares(named names: [String]) -> [Share] {
        names.map { name in
            Share(id: id.uuidString + ":" + name, title: name, name: name, root: [], icon: "externaldrive")
        }
    }
}

enum Server {
    static func protects(_ location: Location) -> Bool {
        !location.isLocal && location.parent == nil
    }
}

struct Credentials: Codable, Sendable {
    let username: String
    let password: String
}

actor LoginKeychain {
    struct Reference: Codable, Sendable {
        enum Storage: String, Codable, Sendable {
            case protectedKeychain
            case macLoginKeychain
            case secureEnclave
        }

        struct SealedLogin: Codable, Sendable {
            let wrappedPrivateKey: Data
            let encapsulatedKey: Data
            let ciphertext: Data
        }

        var id = UUID()
        var storage: Storage = .protectedKeychain
        var sealedLogin: SealedLogin?
        var profile: String?

        var shouldMigrateToSecureEnclave: Bool {
            #if os(macOS)
            storage != .secureEnclave && SecureEnclave.isAvailable
            #else
            false
            #endif
        }
    }

    enum LoginError: LocalizedError {
        case cancelled, verificationUnavailable, verificationFailed, credentialsUnavailable, storageUnavailable

        var errorDescription: String? {
            switch self {
            case .cancelled: nil
            case .verificationUnavailable: String(localized: "当前无法使用设备验证。你可以手动输入 SMB 账号和密码。")
            case .verificationFailed: String(localized: "验证未通过。请重试，或手动输入 SMB 账号和密码。")
            case .credentialsUnavailable: String(localized: "无法读取已保存的登录信息。请手动登录，并重新选择保存。")
            case .storageUnavailable: String(localized: "系统未能保存这次登录信息。你仍可手动连接。")
            }
        }
    }

    static let shared = LoginKeychain()

    private static func preferenceKey(_ profile: String) -> String {
        let digest = SHA256.hash(data: Data(profile.utf8))
        return "ShareShelfSavedLogin." + Data(digest).base64EncodedString()
    }

    static func savedReference(for profile: String) -> Reference? {
        guard let data = UserDefaults.standard.data(forKey: preferenceKey(profile)) else { return nil }
        return try? JSONDecoder().decode(Reference.self, from: data)
    }

    static func setSavedReference(_ reference: Reference?, for profile: String) {
        let key = preferenceKey(profile)
        if let reference, let data = try? JSONEncoder().encode(reference) {
            UserDefaults.standard.set(data, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    func forgetSavedLogin(for profile: String) throws {
        if let reference = Self.savedReference(for: profile) {
            try remove(reference)
            Self.setSavedReference(nil, for: profile)
        }
    }

    func replaceSavedLogin(_ credentials: Credentials, for profile: String) throws -> Reference {
        try forgetSavedLogin(for: profile)
        let reference = try save(credentials, profile: profile)
        Self.setSavedReference(reference, for: profile)
        return reference
    }

    func unlock(_ reference: Reference) async throws -> Credentials {
        let context = LAContext()
        defer { context.invalidate() }
        context.localizedCancelTitle = String(localized: "取消")
        let reason = String(localized: "解锁已保存的 SMB 登录信息，以连接家庭共享。")
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else {
            throw LoginError.verificationUnavailable
        }

        do {
            let verified: Bool
            #if os(macOS)
            if reference.storage == .secureEnclave {
                verified = try await context.evaluateAccessControl(
                    Self.deviceAccessControl(), operation: .useKeyKeyExchange, localizedReason: reason
                )
            } else {
                verified = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            }
            #else
            verified = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            #endif
            guard verified else { throw LoginError.verificationFailed }
        } catch let error as LAError {
            switch error.code {
            case .userCancel, .appCancel, .systemCancel:
                throw LoginError.cancelled
            default:
                throw LoginError.verificationFailed
            }
        }
        try Task.checkCancellation()

        // Use the authenticated context for storage so that reading never opens a second dialog.
        context.interactionNotAllowed = true
        if reference.storage == .secureEnclave {
            #if os(macOS)
            do {
                return try Self.openDeviceLogin(reference, context: context)
            } catch {
                throw LoginError.credentialsUnavailable
            }
            #else
            throw LoginError.credentialsUnavailable
            #endif
        }

        var request = query(for: reference)
        if reference.storage == .protectedKeychain {
            request[kSecUseAuthenticationContext as String] = context
        }
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = withoutKeychainUI(for: reference.storage) {
            SecItemCopyMatching(request as CFDictionary, &item)
        }
        guard status == errSecSuccess, let data = item as? Data,
              let credentials = try? JSONDecoder().decode(Credentials.self, from: data) else {
            throw LoginError.credentialsUnavailable
        }
        return credentials
    }

    func save(_ credentials: Credentials, profile: String) throws -> Reference {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else {
            throw LoginError.verificationUnavailable
        }
        context.interactionNotAllowed = true
        let data = try JSONEncoder().encode(credentials)
        #if os(macOS)
        if SecureEnclave.isAvailable {
            do {
                return try Self.sealDeviceLogin(data, profile: profile, context: context)
            } catch {
                throw LoginError.storageUnavailable
            }
        }
        #endif
        guard let access = SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, .userPresence, nil
        ) else { throw LoginError.storageUnavailable }

        var reference = Reference(profile: profile)
        var request = query(for: reference)
        request[kSecValueData as String] = data
        request[kSecAttrAccessControl as String] = access
        request[kSecUseAuthenticationContext as String] = context
        let status = SecItemAdd(request as CFDictionary, nil)

        #if os(macOS)
        // An ad-hoc build lacks a provisioned access group. Its app-only login keychain item
        // remains behind the explicit device-owner check in unlock(_:).
        if status == errSecMissingEntitlement {
            reference.storage = .macLoginKeychain
            var localRequest = query(for: reference)
            localRequest[kSecValueData as String] = data
            let result = withoutKeychainUI(for: reference.storage) {
                SecItemAdd(localRequest as CFDictionary, nil)
            }
            guard result == errSecSuccess else { throw LoginError.storageUnavailable }
            return reference
        }
        #endif

        guard status == errSecSuccess else { throw LoginError.storageUnavailable }
        return reference
    }

    func remove(_ reference: Reference) throws {
        // The encrypted device record is part of the saved reference in preferences.
        if reference.storage == .secureEnclave { return }
        let context = LAContext()
        context.interactionNotAllowed = true
        var request = query(for: reference)
        if reference.storage == .protectedKeychain {
            request[kSecUseAuthenticationContext as String] = context
        }
        let status = withoutKeychainUI(for: reference.storage) {
            SecItemDelete(request as CFDictionary)
        }
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw LoginError.storageUnavailable
        }
    }

    #if os(macOS)
    private static let cipherSuite = HPKE.Ciphersuite.P256_SHA256_AES_GCM_256

    private static func deviceAccessControl() throws -> SecAccessControl {
        guard let access = SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [.privateKeyUsage, .userPresence], nil
        ) else { throw LoginError.verificationUnavailable }
        return access
    }

    private static func deviceLoginInfo(for reference: Reference) throws -> Data {
        guard let profile = reference.profile else { throw LoginError.credentialsUnavailable }
        return Data("ShareShelf.DeviceLogin.v1|\(preferenceKey(profile))|\(reference.id.uuidString)".utf8)
    }

    private static func sealDeviceLogin(_ data: Data, profile: String, context: LAContext) throws -> Reference {
        let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(
            accessControl: deviceAccessControl(), authenticationContext: context
        )
        var reference = Reference(storage: .secureEnclave, profile: profile)
        var sender = try HPKE.Sender(recipientKey: key.publicKey, ciphersuite: cipherSuite,
                                     info: deviceLoginInfo(for: reference))
        reference.sealedLogin = try Reference.SealedLogin(
            wrappedPrivateKey: key.dataRepresentation,
            encapsulatedKey: sender.encapsulatedKey,
            ciphertext: sender.seal(data)
        )
        return reference
    }

    private static func openDeviceLogin(_ reference: Reference, context: LAContext) throws -> Credentials {
        guard let sealed = reference.sealedLogin else { throw LoginError.credentialsUnavailable }
        let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(
            dataRepresentation: sealed.wrappedPrivateKey, authenticationContext: context
        )
        var recipient = try HPKE.Recipient(privateKey: key, ciphersuite: cipherSuite,
                                           info: deviceLoginInfo(for: reference),
                                           encapsulatedKey: sealed.encapsulatedKey)
        let plaintext = try recipient.open(sealed.ciphertext)
        return try JSONDecoder().decode(Credentials.self, from: plaintext)
    }
    #endif

    private func query(for reference: Reference) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "ShareShelf SMB Login",
            kSecAttrAccount as String: reference.id.uuidString,
            kSecUseDataProtectionKeychain as String: reference.storage == .protectedKeychain
        ]
    }

    private func withoutKeychainUI(for storage: Reference.Storage, _ action: () -> OSStatus) -> OSStatus {
        #if os(macOS)
        if storage == .macLoginKeychain {
            // The older login keychain doesn't use LAContext to control its access dialogs.
            var previous: DarwinBoolean = false
            guard SecKeychainGetUserInteractionAllowed(&previous) == errSecSuccess,
                  SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else {
                return errSecInteractionNotAllowed
            }
            defer { _ = SecKeychainSetUserInteractionAllowed(previous.boolValue) }
            return action()
        }
        #endif
        return action()
    }
}

enum BrowserError: LocalizedError {
    case invalidName, protectedLocation, invalidMove, conflict, changed, tooLarge, insufficientSpace
    case invalidText, invalidImage, invalidPDF, lockedPDF, disconnected, emptyResponse, configuration, noReachableEndpoint
    case operationInProgress, invalidCopy, unsupportedCopy, localAccess

    var errorDescription: String? {
        switch self {
        case .invalidName: String(localized: "请输入有效的名称。")
        case .protectedLocation: String(localized: "预置共享位置及其上级文件夹受到保护。")
        case .invalidMove: String(localized: "请选择同一共享中其他可用的目标文件夹。")
        case .conflict: String(localized: "目标位置已有同名项目。")
        case .changed: String(localized: "文件已发生变化。请刷新目录并重试。")
        case .tooLarge: String(localized: "文件超出预览大小上限。")
        case .insufficientSpace: String(localized: "设备空间不足，无法完成下载。")
        case .invalidText: String(localized: "无法识别文本编码。首版支持 UTF-8。")
        case .invalidImage: String(localized: "无法解码这张图片。")
        case .invalidPDF: String(localized: "无法打开此 PDF。")
        case .lockedPDF: String(localized: "此 PDF 需要密码。")
        case .disconnected: String(localized: "连接已断开，请重试连接。")
        case .emptyResponse: String(localized: "文件读取提前结束。请刷新目录并重试。")
        case .configuration: String(localized: "服务器配置无效，请在侧栏编辑服务器并检查地址和端口。")
        case .noReachableEndpoint: String(localized: "没有可连接的 SMB 地址。请检查当前网络、VPN 或局域网权限。")
        case .operationInProgress: String(localized: "另一项文件操作仍在进行，请稍后重试。")
        case .invalidCopy: String(localized: "请选择有效的目标文件夹。文件夹不能复制到自身或其子目录。")
        case .localAccess: String(localized: "请授权访问你的本机个人目录，并检查此项目的访问权限。")
        case .unsupportedCopy: String(localized: "此项目包含无法复制的文件类型或文件名。")
        }
    }

    static func description(_ error: Error, signingIn: Bool = false, local: Bool = false) -> String {
        if let known = error as? BrowserError { return known.localizedDescription }
        if local { return error.localizedDescription }
        guard let code = (error as? POSIXError)?.code else {
            return String(localized: "SMB 操作失败，请检查服务器是否可用后重试。")
        }
        switch code {
        case .EACCES, .EPERM:
            return signingIn ? String(localized: "登录或共享访问被拒绝。请检查账号、密码和共享权限。") : String(localized: "服务器拒绝访问。请检查此项目的权限。")
        case .ENOTEMPTY:
            return String(localized: "服务器报告文件夹仍有内容。请刷新目录后重试。")
        case .ENOENT, .ENODEV:
            return String(localized: "共享或文件已不存在，或服务器地址无法解析。请核对入口并刷新。")
        case .EEXIST:
            return BrowserError.conflict.localizedDescription
        case .ENOSPC:
            return BrowserError.insufficientSpace.localizedDescription
        case .EPROTONOSUPPORT:
            return String(localized: "服务器未协商 SMB 3。请检查服务器的 SMB 版本设置。")
        case .ENOTSUP where signingIn:
            return String(localized: "无法建立 SMB 3 加密连接。请检查服务器的协议和加密设置。")
        case .ETIMEDOUT:
            return String(localized: "连接超时。请检查网络、VPN 和服务器。")
        default:
            if isConnectionError(error) { return String(localized: "无法连接服务器。请检查网络、VPN 和系统局域网权限。") }
            return String(localized: "SMB 操作失败（\(code.rawValue)）。请刷新目录后重试。")
        }
    }

    static func isConnectionError(_ error: Error) -> Bool {
        if case BrowserError.disconnected = error { return true }
        guard let code = (error as? POSIXError)?.code else { return false }
        return [.ENETDOWN, .ENETUNREACH, .EHOSTDOWN, .EHOSTUNREACH, .ECONNRESET, .ECONNABORTED,
                .ECONNREFUSED, .ENOTCONN, .EPIPE, .ETIMEDOUT, .ENETRESET].contains(code)
    }

    static func isConflict(_ error: Error) -> Bool {
        if case BrowserError.conflict = error { return true }
        if let cocoa = error as? CocoaError, cocoa.code == .fileWriteFileExists { return true }
        return (error as? POSIXError)?.code == .EEXIST
    }
}

private enum SMBConnectionLog {
    static let logger = Logger(subsystem: "local.shareshelf.client", category: "SMBConnection")

    static func milliseconds(since start: ContinuousClock.Instant) -> Int64 {
        let elapsed = start.duration(to: .now).components
        return elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000
    }

    static func failure(_ error: Error) -> (kind: String, code: Int) {
        if let code = (error as? POSIXError)?.code {
            let kind: String
            switch code {
            case .EPROTONOSUPPORT: kind = "protocol"
            case .ENOTSUP: kind = "unsupported"
            case .ETIMEDOUT: kind = "timeout"
            case .EACCES, .EPERM: kind = "permission"
            default: kind = BrowserError.isConnectionError(error) ? "network" : "posix"
            }
            return (kind, Int(code.rawValue))
        }
        if error is CancellationError { return ("cancelled", 0) }
        if case BrowserError.configuration = error { return ("configuration", 0) }
        if case BrowserError.disconnected = error { return ("disconnected", 0) }
        return ("other", 0)
    }
}

enum SMBEndpointSelection {
    private static let probeQueue = DispatchQueue(label: "ShareShelf.endpoint-probes")

    static func firstAvailable<Value: Sendable>(
        from endpoints: [SMBEndpoint],
        probe: @escaping @Sendable (SMBEndpoint) async -> Bool,
        connect: @escaping @Sendable (SMBEndpoint) async throws -> Value
    ) async throws -> Value {
        guard !endpoints.isEmpty else { throw BrowserError.configuration }
        let probes = endpoints.enumerated().map { index, endpoint in
            Task {
                let started = ContinuousClock.now
                let reachable = await probe(endpoint)
                if !Task.isCancelled {
                    let elapsed = SMBConnectionLog.milliseconds(since: started)
                    SMBConnectionLog.logger.info("SMB endpoint checked index=\(index + 1, privacy: .public) reachable=\(reachable, privacy: .public) elapsed_ms=\(elapsed, privacy: .public)")
                }
                return reachable
            }
        }
        defer { probes.forEach { $0.cancel() } }
        var lastFailure: Error?
        for (endpoint, probe) in zip(endpoints, probes) {
            let reachable = await probe.value
            try Task.checkCancellation()
            guard reachable else { continue }
            do {
                return try await connect(endpoint)
            } catch {
                try Task.checkCancellation()
                lastFailure = error
            }
        }
        throw lastFailure ?? BrowserError.noReachableEndpoint
    }

    static func probeTCP(_ endpoint: SMBEndpoint, timeout: Duration) async -> Bool {
        guard !Task.isCancelled, let port = NWEndpoint.Port(rawValue: endpoint.port) else { return false }
        let connection = NWConnection(host: NWEndpoint.Host(endpoint.host), port: port, using: .tcp)
        let (events, result) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(1))
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready: result.yield(true)
            case .failed, .cancelled: result.yield(false)
            case .waiting(.posix(let code)) where code == .ECONNREFUSED || code == .EHOSTUNREACH || code == .ENETUNREACH:
                result.yield(false)
            default: break
            }
        }
        connection.start(queue: probeQueue)
        let deadline = Task {
            do {
                try await Task.sleep(for: timeout)
                result.yield(false)
            } catch {}
        }
        defer {
            deadline.cancel()
            result.finish()
            connection.stateUpdateHandler = nil
            connection.cancel()
        }
        var iterator = events.makeAsyncIterator()
        return await iterator.next() ?? false
    }
}

actor SMBService {
    private enum Channel: String { case directory, media }
    private static let copyStagePrefix = ".shareshelf-copy-"
    private struct Connection: Hashable {
        let share: String
        let channel: Channel
    }

    private let credentials: Credentials
    nonisolated let endpoint: SMBEndpoint
    private nonisolated let sessionID = UUID().uuidString
    private var connections: [Connection: Task<SMB2Manager, Error>] = [:]
    private var closed = false

    init(credentials: Credentials, endpoint: SMBEndpoint) {
        self.credentials = credentials
        self.endpoint = endpoint
    }

    static func openFirst(credentials: Credentials, endpoints: [SMBEndpoint], at location: Location) async throws -> (SMBService, [RemoteFile]) {
        try await openFirst(credentials: credentials, endpoints: endpoints) { service in
            try await service.list(location)
        }
    }

    static func discoverShares(credentials: Credentials, endpoints: [SMBEndpoint]) async throws -> (SMBService, [String]) {
        try await openFirst(credentials: credentials, endpoints: endpoints) { service in
            try await service.discoverShares()
        }
    }

    private func discoverShares() async throws -> [String] {
        let credential = URLCredential(user: credentials.username, password: credentials.password, persistence: .none)
        guard let manager = SMB2Manager(url: endpoint.url, credential: credential) else {
            throw BrowserError.configuration
        }
        manager.timeout = 8
        var seen = Set<String>()
        return try await manager.listShares(encrypted: true)
            .map(\.name)
            .filter { Location.validComponent($0) && seen.insert($0.lowercased()).inserted }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private static func openFirst<Value: Sendable>(
        credentials: Credentials, endpoints: [SMBEndpoint],
        operation: @escaping @Sendable (SMBService) async throws -> Value
    ) async throws -> (SMBService, Value) {
        try await SMBEndpointSelection.firstAvailable(
            from: endpoints,
            probe: { await SMBEndpointSelection.probeTCP($0, timeout: .milliseconds(900)) },
            connect: { try await openCandidate($0, credentials: credentials, operation: operation) }
        )
    }

    private static func openCandidate<Value: Sendable>(
        _ endpoint: SMBEndpoint, credentials: Credentials,
        operation: @escaping @Sendable (SMBService) async throws -> Value
    ) async throws -> (SMBService, Value) {
        let service = SMBService(credentials: credentials, endpoint: endpoint)
        let (events, result) = AsyncStream<Result<Value, Error>>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let connection = Task {
            do { result.yield(.success(try await operation(service))) }
            catch { result.yield(.failure(error)) }
        }
        let deadline = Task {
            do {
                try await Task.sleep(for: .milliseconds(2_400))
                result.yield(.failure(POSIXError(.ETIMEDOUT)))
            } catch {}
        }
        var keepConnection = false
        defer {
            deadline.cancel()
            result.finish()
            if !keepConnection {
                connection.cancel()
                Task { await service.close(gracefully: false) }
            }
        }
        var iterator = events.makeAsyncIterator()
        guard let outcome = await iterator.next() else { throw CancellationError() }
        try Task.checkCancellation()
        let files = try outcome.get()
        keepConnection = true
        return (service, files)
    }

    private func manager(for location: Location, channel: Channel) async throws -> SMB2Manager {
        guard !location.isLocal else { throw BrowserError.localAccess }
        guard !closed else { throw BrowserError.disconnected }
        try Task.checkCancellation()
        let key = Connection(share: location.share.name, channel: channel)
        if let existing = connections[key] {
            let client = try await existing.value
            guard !closed else { throw BrowserError.disconnected }
            return client
        }

        let credentials = self.credentials
        let url = endpoint.url
        let session = sessionID
        let channelName = channel.rawValue
        let connect = Task.detached {
            let logger = SMBConnectionLog.logger
            let attempt = UUID().uuidString
            let started = ContinuousClock.now
            logger.notice("SMB connection started session=\(session, privacy: .public) attempt=\(attempt, privacy: .public) channel=\(channelName, privacy: .public)")
            do {
                let credential = URLCredential(user: credentials.username, password: credentials.password, persistence: .none)
                try Task.checkCancellation()
                guard let manager = SMB2Manager(url: url, credential: credential) else {
                    throw BrowserError.configuration
                }
                manager.timeout = 8
                try await manager.connectShare(name: key.share, encrypted: true)
                let milliseconds = SMBConnectionLog.milliseconds(since: started)
                logger.notice("Encrypted SMB3 share ready session=\(session, privacy: .public) attempt=\(attempt, privacy: .public) channel=\(channelName, privacy: .public) elapsed_ms=\(milliseconds, privacy: .public)")
                return manager
            } catch {
                let failure = SMBConnectionLog.failure(error)
                let milliseconds = SMBConnectionLog.milliseconds(since: started)
                logger.error("SMB connection failed session=\(session, privacy: .public) attempt=\(attempt, privacy: .public) channel=\(channelName, privacy: .public) elapsed_ms=\(milliseconds, privacy: .public) kind=\(failure.kind, privacy: .public) code=\(failure.code, privacy: .public)")
                throw error
            }
        }
        connections[key] = connect
        do {
            let client = try await connect.value
            guard !closed else { throw BrowserError.disconnected }
            return client
        } catch {
            connections[key] = nil
            throw error
        }
    }

    nonisolated func logOffline(_ error: Error) {
        let failure = SMBConnectionLog.failure(error)
        SMBConnectionLog.logger.error("SMB session went offline session=\(self.sessionID, privacy: .public) kind=\(failure.kind, privacy: .public) code=\(failure.code, privacy: .public)")
    }

    func close(gracefully: Bool = true) async {
        closed = true
        let active = connections.values
        connections.removeAll()
        if !gracefully { active.forEach { $0.cancel() } }
        for connection in active {
            if let manager = try? await connection.value {
                try? await manager.disconnectShare(gracefully: gracefully)
            }
        }
    }

    func list(_ location: Location) async throws -> [RemoteFile] {
        let client = try await manager(for: location, channel: .directory)
        try Task.checkCancellation()
        let entries: [[URLResourceKey: any Sendable]]
        do {
            entries = try await client.contentsOfDirectory(atPath: location.path)
        } catch {
            if !Task.isCancelled {
                let failure = SMBConnectionLog.failure(error)
                SMBConnectionLog.logger.error("SMB directory request failed session=\(self.sessionID, privacy: .public) kind=\(failure.kind, privacy: .public) code=\(failure.code, privacy: .public)")
            }
            throw error
        }
        try Task.checkCancellation()
        let items: [RemoteFile] = entries.compactMap { entry in
            guard let name = entry[.nameKey] as? String, Location.validComponent(name),
                  !Self.isCopyStage(name),
                  let type = entry[.fileResourceTypeKey] as? URLFileResourceType,
                  type == .directory || type == .regular else { return nil }
            return RemoteFile(location: location.child(name), isDirectory: type == .directory,
                              size: (entry[.fileSizeKey] as? NSNumber)?.int64Value,
                              modified: entry[.contentModificationDateKey] as? Date)
        }
        return items.sorted(by: FileSort.name.compare)
    }

    func createFolder(_ name: String, in location: Location) async throws {
        guard Location.validComponent(name) else { throw BrowserError.invalidName }
        let client = try await manager(for: location, channel: .directory)
        try await client.createDirectory(atPath: location.child(name).path)
    }

    func move(_ item: RemoteFile, to target: Location) async throws {
        let source = item.location
        guard !Server.protects(source) else { throw BrowserError.protectedLocation }
        let destination = target.child(item.name)
        guard source.share.name == target.share.name, source.components != destination.components,
              target.share.location.contains(target), !source.contains(target) else {
            throw BrowserError.invalidMove
        }
        let client = try await manager(for: source, channel: .directory)
        try await client.moveItem(atPath: source.path, toPath: destination.path)
    }

    func rename(_ item: RemoteFile, to name: String) async throws {
        guard Location.validComponent(name) else { throw BrowserError.invalidName }
        let source = item.location
        guard !Server.protects(source), let parent = source.parent else { throw BrowserError.protectedLocation }
        guard item.name != name else { return }
        let client = try await manager(for: source, channel: .directory)
        try await client.moveItem(atPath: source.path, toPath: parent.child(name).path)
    }

    func copy(_ item: RemoteFile, to target: Location) async throws {
        let source = item.location
        guard target.share.location.contains(target), !source.containsIgnoringCase(target),
              let parent = source.parent else { throw BrowserError.invalidCopy }
        let inPlace = parent.containsIgnoringCase(target) && target.containsIgnoringCase(parent)
        let input = try await manager(for: source, channel: .media)
        let output = try await manager(for: target, channel: .media)
        try await stageCopy(of: item, into: target, output: output, inPlace: inPlace) { working in
            try await transfer(from: source, to: working, input: input, output: output)
        }
    }

    private func stageCopy(
        of item: RemoteFile, into target: Location, output: SMB2Manager, inPlace: Bool = false,
        write: (Location) async throws -> Void
    ) async throws {
        if !inPlace {
            do {
                _ = try await output.attributesOfItem(atPath: target.child(item.name).path)
                throw BrowserError.conflict
            } catch let error as POSIXError where error.code == .ENOENT { }
        }
        let staging = target.child(Self.copyStagePrefix + UUID().uuidString)
        try await output.createDirectory(atPath: staging.path)
        let working = staging.child("payload")
        do {
            try await write(working)
            try Task.checkCancellation()
            var number = 1
            while true {
                let name = inPlace ? item.duplicateName(number: number) : item.name
                do {
                    // SMB rename uses ReplaceIfExists = false.
                    try await output.moveItem(atPath: working.path, toPath: target.child(name).path)
                    break
                } catch where inPlace && BrowserError.isConflict(error) && number < 10_000 {
                    number += 1
                }
            }
        } catch {
            try? await output.removeDirectory(atPath: staging.path, recursive: true)
            throw error
        }
        try? await output.removeDirectory(atPath: staging.path, recursive: false)
    }

    private static func isCopyStage(_ name: String) -> Bool {
        name.hasPrefix(copyStagePrefix) && UUID(uuidString: String(name.dropFirst(copyStagePrefix.count))) != nil
    }

    private func transfer(
        from source: Location, to target: Location, input: SMB2Manager, output: SMB2Manager
    ) async throws {
        try Task.checkCancellation()
        let attributes = try await input.attributesOfItem(atPath: source.path)
        let type = attributes[.fileResourceTypeKey] as? URLFileResourceType
        if type == .directory {
            try await output.createDirectory(atPath: target.path)
            for child in try await copyChildren(of: source, input: input) {
                try await transfer(from: child, to: target.child(child.title), input: input, output: output)
            }
            return
        }
        guard type == .regular, let size = (attributes[.fileSizeKey] as? NSNumber)?.int64Value,
              size >= 0 else { throw BrowserError.unsupportedCopy }
        if input === output {
            do {
                try await input.copyItem(atPath: source.path, toPath: target.path, recursive: false, progress: nil)
                try await verifyCopy(from: source, to: target, size: size, attributes: attributes, input: input, output: output)
                return
            } catch {
                if error is BrowserError || BrowserError.isConnectionError(error) { throw error }
                do { try await output.removeFile(atPath: target.path) }
                catch let failure as POSIXError where failure.code == .ENOENT { }
            }
        }
        try await output.write(data: Data(), toPath: target.path, progress: nil)
        var offset: Int64 = 0
        while offset < size {
            try Task.checkCancellation()
            let end = offset + min(size - offset, 4 * 1_048_576)
            let data = try await input.contents(atPath: source.path, range: offset..<end)
            guard !data.isEmpty, Int64(data.count) <= end - offset else { throw BrowserError.changed }
            try await output.append(data: data, toPath: target.path, offset: offset, progress: nil)
            offset += Int64(data.count)
        }
        try await verifyCopy(from: source, to: target, size: size, attributes: attributes, input: input, output: output)
    }

    private func copyChildren(of source: Location, input: SMB2Manager) async throws -> [Location] {
        try await input.contentsOfDirectory(atPath: source.path).compactMap { entry in
            guard let name = entry[.nameKey] as? String, Location.validComponent(name) else {
                throw BrowserError.unsupportedCopy
            }
            if Self.isCopyStage(name) { return nil }
            let type = entry[.fileResourceTypeKey] as? URLFileResourceType
            guard type == .regular || type == .directory else { throw BrowserError.unsupportedCopy }
            return source.child(name)
        }
    }

    #if os(macOS)
    func uploadCopy(_ item: RemoteFile, from source: URL, into target: Location) async throws {
        guard target.share.location.contains(target) else { throw BrowserError.invalidCopy }
        guard Location.validComponent(item.name) else { throw BrowserError.unsupportedCopy }
        let output = try await manager(for: target, channel: .media)
        try await stageCopy(of: item, into: target, output: output) { working in
            try await uploadTree(from: source, to: working, output: output)
        }
    }

    func downloadCopy(_ item: RemoteFile, into folder: URL) async throws {
        let input = try await manager(for: item.location, channel: .media)
        let destination = folder.appending(path: item.name)
        let files = FileManager.default
        if files.fileExists(atPath: destination.path) { throw BrowserError.conflict }
        let staging = folder.appending(path: Self.copyStagePrefix + UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: staging) }
        let working = staging.appending(path: "payload")
        try await downloadTree(from: item.location, to: working, input: input)
        try Task.checkCancellation()
        try files.moveItem(at: working, to: destination)
    }

    private static let uploadKeys: Set<URLResourceKey> = [
        .isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey
    ]

    private func uploadTree(from source: URL, to target: Location, output: SMB2Manager) async throws {
        try Task.checkCancellation()
        let before = try source.resourceValues(forKeys: Self.uploadKeys)
        guard before.isSymbolicLink != true else { throw BrowserError.unsupportedCopy }
        if before.isDirectory == true {
            try await output.createDirectory(atPath: target.path)
            let directory = try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
            for child in directory {
                let name = child.lastPathComponent
                if Self.isCopyStage(name) { continue }
                guard Location.validComponent(name) else { throw BrowserError.unsupportedCopy }
                try await uploadTree(from: child, to: target.child(name), output: output)
            }
        } else {
            guard before.isRegularFile == true, let size = before.fileSize else { throw BrowserError.unsupportedCopy }
            try await output.uploadItem(at: source, toPath: target.path, progress: nil)
            let result = try await output.attributesOfItem(atPath: target.path)
            let after = try URL(filePath: source.path).resourceValues(forKeys: Self.uploadKeys)
            guard (result[.fileSizeKey] as? NSNumber)?.int64Value == Int64(size),
                  after.fileSize == size, after.contentModificationDate == before.contentModificationDate,
                  after.isSymbolicLink != true else { throw BrowserError.changed }
        }
    }

    private func downloadTree(from source: Location, to target: URL, input: SMB2Manager) async throws {
        try Task.checkCancellation()
        let before = try await input.attributesOfItem(atPath: source.path)
        let type = before[.fileResourceTypeKey] as? URLFileResourceType
        if type == .directory {
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            for child in try await copyChildren(of: source, input: input) {
                try await downloadTree(from: child, to: target.appending(path: child.title), input: input)
            }
        } else {
            guard type == .regular, let size = (before[.fileSizeKey] as? NSNumber)?.int64Value else {
                throw BrowserError.unsupportedCopy
            }
            try await input.downloadItem(atPath: source.path, to: target, progress: nil)
            let after = try await input.attributesOfItem(atPath: source.path)
            let written = try target.resourceValues(forKeys: [.fileSizeKey]).fileSize.map(Int64.init)
            guard written == size, (after[.fileSizeKey] as? NSNumber)?.int64Value == size,
                  after[.contentModificationDateKey] as? Date == before[.contentModificationDateKey] as? Date
            else { throw BrowserError.changed }
        }
    }
    #endif

    private func verifyCopy(
        from source: Location, to target: Location, size: Int64, attributes: [URLResourceKey: Any],
        input: SMB2Manager, output: SMB2Manager
    ) async throws {
        let after = try await input.attributesOfItem(atPath: source.path)
        let result = try await output.attributesOfItem(atPath: target.path)
        guard (result[.fileSizeKey] as? NSNumber)?.int64Value == size,
              (after[.fileSizeKey] as? NSNumber)?.int64Value == size,
              after[.contentModificationDateKey] as? Date == attributes[.contentModificationDateKey] as? Date
        else { throw BrowserError.changed }
    }

    func delete(_ item: RemoteFile) async throws {
        guard !Server.protects(item.location) else { throw BrowserError.protectedLocation }
        let client = try await manager(for: item.location, channel: .directory)
        if item.isDirectory {
            try await client.removeDirectory(atPath: item.location.path, recursive: true)
        } else {
            try await client.removeFile(atPath: item.location.path)
        }
    }

    func read(_ item: RemoteFile, range: Range<Int64>) async throws -> Data {
        let client = try await manager(for: item.location, channel: .media)
        try Task.checkCancellation()
        let bytes = try await client.contents(atPath: item.location.path, range: range, progress: nil)
        try Task.checkCancellation()
        return bytes
    }

    func fileVersion(_ item: RemoteFile) async throws -> RemoteFile {
        let client = try await manager(for: item.location, channel: .media)
        let entry = try await client.attributesOfItem(atPath: item.location.path)
        return RemoteFile(location: item.location, isDirectory: false,
                          size: (entry[.fileSizeKey] as? NSNumber)?.int64Value,
                          modified: entry[.contentModificationDateKey] as? Date)
    }
}
