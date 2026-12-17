import Foundation
#if canImport(AVFoundation)
import AVFoundation
#endif
import Observation
import PlayerCore

@MainActor @Observable
final class LibraryRepository {
    private(set) var catalog: LibraryCatalog
    private(set) var isRefreshing = false
    private(set) var refreshStatus: String?
    var message: String?
    @ObservationIgnored var didUpdateCatalog: ((LibraryCatalog) -> Void)?
    private let fetchUpdate: @MainActor (LibraryCatalog?, OneDriveClient.CatalogSyncStamp?) async throws -> OneDriveClient.CatalogSyncResult
    private let requestImport: @MainActor (String) async throws -> String
    private let url: URL
    private let syncStampURL: URL
    @ObservationIgnored private var syncStamp: OneDriveClient.CatalogSyncStamp?
    @ObservationIgnored private var lastSuccessfulRefreshAt: Date?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var reportRefreshErrors = false
    @ObservationIgnored private var requestTikTokCheck = false

    init(cloud: OneDriveClient, catalogURL: URL = AppFiles.root.appendingPathComponent("catalog.json"),
         fetchCatalog: (@MainActor () async throws -> LibraryCatalog)? = nil,
         requestImport: (@MainActor (String) async throws -> String)? = nil) {
        self.url = catalogURL
        self.syncStampURL = catalogURL.deletingLastPathComponent()
            .appendingPathComponent(catalogURL.deletingPathExtension().lastPathComponent + ".sync.json")
        if let fetchCatalog {
            self.fetchUpdate = { _, _ in .updated(try await fetchCatalog(), stamp: nil) }
        } else {
            self.fetchUpdate = { existing, stamp in try await cloud.catalogUpdate(existing: existing, stamp: stamp) }
        }
        self.requestImport = requestImport ?? { try await cloud.requestTikTokRefresh(libraryID: $0) }
        let savedCatalog: LibraryCatalog? = {
            #if canImport(ObjectiveC)
            return autoreleasepool {
                guard let data = try? Data(contentsOf: catalogURL) else { return nil }
                return try? LibraryCatalog.decode(data)
            }
            #else
            guard let data = try? Data(contentsOf: catalogURL) else { return nil }
            return try? LibraryCatalog.decode(data)
            #endif
        }()
        if let saved = savedCatalog {
            catalog = saved
            if let stampData = try? Data(contentsOf: syncStampURL),
               let savedStamp = try? JSONDecoder().decode(OneDriveClient.CatalogSyncStamp.self, from: stampData),
               savedStamp.libraryID == saved.libraryID {
                syncStamp = savedStamp
            }
        } else {
            catalog = try! LibraryCatalog(libraryID: "local:" + UUID().uuidString, media: [], playlists: [])
        }
    }

    func refresh(silently: Bool = false, checkTikTok: Bool = false) async {
        if !silently { reportRefreshErrors = true }
        if checkTikTok { requestTikTokCheck = true }
        if let refreshTask {
            if (!silently || checkTikTok), refreshStatus == nil {
                refreshStatus = "Refreshing your library…"
            }
            await refreshTask.value
            return
        }
        // Avoid spamming OneDrive on rapid app switches when the catalog was just verified.
        if silently, !checkTikTok, syncStamp != nil,
           let last = lastSuccessfulRefreshAt, Date().timeIntervalSince(last) < 30 {
            return
        }
        isRefreshing = true
        refreshStatus = (!silently || checkTikTok) ? "Refreshing your library…" : nil
        reportRefreshErrors = !silently
        // The operation belongs to the repository, so an inactive SwiftUI scene
        // cannot cancel it and discard the next foreground caller's refresh.
        let task = Task { [self] in
            defer { isRefreshing = false; refreshStatus = nil; refreshTask = nil; reportRefreshErrors = false; requestTikTokCheck = false }
            do {
                try await applySyncUpdate(await fetchUpdate(catalog, syncStamp))
                lastSuccessfulRefreshAt = Date()
                message = nil
                if requestTikTokCheck {
                    refreshStatus = "Checking TikTok and importing new videos with your PC…"
                    let notice: String
                    do { notice = try await requestImport(catalog.libraryID) }
                    catch {
                        // A partly successful import may still have published useful media.
                        if let latest = try? await fetchUpdate(catalog, syncStamp) { try? await applySyncUpdate(latest) }
                        throw error
                    }
                    refreshStatus = "Loading your updated playlists…"
                    try await applySyncUpdate(await fetchUpdate(catalog, syncStamp))
                    lastSuccessfulRefreshAt = Date()
                    message = notice
                }
            }
            catch is CancellationError { }
            catch { if reportRefreshErrors { message = "Could not refresh: \(error.localizedDescription)" } }
        }
        refreshTask = task
        await task.value
    }

