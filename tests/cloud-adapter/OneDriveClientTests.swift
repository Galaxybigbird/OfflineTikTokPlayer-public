import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import PlayerCore
@testable import CloudAdapter

private final class FixtureProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest) throws -> (Int, Data)
    private static let lock = NSLock()
    private static var handler: Handler?
    static func use(_ value: @escaping Handler) {
        lock.lock(); defer { lock.unlock() }
        handler = value
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            Self.lock.lock()
            let handler = Self.handler!
            Self.lock.unlock()
            let (status, data) = try handler(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

private final class RequestState: @unchecked Sendable {
    private let lock = NSLock()
    private var value: [String: Any] = [:]
    func set(_ value: [String: Any]) { lock.lock(); defer { lock.unlock() }; self.value = value }
    func get() -> [String: Any] { lock.lock(); defer { lock.unlock() }; return value }
}

@MainActor
final class OneDriveClientTests: XCTestCase {
    func testFirstUpgradeRefreshesOnlyTheCourseWhenOldCacheDiscardedTimings() async throws {
        let asset = AssetReference(driveID: "fixture", itemID: "file", fileName: "demo.mp4", byteSize: 1234,
                                   sha256: String(repeating: "c", count: 64), contentType: "video/mp4")
        var lesson = MediaRecord(id: "elevitality:lesson:42", title: "Lesson", creator: "Topic",
            sourceURL: Elevitality.course.absoluteString + "/categories/12/posts/42", duration: 120, status: .ready, asset: asset)
        let section = PlaylistRecord(id: "elevitality:section:12", name: "Topic", itemIDs: [lesson.id])
        let saved = try LibraryCatalog(libraryID: "cloud-library", media: [lesson], playlists: [section])
        lesson.lessonIntro = LessonIntro(sourceSHA256: asset.sha256, endSeconds: 47.25)
        let bytes = try JSONEncoder().encode(LibraryCatalog(libraryID: saved.libraryID, media: [lesson], playlists: [section]))
        let oldStamp = try JSONDecoder().decode(OneDriveClient.CatalogSyncStamp.self,
            from: Data(#"{"libraryID":"cloud-library","catalogETag":"main","elevitalityETag":"same"}"#.utf8))
        let state = RequestState()
        let drive = client { request in
            if request.url?.host == "graph.microsoft.com" {
                return (200, try JSONSerialization.data(withJSONObject: ["value": [
                    ["id": "main", "name": "catalog.json", "eTag": "main",
                     "@microsoft.graph.downloadUrl": "https://content.example.test/library"],
                    ["id": "course", "name": Elevitality.catalogName, "size": bytes.count, "eTag": "same",
                     "@microsoft.graph.downloadUrl": "https://content.example.test/course"]
                ]]))
            }
            XCTAssertEqual(request.url?.path, "/course")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            state.set(["requests": (state.get()["requests"] as? Int ?? 0) + 1])
            return (200, bytes)
        }
        let result = try await drive.catalogUpdate(existing: saved, stamp: oldStamp)
        guard case .updated(let catalog, let stamp) = result else { return XCTFail("Ignored new lesson fields") }
        XCTAssertEqual(catalog.media.first?.lessonStart, 47.25)
        let cached = try JSONDecoder().decode(OneDriveClient.CatalogSyncStamp.self,
            from: JSONEncoder().encode(XCTUnwrap(stamp)))
        let next = try await drive.catalogUpdate(existing: catalog, stamp: cached)
        guard case .unchanged = next else { return XCTFail("Timings should stay cached") }
        XCTAssertEqual(state.get()["requests"] as? Int, 1)
    }

    func testCourseOnlySyncRetainsMainLibraryAndNeverSendsMicrosoftCredentialsToFileHost() async throws {
        let base = try LibraryCatalog(libraryID: "cloud-library", media: [.init(id: "old", title: "Library clip")], playlists: [])
        let course = try LibraryCatalog(libraryID: base.libraryID,
            media: [.init(id: "elevitality:lesson:42", title: "A session", creator: "Topic",
                          sourceURL: Elevitality.course.absoluteString + "/categories/12/posts/42", status: .unavailable)],
            playlists: [.init(id: "elevitality:section:12", name: "Topic", itemIDs: ["elevitality:lesson:42"])])
        let bytes = try JSONEncoder().encode(course)
        let state = RequestState()
        state.set(["revision": "v1", "hits": 0])
        let drive = client { request in
            var s = state.get()
            if request.url?.host == "graph.microsoft.com" {
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-token")
                return (200, try JSONSerialization.data(withJSONObject: ["value": [
                    ["id": "library", "name": "catalog.json", "eTag": "unchanged",
                     "@microsoft.graph.downloadUrl": "https://content.example.test/library"],
                    ["id": "course", "name": Elevitality.catalogName, "size": bytes.count, "eTag": s["revision"]!,
                     "@microsoft.graph.downloadUrl": "https://content.example.test/course"]
                ]]))
            }
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertEqual(request.url?.path, "/course")
            s["hits"] = (s["hits"] as? Int ?? 0) + 1
            state.set(s)
            return (200, s["broken"] as? Bool == true ? Data() : bytes)
        }
        let old = try JSONDecoder().decode(OneDriveClient.CatalogSyncStamp.self,
            from: Data(#"{"libraryID":"cloud-library","catalogETag":"unchanged"}"#.utf8))
        let first = try await drive.catalogUpdate(existing: base, stamp: old)
        guard case .updated(let loaded, let stamp) = first else { return XCTFail("Course was missed") }
        XCTAssertEqual(loaded.media.map(\.id), ["old", "elevitality:lesson:42"])
        XCTAssertEqual(loaded.elevitalitySections, course.playlists)
        XCTAssertEqual(stamp?.elevitalityETag, "v1")
        let second = try await drive.catalogUpdate(existing: loaded, stamp: stamp)
        guard case .unchanged = second else { return XCTFail("Unchanged course downloaded twice") }
        XCTAssertEqual(state.get()["hits"] as? Int, 1)
        state.set(["revision": "v2", "broken": true])
        do {
            _ = try await drive.catalogUpdate(existing: loaded, stamp: stamp)
            XCTFail("An interrupted course must not replace the saved outline")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Elevitality")) }
    }

    func testPhoneRefreshWritesOnlyAppFolderAndWaitsForMatchingCompletedReply() async throws {
        let state = RequestState()
        let drive = client { request in
            if request.httpMethod == "PUT" {
                XCTAssertEqual(request.url!.path, "/v1.0/me/drive/special/approot:/refresh-request.json:/content")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-token")
                let data = try Self.body(request)
                state.set(try JSONSerialization.jsonObject(with: data) as! [String: Any])
                return (200, try JSONSerialization.data(withJSONObject: ["size": data.count]))
            }
            if request.url!.host == "graph.microsoft.com" {
                XCTAssertEqual(request.url!.path, "/v1.0/me/drive/special/approot:/refresh-status.json")
                return (200, Data(#"{"id":"reply","size":800,"@microsoft.graph.downloadUrl":"https://content.example.test/reply"}"#.utf8))
            }
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            var reply = state.get()
            XCTAssertEqual(reply["version"] as? Int, 1)
            XCTAssertEqual(reply["libraryId"] as? String, "private")
            XCTAssertNotNil(UUID(uuidString: reply["requestId"] as! String))
            reply["updatedAt"] = Date().timeIntervalSince1970
            reply["phase"] = "completed"; reply["newItems"] = 4
            return (200, try JSONSerialization.data(withJSONObject: reply))
        }
        let notice = try await drive.requestTikTokRefresh(libraryID: "private", wait: .seconds(1), pollEvery: .zero)
        XCTAssertTrue(notice.contains("4"))
    }

    func testNoReplyLeavesAQueuedCheckInsteadOfClaimingAnImport() async throws {
        let drive = client { request in
            if request.httpMethod == "PUT" { return (200, try JSONSerialization.data(withJSONObject: ["size": Self.body(request).count])) }
            return (404, Data())
        }
        let notice = try await drive.requestTikTokRefresh(libraryID: "private", wait: .zero, pollEvery: .zero)
        XCTAssertTrue(notice.lowercased().contains("queued"))
        XCTAssertTrue(notice.contains("PC"))
    }

    func testMatchingReplyAcceptsASmallDifferenceBetweenPhoneAndPCClocks() async throws {
        let state = RequestState()
        let drive = client { request in
            if request.httpMethod == "PUT" {
                let data = try Self.body(request)
                state.set(try JSONSerialization.jsonObject(with: data) as! [String: Any])
                return (200, try JSONSerialization.data(withJSONObject: ["size": data.count]))
            }
            if request.url!.host == "graph.microsoft.com" {
                return (200, Data(#"{"id":"reply","size":800,"@microsoft.graph.downloadUrl":"https://content.example.test/reply"}"#.utf8))
            }
            var reply = state.get()
            reply["updatedAt"] = (reply["requestedAt"] as! Double) - 30
            reply["phase"] = "completed"; reply["newItems"] = 0
            return (200, try JSONSerialization.data(withJSONObject: reply))
        }
        let notice = try await drive.requestTikTokRefresh(libraryID: "private", wait: .milliseconds(20), pollEvery: .milliseconds(5))
        XCTAssertTrue(notice.contains("No new videos"))
    }

    func testStaleAndWrongLibraryRepliesCannotReportCompletion() async throws {
        let state = RequestState()
        let drive = client { request in
            if request.httpMethod == "PUT" {
                let data = try Self.body(request)
                state.set(try JSONSerialization.jsonObject(with: data) as! [String: Any])
                return (200, try JSONSerialization.data(withJSONObject: ["size": data.count]))
            }
            if request.url!.host == "graph.microsoft.com" {
                return (200, Data(#"{"id":"reply","size":800,"@microsoft.graph.downloadUrl":"https://content.example.test/reply"}"#.utf8))
            }
            var reply = state.get()
            reply["libraryId"] = "other-library"
            reply["requestId"] = UUID().uuidString
            reply["updatedAt"] = 0
            reply["phase"] = "completed"; reply["newItems"] = 999
            return (200, try JSONSerialization.data(withJSONObject: reply))
        }
        let notice = try await drive.requestTikTokRefresh(libraryID: "private", wait: .milliseconds(20), pollEvery: .milliseconds(5))
        XCTAssertTrue(notice.lowercased().contains("queued"))
    }

    func testHelperFailureIsReportedWithoutServiceUrls() async throws {
        let state = RequestState()
        let drive = client { request in
            if request.httpMethod == "PUT" {
                let data = try Self.body(request)
                state.set(try JSONSerialization.jsonObject(with: data) as! [String: Any])
                return (200, try JSONSerialization.data(withJSONObject: ["size": data.count]))
            }
            if request.url!.host == "graph.microsoft.com" {
                return (200, Data(#"{"id":"reply","size":800,"@microsoft.graph.downloadUrl":"https://content.example.test/reply"}"#.utf8))
            }
            var reply = state.get()
            reply["updatedAt"] = Date().timeIntervalSince1970
            reply["phase"] = "failed"; reply["error"] = "Sign in https://service.test/?token=secret"
            return (200, try JSONSerialization.data(withJSONObject: reply))
        }
        do {
            _ = try await drive.requestTikTokRefresh(libraryID: "private", wait: .seconds(1), pollEvery: .zero)
            XCTFail("An unsuccessful source import must not be reported as completed")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Sign in"))
            XCTAssertFalse(error.localizedDescription.contains("secret"))
        }
    }

    private nonisolated static func body(_ request: URLRequest) throws -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open(); defer { stream.close() }
        var result = Data(), bytes = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&bytes, maxLength: bytes.count)
            if count < 0 { throw stream.streamError! }
            if count == 0 { break }; result.append(contentsOf: bytes.prefix(count))
        }
        return result
    }

    private func client(_ handler: @escaping FixtureProtocol.Handler) -> OneDriveClient {
        FixtureProtocol.use(handler)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FixtureProtocol.self]
        return OneDriveClient(account: MicrosoftAccount(), session: URLSession(configuration: configuration))
    }

    private nonisolated static let catalog = Data(#"{"schemaVersion":1,"libraryId":"cloud-library","updatedAt":"2026-10-17T00:00:00Z","media":[],"playlists":[]}"#.utf8)

    private nonisolated static func catalogResponse(_ request: URLRequest) throws -> (Int, Data) {
        if request.url!.host == "graph.microsoft.com" {
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-token")
            let filtered = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: { $0.name == "$select" }) == true
            if filtered { return (200, Data(#"{"value":[{"id":"catalog","name":"catalog.json"}]}"#.utf8)) }
            return (200, Data(#"{"value":[{"id":"catalog","name":"catalog.json","@microsoft.graph.downloadUrl":"https://content.example.test/catalog"}]}"#.utf8))
        }
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"), "Bearer credentials must never reach the content host")
        return (200, catalog)
    }

    func testPersonalDrivePlaybackURLIsNotLostToFieldFiltering() async throws {
        let drive = client { request in
            let filtered = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: { $0.name == "$select" }) == true
            if filtered { return (200, Data(#"{"id":"asset"}"#.utf8)) }
            return (200, Data(#"{"id":"asset","@microsoft.graph.downloadUrl":"https://content.example.test/video"}"#.utf8))
        }
        let asset = AssetReference(driveID: "drive", itemID: "asset", fileName: "video.mp4", byteSize: 100,
                                   sha256: String(repeating: "a", count: 64), contentType: "video/mp4")
        let url = try await drive.downloadURL(asset)
        XCTAssertEqual(url.absoluteString, "https://content.example.test/video")
    }

    func testPlaybackURLRefreshRenewsMicrosoftTokenBeforeResolvingTheLink() async throws {
        let drive = client { request in
            XCTAssertEqual(request.url?.host, "graph.microsoft.com")
            if request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-renewed-token" {
                XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
                return (200, Data(#"{"id":"asset","@microsoft.graph.downloadUrl":"https://content.example.test/renewed"}"#.utf8))
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-token")
            return (200, Data(#"{"id":"asset","@microsoft.graph.downloadUrl":"https://content.example.test/stale"}"#.utf8))
        }
        let asset = AssetReference(driveID: "drive", itemID: "asset", fileName: "video.mp4", byteSize: 100,
                                   sha256: String(repeating: "a", count: 64), contentType: "video/mp4")
        let initial = try await drive.downloadURL(asset)
        let renewed = try await drive.downloadURL(asset, forceRefresh: true)
        let cached = try await drive.downloadURL(asset)
        XCTAssertEqual(initial.absoluteString, "https://content.example.test/stale")
        XCTAssertEqual(renewed.absoluteString, "https://content.example.test/renewed")
        XCTAssertEqual(cached, renewed)
    }

    func testPersonalDriveCatalogLoadsAndKeepsCredentialsOffContentHost() async throws {
        let drive = client { try Self.catalogResponse($0) }
        let catalog = try await drive.catalog()
        XCTAssertEqual(catalog.libraryID, "cloud-library")
    }

    func testOptionalPrivateQualityIndexCanAppearAfterAnUnavailableResponse() async throws {
        let archive = AssetReference(driveID: "drive", itemID: "archive", fileName: "base.mp4", byteSize: 21,
                                     sha256: String(repeating: "a", count: 64), contentType: "video/mp4")
        let variant = AssetReference(driveID: "drive", itemID: "enhanced", fileName: "enhanced.mp4", byteSize: 30,
                                     sha256: String(repeating: "b", count: 64), contentType: "video/mp4")
        let base = try LibraryCatalog(libraryID: "cloud-library",
            media: [.init(id: "clip", title: "Example", status: .ready, asset: archive)],
            playlists: [.init(id: "one", name: "One", itemIDs: ["clip"])])
        let catalogBytes = try JSONEncoder().encode(base)
        let assets = try JSONEncoder().encode(["clip": StreamEnhancement(sourceSHA256: archive.sha256, asset: variant, audioMastered: true)])
        let quality = Data((#"{"version":1,"libraryId":"cloud-library","items":"# + String(decoding: assets, as: UTF8.self) + "}").utf8)
        let listed = try JSONSerialization.data(withJSONObject: ["value": [
            ["id": "catalog", "name": "catalog.json", "@microsoft.graph.downloadUrl": "https://content.example.test/catalog"],
            ["id": "quality", "name": "stream-quality-v1.json", "size": quality.count, "eTag": "current",
             "@microsoft.graph.downloadUrl": "https://content.example.test/quality"]
        ]])
        let state = RequestState()
        let drive = client { request in
            if request.url?.host == "graph.microsoft.com" { return (200, listed) }
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            if request.url?.path == "/catalog" { return (200, catalogBytes) }
            XCTAssertEqual(request.url?.path, "/quality")
            if state.get()["available"] as? Bool == true { return (200, quality) }
            return (503, Data())
        }
        let first = try await drive.catalog()
        XCTAssertEqual(first.media[0].preferredStream, archive)
        state.set(["available": true])
        let second = try await drive.catalog()
        XCTAssertEqual(second.media[0].preferredStream, variant)
        XCTAssertEqual(second.media[0].asset, archive)
        XCTAssertEqual(second.playlists, base.playlists)
    }

    func testCatalogUpdateSkipsUnchangedDownloadsAndPreservesQualityOnTransientFailure() async throws {
        let archive = AssetReference(driveID: "drive", itemID: "archive", fileName: "base.mp4", byteSize: 21,
                                     sha256: String(repeating: "a", count: 64), contentType: "video/mp4")
        let variant = AssetReference(driveID: "drive", itemID: "enhanced", fileName: "enhanced.mp4", byteSize: 30,
                                     sha256: String(repeating: "b", count: 64), contentType: "video/mp4")
        let base = try LibraryCatalog(libraryID: "cloud-library",
            media: [.init(id: "clip", title: "Example", status: .ready, asset: archive)],
            playlists: [.init(id: "one", name: "One", itemIDs: ["clip"])])
        let catalogBytes = try JSONEncoder().encode(base)
        let assets = try JSONEncoder().encode(["clip": StreamEnhancement(sourceSHA256: archive.sha256, asset: variant, audioMastered: true)])
        let qualityBytes = Data((#"{"version":1,"libraryId":"cloud-library","items":"# + String(decoding: assets, as: UTF8.self) + "}").utf8)

        let state = RequestState()
        state.set(["catTag": "cat-1", "qTag": "q-1", "qFail": false, "catHits": 0, "qHits": 0])
        let drive = client { request in
            var s = state.get()
            if request.url?.host == "graph.microsoft.com" {
                let listed = try JSONSerialization.data(withJSONObject: ["value": [
                    ["id": "catalog", "name": "catalog.json", "eTag": s["catTag"]!,
                     "@microsoft.graph.downloadUrl": "https://content.example.test/catalog"],
                    ["id": "quality", "name": "stream-quality-v1.json", "size": qualityBytes.count, "eTag": s["qTag"]!,
                     "@microsoft.graph.downloadUrl": "https://content.example.test/quality"]
                ]])
                return (200, listed)
            }
            if request.url?.path == "/catalog" {
                s["catHits"] = (s["catHits"] as? Int ?? 0) + 1
                state.set(s)
                return (200, catalogBytes)
            }
            s["qHits"] = (s["qHits"] as? Int ?? 0) + 1
            state.set(s)
            if s["qFail"] as? Bool == true { return (503, Data()) }
            return (200, qualityBytes)
        }

        // Initial load downloads catalog and quality index once.
        let initial = try await drive.catalogUpdate(existing: nil, stamp: nil)
        guard case .updated(let loaded, let stamp) = initial else {
            XCTFail("Expected initial catalog update"); return
        }
        XCTAssertEqual(loaded.media[0].preferredStream, variant)
        XCTAssertEqual(stamp?.catalogETag, "cat-1")
        XCTAssertEqual(stamp?.qualityETag, "q-1")
        XCTAssertEqual(state.get()["catHits"] as? Int, 1)
        XCTAssertEqual(state.get()["qHits"] as? Int, 1)

        // Unchanged ETags skip downloading both catalog.json and stream-quality-v1.json.
        let unchanged = try await drive.catalogUpdate(existing: loaded, stamp: stamp)
        guard case .unchanged = unchanged else {
            XCTFail("Matching ETags must avoid re-downloading catalog and quality JSON"); return
        }
        XCTAssertEqual(state.get()["catHits"] as? Int, 1)
        XCTAssertEqual(state.get()["qHits"] as? Int, 1)

        // When a new catalog arrives and quality fetch transiently fails, preserve verified enhancements.
        var nextState = state.get()
        nextState["catTag"] = "cat-2"
        nextState["qTag"] = "q-2"
        nextState["qFail"] = true
        state.set(nextState)
        let degraded = try await drive.catalogUpdate(existing: loaded, stamp: stamp)
        guard case .updated(let preserved, let degradedStamp) = degraded else {
            XCTFail("Expected catalog update for new catalog ETag"); return
        }
        XCTAssertEqual(preserved.media[0].preferredStream, variant,
                       "Transient quality fetch failure must preserve matching verified stream enhancements")
        XCTAssertEqual(degradedStamp?.catalogETag, "cat-2")
        XCTAssertNil(degradedStamp?.qualityETag, "Unfetched quality ETag must stay nil so the next refresh retries")

        // Cold-launch client with no in-memory quality cache must also preserve
        // verified enhancements from the persisted catalog when quality fetch fails.
        let coldDrive = client { request in
            var s = state.get()
            if request.url?.host == "graph.microsoft.com" {
                let listed = try JSONSerialization.data(withJSONObject: ["value": [
                    ["id": "catalog", "name": "catalog.json", "eTag": "cat-2",
                     "@microsoft.graph.downloadUrl": "https://content.example.test/catalog"],
                    ["id": "quality", "name": "stream-quality-v1.json", "size": qualityBytes.count, "eTag": "q-2",
                     "@microsoft.graph.downloadUrl": "https://content.example.test/quality"]
                ]])
                return (200, listed)
            }
            if request.url?.path == "/catalog" {
                s["catHits"] = (s["catHits"] as? Int ?? 0) + 1
                state.set(s)
                return (200, catalogBytes)
            }
            s["qHits"] = (s["qHits"] as? Int ?? 0) + 1
            state.set(s)
            return (503, Data())
        }
        let coldDegraded = try await coldDrive.catalogUpdate(existing: loaded, stamp: stamp)
        guard case .updated(let coldPreserved, let coldStamp) = coldDegraded else {
            XCTFail("Expected catalog update on cold launch"); return
        }
        XCTAssertEqual(coldPreserved.media[0].preferredStream, variant,
                       "Cold-launch transient quality failure must preserve persisted stream enhancements")
        XCTAssertEqual(coldStamp?.catalogETag, "cat-2")
        XCTAssertNil(coldStamp?.qualityETag)

        // When catalog ETag matches on a cold launch with local phone items and the quality index
        // changes (removing an enhancement), skip catalog.json, strip local items, and apply the new index cleanly.
        let localItem = MediaRecord(id: "local:phone-1", title: "Local Phone Clip", status: .ready, asset: archive)
        let withLocal = try LibraryCatalog(libraryID: "cloud-library",
            media: loaded.media + [localItem],
            playlists: loaded.playlists + [.init(id: "local:imports", name: "Imports", itemIDs: ["local:phone-1"])])
        let emptyQualityBytes = Data(#"{"version":1,"libraryId":"cloud-library","items":{}}"#.utf8)
        let qualityOnlyState = RequestState()
        qualityOnlyState.set(["catHits": 0, "qHits": 0])
        let qualityOnlyDrive = client { request in
            var s = qualityOnlyState.get()
            if request.url?.host == "graph.microsoft.com" {
                let listed = try JSONSerialization.data(withJSONObject: ["value": [
                    ["id": "catalog", "name": "catalog.json", "eTag": "cat-1",
                     "@microsoft.graph.downloadUrl": "https://content.example.test/catalog"],
                    ["id": "quality", "name": "stream-quality-v1.json", "size": emptyQualityBytes.count, "eTag": "q-empty",
                     "@microsoft.graph.downloadUrl": "https://content.example.test/quality"]
                ]])
                return (200, listed)
            }
            if request.url?.path == "/catalog" {
                s["catHits"] = (s["catHits"] as? Int ?? 0) + 1
                qualityOnlyState.set(s)
                return (200, catalogBytes)
            }
            s["qHits"] = (s["qHits"] as? Int ?? 0) + 1
            qualityOnlyState.set(s)
            return (200, emptyQualityBytes)
        }
        let qualityOnly = try await qualityOnlyDrive.catalogUpdate(existing: withLocal, stamp: stamp)
        guard case .updated(let cloudOnly, let updatedStamp) = qualityOnly else {
            XCTFail("Expected quality-only catalog update"); return
        }
        XCTAssertEqual(qualityOnlyState.get()["catHits"] as? Int, 0,
                       "Matching catalog ETag must avoid re-downloading catalog.json")
        XCTAssertEqual(qualityOnlyState.get()["qHits"] as? Int, 1)
        XCTAssertEqual(cloudOnly.media.map(\.id), ["clip"],
                       "Cloud catalog update must strip local-only items before repository merge")
        XCTAssertEqual(cloudOnly.playlists.map(\.id), ["one"])
        XCTAssertEqual(cloudOnly.media[0].preferredStream, archive,
                       "Removed enhancement in updated quality index must revert to original archive asset")
        XCTAssertEqual(updatedStamp?.catalogETag, "cat-1")
        XCTAssertEqual(updatedStamp?.qualityETag, "q-empty")
    }

    func testOptionalQuotaDenialDoesNotPreventCatalogRefresh() async throws {
        let drive = client { request in
            if request.url!.path == "/v1.0/me/drive" { return (403, Data(#"{"error":{"code":"accessDenied"}}"#.utf8)) }
            return try Self.catalogResponse(request)
        }
        let capacity = try await drive.quota()
        XCTAssertFalse(capacity.isEmpty)
        let catalog = try await drive.catalog()
        XCTAssertEqual(catalog.libraryID, "cloud-library")
    }

    func testQuotaAuthenticationFailureIsNotHiddenAsUnavailableCapacity() async {
        let drive = client { _ in (401, Data()) }
        do {
            _ = try await drive.quota()
            XCTFail("Expired or revoked authentication must still require reconnecting")
        } catch { XCTAssertTrue(error.localizedDescription.contains("401")) }
    }
}
