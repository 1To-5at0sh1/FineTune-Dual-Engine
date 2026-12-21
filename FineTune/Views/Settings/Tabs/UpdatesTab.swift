// FineTune/Views/Settings/Tabs/UpdatesTab.swift
import SwiftUI

@MainActor
struct UpdatesTab: View {
    @ObservedObject var updateManager: UpdateManager
    @State private var repoDraft: String = ""
    @State private var hasEditedRepo: Bool = false

    private var automaticallyChecksBinding: Binding<Bool> {
        Binding(
            get: { updateManager.automaticallyChecksForUpdates },
            set: { updateManager.automaticallyChecksForUpdates = $0 }
        )
    }

    private var statusSubtitle: String {
        let ver = updateManager.currentVersionString
        let build = updateManager.currentBuildString

        switch updateManager.state {
        case .checking:
            return L10n.tr(
                "Current v\(ver) (\(build)) · Checking GitHub Releases…",
                zhHans: "当前版本 v\(ver) (\(build)) · 正在检查 GitHub Releases 更新…",
                zhHant: "目前版本 v\(ver) (\(build)) · 正在檢查 GitHub Releases 更新…",
                ja: "現在 v\(ver) (\(build)) · GitHub Releases を確認中…"
            )
        case .upToDate:
            return L10n.tr(
                "Current v\(ver) (\(build)) · FineTune Dual Engine is up to date",
                zhHans: "当前版本 v\(ver) (\(build)) · 已是最新版本",
                zhHant: "目前版本 v\(ver) (\(build)) · 已是最新版本",
                ja: "現在 v\(ver) (\(build)) · 最新バージョンです"
            )
        case .updateAvailable(let rel):
            return L10n.tr(
                "New version v\(rel.version) is ready to install (current v\(ver))",
                zhHans: "发现新版本 v\(rel.version)，可一键在线升级（当前 v\(ver)）",
                zhHant: "發現新版本 v\(rel.version)，可一鍵線上升級（目前 v\(ver)）",
                ja: "新しいバージョン v\(rel.version) が利用可能です（現在 v\(ver)）"
            )
        case .downloading(_, _, let dlMB, let totMB):
            if totMB > 0.1 {
                return L10n.tr(
                    String(format: "Downloading update package… %.1f / %.1f MB", dlMB, totMB),
                    zhHans: String(format: "正在下载更新包… %.1f / %.1f MB", dlMB, totMB),
                    zhHant: String(format: "正在下載更新套件… %.1f / %.1f MB", dlMB, totMB),
                    ja: String(format: "アップデートをダウンロード中… %.1f / %.1f MB", dlMB, totMB)
                )
            }
            return L10n.tr(
                String(format: "Downloading update package… %.1f MB", dlMB),
                zhHans: String(format: "正在下载更新包… %.1f MB", dlMB),
                zhHant: String(format: "正在下載更新套件… %.1f MB", dlMB),
                ja: String(format: "アップデートをダウンロード中… %.1f MB", dlMB)
            )
        case .extracting(let rel):
            return L10n.tr(
                "Extracting and verifying FineTune Dual Engine v\(rel.version)…",
                zhHans: "正在解压并校验 FineTune Dual Engine v\(rel.version)…",
                zhHant: "正在解壓並校驗 FineTune Dual Engine v\(rel.version)…",
                ja: "FineTune Dual Engine v\(rel.version) を展開・検証中…"
            )
        case .installingDriver(let rel):
            return L10n.tr(
                "Upgrading FineTuneHAL.driver for v\(rel.version)…",
                zhHans: "正在同步升级 FineTuneHAL.driver 虚拟音频驱动 (v\(rel.version))…",
                zhHant: "正在同步升級 FineTuneHAL.driver 虛擬音訊驅動 (v\(rel.version))…",
                ja: "FineTuneHAL.driver (v\(rel.version)) を更新中…"
            )
        case .applyingAndRelaunching(let rel):
            return L10n.tr(
                "Applying v\(rel.version) and relaunching FineTune Dual Engine…",
                zhHans: "正在替换安装 v\(rel.version) 并自动重启…",
                zhHant: "正在替換安裝 v\(rel.version) 並自動重新啟動…",
                ja: "v\(rel.version) を適用して再起動しています…"
            )
        case .error(let msg):
            return "v\(ver) · \(msg)"
        case .idle:
            if let date = updateManager.lastUpdateCheckDate {
                let formatter = RelativeDateTimeFormatter()
                formatter.unitsStyle = .abbreviated
                let relStr = formatter.localizedString(for: date, relativeTo: .now)
                return L10n.tr(
                    "Current v\(ver) (\(build)) · Last checked \(relStr)",
                    zhHans: "当前版本 v\(ver) (\(build)) · 上次检查：\(relStr)",
                    zhHant: "目前版本 v\(ver) (\(build)) · 上次檢查：\(relStr)",
                    ja: "現在 v\(ver) (\(build)) · 最終確認: \(relStr)"
                )
            }
            return L10n.tr(
                "Current v\(ver) (\(build)) · Not checked yet",
                zhHans: "当前版本 v\(ver) (\(build)) · 尚未检查更新",
                zhHant: "目前版本 v\(ver) (\(build)) · 尚未檢查更新",
                ja: "現在 v\(ver) (\(build)) · 未確認"
            )
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                softwareUpdatesSection

                if let release = updateManager.availableRelease {
                    availableUpdateCard(release)
                }

                if !updateManager.usesSparkleBackend {
                    otaSourceSection
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.never)
        .onAppear {
            repoDraft = updateManager.gitHubRepo
            hasEditedRepo = false
        }
        .onChange(of: updateManager.gitHubRepo) { _, newValue in
            if !hasEditedRepo {
                repoDraft = newValue
            }
        }
    }

    // MARK: - Sections

    private var softwareUpdatesSection: some View {
        SettingsSection(L10n.tr("Software Updates", zhHans: "软件在线更新 (OTA)", zhHant: "軟體線上更新 (OTA)", ja: "ソフトウェアアップデート")) {
            SettingsRow(
                L10n.tr("Automatic Updates", zhHans: "自动检查更新", zhHant: "自動檢查更新", ja: "アップデートの自動確認"),
                description: L10n.tr(
                    "Automatically check GitHub Releases in the background for new OTA updates",
                    zhHans: "后台定期自动检查 GitHub Releases 是否有新版本发布",
                    zhHant: "背景定期自動檢查 GitHub Releases 是否有新版本發佈",
                    ja: "バックグラウンドで GitHub Releases の新着更新を自動確認します"
                )
            ) {
                Toggle("", isOn: automaticallyChecksBinding)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
            }

            SettingsRowDivider()

            SettingsRow(
                L10n.tr("Version Status", zhHans: "版本状态", zhHant: "版本狀態", ja: "バージョン状態"),
                description: statusSubtitle
            ) {
                HStack(spacing: 8) {
                    if case .checking = updateManager.state {
                        ProgressView()
                            .controlSize(.small)
                    }

                    Button(L10n.tr("Check Now", zhHans: "立即检查", zhHant: "立即檢查", ja: "今すぐ確認")) {
                        updateManager.checkForUpdates()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(updateManager.isBusy || !updateManager.canCheckForUpdates)
                }
            }
        }
    }

    private func availableUpdateCard(_ release: OTAReleaseInfo) -> some View {
        SettingsSection(L10n.tr("Available OTA Update", zhHans: "发现可用更新", zhHant: "發現可用更新", ja: "利用可能なアップデート")) {
            SettingsRow(
                "FineTune Dual Engine v\(release.version)",
                description: release.asset != nil
                    ? L10n.tr(
                        "One-click OTA package ready (\(release.asset!.name))",
                        zhHans: "一键 OTA 升级包已就绪（\(release.asset!.name)）",
                        zhHant: "一鍵 OTA 升級套件已就緒（\(release.asset!.name)）",
                        ja: "ワンクリック OTA パッケージ準備完了（\(release.asset!.name)）"
                    )
                    : L10n.tr(
                        "Release published on GitHub Releases",
                        zhHans: "新版本已发布在 GitHub Releases",
                        zhHant: "新版本已發佈於 GitHub Releases",
                        ja: "GitHub Releases で公開されています"
                    )
            ) {
                HStack(spacing: 8) {
                    if case .downloading = updateManager.state {
                        Button(L10n.tr("Cancel", zhHans: "取消", zhHant: "取消", ja: "キャンセル")) {
                            updateManager.cancelDownload()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    } else {
                        Button(L10n.tr("Release Page", zhHans: "查看发布页", zhHant: "查看發佈頁", ja: "リリースページ")) {
                            updateManager.openLatestReleaseInBrowser()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(updateManager.isBusy)

                        Button(
                            release.asset != nil
                                ? L10n.tr("Update & Relaunch", zhHans: "一键更新并重启", zhHant: "一鍵更新並重啟", ja: "更新して再起動")
                                : L10n.tr("Download from GitHub", zhHans: "前往 GitHub 下载", zhHant: "前往 GitHub 下載", ja: "GitHub からダウンロード")
                        ) {
                            updateManager.downloadAndInstallUpdate()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(updateManager.isBusy)
                    }
                }
            }

            if case .downloading(_, let progress, _, _) = updateManager.state {
                SettingsRowDivider()
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: progress, total: 1.0)
                        .progressViewStyle(.linear)
                    Text(
                        L10n.tr(
                            "\(Int((progress * 100).rounded()))% completed",
                            zhHans: "已下载 \(Int((progress * 100).rounded()))%",
                            zhHant: "已下載 \(Int((progress * 100).rounded()))%",
                            ja: "\(Int((progress * 100).rounded()))% 完了"
                        )
                    )
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            } else if updateManager.isBusy {
                SettingsRowDivider()
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(statusSubtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }

            if !release.notes.isEmpty {
                SettingsRowDivider()
                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.tr("Release Notes", zhHans: "更新说明", zhHant: "更新說明", ja: "リリースノート"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(release.notes)
                        .font(.system(size: 11))
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
        }
    }

    private var otaSourceSection: some View {
        SettingsSection(L10n.tr("OTA Update Source", zhHans: "OTA 更新源", zhHant: "OTA 更新來源", ja: "OTA 更新ソース")) {
            SettingsRow(
                L10n.tr("GitHub Repository", zhHans: "GitHub 仓库地址", zhHant: "GitHub 儲存庫位址", ja: "GitHub リポジトリ"),
                description: L10n.tr(
                    "Repository slug (owner/repo) queried for OTA releases and update packages",
                    zhHans: "用于获取 OTA 最新版本与安装包的仓库标识（格式：owner/repo）",
                    zhHant: "用於取得 OTA 最新版本與安裝套件的儲存庫標識（格式：owner/repo）",
                    ja: "OTA リリースを取得するリポジトリ（owner/repo）"
                )
            ) {
                HStack(spacing: 6) {
                    TextField("owner/repo", text: $repoDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11, design: .monospaced))
                        .frame(width: 220)
                        .onChange(of: repoDraft) { _, newVal in
                            hasEditedRepo = (newVal != updateManager.gitHubRepo)
                        }
                        .onSubmit {
                            updateManager.updateGitHubRepo(repoDraft)
                            repoDraft = updateManager.gitHubRepo
                            hasEditedRepo = false
                        }

                    if hasEditedRepo {
                        Button(L10n.tr("Save", zhHans: "保存", zhHant: "儲存", ja: "保存")) {
                            updateManager.updateGitHubRepo(repoDraft)
                            repoDraft = updateManager.gitHubRepo
                            hasEditedRepo = false
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    } else {
                        Button(L10n.tr("Releases", zhHans: "发布列表", zhHant: "發佈列表", ja: "一覧を開く")) {
                            updateManager.openLatestReleaseInBrowser()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
    }
}
