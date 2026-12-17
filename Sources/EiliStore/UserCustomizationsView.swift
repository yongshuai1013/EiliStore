import SwiftUI
import UniformTypeIdentifiers

/// Settings > User Customizations, laid out after SideStore's page: an
/// ANISETTE section (on-device toggle, client configuration, adi.pb reset)
/// and a SIDESIGN section. Mode changes apply at the next login; the existing
/// session keeps its mode.
struct UserCustomizationsView: View {
    @AppStorage(EiliAnisetteMode.preferenceKey) private var anisetteModeRawValue = EiliAnisetteMode.remote.rawValue
    @AppStorage(EiliLoginMethod.preferenceKey) private var loginMethodRawValue = EiliLoginMethod.sideSign.rawValue
    @State private var showingResetConfirmation = false
    @State private var isResetting = false
    @State private var resultMessage: String?
    @State private var importingADIJSON = false
    @State private var isFetchingADIJSON = false

    private var onDeviceBinding: Binding<Bool> {
        Binding(
            // Any local backend counts as on; turning the switch off is
            // the one and only way back to the remote servers, so remote
            // is not listed as a backend option.
            get: { selectedMode != .remote },
            set: { isOn in
                if isOn {
                    if selectedMode == .remote {
                        anisetteModeRawValue = EiliAnisetteMode.onDevice.rawValue
                    }
                } else {
                    anisetteModeRawValue = EiliAnisetteMode.remote.rawValue
                }
            }
        )
    }

    private var selectedMode: EiliAnisetteMode {
        EiliAnisetteMode(rawValue: anisetteModeRawValue) ?? .remote
    }

    private var resultPresented: Binding<Bool> {
        Binding(get: { resultMessage != nil }, set: { if !$0 { resultMessage = nil } })
    }

