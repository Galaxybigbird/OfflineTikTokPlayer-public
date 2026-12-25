import Foundation

public enum CatalogError: Error, LocalizedError {
    case invalid(String)
    public var errorDescription: String? {
        switch self { case .invalid(let reason): return reason }
    }
}

public struct AssetReference: Codable, Hashable, Sendable {
    public let driveID: String
    public let itemID: String
    public let fileName: String
    public let byteSize: Int64
    public let sha256: String
    public let contentType: String
    enum CodingKeys: String, CodingKey {
        case driveID = "driveId", itemID = "itemId", fileName, byteSize, sha256, contentType
    }

    public init(driveID: String, itemID: String, fileName: String, byteSize: Int64, sha256: String, contentType: String) {
        self.driveID = driveID; self.itemID = itemID; self.fileName = fileName
        self.byteSize = byteSize; self.sha256 = sha256; self.contentType = contentType
    }

    public func validate() throws {
        guard !driveID.isEmpty, !itemID.isEmpty, byteSize > 0, !fileName.isEmpty,
              !fileName.contains("/"), !fileName.contains("\\"), fileName != ".", fileName != "..",
              sha256.utf8.count == 64,
              sha256.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }) else {
            throw CatalogError.invalid("Invalid asset identity, path, size or checksum.")
        }
    }
}

public struct MediaRecord: Codable, Hashable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable { case video, slideshow }
    public enum Status: String, Codable, Sendable { case ready, pending, unavailable }
    public let id: String
    public var title: String
    public var creator: String
    public var sourceURL: String
    public var duration: Double
    public var kind: Kind
    public var status: Status
    public var asset: AssetReference?
    public var original: AssetReference?
    public var artwork: AssetReference?
    public var audioLoudness: AudioLoudness?
    public var streamEnhancement: StreamEnhancement?
    public var lessonIntro: LessonIntro?
    public var normalizationGainDB: Double? { audioLoudness?.normalizationGainDB(for: asset) }
    public var preferredStream: AssetReference? {
        streamEnhancement.flatMap { $0.matches(asset) ? $0.asset : nil } ?? asset
    }

    public func hasMasteredAudio(for reference: AssetReference?) -> Bool {
        guard let value = streamEnhancement, value.matches(asset) else { return false }
        return value.audioMastered && value.asset == reference
    }

    public var tiktokPostURL: URL? {
        guard var link = URLComponents(string: sourceURL), link.scheme?.lowercased() == "https",
              let host = link.host?.lowercased(), host == "www.tiktok.com" || host == "tiktok.com",
              link.user == nil, link.password == nil, link.port == nil else { return nil }

        let path = link.path
        let postPath = path.hasSuffix("/") ? path.dropLast() : path[...]
        let parts = postPath.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0].isEmpty, parts[1].hasPrefix("@"), parts[1].count > 1,
              parts[2] == "video" || parts[2] == "photo", parts[3] == id,
              !id.isEmpty, id.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }

        link.query = nil
        link.fragment = nil
        return link.url
    }

    public init(id: String, title: String, creator: String = "", sourceURL: String = "", duration: Double = 0,
                kind: Kind = .video, status: Status = .pending, asset: AssetReference? = nil,
                original: AssetReference? = nil, artwork: AssetReference? = nil, audioLoudness: AudioLoudness? = nil,
                streamEnhancement: StreamEnhancement? = nil) {
        self.id = id; self.title = title; self.creator = creator; self.sourceURL = sourceURL
        self.duration = duration; self.kind = kind; self.status = status
        self.asset = asset; self.original = original; self.artwork = artwork
        self.audioLoudness = audioLoudness
        self.streamEnhancement = streamEnhancement
    }
}

public struct StreamEnhancement: Codable, Hashable, Sendable {
    public let version: Int
    public let sourceSHA256: String
    public let asset: AssetReference
    public let audioMastered: Bool

    public init(version: Int = 1, sourceSHA256: String, asset: AssetReference, audioMastered: Bool) {
        self.version = version; self.sourceSHA256 = sourceSHA256; self.asset = asset; self.audioMastered = audioMastered
    }

    public func matches(_ source: AssetReference?) -> Bool {
        guard let source, version == 1, source.sha256 == sourceSHA256, asset.sha256 != source.sha256,
              asset.driveID == source.driveID, asset.contentType == "video/mp4" else { return false }
        return (try? asset.validate()) != nil
    }
}

