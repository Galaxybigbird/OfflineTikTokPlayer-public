import Observation
import Foundation
import PlayerCore

enum AppTab: String, CaseIterable {
    case player = "Player", library = "Library", elevitality = "Elevitality", downloads = "Downloads"
}
enum AppSheet: Hashable, Identifiable {
    case settings
    case newPlaylist
    case playlistsForVideo(String)

    var id: Self { self }
}

@MainActor @Observable
final class AppModel {
    let account: MicrosoftAccount
    let cloud: OneDriveClient
    let network: NetworkStatus
    let downloads: OfflineDownloads
    let library: LibraryRepository
    let personal = PersonalLibrary()
    let playback: PlaybackService
    let artwork: ArtworkStore
    var tab = AppTab.library
    var elevitalityPath: [String] = []
    var sheet: AppSheet?
    var alert: String?
    var isClearDisplay = false

    var isClearDisplayActive: Bool {
        isClearDisplay && tab == .player && playback.current != nil
    }

    func setClearDisplay(_ enabled: Bool) {
        isClearDisplay = enabled
    }

    init() {
        let account = MicrosoftAccount()
        let cloud = OneDriveClient(account: account)
        let network = NetworkStatus()
        let downloads = OfflineDownloads(cloud: cloud, network: network)
        #if DEBUG && targetEnvironment(simulator)
        let environment = ProcessInfo.processInfo.environment
        let library: LibraryRepository
        if let raw = environment["COURSE_TEST_CATALOG"], let data = Data(base64Encoded: raw),
           let fixture = try? LibraryCatalog.decode(data) {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
            library = LibraryRepository(cloud: cloud, catalogURL: url)
            try? library.install(fixture)
        } else {
            library = LibraryRepository(cloud: cloud)
        }
        #else
        let library = LibraryRepository(cloud: cloud)
        #endif
        self.account = account; self.cloud = cloud; self.network = network
        self.downloads = downloads; self.library = library
        playback = PlaybackService(library: library, downloads: downloads, cloud: cloud, defaultRepeatMode: .one)
        artwork = ArtworkStore(cloud: cloud)
        playback.artworkStore = artwork
        playback.requestPlayerUI = { [weak self] in self?.tab = .player }
        playback.didPlayMedia = { [weak self] id in self?.personal.recordPlayed(id) }
        playback.onMemoryTrimRequested = { [weak self] in
            guard let self else { return }
            self.library.catalog.clearSearchIndex()
            let artwork = self.artwork
            let cloud = self.cloud
            Task {
                await artwork.clearMemoryCache()
                await cloud.clearTransientCaches()
            }
        }
        library.didUpdateCatalog = { [weak self] _ in
            self?.playback.catalogDidUpdate()
        }
        DownloadAppDelegate.attach(downloads)
        #if DEBUG && targetEnvironment(simulator)
        // A UI test imports its own short movie on the first of two real process launches.
        if let rawID = environment["SESSION_TEST_MOVIE_ID"], let id = UUID(uuidString: rawID),
           let encoded = environment["SESSION_TEST_MOVIE_DATA"], let movie = Data(base64Encoded: encoded) {
            Task {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("Session test \(id.uuidString).mp4")
                defer { try? FileManager.default.removeItem(at: url) }
                do {
                    try movie.write(to: url, options: .atomic)
                    if environment["COURSE_TEST_CATALOG"] != nil {
                        for lesson in library.catalog.media where lesson.isElevitalityLesson && lesson.status == .pending {
                            _ = try await downloads.importLocal(url, mediaID: lesson.id)
                        }
                    } else {
                        try await library.importVideo(url, downloads: downloads)
                    }
                } catch { self.alert = error.localizedDescription }
            }
        }
        #endif
    }
}