    var body: some View {
        Form {
            Section(header: Text("ANISETTE"),
                    footer: Text("關閉上方開關即使用遠端伺服器（保留現有伺服器與自動輪換）；開啟後點「目前 ADI 後端」選擇本機後端。本機模式只在裝置產生 Anisette，初次啟用仍須連線 Apple；失敗不會自動改用遠端。模式變更於下次登入生效，現有登入維持原模式。")) {
                Toggle(isOn: onDeviceBinding) {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("On-Device Anisette")
                            Text("Run ADI emulation directly on device instead of remote servers")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    } icon: {
                        Image(systemName: "cpu")
                    }
                }
                .disabled(!EiliAnisetteMode.localBuildAvailable || isResetting)
                .accessibilityIdentifier("anisette-ondevice-toggle")

                if !EiliAnisetteMode.localBuildAvailable {
                    Text("此版本未包含本機 Anisette 引擎，只能使用遠端模式。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                // ALink-shaped dropdown: tap the current backend and a
                // menu drops from the row (title + options with icons),
                // instead of a bottom popup sheet.
                Menu {
                    Section("ADI 後端") {
                        ForEach(EiliADIBackendOption.all) { option in
                            Button {
                                if let mode = option.mode {
                                    anisetteModeRawValue = mode.rawValue
                                }
                            } label: {
                                if option.mode == selectedMode {
                                    Label(option.name, systemImage: "checkmark")
                                } else {
                                    Label(option.name, systemImage: "cpu")
                                }
                            }
                            .disabled(!option.isAvailable)
                            .accessibilityIdentifier("anisette-backend-\(option.id)")
                        }
                    }
                    Button {
                        fetchADIJSONFromGitHub()
                    } label: {
                        Label("從 GitHub 獲取 ADI（macOS／Windows）", systemImage: "arrow.down.circle")
                    }
                    .disabled(isFetchingADIJSON)
                    .accessibilityIdentifier("anisette-fetch-adi-json-github")
                    Button {
                        importingADIJSON = true
                    } label: {
                        Label("匯入 ADI JSON（macOS／Windows）", systemImage: "arrow.down.doc")
                    }
                    .accessibilityIdentifier("anisette-import-adi-json")
                } label: {
                    HStack {
                        Label("目前 ADI 後端", systemImage: "cpu")
                            .foregroundColor(.primary)
                        Spacer()
                        Text(selectedMode.adiBackendName)
                            .foregroundColor(.secondary)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .disabled(isResetting)
                .accessibilityIdentifier("anisette-current-backend")

                NavigationLink(destination: AnisetteClientConfigurationView()) {
                    Label("Anisette Client Configuration", systemImage: "slider.horizontal.3")
                }
                .accessibilityIdentifier("customizations-anisette-client-config")

                NavigationLink(destination: ODALibraryView()) {
                    Label("On-Device Library Source", systemImage: "arrow.down.doc")
                }
                .accessibilityIdentifier("customizations-oda-library")

                Button(role: .destructive) {
                    showingResetConfirmation = true
                } label: {
                    HStack {
                        if isResetting {
                            ProgressView()
                        } else {
                            Image(systemName: "trash")
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Reset adi.pb")
                            Text("清除本機 provisioning 資料；函式庫與遠端資料保留。")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }
                .disabled(isResetting)
                .accessibilityIdentifier("anisette-local-reset")
            }

            if loginMethodRawValue != EiliLoginMethod.rust.rawValue {
                Section(header: Text("SIDESIGN")) {
                    NavigationLink(destination: SideSignClientConfigurationView()) {
                        Label("SideSign Client Configuration", systemImage: "network")
                    }
                    .accessibilityIdentifier("customizations-sidesign-client-config")

                    NavigationLink(destination: AnisetteDeviceProfileView()) {
                        Label("On-Device Device Profile", systemImage: "iphone")
                    }
                    .accessibilityIdentifier("customizations-device-profile")
                }
            }

            Section(header: Text("LOGIN"),
                    footer: Text("登入方式於下次登入生效，現有登入不受影響。Rust (isideload) 是備用登入：SRP 段用安卓標籤、領 token 起改報 Mac，與 SideSign 共用同一套 anisette 與 2FA 輸入。")) {
                Picker("登入方式", selection: $loginMethodRawValue) {
                    Text("SideSign（現行）").tag(EiliLoginMethod.sideSign.rawValue)
                    Text("Rust (isideload)（備用）").tag(EiliLoginMethod.rust.rawValue)
                }
                .accessibilityIdentifier("login-method-picker")

                NavigationLink(destination: RustLoginSettingsView()) {
                    Label("Rust 登入設定", systemImage: "terminal")
                }
                .accessibilityIdentifier("customizations-rust-login-settings")
            }
        }
        .confirmationDialog("重設本機 Anisette？", isPresented: $showingResetConfirmation, titleVisibility: .visible) {
            Button("重設本機資料", role: .destructive) { resetLocal() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只會刪除本機 adi.pb／provisioning 身分及其 routing 資料；函式庫、Client Configuration、遠端資料與憑證保留。若正使用本機帳號，須先自行登出；本操作不會自動登出。下一次本機登入須重新向 Apple 佈建。")
        }
        .alert("本機 Anisette", isPresented: resultPresented) {
            Button("好") { resultMessage = nil }
        } message: {
            Text(resultMessage ?? "")
        }
        .fileImporter(isPresented: $importingADIJSON,
                      allowedContentTypes: [.json], allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                Task {
                    do {
                        let installed = try await EiliAnisetteService.shared.importADIJSON(from: url)
                        resultMessage = "ADI JSON 已匯入：\(installed.map(\.adiBackendName).joined(separator: "、"))，登入時再驗證。"
                    } catch {
                        resultMessage = "匯入失敗：\(error.localizedDescription)"
                    }
                }
            case .failure(let error):
                resultMessage = "匯入失敗：\(error.localizedDescription)"
            }
        }
        .background(EiliTheme.background.ignoresSafeArea())
        .accentColor(EiliTheme.accent)
        .navigationTitle("用戶自定義")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("user-customizations-page")
    }

    private func fetchADIJSONFromGitHub() {
        guard !isFetchingADIJSON else { return }
        isFetchingADIJSON = true
        resultMessage = "從 GitHub 獲取 adi.json 並獲取 ADI 中（Windows 需下載 iTunes 安裝包抽取，較久）…"
        Task {
            do {
                let installed = try await EiliAnisetteService.shared.fetchADIJSONFromGitHub()
                resultMessage = "ADI 已獲取：\(installed.map(\.adiBackendName).joined(separator: "、"))，登入時再驗證。"
            } catch {
                resultMessage = "獲取失敗：\(error.localizedDescription)"
            }
            isFetchingADIJSON = false
        }
    }

    private func resetLocal() {
        guard !isResetting else { return }
        isResetting = true
        Task {
            do {
                try await EiliAnisetteService.shared.resetLocal()
                resultMessage = "本機 Anisette provisioning 資料已重設；下一次本機登入須重新向 Apple 佈建。"
            } catch {
                resultMessage = error.localizedDescription
            }
            isResetting = false
        }
    }
}