public struct StreamQualityIndex: Decodable, Sendable {
    let version: Int
    let libraryId: String
    let items: [String: StreamEnhancement]

    public func applying(to catalog: LibraryCatalog) throws -> LibraryCatalog {
        guard version == 1, libraryId == catalog.libraryID else { return catalog }
        var changed = false
        let media = catalog.media.map { original -> MediaRecord in
            guard original.status == .ready, let enhancement = items[original.id], enhancement.matches(original.asset) else {
                return original
            }
            if original.streamEnhancement == enhancement { return original }
            changed = true
            var item = original
            item.streamEnhancement = enhancement
            return item
        }
        guard changed else { return catalog }
        return LibraryCatalog(validatedLibraryID: catalog.libraryID, media: media, playlists: catalog.playlists,
                              updatedAt: catalog.updatedAt, schemaVersion: catalog.schemaVersion)
    }
}

public struct PlaylistRecord: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public var name: String
    public var itemIDs: [String]
    enum CodingKeys: String, CodingKey { case id, name, itemIDs = "itemIds" }
    public init(id: String, name: String, itemIDs: [String]) {
        self.id = id; self.name = name; self.itemIDs = itemIDs
    }
}

private final class CatalogSearchIndex: @unchecked Sendable {
    private let lock = NSLock()
    private var terms: [String: String]?

    func terms(for media: [MediaRecord]) -> [String: String] {
        lock.lock()
        if let cached = terms {
            lock.unlock()
            return cached
        }
        lock.unlock()
        var built: [String: String] = [:]
        built.reserveCapacity(media.count)
        for item in media {
            built[item.id] = (item.title + " " + item.creator)
                .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        }
        lock.lock()
        if let cached = terms {
            lock.unlock()
            return cached
        }
        terms = built
        lock.unlock()
        return built
    }

    func clear() {
        lock.lock()
        terms = nil
        lock.unlock()
    }
}

public struct LibraryCatalog: Codable, Sendable {
    public let schemaVersion: Int
    public let libraryID: String
    public let updatedAt: String
    public let media: [MediaRecord]
    public let playlists: [PlaylistRecord]
    public let mediaByID: [String: MediaRecord]
    public let libraryVideoCount: Int
    private let searchIndex = CatalogSearchIndex()
    enum CodingKeys: String, CodingKey {
        case schemaVersion, libraryID = "libraryId", updatedAt, media, playlists
    }

    public init(libraryID: String, media: [MediaRecord], playlists: [PlaylistRecord],
                updatedAt: String = ISO8601DateFormatter().string(from: Date()), schemaVersion: Int = 1) throws {
        guard schemaVersion == 1 else { throw CatalogError.invalid("Unsupported library version.") }
        var byID: [String: MediaRecord] = [:]
        byID.reserveCapacity(media.count)
        guard !libraryID.isEmpty, !updatedAt.isEmpty else {
            throw CatalogError.invalid("Library contains missing or duplicate identities.")
        }
        for item in media {
            guard !item.id.isEmpty, byID[item.id] == nil else {
                throw CatalogError.invalid("Library contains missing or duplicate identities.")
            }
            guard item.duration.isFinite, item.duration >= 0, item.status != .ready || item.asset != nil else {
                throw CatalogError.invalid("Ready media needs a complete asset and valid duration.")
            }
            try item.asset?.validate(); try item.original?.validate(); try item.artwork?.validate()
            byID[item.id] = item
        }
        var playlistIDs = Set<String>()
        playlistIDs.reserveCapacity(playlists.count)
        for playlist in playlists {
            guard !playlist.id.isEmpty, playlistIDs.insert(playlist.id).inserted else {
                throw CatalogError.invalid("Library contains missing or duplicate identities.")
            }
            var seenItems = Set<String>()
            seenItems.reserveCapacity(playlist.itemIDs.count)
            for itemID in playlist.itemIDs {
                guard byID[itemID] != nil, seenItems.insert(itemID).inserted else {
                    throw CatalogError.invalid("Playlist contains duplicate or missing media.")
                }
            }
        }
        self.schemaVersion = schemaVersion; self.libraryID = libraryID; self.updatedAt = updatedAt
        self.media = media; self.playlists = playlists
        mediaByID = byID
        libraryVideoCount = media.count - media.count(where: \.isElevitalityLesson)
    }

