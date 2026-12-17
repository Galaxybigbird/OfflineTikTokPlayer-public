import XCTest
@testable import PlayerCore

final class CatalogTests: XCTestCase {
    func testPythonContractDecodesAndCombinesPlaylistsWithoutDuplicates() throws {
        let catalog = try LibraryCatalog.decode(Data(Self.fixture.utf8))
        XCTAssertEqual(catalog.queue(playlistIDs: ["music", "other"]), ["1", "2"])
        XCTAssertEqual(catalog.queue(playlistIDs: ["music"], localIDs: ["2"], offlineOnly: true), ["2"])
        XCTAssertEqual(catalog.queue(playlistIDs: ["music"], localIDs: ["3"]), ["1", "2", "3"])
        XCTAssertEqual(catalog.search("CREATOR").count, 2)
        XCTAssertEqual(catalog.mediaByID["1"]?.asset?.itemID, "asset")
    }

    func testTikTokPostLinkUsesTheOriginalURLFromAnExistingCatalog() throws {
        let catalog = try LibraryCatalog.decode(Data(Self.fixture.utf8))
        XCTAssertEqual(catalog.mediaByID["1"]?.tiktokPostURL?.absoluteString,
                       "https://www.tiktok.com/@fixture_creator_4/video/1")
        XCTAssertNil(catalog.mediaByID["3"]?.tiktokPostURL)
    }

    func testTikTokPhotoLinkIsAvailableWithoutAnArchivedVideo() {
        let item = MediaRecord(id: "2", title: "Photo post",
                               sourceURL: "https://www.tiktok.com/@creator/photo/2?share=1#post",
                               kind: .slideshow, status: .unavailable)
        XCTAssertEqual(item.tiktokPostURL?.absoluteString, "https://www.tiktok.com/@creator/photo/2")
    }

    func testTikTokPostLinkRequiresAnHTTPSPostForTheSameItem() {
        for sourceURL in ["", "http://www.tiktok.com/@creator/video/1", "file:///video/1",
                          "https://www.tiktok.com.example.org/@creator/video/1",
                          "https://www.tiktok.com@other.example/@creator/video/1",
                          "https://name@www.tiktok.com/@creator/video/1",
                          "https://www.tiktok.com:8443/@creator/video/1",
                          "https://www.tiktok.com/@creator%2Fother/video/1",
                          "https://www.tiktok.com/@creator/collection/1",
                          "https://www.tiktok.com/@creator/video/10"] {
            XCTAssertNil(MediaRecord(id: "1", title: "Post", sourceURL: sourceURL).tiktokPostURL, sourceURL)
        }
    }

    func testMalformedCatalogCannotReplaceLibrary() {
        for raw in [Self.fixture.replacingOccurrences(of: "\"schemaVersion\":1", with: "\"schemaVersion\":99"),
                    Self.fixture.replacingOccurrences(of: "\"itemIds\":[\"1\",\"2\",\"3\"]", with: "\"itemIds\":[\"missing\"]"),
                    Self.fixture.replacingOccurrences(of: "\"byteSize\":10", with: "\"byteSize\":0"),
                    Self.fixture.replacingOccurrences(of: "video.mp4", with: "../video.mp4")] {
            XCTAssertThrowsError(try LibraryCatalog.decode(Data(raw.utf8)))
        }
    }

    func testScaleCatalogContainsMetadataWithoutInstantiatingPlayers() throws {
        let media = (0..<6212).map { MediaRecord(id: String($0), title: "Music \($0)", creator: "creator",
                                                sourceURL: "", duration: 30, kind: .video, status: .pending) }
        let playlist = PlaylistRecord(id: "large", name: "Large", itemIDs: Array(media.prefix(2753).map(\.id)))
        let catalog = try LibraryCatalog(libraryID: "scale", media: media, playlists: [playlist])
        let data = try JSONEncoder().encode(catalog)
        let decoded = try LibraryCatalog.decode(data)
        XCTAssertEqual(decoded.media.count, 6212)
        XCTAssertEqual(decoded.queue(playlistIDs: ["large"], localIDs: Set(media.map(\.id)), offlineOnly: true).count, 2753)
        XCTAssertEqual(decoded.search("", within: playlist.itemIDs).count, 2753)
        XCTAssertEqual(decoded.search("music 6211").first?.id, "6211")
        XCTAssertEqual(decoded.search("MUSIC 0").first?.id, "0")
    }

