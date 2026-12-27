import AppKit
import Combine
import CryptoKit
import Foundation

struct MacSemanticVersion: Comparable, CustomStringConvertible {
    let major: Int
    let minor: Int
    let patch: Int

    init?(_ raw: String) {
        let value = raw.hasPrefix("v") ? String(raw.dropFirst()) : raw
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty }),
              let major = Int(parts[0]), let minor = Int(parts[1]), let patch = Int(parts[2]),
              major >= 0, minor >= 0, patch >= 0 else { return nil }
        self.major = major; self.minor = minor; self.patch = patch
    }

    var description: String { "\(major).\(minor).\(patch)" }

    static func < (lhs: MacSemanticVersion, rhs: MacSemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }
}

struct MacUpdateRelease {
    let version: MacSemanticVersion
    let tagName: String
    let notes: String
    let assetURL: URL?
    let assetSize: Int64
    let digest: String?
    let publishedAt: Date?
}

enum MacUpdateActivity: Equatable {
    case idle
    case checking
    case downloading
}

@MainActor
final class MacUpdateService: ObservableObject {
    static let repositoryAPI = URL(string: "https://api.github.com/repos/TOBYmiz/YuWangSync-macOS/releases/latest")!
    nonisolated static let assetName = "YuWangSync-macOS-arm64.dmg"
    private static let lastCheckKey = "updates.lastCheckDate"

    @Published private(set) var activity: MacUpdateActivity = .idle
    @Published private(set) var latestRelease: MacUpdateRelease?
    @Published private(set) var downloadedURL: URL?
    @Published private(set) var downloadedBytes: Int64 = 0
    @Published private(set) var totalBytes: Int64 = 0
    @Published private(set) var statusMessage = ""
    @Published private(set) var errorMessage: String?

    private let preferences: UserDefaults
    private var operation: Task<Void, Never>?
    private var started = false
    private var downloadedDigest: String?

    init(preferences: UserDefaults = .standard) { self.preferences = preferences }

    var currentVersionString: String {
        Bundle.main.object(forInfoDictionaryKey: "YuWangReleaseVersion") as? String ?? "1.0.1"
    }

    private var currentVersion: MacSemanticVersion {
        MacSemanticVersion(currentVersionString) ?? MacSemanticVersion("0.0.0")!
    }

    var isUpdateAvailable: Bool {
        guard let release = latestRelease, release.version > currentVersion,
              release.assetURL != nil, release.assetSize > 0, release.digest != nil else { return false }
        return true
    }

