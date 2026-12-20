import Foundation
import SwiftUI
import UserNotifications

/// 线上更新：检查 shiren23333/3uFPSync-iOS 的 GitHub Release。
/// 优先读 Release 资产里的 update.json 清单（不占 api.github.com 限流），
/// 清单读不到时回退 GitHub API。有新版发本地通知并在 App 内提示，
/// 点下载把未签名 IPA 存到 Documents/Updates，用户自行签名安装。
@MainActor
final class UpdateManager: NSObject, ObservableObject {
    struct UpdateInfo: Equatable {
        let version: String
        let tag: String
        let ipaURL: URL
        let notes: String
    }

    @Published private(set) var available: UpdateInfo?
    @Published private(set) var isChecking = false
    @Published private(set) var downloadProgress: Double?
    @Published private(set) var downloadedURL: URL?
    @Published private(set) var statusText: String?

    private var lastCheckAt: Date?
    private var downloadTask: URLSessionDownloadTask?
    private var downloadDestination: URL?

    private static let manifestURL = URL(string: "https://github.com/shiren23333/3uFPSync-iOS/releases/latest/download/update.json")!
    private static let apiURL = URL(string: "https://api.github.com/repos/shiren23333/3uFPSync-iOS/releases/latest")!
    private static let throttle: TimeInterval = 600
    private static let notifiedKey = "update.notifiedVersion"

    var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    /// 前台自动检查（10 分钟节流）；manual=true 时立即检查。
    func check(manual: Bool = false) {
        if isChecking { return }
        if !manual, let last = lastCheckAt, Date().timeIntervalSince(last) < Self.throttle { return }
        lastCheckAt = Date()
        isChecking = true
        if manual { statusText = "正在检查更新…" }
        Task {
            let info = await fetchLatest()
            isChecking = false
            guard let info else {
                if manual { statusText = "检查更新失败，请稍后再试" }
                return
            }
            if Self.isNewer(info.version, than: currentVersion) {
                available = info
                statusText = "发现新版本 \(info.version)"
                notifyIfNeeded(info)
            } else {
                available = nil
                if manual { statusText = "已是最新版本（\(currentVersion)）" }
            }
        }
    }

    func downloadUpdate() {
        guard let info = available, downloadTask == nil else { return }
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Updates", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent("3uFPSync-iOS-\(info.version)-unsigned.ipa")
        downloadDestination = dest
        downloadProgress = 0
        statusText = "正在下载 \(info.version)…"
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        let task = session.downloadTask(with: info.ipaURL)
        downloadTask = task
        task.resume()
    }

    // MARK: - Fetch

    private func fetchLatest() async -> UpdateInfo? {
        if let info = await fetchManifest() { return info }
        return await fetchAPI()
    }

    private func fetchManifest() async -> UpdateInfo? {
        var request = URLRequest(url: Self.manifestURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 20
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = obj["version"] as? String,
              let urlText = obj["ipa_url"] as? String,
              let url = URL(string: urlText) else { return nil }
        return UpdateInfo(version: version,
                          tag: obj["tag"] as? String ?? "v\(version)",
                          ipaURL: url,
                          notes: obj["notes"] as? String ?? "")
    }

    private func fetchAPI() async -> UpdateInfo? {
        var request = URLRequest(url: Self.apiURL)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 20
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = obj["tag_name"] as? String,
              let assets = obj["assets"] as? [[String: Any]] else { return nil }
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        guard let asset = assets.first(where: { ($0["name"] as? String)?.hasSuffix(".ipa") == true }),
              let urlText = asset["browser_download_url"] as? String,
              let url = URL(string: urlText) else { return nil }
        return UpdateInfo(version: version, tag: tag, ipaURL: url,
                          notes: obj["body"] as? String ?? "")
    }

    static func isNewer(_ candidate: String, than current: String) -> Bool {
        let a = candidate.split(separator: ".").map { Int($0) ?? 0 }
        let b = current.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    private func notifyIfNeeded(_ info: UpdateInfo) {
        let defaults = UserDefaults.standard
        guard defaults.string(forKey: Self.notifiedKey) != info.version else { return }
        defaults.set(info.version, forKey: Self.notifiedKey)
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = "3uFPSync-iOS 有新版本"
            content.body = "版本 \(info.version) 已发布，打开 App 下载未签名包后签名安装。"
            content.sound = .default
            let request = UNNotificationRequest(identifier: "update-\(info.version)",
                                                content: content, trigger: nil)
            center.add(request)
        }
    }
}

extension UpdateManager: URLSessionDownloadDelegate {
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let progress = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        Task { @MainActor in self.downloadProgress = progress }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        Task { @MainActor in
            guard let dest = self.downloadDestination else { return }
            try? FileManager.default.removeItem(at: dest)
            do {
                try FileManager.default.moveItem(at: location, to: dest)
                self.downloadedURL = dest
                self.statusText = "已下载到「文件」App 的 Updates 文件夹，签名后安装"
            } catch {
                self.statusText = "下载保存失败：\(error.localizedDescription)"
            }
            self.downloadProgress = nil
            self.downloadTask = nil
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                                didCompleteWithError error: Error?) {
        guard let error else { return }
        Task { @MainActor in
            self.statusText = "下载失败：\(error.localizedDescription)"
            self.downloadProgress = nil
            self.downloadTask = nil
        }
    }
}

/// 安装页顶部的更新提示卡：有新版时显示，含下载进度与导出。
struct UpdateBanner: View {
    @EnvironmentObject private var updates: UpdateManager

    var body: some View {
        if let info = updates.available {
            Card {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.title3)
                            .foregroundStyle(Theme.accent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("发现新版本 \(info.version)")
                                .font(.cardTitle)
                            Text("当前版本 \(updates.currentVersion)，下载未签名包后自行签名安装")
                                .font(.cardBody)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    if let progress = updates.downloadProgress {
                        ProgressView(value: progress)
                    }
                    if let downloaded = updates.downloadedURL {
                        ShareLink(item: downloaded) {
                            Label("导出更新包", systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(.bordered)
                    } else if updates.downloadProgress == nil {
                        Button {
                            updates.downloadUpdate()
                        } label: {
                            Label("下载更新", systemImage: "arrow.down.to.line")
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    if let status = updates.statusText {
                        Text(status)
                            .font(.rowCaption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}