    func testPreservingStreamEnhancementsRetainsOnlyMatchingVerifiedVariants() throws {
        let archiveA = AssetReference(driveID: "d", itemID: "a1", fileName: "a.mp4", byteSize: 100,
                                      sha256: String(repeating: "a", count: 64), contentType: "video/mp4")
        let enhancedA = AssetReference(driveID: "d", itemID: "e1", fileName: "e.mp4", byteSize: 120,
                                       sha256: String(repeating: "b", count: 64), contentType: "video/mp4")
        let archiveB = AssetReference(driveID: "d", itemID: "b1", fileName: "b.mp4", byteSize: 100,
                                      sha256: String(repeating: "c", count: 64), contentType: "video/mp4")
        let archiveBUpdated = AssetReference(driveID: "d", itemID: "b2", fileName: "b2.mp4", byteSize: 110,
                                             sha256: String(repeating: "d", count: 64), contentType: "video/mp4")
        let enhancedB = AssetReference(driveID: "d", itemID: "e2", fileName: "e2.mp4", byteSize: 130,
                                       sha256: String(repeating: "e", count: 64), contentType: "video/mp4")
        let prior = try LibraryCatalog(libraryID: "lib", media: [
            MediaRecord(id: "1", title: "One", status: .ready, asset: archiveA,
                        streamEnhancement: StreamEnhancement(sourceSHA256: archiveA.sha256, asset: enhancedA, audioMastered: true)),
            MediaRecord(id: "2", title: "Two", status: .ready, asset: archiveB,
                        streamEnhancement: StreamEnhancement(sourceSHA256: archiveB.sha256, asset: enhancedB, audioMastered: true))
        ], playlists: [])
        let refreshedWithoutQuality = try LibraryCatalog(libraryID: "lib", media: [
            MediaRecord(id: "1", title: "One", status: .ready, asset: archiveA),
            MediaRecord(id: "2", title: "Two", status: .ready, asset: archiveBUpdated)
        ], playlists: [])
        let merged = refreshedWithoutQuality.preservingStreamEnhancements(from: prior)
        XCTAssertEqual(merged.mediaByID["1"]?.preferredStream, enhancedA)
        XCTAssertEqual(merged.mediaByID["2"]?.preferredStream, archiveBUpdated,
                       "An enhancement bound to an older source hash must not survive an asset change")
        merged.clearSearchIndex()
        XCTAssertEqual(merged.search("two").map(\.id), ["2"])
    }

    static let fixture = #"""
    {"schemaVersion":1,"libraryId":"test","updatedAt":"2026-10-14T00:00:00Z","media":[
    {"id":"1","title":"First","creator":"Creator","sourceURL":"https://www.tiktok.com/@fixture_creator_4/video/1","duration":30,"kind":"video","status":"ready","asset":{"driveId":"drive","itemId":"asset","fileName":"video.mp4","byteSize":10,"sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","contentType":"video/mp4"},"original":null,"artwork":null},
    {"id":"2","title":"Second","creator":"Creator","sourceURL":"https://www.tiktok.com/@fixture_creator_4/video/2","duration":20,"kind":"slideshow","status":"ready","asset":{"driveId":"drive","itemId":"asset2","fileName":"video.mp4","byteSize":10,"sha256":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","contentType":"video/mp4"},"original":null,"artwork":null},
    {"id":"3","title":"Unavailable","creator":"","sourceURL":"","duration":0,"kind":"video","status":"unavailable","asset":null,"original":null,"artwork":null}],
    "playlists":[{"id":"music","name":"Music","itemIds":["1","2","3"]},{"id":"other","name":"Other","itemIds":["2","1"]}]}
    """#
}