    var isDownloaded: Bool {
        guard isUpdateAvailable, let url = downloadedURL else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    var progress: Double? {
        guard totalBytes > 0, downloadedBytes > 0 else { return nil }
        return min(1, max(0, Double(downloadedBytes) / Double(totalBytes)))
    }

    var actionLabel: String {
        if isDownloaded { return "打开 DMG" }
        if isUpdateAvailable { return "下载 DMG" }
        return "检查更新"
    }

    func start(automatic: Bool) {
        guard automatic, !started else { return }
        started = true
        checkNow(force: false)
    }

    func stop() { operation?.cancel(); operation = nil }

    func performAction() {
        if isDownloaded { openDownloadedDMG() }
        else if isUpdateAvailable { download() }
        else { checkNow(force: true) }
    }

    func checkNow(force: Bool) {
        guard activity == .idle, operation == nil else { return }
        if !force, let last = preferences.object(forKey: Self.lastCheckKey) as? Date, Calendar.current.isDateInToday(last) { return }
        operation = Task { [weak self] in
            guard let self else { return }
            await self.checkLatest()
        }
    }

    func download() {
        guard activity == .idle, operation == nil, let release = latestRelease, isUpdateAvailable,
              let assetURL = release.assetURL, let digest = release.digest else { return }
        operation = Task { [weak self] in
            guard let self else { return }
            await self.download(release: release, assetURL: assetURL, digest: digest)
        }
    }

    func openDownloadedDMG() {
        guard let url = downloadedURL, FileManager.default.fileExists(atPath: url.path) else {
            downloadedURL = nil
            statusMessage = "更新文件已不存在，请重新下载。"
            return
        }
        if NSWorkspace.shared.open(url) {
            statusMessage = "已打开 DMG，请将育网云拖入 Applications。"
        } else {
            errorMessage = "无法打开已下载的 DMG 文件。"
        }
    }

    private func checkLatest() async {
        activity = .checking; errorMessage = nil; statusMessage = "正在检查更新…"
        defer { activity = .idle; operation = nil }
        do {
            let release = try await fetchLatestRelease()
            latestRelease = release
            if downloadedDigest != release.digest { downloadedURL = nil; downloadedDigest = nil }
            preferences.set(Date(), forKey: Self.lastCheckKey)
            if release.version > currentVersion {
                statusMessage = "发现新版本 \(release.version.description)。"
            } else {
                statusMessage = "已是最新版本。"
                downloadedURL = nil; downloadedDigest = nil
            }
        } catch is CancellationError {
        } catch {
            errorMessage = error.localizedDescription
            statusMessage = ""
        }
    }

    private func fetchLatestRelease() async throws -> MacUpdateRelease {
        var request = URLRequest(url: Self.repositoryAPI)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("YuWangSync-macOS/\(currentVersionString)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw MacUpdateError.http((response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        let payload = try JSONDecoder().decode(GitHubReleasePayload.self, from: data)
        guard let version = MacSemanticVersion(payload.tagName) else { throw MacUpdateError.invalidVersion(payload.tagName) }
        let asset = payload.assets.first { $0.name == Self.assetName }
        var digest = Self.normalizeDigest(asset?.digest)
        if digest == nil, let checksum = payload.assets.first(where: { $0.name == Self.assetName + ".sha256" }) {
            digest = try? await fetchDigest(from: checksum.browserDownloadURL)
        }
        if version > currentVersion && (asset == nil || asset!.size <= 0 || digest == nil) {
            throw MacUpdateError.missingAsset(version.description)
        }
        let publishedAt = payload.publishedAt.flatMap { ISO8601DateFormatter().date(from: $0) }
        return MacUpdateRelease(version: version, tagName: payload.tagName, notes: payload.body ?? "",
                                assetURL: asset?.browserDownloadURL, assetSize: asset?.size ?? 0,
                                digest: digest, publishedAt: publishedAt)
    }

    private func fetchDigest(from url: URL) async throws -> String? {
        var request = URLRequest(url: url)
        request.setValue("YuWangSync-macOS/\(currentVersionString)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let text = String(data: data, encoding: .utf8) else { return nil }
        for token in text.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\r" || $0 == "\t" }) {
            if let digest = Self.normalizeDigest(String(token)) { return digest }
        }
        return nil
    }

    private func download(release: MacUpdateRelease, assetURL: URL, digest: String) async {
        activity = .downloading; errorMessage = nil; statusMessage = "正在下载 \(release.version.description) 的 DMG…"
        downloadedBytes = 0; totalBytes = release.assetSize
        var temporaryURL: URL?
        var partialURL: URL?
        defer {
            activity = .idle; operation = nil
            if let temporaryURL { try? FileManager.default.removeItem(at: temporaryURL) }
            if let partialURL { try? FileManager.default.removeItem(at: partialURL) }
        }
        do {
            let (source, response) = try await URLSession.shared.download(from: assetURL)
            temporaryURL = source
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw MacUpdateError.http((response as? HTTPURLResponse)?.statusCode ?? 0)
            }
            let size = try FileManager.default.attributesOfItem(atPath: source.path)[.size] as? NSNumber
            let actualSize = size?.int64Value ?? 0
            guard actualSize == release.assetSize else { throw MacUpdateError.sizeMismatch }
            downloadedBytes = actualSize
            let actualDigest = try sha256(of: source)
            guard actualDigest == digest else { throw MacUpdateError.digestMismatch }

            let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
            let destination = downloads.appendingPathComponent(Self.assetName)
            let partial = downloads.appendingPathComponent(Self.assetName + ".partial-" + UUID().uuidString)
            partialURL = partial
            try? FileManager.default.removeItem(at: partial)
            try FileManager.default.moveItem(at: source, to: partial)
            temporaryURL = nil
            if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
            try FileManager.default.moveItem(at: partial, to: destination)
            partialURL = nil
            downloadedURL = destination; downloadedDigest = digest
            statusMessage = "DMG 已下载到 \(destination.path)。"
        } catch is CancellationError {
        } catch {
            errorMessage = error.localizedDescription
            statusMessage = ""
        }
    }

    private func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func normalizeDigest(_ digest: String?) -> String? {
        guard var value = digest?.lowercased() else { return nil }
        if value.hasPrefix("sha256:") { value.removeFirst(7) }
        guard value.count == 64, value.allSatisfy({ "0123456789abcdef".contains($0) }) else { return nil }
        return value
    }

    private struct GitHubReleasePayload: Decodable {
        let tagName: String
        let body: String?
        let publishedAt: String?
        let assets: [GitHubAsset]
        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case body
            case publishedAt = "published_at"
            case assets
        }
    }

    private struct GitHubAsset: Decodable {
        let name: String
        let size: Int64
        let browserDownloadURL: URL
        let digest: String?
        enum CodingKeys: String, CodingKey {
            case name, size
            case browserDownloadURL = "browser_download_url"
            case digest
        }
    }

    private enum MacUpdateError: LocalizedError {
        case http(Int)
        case invalidVersion(String)
        case missingAsset(String)
        case sizeMismatch
        case digestMismatch
        var errorDescription: String? {
            switch self {
            case .http(let status): return status == 404 ? "没有可用的 macOS Release。" : "更新服务器返回 HTTP \(status)。"
            case .invalidVersion(let tag): return "Release 版本号无效：\(tag)"
            case .missingAsset(let version): return "Release \(version) 缺少可校验的 \(MacUpdateService.assetName)。"
            case .sizeMismatch: return "下载的 DMG 文件大小与 Release 不一致。"
            case .digestMismatch: return "下载的 DMG 文件 SHA-256 校验失败。"
            }
        }
    }
}