    private func applySyncUpdate(_ update: OneDriveClient.CatalogSyncResult) async throws {
        switch update {
        case .unchanged:
            return
        case .updated(let replacement, let stamp):
            try await installAsync(replacement, stamp: stamp)
        }
    }

    private func mergedCatalog(for replacement: LibraryCatalog) throws -> LibraryCatalog? {
        guard catalog.libraryID == replacement.libraryID || catalog.libraryID.hasPrefix("local:") || catalog.media.isEmpty else {
            throw AppError.message("This catalog belongs to a different library. Use the original Microsoft account.")
        }
        // Locally added videos remain available when the cloud catalog is refreshed.
        let local = catalog.media.filter { $0.id.hasPrefix("local:") && replacement.mediaByID[$0.id] == nil }
        let localLists = catalog.playlists.filter { list in
            list.id.hasPrefix("local:") && !replacement.playlists.contains { $0.id == list.id }
        }
        let media = local.isEmpty ? replacement.media : replacement.media + local
        let playlists = localLists.isEmpty ? replacement.playlists : replacement.playlists + localLists
        // Automatic refresh often returns the same catalog. Avoid both the
        // cache write and a feed update unless the content changed.
        guard catalog.libraryID != replacement.libraryID || catalog.updatedAt != replacement.updatedAt
            || catalog.media != media || catalog.playlists != playlists else { return nil }
        return local.isEmpty && localLists.isEmpty ? replacement
            : try LibraryCatalog(libraryID: replacement.libraryID, media: media, playlists: playlists,
                updatedAt: replacement.updatedAt, schemaVersion: replacement.schemaVersion)
    }

    private func installAsync(_ replacement: LibraryCatalog, stamp: OneDriveClient.CatalogSyncStamp?) async throws {
        guard let result = try mergedCatalog(for: replacement) else {
            if let stamp, stamp != syncStamp {
                syncStamp = stamp
                let stampTarget = syncStampURL
                await Task.detached(priority: .utility) { try? AppFiles.save(stamp, to: stampTarget) }.value
            }
            return
        }
        let target = url
        let stampTarget = syncStampURL
        let beforeUpdatedAt = catalog.updatedAt
        let beforeCount = catalog.media.count
        try await Task.detached(priority: .utility) {
            try AppFiles.save(result, to: target)
            if let stamp { try? AppFiles.save(stamp, to: stampTarget) }
        }.value
        // If a local phone video was imported while the background save ran,
        // re-merge synchronously so the local item is never lost.
        if catalog.updatedAt != beforeUpdatedAt || catalog.media.count != beforeCount {
            if let remerged = try mergedCatalog(for: replacement) {
                try await Task.detached(priority: .utility) {
                    try AppFiles.save(remerged, to: target)
                }.value
                catalog = remerged
                didUpdateCatalog?(remerged)
            }
        } else {
            catalog = result
            didUpdateCatalog?(result)
        }
        syncStamp = stamp
    }

    func install(_ replacement: LibraryCatalog) throws {
        guard let result = try mergedCatalog(for: replacement) else { return }
        try AppFiles.save(result, to: url); catalog = result
        syncStamp = nil
        try? FileManager.default.removeItem(at: syncStampURL)
        didUpdateCatalog?(result)
    }

    #if canImport(AVFoundation)
    func importVideo(_ source: URL, downloads: OfflineDownloads) async throws {
        let accessing = source.startAccessingSecurityScopedResource()
        defer { if accessing { source.stopAccessingSecurityScopedResource() } }
        let asset = AVURLAsset(url: source)
        guard try await asset.load(.isPlayable) else { throw AppError.message("This file cannot be played on your iPhone.") }
        let duration = try await asset.load(.duration).seconds
        let (id, _) = try await downloads.importLocal(source)
        guard catalog.mediaByID[id] == nil else { return }
        let item = MediaRecord(id: id, title: source.deletingPathExtension().lastPathComponent,
            creator: "On your iPhone", duration: duration.isFinite ? duration : 0)
        var lists = catalog.playlists
        if let index = lists.firstIndex(where: { $0.id == "local:videos" }) { lists[index].itemIDs.append(id) }
        else { lists.append(PlaylistRecord(id: "local:videos", name: "On your iPhone", itemIDs: [id])) }
        let next = try LibraryCatalog(libraryID: catalog.libraryID, media: catalog.media + [item], playlists: lists)
        try AppFiles.save(next, to: url); catalog = next
    }
    #endif

    func importCatalog(_ source: URL) throws {
        let accessing = source.startAccessingSecurityScopedResource()
        defer { if accessing { source.stopAccessingSecurityScopedResource() } }
        try install(LibraryCatalog.decode(Data(contentsOf: source)))
    }
}
