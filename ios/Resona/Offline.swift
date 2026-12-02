import Foundation
import CryptoKit
import SwiftUI
import Darwin
import ImageIO
#if os(iOS)
import UIKit
#else
import AppKit
#endif

final class ArtworkCache: @unchecked Sendable {
    static let shared = ArtworkCache()
    private let cache = NSCache<NSString, PlatformImage>()
    private let lock = NSLock()
    private var inFlight: [String: Task<PlatformImage?, Never>] = [:]

    private init() {
        cache.countLimit = 150
        cache.totalCostLimit = 64 * 1024 * 1024
    }

    @discardableResult
    private func withLock<T>(_ work: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return work()
    }

    func cached(for key: String) -> PlatformImage? {
        cache.object(forKey: key as NSString)
    }

    func load(
        key: String,
        localURLs: [URL],
        remoteURL: URL?,
        token: String?,
        maxPixelSize: Int
    ) async -> PlatformImage? {
        if let hit = cache.object(forKey: key as NSString) { return hit }
        let task: Task<PlatformImage?, Never> = withLock {
            if let existing = inFlight[key] { return existing }
            let created = Task<PlatformImage?, Never>.detached(priority: .utility) { [self] in
                defer { self.withLock { self.inFlight.removeValue(forKey: key) } }
                for url in localURLs {
                    if let (image, cost) = Self.decodeThumbnail(fileURL: url, maxPixelSize: maxPixelSize) {
                        self.cache.setObject(image, forKey: key as NSString, cost: cost)
                        return image
                    }
                }
                guard let remoteURL else { return nil }
                var req = URLRequest(url: remoteURL)
                if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
                guard let (data, resp) = try? await URLSession.shared.data(for: req),
                      let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                      let (image, cost) = Self.decodeThumbnail(data: data, maxPixelSize: maxPixelSize) else {
                    return nil
                }
                self.cache.setObject(image, forKey: key as NSString, cost: cost)
                return image
            }
            inFlight[key] = created
            return created
        }
        return await task.value
    }

    private static func decodeThumbnail(fileURL: URL, maxPixelSize: Int) -> (PlatformImage, Int)? {
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else { return nil }
        return thumbnail(from: source, maxPixelSize: maxPixelSize)
    }

    private static func decodeThumbnail(data: Data, maxPixelSize: Int) -> (PlatformImage, Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return thumbnail(from: source, maxPixelSize: maxPixelSize)
    }

    private static func thumbnail(from source: CGImageSource, maxPixelSize: Int) -> (PlatformImage, Int)? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(64, maxPixelSize)
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let cost = cgImage.bytesPerRow * cgImage.height
        #if os(iOS)
        return (UIImage(cgImage: cgImage), cost)
        #else
        return (NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height)), cost)
        #endif
    }
}

struct OfflineStore: Sendable {
    static let shared = OfflineStore(root: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent(Bundle.main.bundleIdentifier ?? "app.resona", isDirectory: true)
        .appendingPathComponent("Downloads", isDirectory: true))
    let root: URL

    init(root: URL) {
        self.root = root
        Self.sweepStaleDownloads(at: root)
    }

    static func sweepStaleDownloads(at root: URL) {
        guard let items = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        for item in items where item.lastPathComponent.hasPrefix(".download-") {
            try? FileManager.default.removeItem(at: item)
        }
    }

    private func directory(_ id: String) -> URL? {
        guard id.count == 64, id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return root.appendingPathComponent(id, isDirectory: true)
    }

    private func audioName(_ track: Track) -> String {
        let formats = ["mp3", "flac", "m4a", "aac", "ogg", "opus", "wav", "aiff", "alac", "wma"]
        return "audio." + (formats.contains(track.format.lowercased()) ? track.format.lowercased() : "bin")
    }