    fileprivate init(validatedLibraryID: String, media: [MediaRecord], playlists: [PlaylistRecord],
                     updatedAt: String, schemaVersion: Int) {
        self.schemaVersion = schemaVersion; self.libraryID = validatedLibraryID; self.updatedAt = updatedAt
        self.media = media; self.playlists = playlists
        var byID: [String: MediaRecord] = [:]
        byID.reserveCapacity(media.count)
        for item in media { byID[item.id] = item }
        mediaByID = byID
        libraryVideoCount = media.count - media.count(where: \.isElevitalityLesson)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(libraryID: c.decode(String.self, forKey: .libraryID),
                      media: c.decode([MediaRecord].self, forKey: .media),
                      playlists: c.decode([PlaylistRecord].self, forKey: .playlists),
                      updatedAt: c.decode(String.self, forKey: .updatedAt),
                      schemaVersion: c.decode(Int.self, forKey: .schemaVersion))
    }

    public static func decode(_ data: Data) throws -> LibraryCatalog { try JSONDecoder().decode(Self.self, from: data) }

    /// Release cached search-folding strings under memory pressure or backgrounding.
    /// The index rebuilds lazily on the next search query.
    public func clearSearchIndex() {
        searchIndex.clear()
    }

    /// Preserve verified stream enhancements from a prior catalog when a refresh
    /// could not fetch the optional quality index transiently.
    public func preservingStreamEnhancements(from previous: LibraryCatalog) -> LibraryCatalog {
        guard libraryID == previous.libraryID, !previous.media.isEmpty else { return self }
        var changed = false
        let updated = media.map { original -> MediaRecord in
            guard original.status == .ready, original.streamEnhancement == nil,
                  let prior = previous.mediaByID[original.id]?.streamEnhancement,
                  prior.matches(original.asset) else {
                return original
            }
            changed = true
            var item = original
            item.streamEnhancement = prior
            return item
        }
        guard changed else { return self }
        return LibraryCatalog(validatedLibraryID: libraryID, media: updated, playlists: playlists,
                              updatedAt: updatedAt, schemaVersion: schemaVersion)
    }

    /// Return only the cloud portion of the catalog with stream enhancements
    /// cleared so a fresh quality index can be applied without duplicating
    /// locally imported items or retaining removed enhancements.
    public func withoutLocalItemsOrStreamEnhancements() -> LibraryCatalog {
        let cloudMedia: [MediaRecord] = media.compactMap { item in
            guard !item.id.hasPrefix("local:"), !item.isElevitalityLesson else { return nil }
            var copy = item
            copy.streamEnhancement = nil
            return copy
        }
        let cloudIDs = Set(cloudMedia.map(\.id))
        let cloudPlaylists: [PlaylistRecord] = playlists.compactMap { playlist in
            guard !playlist.id.hasPrefix("local:"), !playlist.isElevitalitySection else { return nil }
            let filtered = playlist.itemIDs.filter { cloudIDs.contains($0) }
            if filtered.count == playlist.itemIDs.count { return playlist }
            return PlaylistRecord(id: playlist.id, name: playlist.name, itemIDs: filtered)
        }
        return LibraryCatalog(validatedLibraryID: libraryID, media: cloudMedia, playlists: cloudPlaylists,
                              updatedAt: updatedAt, schemaVersion: schemaVersion)
    }

    public func queue(playlistIDs: [String], localIDs: Set<String> = [], offlineOnly: Bool = false,
                      within itemIDs: [String]? = nil) -> [String] {
        let selected = Set(playlistIDs)
        let ordered = itemIDs ?? (selected.isEmpty ? media.map(\.id) : playlists.filter { selected.contains($0.id) }.flatMap(\.itemIDs))
        var seen = Set<String>()
        return ordered.filter { id in
            guard let item = mediaByID[id], seen.insert(id).inserted else { return false }
            if item.isElevitalityLesson && selected.isEmpty && itemIDs == nil && !offlineOnly { return false }
            return localIDs.contains(id) || (!offlineOnly && item.status == .ready && item.asset != nil)
        }
    }

    public func search(_ query: String, within ids: [String]? = nil) -> [MediaRecord] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            guard let ids else { return media }
            return ids.compactMap { mediaByID[$0] }
        }
        let needle = trimmed.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        let terms = searchIndex.terms(for: media)
        return (ids ?? media.map(\.id)).compactMap { id in
            guard terms[id]?.contains(needle) == true else { return nil }
            return mediaByID[id]
        }
    }
}
