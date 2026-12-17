import Foundation
import CryptoKit
import SideSign

/// Remote remains the default. Local mode never silently sends data to a remote provider.
enum EiliAnisetteMode: String, CaseIterable, Identifiable {
    case remote, onDevice, macOS, windows
    var id: String { rawValue }
    static let preferenceKey = "eilistore.anisette.mode"
    static let sessionKey = "eilistore.auth.anisette.mode"
    static var savedSessionMode: Self {
        Self(rawValue: UserDefaults.standard.string(forKey: sessionKey) ?? "") ?? .remote
    }
    static var selected: Self {
        Self(rawValue: UserDefaults.standard.string(forKey: preferenceKey) ?? "") ?? .remote
    }
    static var localBuildAvailable: Bool {
        #if EILI_ON_DEVICE_ANISETTE
        return true
        #else
        return false
        #endif
    }

    /// Human-readable ADI backend behind this mode, shown wherever the
    /// user picks or reviews anisette so the active backend is never a guess.
    var adiBackendName: String {
        switch self {
        case .remote: return "遠端伺服器 ADI"
        case .onDevice: return "Android ADI（本機）"
        case .macOS: return "macOS ADI（本機）"
        case .windows: return "Windows ADI（本機）"
        }
    }
    var adiBackendDetail: String {
        switch self {
        case .remote: return "由所選 Anisette 伺服器產生"
        case .onDevice: return "裝置內以 Unicorn 模擬 Android ADI 產生"
        case .macOS: return "裝置內以 TCI Unicorn 模擬 x86_64 macOS ADI 產生（實驗，ADI 從來源獲取）"
        case .windows: return "裝置內以 TCI Unicorn 模擬 x86_64 Windows CoreADI 產生（實驗，ADI 從來源獲取）"
        }
    }

    /// Client-info preset matching this backend, byte-identical to
    /// what the backend itself presents (Android: AnisetteKit
    /// defaultClientInfo; macOS/Windows: the vendored Rust crates'
    /// CLIENT_INFO). A preset that disagrees with the ADI identity
    /// is the -80045 mismatch, so these move with the backend.
    var adiClientInfo: String? {
        switch self {
        case .remote: return nil
        case .onDevice:
            return "<MacBookPro18,3> <macOS;26.6;25F84> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
        case .macOS:
            return "<MacBookPro16,2> <Mac OS X;26.7.1;25G241> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
        case .windows:
            return "<PC> <Windows;6.2(0,0);9200> <com.apple.AuthKit/1 (com.apple.iTunes/12.12.4.1)>"
        }
    }
    var adiUserAgent: String? {
        switch self {
        case .remote: return nil
        case .onDevice: return "AuthKit/1 (Macintosh; OS X 26.6) (com.apple.akd/1.0)"
        case .macOS: return "akd/1.0 CFNetwork/3860.100.1 Darwin/25.0.0"
        case .windows: return "akd/1.0 CFNetwork/808.1.4"
        }
    }
}

/// One option of the ADI backend picker sheet. Local backends only:
/// remote is not an option here, it is what the On-Device Anisette
/// switch being off means.
struct EiliADIBackendOption: Identifiable {
    let id: String
    let name: String
    let detail: String
    /// Mode this option selects; nil when the backend is not implemented.
    let mode: EiliAnisetteMode?
    var isAvailable: Bool { mode != nil }

    static var all: [EiliADIBackendOption] {
        [
            .init(id: "android", name: EiliAnisetteMode.onDevice.adiBackendName,
                  detail: EiliAnisetteMode.localBuildAvailable
                      ? EiliAnisetteMode.onDevice.adiBackendDetail
                      : "此版本未包含本機引擎，不能選",
                  mode: EiliAnisetteMode.localBuildAvailable ? .onDevice : nil),
            .init(id: "macos", name: EiliAnisetteMode.macOS.adiBackendName,
                  detail: EiliAnisetteMode.localBuildAvailable
                      ? EiliAnisetteMode.macOS.adiBackendDetail
                      : "此版本未包含本機引擎，不能選",
                  mode: EiliAnisetteMode.localBuildAvailable ? .macOS : nil),
            .init(id: "windows", name: EiliAnisetteMode.windows.adiBackendName,
                  detail: EiliAnisetteMode.localBuildAvailable
                      ? EiliAnisetteMode.windows.adiBackendDetail
                      : "此版本未包含本機引擎，不能選",
                  mode: EiliAnisetteMode.localBuildAvailable ? .windows : nil),
        ]
    }
}


/// The one ADI source for all three backends: a preset URL the
/// user can override, empty means preset. The preset adi.json
/// lives in our own GitHub repo and only points at Apple's
/// binaries / library catalogs; there is no second source page.
struct EiliADISourceConfiguration: Sendable {
    static let sourceURLKey = "eilistore.anisette.adi.sourceURL"
    static let defaultSourceURLString =
        "https://raw.githubusercontent.com/yongshuai1013/EiliStore/main/adi.json"
    static var selectedSourceURLString: String {
        let saved = UserDefaults.standard.string(forKey: sourceURLKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return saved.isEmpty ? defaultSourceURLString : saved
    }
}

struct EiliODASourceConfiguration: Sendable {
    static let catalogURLKey = "paxstore.anisette.catalogURL"
    static let sourceURLKey = "eilistore.anisette.oda.sourceURL"
    static let fallbackURLKey = "eilistore.anisette.oda.fallbackURL"
    static let automaticAcquisitionKey = "eilistore.anisette.oda.automaticAcquisition"
    static let defaultCatalogURLString = "https://servers.sidestore.io/servers.json"
    static let defaultFallbackURLString = "https://zzz.haus/oda.json"
    let sourceURL: URL
    let fallbackURL: URL?
    let automaticAcquisition: Bool