    func audio(_ track: Track) -> URL? {
        guard let dir = directory(track.id) else { return nil }
        let url = dir.appendingPathComponent(audioName(track))
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("track.json")),
              let saved = try? JSONDecoder().decode(Track.self, from: data),
              saved.id == track.id, saved.hashAlgorithm == track.hashAlgorithm, saved.contentHash == track.contentHash,
              let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 else { return nil }
        if let expected = try? String(contentsOf: dir.appendingPathComponent("audio.bytes"), encoding: .utf8),
           Int(expected) != size { return nil }
        return url
    }

    func sidecar(_ id: String, name: String) -> URL? {
        guard ["cover", "lyrics"].contains(name), let dir = directory(id) else { return nil }
        let url = dir.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func tracks() throws -> [Track] {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).compactMap { dir in
            guard directory(dir.lastPathComponent) != nil,
                  let data = try? Data(contentsOf: dir.appendingPathComponent("track.json")),
                  let track = try? JSONDecoder().decode(Track.self, from: data),
                  track.id == dir.lastPathComponent, audio(track) != nil else { return nil }
            return track
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    // Track identity and the audio content digest are separate for remote sources.
    func save(_ track: Track, temporary: URL, cover: Data?, lyrics: Data?) throws {
        guard let dir = directory(track.id) else { throw APIError.message("下载歌曲标识无效") }
        let input = try FileHandle(forReadingFrom: temporary)
        defer { try? input.close() }
        var sha256 = SHA256()
        var sha1 = Insecure.SHA1()
        let algorithm = track.hashAlgorithm ?? "sha256"
        let expected = track.contentHash ?? track.id
        guard algorithm == "sha256" || algorithm == "sha1" else {
            throw APIError.message("服务器未提供可用的下载校验值")
        }
        while let chunk = try input.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            if algorithm == "sha1" { sha1.update(data: chunk) }
            else { sha256.update(data: chunk) }
        }
        let actual = algorithm == "sha1"
            ? sha1.finalize().map({ String(format: "%02x", $0) }).joined()
            : sha256.finalize().map({ String(format: "%02x", $0) }).joined()
        guard actual == expected.lowercased() else {
            throw APIError.message("下载文件校验失败，请重试")
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let staging = root.appendingPathComponent(".download-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        try FileManager.default.copyItem(at: temporary, to: staging.appendingPathComponent(audioName(track)))
        let size = try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        try String(size).write(to: staging.appendingPathComponent("audio.bytes"), atomically: true, encoding: .utf8)
        try cover?.write(to: staging.appendingPathComponent("cover"), options: .atomic)
        try lyrics?.write(to: staging.appendingPathComponent("lyrics"), options: .atomic)
        try JSONEncoder().encode(track).write(to: staging.appendingPathComponent("track.json"), options: .atomic)
        if audio(track) != nil { return }
        try publish(staging, to: dir)
    }

    func publish(_ staging: URL, to destination: URL) throws {
        if FileManager.default.fileExists(atPath: destination.path) {
            // Exchange complete directories atomically; staging then contains the old download.
            guard renamex_np(staging.path, destination.path, UInt32(RENAME_SWAP)) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        } else {
            try FileManager.default.moveItem(at: staging, to: destination)
        }
    }

    func remove(_ track: Track) throws {
        guard let dir = directory(track.id) else { throw APIError.message("下载歌曲标识无效") }
        try FileManager.default.removeItem(at: dir)
    }

    func updateFavorite(_ id: String, favorite: Bool) throws {
        guard let dir = directory(id),
              let data = try? Data(contentsOf: dir.appendingPathComponent("track.json")),
              var saved = try? JSONDecoder().decode(Track.self, from: data),
              saved.id == id,
              audio(saved) != nil else { return }
        saved.favorite = favorite
        let metadata = dir.appendingPathComponent("track.json")
        try JSONEncoder().encode(saved).write(to: metadata, options: .atomic)
    }

    func fetch(_ track: Track, session: Session) async throws -> Bool {
        var request = URLRequest(url: session.server.appendingPathComponent("api/v1/tracks/\(track.id)/stream"))
        request.timeoutInterval = 120
        request.setValue("Bearer \(session.token)", forHTTPHeaderField: "Authorization")
        let (temporary, response) = try await URLSession.shared.download(for: request)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Task.checkCancellation()
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw APIError.message("下载失败，请检查服务器登录") }
        let cover = await sidecarData("cover", track: track, session: session)
        let lyrics = await sidecarData("lyrics", track: track, session: session)
        try Task.checkCancellation()
        try await Task.detached(priority: .utility) {
            try save(track, temporary: temporary, cover: cover, lyrics: lyrics)
        }.value
        return (track.artwork == nil || cover != nil) && lyrics != nil
    }

    private func sidecarData(_ name: String, track: Track, session: Session) async -> Data? {
        if name == "cover" && track.artwork == nil { return nil }
        var request = URLRequest(url: session.server.appendingPathComponent("api/v1/tracks/\(track.id)/\(name)"))
        request.timeoutInterval = 20
        request.setValue("Bearer \(session.token)", forHTTPHeaderField: "Authorization")
        guard !Task.isCancelled, let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return data
    }
}

@MainActor
final class PlaybackCache: ObservableObject {
    static let shared = PlaybackCache(root: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent(Bundle.main.bundleIdentifier ?? "app.resona", isDirectory: true)
        .appendingPathComponent("Playback", isDirectory: true))
    @Published private(set) var bytes: Int64 = 0
    @Published private(set) var clearing = false
    @Published private(set) var message: String?
    private let root: URL
    let maxBytes: Int64
    private(set) var identity: Session?
    private(set) var store: OfflineStore?
    private var pending: [String: Task<Void, Never>] = [:]
    private var tail: Task<Void, Never>?
    private var generation = 0
    private var favorites: [String: Bool] = [:]

    init(root: URL, maxBytes: Int64 = 2 * 1024 * 1024 * 1024) {
        self.root = root
        self.maxBytes = maxBytes
        if let data = try? Data(contentsOf: root.appendingPathExtension("identity.json")),
           let saved = try? JSONDecoder().decode(Session.self, from: data) {
            activate(saved)
        }
    }

    func activate(_ session: Session) {
        let scope = SHA256.hash(data: Data((session.server.absoluteString + "\0" + session.username).utf8))
            .map { String(format: "%02x", $0) }.joined()
        let scoped = root.appendingPathComponent(scope, isDirectory: true)
        guard store?.root != scoped else { return }
        let identity = Session(server: session.server, username: session.username, token: "")
        do {
            try FileManager.default.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(identity).write(to: root.appendingPathExtension("identity.json"), options: .atomic)
        } catch {
            message = "无法保存本机缓存账户：\(error.localizedDescription)"
        }
        self.identity = identity
        store = OfflineStore(root: scoped)
    }

    nonisolated private static func evictLRU(at root: URL, limit: Int64, keeping keepID: String) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        struct Entry {
            let id: String
            let url: URL
            let size: Int64
            let mtime: Date
        }
        var total: Int64 = 0
        var entries: [Entry] = []
        for dir in items {
            let values = try? dir.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey])
            guard values?.isDirectory == true else { continue }
            let id = dir.lastPathComponent
            var size: Int64 = 0
            var latest = values?.contentModificationDate ?? .distantPast
            if let children = fm.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]) {
                for case let file as URL in children {
                    if let fv = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                       fv.isRegularFile == true {
                        size += Int64(fv.fileSize ?? 0)
                        if let d = fv.contentModificationDate, d > latest { latest = d }
                    }
                }
            }
            total += size
            if id != keepID {
                entries.append(Entry(id: id, url: dir, size: size, mtime: latest))
            }
        }
        guard total > limit else { return }
        entries.sort { $0.mtime < $1.mtime }
        for entry in entries {
            guard total > limit else { break }
            if (try? fm.removeItem(at: entry.url)) != nil {
                total -= entry.size
            }
        }
    }

    private func evictIfNeeded(keeping keepID: String) async {
        guard let root = store?.root, maxBytes > 0 else { return }
        let limit = maxBytes
        await Task.detached(priority: .utility) {
            Self.evictLRU(at: root, limit: limit, keeping: keepID)
        }.value
    }

    func audio(_ track: Track) -> URL? {
        guard let url = store?.audio(track) else { return nil }
        let now = Date()
        try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: url.path)
        try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: url.deletingLastPathComponent().path)
        return url
    }

    func start(_ track: Track, session: Session) {
        guard !clearing else { return }
        activate(session)
        guard let store, store.audio(track) == nil else { return }
        let key = store.root.path + "/" + track.id
        guard pending[key] == nil else { return }
        let generation = generation
        let previous = tail
        let task = Task {
            defer { pending[key] = nil }
            do {
                if let previous { await previous.value }
                try Task.checkCancellation()
                _ = try await store.fetch(track, session: session)
                if let favorite = favorites[key] {
                    try store.updateFavorite(track.id, favorite: favorite)
                }
                guard !Task.isCancelled, generation == self.generation else { return }
                await evictIfNeeded(keeping: track.id)
                await refreshSize()
            } catch {
                if !Task.isCancelled {
                    message = "播放缓存未完成，下次播放将重试。\(error.localizedDescription)"
                }
            }
        }
        pending[key] = task
        tail = task
    }

    func updateFavorite(_ track: Track) throws {
        guard let store else { return }
        favorites[store.root.path + "/" + track.id] = track.favorite
        try store.updateFavorite(track.id, favorite: track.favorite)
    }

    func refreshSize() async {
        let root = root
        let generation = generation
        let size = await Task.detached(priority: .utility) {
            let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
            let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys)
            var total: Int64 = 0
            while let file = files?.nextObject() as? URL {
                if let values = try? file.resourceValues(forKeys: Set(keys)), values.isRegularFile == true {
                    total += Int64(values.fileSize ?? 0)
                }
            }
            return total
        }.value
        if generation == self.generation { bytes = size }
    }

    func clear() async {
        guard !clearing else { return }
        clearing = true
        generation += 1
        message = nil
        defer { clearing = false }
        let tasks = Array(pending.values)
        tasks.forEach { $0.cancel() }
        // Wait for any integrity check / atomic save before removing the cache.
        for task in tasks { await task.value }
        tail = nil
        do {
            let root = root
            try await Task.detached(priority: .utility) {
                if FileManager.default.fileExists(atPath: root.path) {
                    try FileManager.default.removeItem(at: root)
                }
            }.value
            bytes = 0
            message = "播放缓存已清理，手动下载的音乐已保留。"
        } catch { message = "清理缓存失败：\(error.localizedDescription)" }
    }
}
