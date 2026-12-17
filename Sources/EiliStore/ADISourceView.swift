import SwiftUI

/// The one ADI source page for all three backends (Android /
/// macOS / Windows): a preset source URL field,
/// save, then an explicit re-download. The preset is adi.json in our
/// own GitHub repo; leaving the field empty uses it. Saving a URL
/// never replaces already-downloaded ADI by itself.
struct ADISourceView: View {
    @State private var sourceURL: String
    @State private var isRefreshing = false
    @State private var message: String?

    init() {
        _sourceURL = State(initialValue: UserDefaults.standard
            .string(forKey: EiliADISourceConfiguration.sourceURLKey) ?? "")
    }

    var body: some View {
        Form {
            Section(header: Text("LIBRARY SOURCE"),
                    footer: Text("來源留空時使用預設位址（\(EiliADISourceConfiguration.defaultSourceURLString)）。只改網址不會更換已下載的 ADI：改完請按下方重新下載。三顆後端都在同一份 adi.json；Windows 需下載 iTunes 安裝包抽取，較久。Android 函式庫更換後請 Reset adi.pb 再登入。")) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("來源網址").font(.subheadline)
                    TextField(EiliADISourceConfiguration.defaultSourceURLString, text: $sourceURL)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                        .keyboardType(.URL)
                        .accessibilityIdentifier("adisource-source-field")
                }
                Button("儲存來源") { saveSource() }
                    .accessibilityIdentifier("adisource-save-source")
                    .disabled(isRefreshing)
            }

            Section(header: Text("LIBRARIES")) {
                Button {
                    refresh()
                } label: {
                    HStack {
                        if isRefreshing {
                            ProgressView()
                        }
                        Text("從來源重新下載 ADI（Android／macOS／Windows）")
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                }
                .disabled(isRefreshing)
                .accessibilityIdentifier("adisource-refresh")

                if let message {
                    Text(message)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
        }
        .navigationTitle("ADI 來源")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("adi-source-page")
    }

    private func saveSource() {
        let source = sourceURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if source.isEmpty {
            UserDefaults.standard.removeObject(forKey: EiliADISourceConfiguration.sourceURLKey)
        } else {
            UserDefaults.standard.set(source, forKey: EiliADISourceConfiguration.sourceURLKey)
        }
        message = "來源已儲存；重新下載會使用新來源。"
    }

    private func refresh() {
        guard !isRefreshing else { return }
        saveSource()
        isRefreshing = true
        message = "從來源獲取 ADI 中（Android／macOS／Windows；Windows 需下載 iTunes 安裝包抽取，較久）…"
        Task {
            do {
                let installed = try await EiliAnisetteService.shared.fetchADIJSONFromSource()
                message = "ADI 已獲取：\(installed.map(\.adiBackendName).joined(separator: "、"))，登入時再驗證。"
            } catch {
                message = "獲取失敗：\(error.localizedDescription)"
            }
            isRefreshing = false
        }
    }
}