    enum ValidationError: LocalizedError { case insecureSource, insecureFallback
        var errorDescription: String? { switch self { case .insecureSource: return "ODA 來源必須是沒有帳號密碼的 HTTPS 網址。"; case .insecureFallback: return "ODA 備援來源必須是沒有帳號密碼的 HTTPS 網址。" } }
    }
    static var selected: Self {
        let defaults = UserDefaults.standard
        let catalog = defaults.string(forKey: catalogURLKey) ?? defaultCatalogURLString
        let source = defaults.string(forKey: sourceURLKey) ?? catalog
        let fallback = defaults.string(forKey: fallbackURLKey) ?? defaultFallbackURLString
        return Self(sourceURL: URL(string: source) ?? URL(string: "invalid:")!, fallbackURL: URL(string: fallback) ?? URL(string: "invalid:")!, automaticAcquisition: defaults.bool(forKey: automaticAcquisitionKey))
    }
    func validated() throws -> Self {
        guard Self.secure(sourceURL) else { throw ValidationError.insecureSource }
        if let fallbackURL, !Self.secure(fallbackURL) { throw ValidationError.insecureFallback }
        return self
    }
    private static func secure(_ url: URL) -> Bool { url.scheme?.lowercased() == "https" && !(url.host ?? "").isEmpty && url.user == nil && url.password == nil }
}

/// User-supplied synthesized Android device profile for on-device
/// provisioning (ro.product.model and friends), edited on the device
/// profile page. Nil when the user has not set any field, which keeps
/// AnisetteKit's built-in default profile.
struct EiliDeviceProfileConfiguration {
    static let keyPrefix = "eilistore.anisette.deviceProfile."
    static var override: SideSign.AnisetteDeviceProfileOverride? {
        let defaults = UserDefaults.standard
        var result = SideSign.AnisetteDeviceProfileOverride()
        var any = false
        func take(_ key: String, _ assign: (String) -> Void) {
            if let value = defaults.string(forKey: keyPrefix + key), !value.isEmpty {
                assign(value)
                any = true
            }
        }
        take("sdkVersion") { result.sdkVersion = $0 }
        take("release") { result.release = $0 }
        take("model") { result.model = $0 }
        take("brand") { result.brand = $0 }
        take("name") { result.name = $0 }
        take("device") { result.device = $0 }
        take("manufacturer") { result.manufacturer = $0 }
        take("fingerprint") { result.fingerprint = $0 }
        return any ? result : nil
    }
}

struct EiliAnisetteStorageStatus: Sendable {
    let cache: EiliAnisetteLibraryStatus
    let provisioningPresent: Bool
    let automaticAcquisition: Bool
}

enum EiliAnisetteLibraryStatus: Equatable, Sendable {
    case engineUnavailable, missing, invalid, present
    case incompatible(String)
}
enum EiliAnisetteError: LocalizedError {
    case localBuildRequired, missingLibraries, invalidLibraries, invalidHeaders, storageFailed, logoutRequired
    case incompatibleLibraries(String)
    case libraryRecoveryRequired(String)
    var errorDescription: String? {
        switch self {
        case .localBuildRequired: return "此版本未包含本機 Anisette，請使用本機相容性建置，或切回遠端模式。"
        case .missingLibraries: return "ADI 函式庫尚未完整匯入；請選取同一版本的完整舊版兩庫或新版五庫（ARM64）。"
        case .invalidLibraries: return "請完整選取舊版兩庫或新版五庫的指定 ARM64 ELF 檔案，勿混用或改名；原有資料未變更。"
        case .incompatibleLibraries(let reason): return reason
        case .libraryRecoveryRequired(let backup): return "匯入及自動回復均失敗；原函式庫仍保留於 \(backup) 備份資料夾，未刪除。請保留備份，不要將此次匯入視為成功。"
        case .invalidHeaders: return "本機 Anisette 回傳不完整，未進行 Apple 登入。"
        case .storageFailed: return "無法安全保存本機 Anisette 資料，請重試。"
        case .logoutRequired: return "請先登出本機 Anisette 帳號，再匯入或重設本機資料。"
        }
    }
}

/// The failover API reports the answering server through an @Sendable
/// onSuccess closure; this box carries the URL back into the actor.
private final class RemoteResponderBox: @unchecked Sendable { var url: URL? }

/// The ADI JSON file shape (see importADIJSON).
struct EiliADIJSONManifest: Decodable {
    struct Entry: Decodable {
        let url: String?
        let sha256: String?
        let data: String?
        let method: String?
        let sizeBytes: Int?
        let installerURL: String?
        let installerSHA256: String?
        let extract: String?
        let catalogURL: String?
        let fallbackURL: String?
        enum CodingKeys: String, CodingKey {
            case url, sha256, data, method, extract
            case sizeBytes = "size_bytes"
            case installerURL = "installer_url"
            case installerSHA256 = "installer_sha256"
            case catalogURL = "catalog_url"
            case fallbackURL = "fallback_url"
        }
    }
    let version: Int?
    let backends: [String: Entry]
}

actor EiliAnisetteService {
    static let shared = EiliAnisetteService()
    
    /// The server that actually answered the most recent remote fetch
    /// (named in the login log, so nobody has to guess from fingerprints).
    private(set) var lastRemoteResponderURL: URL?
    private static let localIdentifierKey = "eilistore.anisette.local.identifier"
    private static let localBlobKey = "eilistore.anisette.local.adiblob"
    private static let localRoutingInfoKey = "eilistore.anisette.local.routinginfo"
    private let stagedDownloader: (@Sendable (URL) async throws -> [URL])?
    init(staging: (@Sendable (URL) async throws -> [URL])? = nil) { self.stagedDownloader = staging }
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private let localDiagnostics = EiliLoginDiagnostics.Relay()

    // Actor methods re-enter at await: explicitly serialize provisioning, imports and resets.
    private func acquire() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    private func release() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }

