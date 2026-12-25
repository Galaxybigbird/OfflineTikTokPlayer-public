import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import PlayerCore

actor OneDriveClient {
    private struct GraphFailure: LocalizedError {
        let statusCode: Int
        var errorDescription: String? {
            statusCode == 404 ? "This file is no longer available in OneDrive." : "OneDrive request failed (\(statusCode))."
        }
    }
    struct CatalogSyncStamp: Codable, Equatable, Sendable {
        let libraryID: String
        let catalogETag: String?
        let qualityETag: String?
        var elevitalityETag: String? = nil

        // Older releases cached the course ETag but dropped unknown lesson
        // timings. Refresh just that outline once, even if its ETag matches.
        private enum CodingKeys: String, CodingKey {
            case libraryID, catalogETag, qualityETag
            case elevitalityETag = "timedCourseETag"
        }
    }

    enum CatalogSyncResult: Sendable {
        case unchanged
        case updated(LibraryCatalog, stamp: CatalogSyncStamp?)
    }

    private let account: MicrosoftAccount
    private let session: URLSession
    private let cache = AssetURLCache(ttl: 180)

    private static func makeDefaultSession() -> URLSession {
        let configuration = URLSessionConfiguration.default
        configuration.httpMaximumConnectionsPerHost = 6
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 60
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }

    private nonisolated static func withReleasePool<T>(_ body: () throws -> T) rethrows -> T {
        #if canImport(ObjectiveC)
        return try autoreleasepool(invoking: body)
        #else
        return try body()
        #endif
    }

    init(account: MicrosoftAccount, session: URLSession? = nil) {
        self.account = account
        self.session = session ?? Self.makeDefaultSession()
    }

    private func graph(_ path: String, query: [URLQueryItem] = [], method: String = "GET", body: Data? = nil,
                       forceTokenRefresh: Bool = false) async throws -> Data {
        guard var components = URLComponents(string: "https://graph.microsoft.com/v1.0" + path) else {
            throw AppError.message("Invalid OneDrive request URL.")
        }
        components.queryItems = query.isEmpty ? nil : query
        guard let requestURL = components.url else {
            throw AppError.message("Invalid OneDrive request URL.")
        }
        for attempt in 0..<3 {
            var request = URLRequest(url: requestURL)
            request.timeoutInterval = 15
            if forceTokenRefresh { request.cachePolicy = .reloadIgnoringLocalCacheData }
            request.httpMethod = method; request.httpBody = body
            if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
            request.setValue("Bearer " + (try await account.token(forceRefresh: forceTokenRefresh || attempt > 0)),
                             forHTTPHeaderField: "Authorization")
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw AppError.message("OneDrive returned no response.") }
            if http.statusCode == 401, attempt == 0 { continue }
            if [429, 503].contains(http.statusCode), attempt < 2 {
                let delay = min(10, max(1, Double(http.value(forHTTPHeaderField: "Retry-After") ?? "2") ?? 2))
                try await Task.sleep(for: .seconds(delay)); continue
            }
            guard (200..<300).contains(http.statusCode) else {
                throw GraphFailure(statusCode: http.statusCode)
            }
            return data
        }
        throw AppError.message("OneDrive is busy. Try again shortly.")
    }

    private nonisolated func segment(_ text: String) throws -> String {
        guard !text.isEmpty, text != ".", text != "..",
              let value = text.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/%?#"))) else {
            throw AppError.message("Invalid OneDrive item identity.")
        }
        return value
    }

    func clearURLCache() async {
        await cache.clear()
    }

    func clearTransientCaches() {
        qualityIndex = nil
    }

    func downloadURL(_ asset: AssetReference, forceRefresh: Bool = false) async throws -> URL {
        try await cache.resolve(asset, forceRefresh: forceRefresh) { [self] ref in
            let path = try "/drives/" + segment(ref.driveID) + "/items/" + segment(ref.itemID)
            // Personal OneDrive can omit the download annotation under a field filter.
            // Graph can return metadata from a token whose content links no longer play.
            let data = try await graph(path, forceTokenRefresh: forceRefresh)
            let item = try JSONDecoder().decode(DriveItem.self, from: data)
            guard let url = item.downloadURL, url.scheme == "https" else { throw AppError.message("OneDrive did not provide a playable download link.") }
            return url
        }
    }

    func catalog() async throws -> LibraryCatalog {
        switch try await catalogUpdate(existing: nil, stamp: nil) {
        case .updated(let catalog, _): return catalog
        case .unchanged: throw AppError.message("The catalog download was interrupted. Try Refresh again.")
        }
    }

    func catalogUpdate(existing: LibraryCatalog?, stamp: CatalogSyncStamp?) async throws -> CatalogSyncResult {
        let children = try JSONDecoder().decode(Children.self, from: await graph("/me/drive/special/approot/children"))
        guard let item = children.value.first(where: { $0.name == "catalog.json" }), let url = item.downloadURL, url.scheme == "https" else {
            throw AppError.message("Upload your selected playlist from the Windows helper first.")
        }
        let quality = children.value.first(where: { $0.name == "stream-quality-v1.json" })
        let catalogMatchesStamp = existing != nil && item.eTag != nil
            && stamp?.libraryID == existing?.libraryID && stamp?.catalogETag == item.eTag
        let qualityMatchesStamp: Bool
        if let quality {
            qualityMatchesStamp = quality.eTag != nil && stamp?.qualityETag == quality.eTag
        } else {
            qualityMatchesStamp = stamp?.qualityETag == nil
        }
        let course = children.value.first { $0.name == Elevitality.catalogName }
        let courseMatchesStamp = course.map { $0.eTag != nil && $0.eTag == stamp?.elevitalityETag }
            ?? (stamp?.elevitalityETag == nil)
        if catalogMatchesStamp && qualityMatchesStamp && courseMatchesStamp {
            return .unchanged
        }

        // An update to course lessons alone should not download or strip the
        // playback enhancements of the much larger TikTok catalog.
        if catalogMatchesStamp && qualityMatchesStamp, let existing, let course {
            let index = try await readElevitality(course)
            let updated = try existing.replacingElevitality(with: index)
            var next = stamp
            next?.elevitalityETag = course.eTag
            return .updated(updated, stamp: next)
        }

        let baseCatalog: LibraryCatalog
        if catalogMatchesStamp, let existing {
            baseCatalog = existing.withoutLocalItemsOrStreamEnhancements()
        } else {
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                throw AppError.message("The catalog download was interrupted. Try Refresh again.")
            }
            baseCatalog = try Self.withReleasePool { try LibraryCatalog.decode(data) }
        }

        // The quality worker never rewrites the importer's catalog. A stale,
        // unavailable or mismatched index must leave the original library usable.
        let (merged, appliedQualityETag) = await withStreamQuality(baseCatalog, item: quality, existing: existing)
        var finalCatalog = merged
        var courseTag: String?
        if let course {
            do {
                let index: LibraryCatalog
                if courseMatchesStamp, let existing, existing.libraryID == merged.libraryID,
                   !existing.elevitalitySections.isEmpty {
                    index = try existing.elevitalitySnapshot()
                } else {
                    index = try await readElevitality(course)
                }
                finalCatalog = try merged.replacingElevitality(with: index)
                courseTag = course.eTag
            } catch {
                // Keep the last usable outline and retry on the next refresh.
                // A broken optional file must not block TikTok or change accounts.
                if let existing, existing.libraryID == merged.libraryID,
                   let previous = try? existing.elevitalitySnapshot(),
                   let preserved = try? merged.replacingElevitality(with: previous) {
                    finalCatalog = preserved
                }
            }
        }
        let nextStamp = item.eTag.map {
            CatalogSyncStamp(libraryID: merged.libraryID, catalogETag: $0, qualityETag: appliedQualityETag,
                             elevitalityETag: courseTag)
        }
        return .updated(finalCatalog, stamp: nextStamp)
    }

    private func readElevitality(_ item: DriveItem) async throws -> LibraryCatalog {
        guard let size = item.size, (1...10 * 1024 * 1024).contains(size),
              let url = item.downloadURL, url.scheme == "https", url.user == nil, url.password == nil else {
            throw AppError.message("The Elevitality course outline is invalid. Sync it again from the PC helper.")
        }
        // Do not send the Graph Authorization header to the content host.
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count == size else {
            throw AppError.message("The Elevitality outline could not be loaded. Pull down to retry.")
        }
        return try Self.withReleasePool { try LibraryCatalog.decode(data) }
    }

    private func withStreamQuality(_ catalog: LibraryCatalog, item: DriveItem?,
                                   existing: LibraryCatalog?) async -> (LibraryCatalog, String?) {
        guard let item, let url = item.downloadURL, url.scheme == "https",
              let size = item.size, (1...10 * 1024 * 1024).contains(size) else {
            return (catalog, nil)
        }
        if let cached = qualityIndex, let etag = item.eTag, cached.etag == etag,
           cached.itemID == item.id, cached.libraryID == catalog.libraryID {
            let merged = (try? cached.index.applying(to: catalog)) ?? catalog
            return (merged, etag)
        }
        // Only build the fallback catalog if fetching/decoding the new quality index fails,
        // avoiding holding four simultaneous 4,500-item catalogs in RAM during sync.
        func fallbackCatalog() -> LibraryCatalog {
            qualityIndex.flatMap { cached in
                cached.itemID == item.id && cached.libraryID == catalog.libraryID ? (try? cached.index.applying(to: catalog)) : nil
            } ?? existing.map { catalog.preservingStreamEnhancements(from: $0) } ?? catalog
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200, data.count == size else {
            return (fallbackCatalog(), nil)
        }
        // Decode the replacement index without retaining a stale copy on the happy path.
        let decoded = Self.withReleasePool { try? JSONDecoder().decode(StreamQualityIndex.self, from: data) }
        guard let index = decoded, let merged = try? index.applying(to: catalog) else {
            return (fallbackCatalog(), nil)
        }
        qualityIndex = nil
        if let etag = item.eTag { qualityIndex = (item.id, catalog.libraryID, etag, index) }
        return (merged, item.eTag)
    }

    /// Ask the PC that owns the TikTok session; never move that session to the phone.
    func requestTikTokRefresh(libraryID: String, wait: Duration = .seconds(120), pollEvery: Duration = .seconds(3)) async throws -> String {
        guard !libraryID.isEmpty, !libraryID.hasPrefix("local:") else {
            throw AppError.message("Connect your private OneDrive library first.")
        }
        let request = ImportRequest(libraryId: libraryID, requestedAt: Date().timeIntervalSince1970)
        let content = try JSONEncoder().encode(request)
        struct WrittenFile: Decodable { let size: Int }
        let written = try JSONDecoder().decode(WrittenFile.self, from: await graph(
            "/me/drive/special/approot:/refresh-request.json:/content", method: "PUT", body: content))
        guard written.size == content.count else { throw AppError.message("OneDrive did not confirm the TikTok check request. Try again.") }
        let deadline = ContinuousClock.now.advanced(by: wait)
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if let data = try await refreshReply(), let reply = try? JSONDecoder().decode(ImportStatus.self, from: data),
               reply.version == 1, reply.requestId == request.requestId, reply.libraryId == libraryID,
               reply.requestedAt == request.requestedAt, reply.updatedAt.isFinite,
               reply.updatedAt >= request.requestedAt - 300, reply.updatedAt <= Date().timeIntervalSince1970 + 300 {
                if reply.phase == "completed", let count = reply.newItems, (0...1_000_000).contains(count) {
                    return count == 0 ? "TikTok checked. No new videos found." : "Imported \(count) new video\(count == 1 ? "" : "s") from TikTok."
                }
                if reply.phase == "failed" {
                    let reason = String((reply.error ?? "Retry in the Windows helper.").prefix(700))
                        .replacingOccurrences(of: "https?://\\S+", with: "[service URL]", options: .regularExpression)
                    throw AppError.message("TikTok check did not finish: " + reason)
                }
            }
            try await Task.sleep(for: max(.zero, min(pollEvery, ContinuousClock.now.duration(to: deadline))))
        }
        return "TikTok check queued for your PC. Keep the helper running and your PC awake; reopen the app after it finishes."
    }

    private func refreshReply() async throws -> Data? {
        let data: Data
        do { data = try await graph("/me/drive/special/approot:/refresh-status.json") }
        catch let error as GraphFailure where error.statusCode == 404 { return nil }
        let item = try JSONDecoder().decode(DriveItem.self, from: data)
        guard let size = item.size, (1...8192).contains(size), let url = item.downloadURL, url.scheme == "https" else {
            throw AppError.message("The helper's refresh reply is invalid. Retry in the Windows helper.")
        }
        var download = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        download.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        let (content, response) = try await session.data(for: download)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, content.count <= 8192 else {
            throw AppError.message("The helper's refresh reply could not be read. Try again shortly.")
        }
        return content
    }

    private struct ImportRequest: Encodable {
        let version = 1
        let requestId = UUID().uuidString
        let libraryId: String
        let requestedAt: Double
    }
    private struct ImportStatus: Decodable {
        let version: Int
        let requestId: String
        let libraryId: String
        let requestedAt: Double
        let updatedAt: Double
        let phase: String
        let newItems: Int?
        let error: String?
    }

    func quota() async throws -> String {
        struct Drive: Decodable { struct Quota: Decodable { let remaining: Int64? }; let quota: Quota? }
        do {
            let drive = try JSONDecoder().decode(Drive.self, from: await graph("/me/drive", query: [URLQueryItem(name: "$select", value: "quota")]))
            guard let remaining = drive.quota?.remaining else { return "Capacity is reported by OneDrive." }
            return ByteCountFormatter.string(fromByteCount: remaining, countStyle: .file) + " available in OneDrive"
        } catch let error as GraphFailure where error.statusCode == 403 {
            // The app-folder grant does not always expose drive-level capacity.
            return "Capacity is reported by OneDrive. Your private library is connected."
        }
    }

    private struct Children: Decodable { let value: [DriveItem] }
    private var qualityIndex: (itemID: String, libraryID: String, etag: String, index: StreamQualityIndex)?
    private struct DriveItem: Decodable {
        let id: String
        let name: String?
        let downloadURL: URL?
        let size: Int?
        let eTag: String?
        enum CodingKeys: String, CodingKey { case id, name, size, eTag, downloadURL = "@microsoft.graph.downloadUrl" }
    }
}
