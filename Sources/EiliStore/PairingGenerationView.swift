import SwiftUI

/// 在本機生成配對檔：把 eiliash v0.3.11 實證過的 classic lockdown
/// Pair 流程（RustPair）接到 App 既有通道上跑一次。裝置的回覆
/// （包括拒絕）逐字呈現；新紀錄另存新檔，不覆蓋、不自動切換現行
/// 配對檔，生成後立即以新紀錄試開一次 session 驗證。
struct PairingGenerationView: View {
    @Environment(\.presentationMode) private var presentationMode
    @State private var statusLines: [String] = []
    @State private var isRunning = false
    @State private var resultText: String?

    private let store = PairingFileStore.shared

    var body: some View {
        NavigationView {
            List {
                Section {
                    Text("透過 App 目前的裝置通道（\(VPNConnectionChecker.shared.effectiveGatewayHost):62078）向裝置送出 Pair 請求。裝置可能會跳出「信任這部電腦」提示，請在裝置上確認。")
                    Text("新紀錄會存成一份新檔案，不會覆蓋或切換目前使用的配對檔；生成成功後會立即以新紀錄試開一次 Lockdown session 驗證。")
                        .foregroundColor(.secondary)
                } header: {
                    Text("生成方式")
                }

                Section {
                    Button {
                        start()
                    } label: {
                        Label(isRunning ? "生成中…" : "開始生成", systemImage: "key.fill")
                    }
                    .disabled(isRunning)
                }

                if !statusLines.isEmpty {
                    Section("進度") {
                        ForEach(Array(statusLines.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                }

                if isRunning {
                    ProgressView("正在與裝置進行配對…")
                }

                if let resultText {
                    Section("結果") {
                        Text(resultText)
                            .font(.subheadline)
                            .textSelection(.enabled)
                    }
                }
            }
            .navigationTitle("在本機生成配對檔")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("關閉") { presentationMode.wrappedValue.dismiss() }
                        .disabled(isRunning)
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func start() {
        guard !isRunning else { return }
        guard !RustFFILock.shared.isTransferActive,
              !AppManager.shared.isRefreshing,
              !AppManager.shared.isRefreshingExternal else {
            resultText = "安裝或刷新正在進行，請稍後再試。"
            return
        }
        isRunning = true
        resultText = nil
        statusLines = []
        Task { @MainActor in
            await HeartbeatManager.shared.stop()
            let host = VPNConnectionChecker.shared.effectiveGatewayHost
            let base = store.lockdownBootstrapData()
            let result = await RustPairClient().generate(host: host, basePairingData: base) { line in
                Task { @MainActor in statusLines.append(line) }
            }
            switch result {
            case .failure(let failure):
                resultText = "生成失敗（code \(failure.code)）：\n\(failure.message)"
            case .success(let data):
                await finish(data: data, host: host)
            }
            isRunning = false
        }
    }

    @MainActor
    private func finish(data: Data, host: String) async {
        let saved: URL
        do {
            saved = try store.saveGeneratedLockdown(data)
        } catch let error as PairingStoreError {
            resultText = "配對已完成，但新紀錄存檔失敗：\(error.errorDescription ?? "無法儲存配對檔。")"
            return
        } catch {
            resultText = "配對已完成，但新紀錄存檔失敗。"
            return
        }
        let name = saved.lastPathComponent
        switch await PairingSessionVerifier.verify(host: host, pairingData: data) {
        case .sessionOpened:
            resultText = "已生成並儲存為 \(name)。以新紀錄試開 Lockdown session 成功，這份配對檔可用。目前選用的配對檔未變更；心跳服務已停止，請重新啟動 App。"
        case .startSessionFailed(let code, let subCode):
            resultText = "已生成並儲存為 \(name)，但以新紀錄試開 Lockdown session 失敗 [code \(code):\(subCode)]。這份檔案未驗通，保留在清單中；目前選用的配對檔未變更。"
        case .connectFailed(let code):
            resultText = "已生成並儲存為 \(name)，但以新紀錄連線驗證失敗 [code \(code)]。這份檔案未驗通，保留在清單中；目前選用的配對檔未變更。"
        }
    }
}