    private var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("EiliStore/OnDeviceAnisette", isDirectory: true)
    }
    private var libraries: URL { root.appendingPathComponent("Libraries", isDirectory: true) }

    /// Both layouts require bounded ELF metadata. Legacy symbol/dependency findings
    /// are diagnostic only; passing preflight is not proof of ABI or login support.
    /// Neither path initializes a VM/provider, creates an identity, or contacts Apple.
    func localStorageStatus() -> EiliAnisetteStorageStatus {
        let provisioning = root.appendingPathComponent("Provisioning", isDirectory: true).appendingPathComponent("adi.pb")
        return EiliAnisetteStorageStatus(cache: localLibraryStatus(),
            provisioningPresent: KeychainHelper.load(forKey: Self.localBlobKey) != nil || FileManager.default.fileExists(atPath: provisioning.path),
            automaticAcquisition: EiliODASourceConfiguration.selected.automaticAcquisition)
    }

    func localLibraryStatus() -> EiliAnisetteLibraryStatus {
        #if EILI_ON_DEVICE_ANISETTE
        let fm = FileManager.default
        guard let profile = ADILibraryProfile.detected(in: libraries) else { return .invalid }
        let files = profile.filenames.map { libraries.appendingPathComponent($0, isDirectory: false) }
        guard files.allSatisfy({ fm.fileExists(atPath: $0.path) }) else { return .missing }
        for url in files {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true,
                  let size = values.fileSize, size > 64, size <= 64 * 1024 * 1024 else {
                return .invalid
            }
            guard let handle = try? FileHandle(forReadingFrom: url) else { return .invalid }
            defer { try? handle.close() }
            guard let header = try? handle.read(upToCount: 64),
                  Self.validLibrary(header) else { return .invalid }
        }
        guard let report = try? ADILibraryCompatibility.read(directory: libraries, profile: profile) else { return .invalid }
        if !report.runtimeAdapterAvailable || report.hasStaticBlockers { return .incompatible(report.summary) }
        return .present
        #else
        return .engineUnavailable
        #endif
    }

    func fetch(remoteIdentifier: UUID, remoteBlob: Data?, servers: [URL],
               mode: EiliAnisetteMode = .selected,
               configuration: EiliAnisetteClientConfiguration = .empty,
               diagnosticAttempt: UUID? = nil) async throws -> SideSign.AnisetteData {
        EiliLoginDiagnostics.record(.anisetteWaiting, for: diagnosticAttempt)
        await acquire()
        localDiagnostics.bind(diagnosticAttempt)
        defer { localDiagnostics.bind(nil); release() }
        try Task.checkCancellation()
        let configuration = try configuration.validated()
        switch mode {
        case .remote:
            let urls = servers.isEmpty ? [URL(string: "https://ani.sidestore.zip")!] : servers
            EiliLoginDiagnostics.record(.remoteRequestStarted, for: diagnosticAttempt)
            lastRemoteResponderURL = nil
            let responderBox = RemoteResponderBox()
            func attempt(_ blob: Data?) async throws -> (SideSign.AnisetteData, Data?) {
                try await SideSign.AnisetteDataManager.shared.fetchAnisetteDataWithFailover(
                    servers: urls, identifier: remoteIdentifier, existingAdiBlob: blob,
                    headers: .init(rawHeaders: configuration.requestHeaderOverrides),
                    onSuccess: { responderBox.url = $0 })
            }
            let data: SideSign.AnisetteData
            let blob: Data?
            do {
                (data, blob) = try await attempt(remoteBlob)
            } catch {
                // The stored blob is shared across servers, but a blob is
                // provisioned per (server, identifier): after a server
                // switch it belongs to the previous server and this one
                // rejects it with -45061 ("not provisioned for this
                // server"). Drop the poisoned blob and retry once with
                // none, which runs the provisioning flow and mints a
                // blob bound to this server.
                guard let stale = remoteBlob, !stale.isEmpty, Self.isNotProvisioned(error) else { throw error }
                KeychainHelper.delete(forKey: "paxstore.anisette.adiblob")
                responderBox.url = nil
                (data, blob) = try await attempt(nil)
            }
            lastRemoteResponderURL = responderBox.url
            EiliLoginDiagnostics.record(.remoteRequestReturned, for: diagnosticAttempt)
            try Task.checkCancellation()
            if let blob { KeychainHelper.save(blob, forKey: "paxstore.anisette.adiblob") }
            // SideSign may reuse a provider cache; reapply metadata so a saved
            // override is honored even when a cached Anisette result is returned.
            return configuration.applying(to: data)
        case .onDevice:
            return try await fetchLocal(configuration: configuration, diagnosticAttempt: diagnosticAttempt)
        case .macOS, .windows:
            return try await fetchX86(mode: mode, configuration: configuration, diagnosticAttempt: diagnosticAttempt)
        }
    }

    /// Whether an anisette failure is the server rejecting our stored ADI
    /// blob as provisioned elsewhere (-45061). The provider surfaces the
    /// server's message as an opaque payload, so match on the error text.
    private static func isNotProvisioned(_ error: Error) -> Bool {
        let text = String(describing: error)
        return text.contains("-45061") || text.contains("not provisioned for this server")
    }

    /// On-device path: SideSign's AnisetteDataManager in remoteODA mode — the
    /// exact call ODATest verified on device (SideSign fork 7ce202e4 ->
    /// AnisetteKit fork 2b4a643f -> self-built armv8-a Unicorn 2.1.4-xcf-a10).
    /// The manager downloads the runtime libraries itself, provisions ADI and
    /// returns fresh headers, so the retired vendored AnisetteClient path and
    /// its on-disk library gate are gone. Identity, ADI blob and routing info
    /// stay in the same Keychain entries as before, and configuration overrides
    /// are applied exactly like the remote path.
    private func fetchLocal(configuration: EiliAnisetteClientConfiguration, diagnosticAttempt: UUID?) async throws -> SideSign.AnisetteData {
        #if EILI_ON_DEVICE_ANISETTE
        EiliLoginDiagnostics.record(.localPreflightStarted, for: diagnosticAttempt)
        let identifier: UUID
        if let stored = KeychainHelper.loadString(forKey: Self.localIdentifierKey), let uuid = UUID(uuidString: stored) {
            identifier = uuid
        } else {
            identifier = UUID()
            guard KeychainHelper.saveString(identifier.uuidString, forKey: Self.localIdentifierKey) else {
                throw EiliAnisetteError.storageFailed
            }
        }
        var requestHeaders = configuration.requestHeaderOverrides
        let explicitRoutingOverride = requestHeaders.keys.contains { $0.caseInsensitiveCompare("X-Apple-I-MD-RINFO") == .orderedSame }
        if !explicitRoutingOverride, let routingInfo = KeychainHelper.loadString(forKey: Self.localRoutingInfoKey) {
            requestHeaders["X-Apple-I-MD-RINFO"] = routingInfo
        }
        EiliLoginDiagnostics.record(.localPreflightPassed, for: diagnosticAttempt)
        EiliLoginDiagnostics.record(.localRequestStarted, for: diagnosticAttempt)
        let odaConfig = try EiliODASourceConfiguration.selected.validated()
        SideSign.AnisetteDataManager.shared.deviceProfileOverride = EiliDeviceProfileConfiguration.override
        let (data, blob) = try await SideSign.AnisetteDataManager.shared.fetchAnisetteData(
            mode: .remoteODA(sourceURL: odaConfig.sourceURL, fallbackURL: odaConfig.fallbackURL ?? odaConfig.sourceURL),
            identifier: identifier,
            existingAdiBlob: KeychainHelper.load(forKey: Self.localBlobKey).flatMap { $0.isEmpty ? nil : $0 },
            headers: .init(rawHeaders: requestHeaders))
        EiliLoginDiagnostics.record(.localRequestReturned, for: diagnosticAttempt)
        // Save a provisioned identity before honouring cancellation, never log its payload.
        if let blob, !KeychainHelper.save(blob, forKey: Self.localBlobKey) {
            throw EiliAnisetteError.storageFailed
        }
        if (blob != nil || !explicitRoutingOverride), !data.routingInfo.isEmpty,
           !KeychainHelper.saveString(data.routingInfo, forKey: Self.localRoutingInfoKey) {
            throw EiliAnisetteError.storageFailed
        }
        try Task.checkCancellation()
        return configuration.applying(to: data)
        #else
        throw EiliAnisetteError.localBuildRequired
        #endif
    }

    /// macOS / Windows backend: x86_64 ADI guest on TCI Unicorn via the
    /// Rust bridge (vendored anisette-server-rs crates). The ADI binary is
    /// user-imported and SHA-256-pinned in Rust; missing binary is an
    /// honest error, never a silent remote fallback.
    private func fetchX86(mode: EiliAnisetteMode, configuration: EiliAnisetteClientConfiguration,
                          diagnosticAttempt: UUID?) async throws -> SideSign.AnisetteData {
        #if EILI_ON_DEVICE_ANISETTE
        EiliLoginDiagnostics.record(.localPreflightStarted, for: diagnosticAttempt)
        let dir = root.appendingPathComponent("X86/\(mode.rawValue)", isDirectory: true)
        let binary = dir.appendingPathComponent("adi-binary")
        guard FileManager.default.fileExists(atPath: binary.path) else {
            throw EiliAnisetteError.incompatibleLibraries(
                "\(mode.adiBackendName) 尚未獲取 ADI；請到設定 > 用戶自定義 > ADI 來源重新下載後再登入。")
        }
        let idKey = "eilistore.anisette.x86.\(mode.rawValue).identifier"
        let identifier: UUID
        if let stored = KeychainHelper.loadString(forKey: idKey), let uuid = UUID(uuidString: stored) {
            identifier = uuid
        } else {
            identifier = UUID()
            guard KeychainHelper.saveString(identifier.uuidString, forKey: idKey) else {
                throw EiliAnisetteError.storageFailed
            }
        }
        let request: [String: String] = [
            "backend": mode == .macOS ? "macos" : "windows",
            "binaryPath": binary.path,
            "statePath": dir.appendingPathComponent("state.bin").path,
            "identifier": identifier.uuidString,
        ]
        let requestJSON = String(data: try JSONSerialization.data(withJSONObject: request), encoding: .utf8)!
        EiliLoginDiagnostics.record(.localRequestStarted, for: diagnosticAttempt)
        let responseJSON: String = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                guard let raw = eili_adi_x86_headers(requestJSON) else {
                    continuation.resume(throwing: EiliAnisetteError.invalidHeaders)
                    return
                }
                defer { eili_adi_x86_free(raw) }
                continuation.resume(returning: String(cString: raw))
            }
        }
        EiliLoginDiagnostics.record(.localRequestReturned, for: diagnosticAttempt)
        guard let object = try JSONSerialization.jsonObject(with: Data(responseJSON.utf8)) as? [String: Any] else {
            throw EiliAnisetteError.invalidHeaders
        }
        if let error = object["error"] as? String {
            throw EiliAnisetteError.incompatibleLibraries("\(mode.adiBackendName) 失敗：\(error)")
        }
        func field(_ key: String) throws -> String {
            guard let value = object[key] as? String, !value.isEmpty else {
                throw EiliAnisetteError.invalidHeaders
            }
            return value
        }
        let data = SideSign.AnisetteData(
            machineID: try field("machineID"), oneTimePassword: try field("oneTimePassword"),
            localUserID: try field("localUserID"), routingInfo: try field("routingInfo"),
            deviceID: try field("deviceID"), serialNumber: try field("serialNumber"),
            clientInfo: try field("clientInfo"), userAgent: try field("userAgent"),
            clientTime: try field("clientTime"),
            locale: Locale.current.identifier, timeZone: TimeZone.current.identifier)
        try Task.checkCancellation()
        return configuration.applying(to: data)
        #else
        throw EiliAnisetteError.localBuildRequired
        #endif
    }

    /// SideStore-shaped ADI acquisition: one JSON file describes where
    /// all three backends' ADI comes from, instead of picking raw
    /// binaries one by one or keeping a second library source. Shape:
    ///   {"version": 1, "backends": {
    ///      "android": {"catalog_url": "https://…", "fallback_url": "https://…"},
    ///      "macos":   {"url": "https://…", "sha256": "…"},
    ///      "windows": {"data": "<base64>"}}}
    /// The android entry installs the runtime libraries through the
    /// same SideSign remote-ODA path the login uses; `url` entries
    /// are downloaded over HTTPS only (POST when the entry says so)
    /// and verified against `sha256`/`size_bytes`; `installer_url`
    /// entries extract from Apple's installer; `data` entries carry
    /// the binary inline. Apple ADI binaries are not bundled: the
    /// default JSON is fetched from our GitHub repo
    /// (fetchADIJSONFromSource).
    /// Returns the
    /// backends actually installed; a JSON with neither backend, a bad
    /// URL, a size outside bounds or a hash mismatch installs nothing
    /// for that backend and throws, never a silent partial success
    /// reported as done.
    /// Default ADI source: adi.json in our own GitHub repo, fetched
    /// like SideStore fetches its server list JSON. The JSON only
    /// points at Apple's binaries / catalogs (Android ODA catalog,
    /// macOS sharebin POST, Windows iTunes installer); nothing
    /// Apple-owned is bundled or mirrored.
    func fetchADIJSONFromSource() async throws -> [EiliAnisetteMode] {
        guard let url = Self.httpsURL(EiliADISourceConfiguration.selectedSourceURLString) else {
            throw EiliAnisetteError.incompatibleLibraries("ADI 來源必須是沒有帳號密碼的 HTTPS 網址。")
        }
        let (data, response) = try await URLSession.shared.data(from: url)
        guard (response as? HTTPURLResponse).map({ (200...299).contains($0.statusCode) }) ?? false else {
            throw EiliAnisetteError.incompatibleLibraries("從來源獲取 adi.json 失敗（HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)）。")
        }
        return try await importADIJSON(data: data)
    }

    func importADIJSON(from url: URL) async throws -> [EiliAnisetteMode] {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try await importADIJSON(data: Data(contentsOf: url))
    }

    func importADIJSON(data: Data) async throws -> [EiliAnisetteMode] {
        await acquire()
        defer { release() }
        let manifest: EiliADIJSONManifest
        do {
            manifest = try JSONDecoder().decode(EiliADIJSONManifest.self, from: data)
        } catch {
            throw EiliAnisetteError.incompatibleLibraries(
                "ADI JSON 格式不正確：需要 {\"backends\":{\"android\":{\"catalog_url\":\"https://…\"},\"macos\":{\"url\":\"https://…\",\"sha256\":\"…\"},\"windows\":{…}}}，android 給 catalog_url，x86 後端給 url、installer_url 或 base64 data。")
        }
        var installed: [EiliAnisetteMode] = []
        if let android = manifest.backends["android"] {
            guard let catalog = (android.catalogURL ?? android.url).flatMap(Self.httpsURL) else {
                throw EiliAnisetteError.incompatibleLibraries("Android ADI 需要 https catalog_url，未匯入。")
            }
            let fallback = android.fallbackURL.flatMap(Self.httpsURL)
            if android.fallbackURL != nil, fallback == nil {
                throw EiliAnisetteError.incompatibleLibraries("Android ADI 的 fallback_url 必須是 https，未匯入。")
            }
            #if EILI_ON_DEVICE_ANISETTE
            try await SideSign.AnisetteDataManager.shared.setupFromRemote(
                serverSourceURL: catalog, fallbackODAURL: fallback, force: true)
            // Keep the login-time acquisition on the same single
            // source the user just downloaded from.
            let defaults = UserDefaults.standard
            defaults.set(catalog.absoluteString, forKey: EiliODASourceConfiguration.sourceURLKey)
            if let fallback {
                defaults.set(fallback.absoluteString, forKey: EiliODASourceConfiguration.fallbackURLKey)
            } else {
                defaults.removeObject(forKey: EiliODASourceConfiguration.fallbackURLKey)
            }
            installed.append(.onDevice)
            #else
            throw EiliAnisetteError.localBuildRequired
            #endif
        }
        for mode in [EiliAnisetteMode.macOS, .windows] {
            // adi.json keys are lowercase ("macos"); the mode rawValue
            // is "macOS". Looking up by rawValue alone never found mac.
            let key = mode == .macOS ? "macos" : "windows"
            guard let entry = manifest.backends[key] ?? manifest.backends[mode.rawValue] else { continue }
            let dir = root.appendingPathComponent("X86/\(mode.rawValue)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let destination = dir.appendingPathComponent("adi-binary")
            if let installer = entry.installerURL {
                try await installFromInstaller(entry: entry, address: installer, mode: mode, destination: destination)
                installed.append(mode)
                continue
            }
            let binary: Data
            if let inline = entry.data, !inline.isEmpty {
                guard let decoded = Data(base64Encoded: inline) else {
                    throw EiliAnisetteError.incompatibleLibraries("\(mode.adiBackendName) 的 data 不是有效 base64，未匯入。")
                }
                binary = decoded
            } else if let address = entry.url, let remote = Self.httpsURL(address) {
                var request = URLRequest(url: remote)
                if entry.method?.uppercased() == "POST" {
                    // sharebin serves the macOS CoreADI only to an
                    // empty-body POST (upstream manifest download_method).
                    request.httpMethod = "POST"
                    request.httpBody = Data()
                }
                let (downloaded, response) = try await URLSession.shared.data(for: request)
                guard (response as? HTTPURLResponse).map({ (200...299).contains($0.statusCode) }) ?? false else {
                    throw EiliAnisetteError.incompatibleLibraries("\(mode.adiBackendName) 下載失敗（HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)），未匯入。")
                }
                binary = downloaded
            } else {
                throw EiliAnisetteError.incompatibleLibraries("\(mode.adiBackendName) 需要 https url、installer_url 或 base64 data，未匯入。")
            }
            try Self.verify(binary: binary, entry: entry, mode: mode)
            try binary.write(to: destination, options: .atomic)
            installed.append(mode)
        }
        guard !installed.isEmpty else {
            throw EiliAnisetteError.incompatibleLibraries("ADI JSON 裡沒有 android／macos／windows 後端，未匯入任何東西。")
        }
        return installed
    }

    private static func httpsURL(_ address: String) -> URL? {
        guard let url = URL(string: address), url.scheme?.lowercased() == "https",
              !(url.host ?? "").isEmpty, url.user == nil, url.password == nil else { return nil }
        return url
    }

    private static func verify(binary: Data, entry: EiliADIJSONManifest.Entry, mode: EiliAnisetteMode) throws {
        guard binary.count > 64 * 1024, binary.count <= 32 * 1024 * 1024 else {
            throw EiliAnisetteError.incompatibleLibraries("\(mode.adiBackendName) 大小不合理（\(binary.count) bytes），未匯入。")
        }
        if let size = entry.sizeBytes, binary.count != size {
            throw EiliAnisetteError.incompatibleLibraries("\(mode.adiBackendName) 大小對不上（\(binary.count) != \(size)），未匯入。")
        }
        if let expected = entry.sha256?.lowercased(), !expected.isEmpty {
            let actual = SHA256.hash(data: binary).map { String(format: "%02x", $0) }.joined()
            guard actual == expected else {
                throw EiliAnisetteError.incompatibleLibraries("\(mode.adiBackendName) SHA-256 對不上，未匯入。")
            }
        }
    }

    /// Windows: download Apple's iTunes installer (hash-pinned in
    /// adi.json), then the Rust bridge extracts CoreADI.dll from the
    /// embedded LZX cabinet -> iTunes64.msi -> MSI cabinets, matching
    /// the pinned size+SHA-256. The 202MB installer never lands in
    /// memory whole: download to file, hash by streaming.
    private func installFromInstaller(entry: EiliADIJSONManifest.Entry, address: String,
                                      mode: EiliAnisetteMode, destination: URL) async throws {
        guard let remote = Self.httpsURL(address),
              let installerSHA = entry.installerSHA256?.lowercased(), !installerSHA.isEmpty,
              let binarySHA = entry.sha256?.lowercased(), !binarySHA.isEmpty,
              let binarySize = entry.sizeBytes else {
            throw EiliAnisetteError.incompatibleLibraries("\(mode.adiBackendName) installer 條目缺 https installer_url／installer_sha256／sha256／size_bytes，未匯入。")
        }
        let (downloaded, response) = try await URLSession.shared.download(from: remote)
        guard (response as? HTTPURLResponse).map({ (200...299).contains($0.statusCode) }) ?? false else {
            throw EiliAnisetteError.incompatibleLibraries("\(mode.adiBackendName) 安裝包下載失敗（HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)），未匯入。")
        }
        let installer = FileManager.default.temporaryDirectory
            .appendingPathComponent("eili-itunes-\(UUID().uuidString).exe")
        try FileManager.default.moveItem(at: downloaded, to: installer)
        defer { try? FileManager.default.removeItem(at: installer) }
        guard try Self.sha256(ofFile: installer) == installerSHA else {
            throw EiliAnisetteError.incompatibleLibraries("\(mode.adiBackendName) 安裝包 SHA-256 對不上，未匯入。")
        }
        #if EILI_ON_DEVICE_ANISETTE
        let request: [String: Any] = [
            "installerPath": installer.path,
            "outputPath": destination.path,
            "sha256": binarySHA,
            "sizeBytes": binarySize,
        ]
        let requestJSON = String(data: try JSONSerialization.data(withJSONObject: request), encoding: .utf8)!
        let responseJSON: String = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                guard let raw = eili_adi_extract_windows(requestJSON) else {
                    continuation.resume(throwing: EiliAnisetteError.incompatibleLibraries("\(mode.adiBackendName) 抽取橋無回應，未匯入。"))
                    return
                }
                defer { eili_adi_x86_free(raw) }
                continuation.resume(returning: String(cString: raw))
            }
        }
        let object = try? JSONSerialization.jsonObject(with: Data(responseJSON.utf8)) as? [String: Any]
        if let error = object?["error"] as? String {
            throw EiliAnisetteError.incompatibleLibraries("\(mode.adiBackendName) 從安裝包抽取失敗：\(error)，未匯入。")
        }
        guard object?["ok"] as? Bool == true,
              try Self.sha256(ofFile: destination) == binarySHA else {
            throw EiliAnisetteError.incompatibleLibraries("\(mode.adiBackendName) 抽取結果驗證失敗，未匯入。")
        }
        #else
        throw EiliAnisetteError.localBuildRequired
        #endif
    }

    private static func sha256(ofFile url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func x86BinaryPresent(mode: EiliAnisetteMode) -> Bool {
        FileManager.default.fileExists(
            atPath: root.appendingPathComponent("X86/\(mode.rawValue)/adi-binary").path)
    }

    static func convertHeaders(_ headers: [String: String]) throws -> SideSign.AnisetteData {
        let names = ["X-Apple-I-MD-M", "X-Apple-I-MD", "X-Apple-I-MD-LU", "X-Apple-I-MD-RINFO",
                     "X-Mme-Device-Id", "X-Apple-I-SRL-NO", "X-Mme-Client-Info", "User-Agent",
                     "X-Apple-I-Client-Time", "X-Apple-Locale", "X-Apple-I-TimeZone"]
        let values = names.map { name in headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value ?? "" }
        // SideStore preserves present-but-empty generated machineID/OTP values.
        // Required header presence remains strict, and all other metadata must be nonempty.
        guard headers.keys.contains(where: { $0.caseInsensitiveCompare(names[0]) == .orderedSame }),
              headers.keys.contains(where: { $0.caseInsensitiveCompare(names[1]) == .orderedSame }),
              values.dropFirst(2).allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw EiliAnisetteError.invalidHeaders
        }
        return SideSign.AnisetteData(machineID: values[0], oneTimePassword: values[1], localUserID: values[2],
            routingInfo: values[3], deviceID: values[4], serialNumber: values[5], clientInfo: values[6],
            userAgent: values[7], clientTime: values[8], locale: values[9], timeZone: values[10])
    }

    /// Validate ELF64 little-endian AArch64 shared objects before replacing anything.
    static func validLibrary(_ data: Data) -> Bool {
        let bytes = [UInt8](data.prefix(64))
        return bytes.count == 64 && Array(bytes[0..<4]) == [0x7f, 0x45, 0x4c, 0x46]
            && bytes[4] == 2 && bytes[5] == 1 && bytes[6] == 1
            && bytes[16] == 3 && bytes[17] == 0 && bytes[18] == 183 && bytes[19] == 0
    }

    @discardableResult
    func importLibraries(_ urls: [URL]) async throws -> EiliAnisetteLibraryStatus {
        await acquire()
        defer { release() }
        return try installLibraries(urls)
    }

    /// Manual acquisition or explicit persistent opt-in for a missing local cache;
    /// never read-only/remote. The gate covers network, validation and replacement so a session cannot
    /// begin provisioning while its libraries are being replaced.
    private func selectedDownloaderStage() -> @Sendable (URL) async throws -> [URL] {
        if let stagedDownloader { return stagedDownloader }
        return { directory in
            let config = try EiliODASourceConfiguration.selected.validated()
            return try await ADIRuntimeLibraryDownloader(metadataURL: config.sourceURL, fallbackURL: config.fallbackURL).stageLibraries(in: directory)
        }
    }

    @discardableResult
    func downloadLibraries() async throws -> EiliAnisetteLibraryStatus {
        try await downloadLibraries(using: selectedDownloaderStage())
    }

    /// Re-downloads the on-device runtime libraries from the configured ODA
    /// source, replacing the SideSign manager's cached set. Changing the
    /// source URL alone never replaces an already-cached set; this is the
    /// explicit refresh the library source page offers.
    func refreshRemoteODALibraries() async throws {
        #if EILI_ON_DEVICE_ANISETTE
        await acquire()
        defer { release() }
        try Task.checkCancellation()
        let config = try EiliODASourceConfiguration.selected.validated()
        try await SideSign.AnisetteDataManager.shared.setupFromRemote(
            serverSourceURL: config.sourceURL, fallbackODAURL: config.fallbackURL, force: true)
        #else
        throw EiliAnisetteError.localBuildRequired
        #endif
    }

    @discardableResult
    func ensureLibraries(force: Bool = false) async throws -> EiliAnisetteLibraryStatus {
        await acquire()
        defer { release() }
        try Task.checkCancellation()
        let status = localLibraryStatus()
        if !force {
            if status == .present { return status }
            if status != .missing { throw EiliAnisetteError.invalidLibraries }
        }
        return try await performDownload(using: selectedDownloaderStage())
    }

    @discardableResult
    func downloadLibraries(using stage: @Sendable (URL) async throws -> [URL]) async throws -> EiliAnisetteLibraryStatus {
        await acquire()
        defer { release() }
        return try await performDownload(using: stage)
    }

    private func performDownload(using stage: @Sendable (URL) async throws -> [URL]) async throws -> EiliAnisetteLibraryStatus {
        try Task.checkCancellation()
        guard EiliAnisetteMode.localBuildAvailable else { throw EiliAnisetteError.localBuildRequired }
        guard !hasActiveLocalSession else { throw EiliAnisetteError.logoutRequired }
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let download = root.appendingPathComponent(".download-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: download, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: download) }
        let urls = try await stage(download)
        try Task.checkCancellation()
        return try installLibraries(urls)
    }

    private func installLibraries(_ urls: [URL]) throws -> EiliAnisetteLibraryStatus {
        try Task.checkCancellation()
        guard EiliAnisetteMode.localBuildAvailable else { throw EiliAnisetteError.localBuildRequired }
        guard !hasActiveLocalSession else { throw EiliAnisetteError.logoutRequired }
        guard let profile = ADILibraryProfile.selected(urls.map(\.lastPathComponent)) else {
            throw EiliAnisetteError.invalidLibraries
        }
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let staging = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let backup = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        for url in urls {
            #if os(iOS)
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            #endif
            let data: Data
            do { data = try ADILibraryCompatibility.readLibrary(url) }
            catch { throw EiliAnisetteError.invalidLibraries }
            guard Self.validLibrary(data) else { throw EiliAnisetteError.invalidLibraries }
            if profile == .legacy, let metadata = try? ADIELFMetadata.parse(data), metadata.soname == "libstoreapi.so" {
                throw EiliAnisetteError.incompatibleLibraries("新版 libstoreapi.so 不可改名冒充 libstoreservicescore.so；舊檔案未變更。")
            }
            try data.write(to: staging.appendingPathComponent(url.lastPathComponent), options: .atomic)
        }
        let report: ADILibraryCompatibility
        do { report = try ADILibraryCompatibility.read(directory: staging, profile: profile) }
        catch { throw EiliAnisetteError.invalidLibraries }
        let status: EiliAnisetteLibraryStatus = report.runtimeAdapterAvailable && !report.hasStaticBlockers
            ? .present : .incompatible(report.summary)
        // Keep manual diagnostic imports when there is no usable set, but never
        // replace an existing preflight-passing set with an incompatible one.
        if case .incompatible = status, localLibraryStatus() == .present {
            throw EiliAnisetteError.incompatibleLibraries(report.summary + " 原有通過檢查的函式庫已保留，未替換。")
        }
        try Task.checkCancellation()
        let hadLibraries = fm.fileExists(atPath: libraries.path)
        if hadLibraries { try fm.moveItem(at: libraries, to: backup) }
        do { try fm.moveItem(at: staging, to: libraries) }
        catch {
            if hadLibraries {
                do { try fm.moveItem(at: backup, to: libraries) }
                catch { throw EiliAnisetteError.libraryRecoveryRequired(backup.lastPathComponent) }
            }
            throw error
        }
        if hadLibraries { try? fm.removeItem(at: backup) }
        return status
    }

    func resetLocal() async throws {
        await acquire()
        defer { release() }
        try Task.checkCancellation()
        guard !hasActiveLocalSession else { throw EiliAnisetteError.logoutRequired }
        let provisioning = root.appendingPathComponent("Provisioning", isDirectory: true)
        if FileManager.default.fileExists(atPath: provisioning.path) {
            try FileManager.default.removeItem(at: provisioning)
        }
        KeychainHelper.delete(forKey: Self.localIdentifierKey)
        KeychainHelper.delete(forKey: Self.localBlobKey)
        KeychainHelper.delete(forKey: Self.localRoutingInfoKey)
    }

    private var hasActiveLocalSession: Bool {
        EiliAnisetteMode.savedSessionMode == .onDevice
            && KeychainHelper.load(forKey: "paxstore.auth.session") != nil
    }
}

