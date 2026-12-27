import AppKit
import SwiftUI

struct AboutView: View {
    @ObservedObject var updates: MacUpdateService
    private let notices: String = {
        guard let url = Bundle.main.url(forResource: "OpenSourceNotices", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return "许可文件缺失，请重新下载完整应用包。" }
        return text
    }()
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 16) {
                Image(nsImage: NSApplication.shared.applicationIconImage).resizable().frame(width: 64, height: 64)
                VStack(alignment: .leading, spacing: 4) {
                    Text("育网云 macOS").font(.title2.bold())
                    Text(updates.currentVersionString).foregroundStyle(.secondary)
                    Text("作者：TOBYmiz")
                }
                Spacer()
            }
            Link("项目主页", destination: URL(string: "https://github.com/TOBYmiz/YuWangSync-macOS")!)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("更新").font(.headline)
                    Spacer()
                    Button(updates.actionLabel) { updates.performAction() }
                        .disabled(updates.activity != .idle)
                }
                if updates.activity == .checking {
                    ProgressView("正在检查更新…")
                } else if updates.activity == .downloading {
                    if let progress = updates.progress {
                        ProgressView(value: progress)
                    } else {
                        ProgressView()
                    }
                    Text("正在下载 DMG，请稍候。").font(.caption).foregroundStyle(.secondary)
                } else if updates.isUpdateAvailable, let release = updates.latestRelease {
                    Text("发现新版本 \(release.version.description)").font(.callout.bold())
                    if !release.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(release.notes).font(.caption).foregroundStyle(.secondary).lineLimit(5)
                    }
                    if updates.isDownloaded, let url = updates.downloadedURL {
                        Text("已保存到 \(url.path)").font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                } else if let error = updates.errorMessage {
                    Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.caption)
                } else if !updates.statusMessage.isEmpty {
                    Text(updates.statusMessage).font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("每天启动时自动检查一次，也可以手动检查。").font(.caption).foregroundStyle(.secondary)
                }
            }.padding(12).background(.quaternary.opacity(0.35)).clipShape(RoundedRectangle(cornerRadius: 8))
            Text("开源许可").font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 7) {
                GridRow { Text("YuWangSync-macOS"); Text("MIT") }
                GridRow { Text(".NET Runtime / Microsoft.Data.Sqlite"); Text("MIT") }
                GridRow { Text("SQLitePCLRaw"); Text("Apache-2.0") }
                GridRow { Text("SQLite"); Text("Public Domain") }
            }.font(.callout)
            Divider()
            ScrollView {
                Text(notices).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8)
            }.background(.background).border(Color(nsColor: .separatorColor))
        }.padding(24).frame(minWidth: 520, minHeight: 480)
    }
}
