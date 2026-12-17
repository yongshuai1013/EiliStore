import SwiftUI

/// 資源庫：Feather Library 排列借版面自寫——搜尋列、Signed 分段（到期膠囊）、
/// Imported 分段（Sign 膠囊）。無排序按鈕。簽名學 SideStore：匯入 IPA 直接簽名安裝，
/// 不經簽名選項頁。
struct LibraryView: View {
    @StateObject private var manager = AppManager.shared
    @State private var searchText = ""
    @State private var showImportIPA = false

    private var signedApps: [InstalledApp] {
        guard !searchText.isEmpty else { return manager.displayApps }
        return manager.displayApps.filter {
            $0.name.localizedCaseInsensitiveContains(searchText)
                || $0.bundleId.localizedCaseInsensitiveContains(searchText)
        }
    }

    private var importedBundleIds: [String] {
        guard !searchText.isEmpty else { return manager.externalDisplayBundleIds }
        return manager.externalDisplayBundleIds.filter {
            (manager.externalNames[$0] ?? $0).localizedCaseInsensitiveContains(searchText)
                || $0.localizedCaseInsensitiveContains(searchText)
        }
    }

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    searchBar

                    sectionHeader("Signed", count: signedApps.count)
                    if signedApps.isEmpty {
                        Text("還沒有已簽名的 App，點右上角 + 匯入 IPA 直接簽名安裝")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    } else {
                        VStack(spacing: 0) {
                            ForEach(signedApps) { app in
                                signedRow(app)
                                if app.id != signedApps.last?.id {
                                    Divider().padding(.leading, 64)
                                }
                            }
                        }
                    }

                    sectionHeader("Imported", count: importedBundleIds.count)
                    if importedBundleIds.isEmpty {
                        Text("還沒有匯入的 App")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    } else {
                        VStack(spacing: 0) {
                            ForEach(importedBundleIds, id: \.self) { bid in
                                importedRow(bid)
                                if bid != importedBundleIds.last {
                                    Divider().padding(.leading, 64)
                                }
                            }
                        }
                    }
                }
                .padding()
            }
            .navigationTitle("資源庫")
            .background(EiliTheme.background.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        showImportIPA = true
                    } label: {
                        Image(systemName: "plus")
                            .foregroundColor(EiliTheme.accent)
                    }
                    .accessibilityIdentifier("library-import-ipa")
                }
            }
            .sheet(isPresented: $showImportIPA) {
                NavigationView {
                    SignIPAView()
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("完成") { showImportIPA = false }
                            }
                        }
                }
                .navigationViewStyle(.stack)
            }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundColor(.secondary)
            TextField("Search", text: $searchText)
                .autocapitalization(.none)
                .disableAutocorrection(true)
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color.white.opacity(0.08))
        .cornerRadius(12)
    }

    private func sectionHeader(_ title: String, count: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title)
                .font(.title3.bold())
            Text("\(count)")
                .font(.caption)
                .foregroundColor(.secondary)
            Spacer()
        }
    }

    private func signedRow(_ app: InstalledApp) -> some View {
        HStack(spacing: 12) {
            appIcon(bundleId: app.bundleId, iconPath: app.iconPath)
            VStack(alignment: .leading, spacing: 3) {
                Text(app.name)
                    .font(.headline)
                    .lineLimit(1)
                Text(app.bundleId)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button {
                Task { await manager.refreshApp(app) }
            } label: {
                Text("\(app.daysRemaining) 天")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(expiryColor(days: app.daysRemaining)))
            }
            .buttonStyle(PlainButtonStyle())
            .disabled(manager.isRefreshing)
            .accessibilityLabel("刷新 \(app.name)")
        }
        .padding(.vertical, 8)
    }

    private func importedRow(_ bid: String) -> some View {
        HStack(spacing: 12) {
            appIcon(bundleId: bid, iconPath: nil)
            VStack(alignment: .leading, spacing: 3) {
                Text(manager.externalNames[bid] ?? bid)
                    .font(.headline)
                    .lineLimit(1)
                Text(bid)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button {
                showImportIPA = true
            } label: {
                Text("Sign")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(EiliTheme.accent)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(Color.white.opacity(0.10)))
            }
            .buttonStyle(PlainButtonStyle())
        }
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private func appIcon(bundleId: String, iconPath: String?) -> some View {
        if let path = manager.externalIconPath(for: bundleId) ?? iconPath,
           let uiImage = UIImage(contentsOfFile: path) {
            Image(uiImage: uiImage)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 52, height: 52)
                .cornerRadius(12)
        } else {
            RoundedRectangle(cornerRadius: 12)
                .fill(EiliTheme.accent.opacity(0.18))
                .frame(width: 52, height: 52)
                .overlay(
                    Image(systemName: "app.fill")
                        .foregroundColor(EiliTheme.accent)
                )
        }
    }
}
