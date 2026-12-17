import Foundation
import SideSign
import UIKit

// MARK: - Signing Flow

extension PaxSigningService {
    /// 查找或創建 App ID
    public func findOrCreateAppID(bundleIdentifier: String, name: String, for team: SideSign.Team) async throws -> SideSign.AppID {
        let existing = try await fetchAppIDs(for: team)
        if let found = existing.first(where: { SigningBundleIdentifiers.matches($0.bundleIdentifier, bundleIdentifier) }) {
            return found
        }

        // Apple 要求名字只能含字母數字和空格，把 bundle ID 的點換成空格
        let sanitizedName = name.replacingOccurrences(of: ".", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
        return try await createAppID(name: sanitizedName, bundleIdentifier: bundleIdentifier, for: team)
    }
    
    /// 只開啟 App Groups 單一開關（不重送整包 features，避免 4100）
    public func enableAppGroups(for appID: SideSign.AppID, team: SideSign.Team) async throws -> SideSign.AppID {
        var modified = appID.copy()
        modified.features = [SideSign.Feature.appGroups: "true"]
        return try await updateAppID(modified, for: team)
    }

    /// 獲取 App Groups 列表
    public func fetchAppGroups(for team: SideSign.Team) async throws -> [SideSign.AppGroup] {
        let (_, session) = try await sessionWithFreshAnisette()
        if isRustSession {
            let result = try await rustDevOp("list_app_groups", params: ["team_id": team.identifier], session: session)
            return (result["groups"] as? [[String: Any]] ?? []).map(rustMapAppGroup)
        }
        let portal = try await EiliSideSignClientConfigurationStore.shared.makePortal()
        return try await portal.fetchAppGroups(for: team, session: session)
    }

    /// 創建 App Group
    public func addAppGroup(name: String, groupIdentifier: String, for team: SideSign.Team) async throws -> SideSign.AppGroup {
        let (_, session) = try await sessionWithFreshAnisette()
        if isRustSession {
            let result = try await rustDevOp("add_app_group", params: [
                "team_id": team.identifier,
                "name": name,
                "identifier": groupIdentifier,
            ], session: session)
            guard let dict = result["group"] as? [String: Any] else {
                throw SigningError.signingFailed("Rust Portal 未回傳 App Group")
            }
            return rustMapAppGroup(dict)
        }
        let portal = try await EiliSideSignClientConfigurationStore.shared.makePortal()
        return try await portal.addAppGroup(name: name, groupIdentifier: groupIdentifier, team: team, session: session)
    }
    
    /// 查找或創建 App Group
    public func findOrCreateAppGroup(identifier: String, name: String, for team: SideSign.Team) async throws -> SideSign.AppGroup {
        let existing = try await fetchAppGroups(for: team)
        if let found = existing.first(where: { $0.identifier == identifier }) {
            return found
        }

        return try await addAppGroup(name: name, groupIdentifier: identifier, for: team)
    }
    
    /// 指派 App Groups 到 App ID
    public func assignAppGroups(_ groups: [SideSign.AppGroup], to appID: SideSign.AppID, for team: SideSign.Team) async throws -> SideSign.AppID {
        let (_, session) = try await sessionWithFreshAnisette()
        if isRustSession {
            for group in groups {
                _ = try await rustDevOp("assign_app_group", params: [
                    "team_id": team.identifier,
                    "app_id_id": appID.identifier,
                    "application_group": group.groupID,
                    "group_identifier": group.identifier,
                    "group_name": group.name,
                ], session: session)
            }
            return appID
        }
        let portal = try await EiliSideSignClientConfigurationStore.shared.makePortal()
        return try await portal.assignAppGroups(groups, to: appID, team: team, session: session)
    }
    
    /// 比照 SideStore 的 updateAppGroups：下載 profile 前，先把目標宣告的 App Groups
    /// 對齊到 App ID（調整 ID、啟用功能、建立並指派群組），否則下載回來的 profile
    /// 缺 application-groups，簽出的 App 進不了 App Group 共享容器
    /// （例：LC+SS 合體版裡的 SideStore 會直接拒絕啟動）。
    public func syncAppGroups(for appID: SideSign.AppID, declaredGroups: [String], team: SideSign.Team) async throws -> SideSign.AppID {
        let valid = declaredGroups.filter { !$0.contains("$(") }
        guard !valid.isEmpty else { return appID }
        
        // SideStore 規則：群組 ID 補上 .<teamID> 後綴（已帶後綴的不重複加）
        let adjusted = Array(Set(valid.map { group -> String in
            group.hasSuffix("." + team.identifier) ? group : group + "." + team.identifier
        })).sorted()
        
        // 啟用 App Groups 功能（與既有 features 合併，不覆蓋）
        var updatedAppID = appID
        if appID.features[SideSign.Feature.appGroups] != "true" {
            var modified = appID.copy()
            var features = modified.features
            features[SideSign.Feature.appGroups] = "true"
            modified.features = features
            updatedAppID = try await updateAppID(modified, for: team)
        }
        
        // 找／建群組並指派
        var groups: [SideSign.AppGroup] = []
        let existing = try await fetchAppGroups(for: team)
        for groupIdentifier in adjusted {
            if let found = existing.first(where: { $0.identifier == groupIdentifier }) {
                groups.append(found)
            } else {
                let name = "EiliStore " + groupIdentifier.replacingOccurrences(of: ".", with: " ")
                groups.append(try await addAppGroup(name: name, groupIdentifier: groupIdentifier, for: team))
            }
        }
        
        let assigned = try await assignAppGroups(groups, to: updatedAppID, for: team)
        AppLogger.shared.log("App Groups 已同步 \(appID.bundleIdentifier): \(adjusted.joined(separator: ", "))")
        return assigned
    }
    
    /// 獲取 provisioning profile（查找或創建，然後下載）
    public func provisioningProfile(for appID: SideSign.AppID, team: SideSign.Team) async throws -> SideSign.ProvisioningProfile {
        // Rust 路線沒有手動 profile 清單 API，簽名改走與 SigningFlowView
        // 相同的 team profile 下載（本來就是現行簽名法）。
        if isRustSession {
            return try await refreshProvisioningProfile(for: appID, team: team)
        }
        let (_, session) = try await sessionWithFreshAnisette()
        let portal = try await EiliSideSignClientConfigurationStore.shared.makePortal()
        
        // 查找現有
        let existing = try await portal.listProvisioningProfiles(for: team, session: session)
        AppLogger.shared.log("現有 profile 數量: \(existing.count)，目標: \(appID.bundleIdentifier)")
        for p in existing {
            AppLogger.shared.log("  - \(p.name ?? "?") [\(p.bundleIdentifier ?? "?")]")
        }
        let matches = existing.filter { $0.bundleIdentifier == appID.bundleIdentifier }
        if let found = matches.first {
            // 如果有多個重複的，刪掉多餘的只留一個
            if matches.count > 1 {
                for dup in matches.dropFirst() {
                    if let dupID = dup.identifier {
                        try? await portal.deleteProvisioningProfile(profileID: dupID, team: team, session: session)
                    }
                }
            }
            guard let profileID = found.identifier else { throw SigningError.profileFailed("Profile 缺少 ID") }
            return try await portal.downloadProvisioningProfile(profileID: profileID, team: team, session: session)
        }
        // 創建前清掉所有重複：同 bundleID、同名、或名字包含 bundleID 的都刪（避免 Apple 報 duplicate 35）
        let profileName = "EiliStore \(appID.bundleIdentifier)"
        for p in existing where p.bundleIdentifier == appID.bundleIdentifier || p.name == profileName {
            if let pid = p.identifier {
                AppLogger.shared.log("刪除重複 profile: \(p.name ?? "") (\(pid))")
                do {
                    try await portal.deleteProvisioningProfile(profileID: pid, team: team, session: session)
                    AppLogger.shared.log("已刪除: \(pid)")
                } catch {
                    AppLogger.shared.log("刪除失敗 \(pid): \(error.localizedDescription)")
                }
            } else {
                AppLogger.shared.log("profile 無 ID，跳過: \(p.name ?? "")")
            }
        }
        // 重新拉取列表確認（清不乾淨也不硬擋，交給下方 create 的 duplicate 恢復處理）
        let existing2 = try await portal.listProvisioningProfiles(for: team, session: session)
        let stillDup = existing2.filter { $0.name == profileName }
        if !stillDup.isEmpty {
            AppLogger.shared.log("警告: 清理後仍有 \(stillDup.count) 份同名 profile，繼續嘗試創建（失敗會走 duplicate 恢復）")
        }

        // 需要證書 ID 來創建 profile
        let certs = try await portal.fetchCertificates(for: team, session: session)
        guard let cert = certs.first, let certID = cert.identifier else {
            throw SigningError.certificateFailed("沒有可用證書")
        }

        var deviceIDs = try await portal.fetchDevices(for: team, session: session).compactMap { $0.deviceID }
        if deviceIDs.isEmpty {
            // 沒有設備，拋出明確錯誤（需要用戶提供 UDID 註冊）
            throw SigningError.profileFailed("團隊沒有註冊的設備，請先在下方輸入設備 UDID 註冊")
        }

        func isDuplicateError(_ error: Error) -> Bool {
            let text = error.localizedDescription + " " + String(describing: error)
            return text.contains("Multiple profiles") || text.contains("(35)") || text.localizedCaseInsensitiveContains("duplicate")
        }
        func createProfile(name: String) async throws -> SideSign.ProvisioningProfile {
            try await portal.createProvisioningProfile(
                name: name,
                appID: appID,
                certificateIDs: [certID],
                deviceIDs: deviceIDs,
                team: team,
                session: session
            )
        }
        let newProfile: SideSign.ProvisioningProfile
        do {
            newProfile = try await createProfile(name: profileName)
        } catch {
            guard isDuplicateError(error) else { throw error }
            AppLogger.shared.log("創建撞 duplicate(35)，重新拉清單強力清理後重試: \(profileName)")
            let latest = try await portal.listProvisioningProfiles(for: team, session: session)
            for p in latest where p.name == profileName || p.name.hasPrefix(profileName) || p.bundleIdentifier == appID.bundleIdentifier {
                if let pid = p.identifier {
                    try? await portal.deleteProvisioningProfile(profileID: pid, team: team, session: session)
                }
            }
            do {
                newProfile = try await createProfile(name: profileName)
            } catch {
                guard isDuplicateError(error) else { throw error }
                // 清單看不到的殘留同名 profile：換上帶時間戳的唯一名，保證能建出來
                let stamp = DateFormatter()
                stamp.dateFormat = "MMddHHmmss"
                let fallbackName = "\(profileName) \(stamp.string(from: Date()))"
                AppLogger.shared.log("同名仍撞，改用唯一名稱創建: \(fallbackName)")
                newProfile = try await createProfile(name: fallbackName)
            }
        }
        guard let newProfileID = newProfile.identifier else { throw SigningError.profileFailed("新 Profile 缺少 ID") }
        return try await portal.downloadProvisioningProfile(profileID: newProfileID, team: team, session: session)
    }

    /// 刷新已安裝 App 時，使用 Apple 的 team profile API 取得新 profile。
    /// 這和一般簽 IPA 時重用／建立 portal 手動 profile 的流程分開；不會刪除 Apple 端資料。
    public func refreshProvisioningProfile(for appID: SideSign.AppID, team: SideSign.Team) async throws -> SideSign.ProvisioningProfile {
        let (_, session) = try await sessionWithFreshAnisette()
        if isRustSession {
            let result = try await rustDevOp("download_team_profile", params: [
                "team_id": team.identifier,
                "app_id_id": appID.identifier,
                "identifier": appID.bundleIdentifier,
                "name": appID.name,
            ], session: session)
            guard let b64 = result["profile_b64"] as? String, let data = Data(base64Encoded: b64) else {
                throw SigningError.profileFailed("Rust Portal 未回傳 team profile")
            }
            return try SideSign.ProvisioningProfile(data: data)
        }
        let portal = try await EiliSideSignClientConfigurationStore.shared.makePortal()
        return try await portal.downloadProvisioningProfile(
            for: appID,
            isTeamProfile: true,
            team: team,
            session: session
        )
    }

    /// 簽名流程使用（SideStore 方法）：與刷新相同，直接下載 Apple 的 team profile。
    /// 不建立手動命名的 profile，因此不會撞 duplicate(35)，也不受手動 profile 清單盲區影響。
    public func signingProvisioningProfile(for appID: SideSign.AppID, team: SideSign.Team) async throws -> SideSign.ProvisioningProfile {
        try await refreshProvisioningProfile(for: appID, team: team)
    }
    
    /// 註冊設備
    public func registerDevice(udid: String, name: String, for team: SideSign.Team) async throws -> SideSign.Device {
        try DeveloperPortalValidation.validateDeviceIdentifier(udid)
        let (_, session) = try await sessionWithFreshAnisette()
        if isRustSession {
            let result = try await rustDevOp("add_device", params: [
                "team_id": team.identifier,
                "name": name,
                "device_number": udid,
            ], session: session)
            guard let dict = result["device"] as? [String: Any] else {
                throw SigningError.signingFailed("Rust Portal 未回傳設備")
            }
            return rustMapDevice(dict)
        }
        let portal = try await EiliSideSignClientConfigurationStore.shared.makePortal()
        return try await portal.registerDevice(name: name, identifier: udid, type: .iPhone, team: team, session: session)
    }
    
    /// 獲取已註冊設備
    public func fetchDevices(for team: SideSign.Team) async throws -> [SideSign.Device] {
        let (_, session) = try await sessionWithFreshAnisette()
        if isRustSession {
            let result = try await rustDevOp("list_devices", params: ["team_id": team.identifier], session: session)
            return (result["devices"] as? [[String: Any]] ?? []).map(rustMapDevice)
        }
        let portal = try await EiliSideSignClientConfigurationStore.shared.makePortal()
        return try await portal.fetchDevices(for: team, session: session)
    }
}


extension PaxSigningService {
    /// 登入後自動註冊本機 UDID 到第一個團隊（學 SideStore，不再手填）。
    /// UDID 讀自已選配對檔內容（UDID／HardwareUDID），或舊式配對檔檔名。
    /// 已註冊就跳過；失敗只入誌、不擋登入與簽名，簽名時 profile 流程會再明示。
    @discardableResult
    public func autoRegisterCurrentDevice() async -> Bool {
        guard PaxAuthService.shared.hasSavedSession else { return false }
        guard let udid = Self.currentDeviceUDID() else {
            AppLogger.shared.log("自動註冊裝置：配對檔讀不到 UDID，跳過")
            return false
        }
        do {
            guard let team = try await fetchTeams().first else {
                AppLogger.shared.log("自動註冊裝置：沒有可用 Team，跳過")
                return false
            }
            let devices = try await fetchDevices(for: team)
            if devices.contains(where: { $0.identifier.caseInsensitiveCompare(udid) == .orderedSame }) {
                AppLogger.shared.log("自動註冊裝置：本機已在團隊註冊清單，跳過")
                return true
            }
            let name = UIDevice.current.name.isEmpty ? "iPhone" : UIDevice.current.name
            let device = try await registerDevice(udid: udid, name: name, for: team)
            AppLogger.shared.log("自動註冊裝置完成：\(device.name)")
            return true
        } catch {
            AppLogger.shared.log("自動註冊裝置失敗：\(error.localizedDescription)")
            return false
        }
    }

    private static func currentDeviceUDID() -> String? {
        guard let url = PairingFileStore.shared.selectedPairingFileURL() else { return nil }
        if let data = try? Data(contentsOf: url),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
           let dict = plist as? [String: Any] {
            for key in ["UDID", "HardwareUDID"] {
                if let value = dict[key] as? String,
                   (try? DeveloperPortalValidation.validateDeviceIdentifier(value)) != nil {
                    return value
                }
            }
        }
        return try? DeveloperPortalValidation.deviceIdentifier(fromPairingFileName: url.lastPathComponent)
    }
}
