import XCTest
@testable import PlayerCore

private actor Counter {
    private(set) var value = 0
    func increment() -> Int { value += 1; return value }
}

final class AssetURLTests: XCTestCase {
    func testTemporaryURLsExpireAndCanBeForcedFreshWithoutChangingAssetIdentity() async throws {
        let cache = AssetURLCache()
        let count = Counter()
        let asset = AssetReference(driveID: "drive", itemID: "item", fileName: "v.mp4", byteSize: 100,
                                   sha256: String(repeating: "a", count: 64), contentType: "video/mp4")
        let start = Date(timeIntervalSince1970: 100)
        let loader: @Sendable (AssetReference) async throws -> URL = { _ in
            let n = await count.increment()
            return URL(string: "https://cdn.example.test/video?token=\(n)")!
        }
        let first = try await cache.resolve(asset, at: start, loader: loader)
        let reused = try await cache.resolve(asset, at: start.addingTimeInterval(1), loader: loader)
        XCTAssertEqual(first, reused)
        let expired = try await cache.resolve(asset, at: start.addingTimeInterval(121), loader: loader)
        XCTAssertNotEqual(first, expired)
        let forced = try await cache.resolve(asset, at: start.addingTimeInterval(122), forceRefresh: true, loader: loader)
        XCTAssertNotEqual(expired, forced)
        let requests = await count.value
        XCTAssertEqual(requests, 3)
    }

    func testCleartextAssetURLsAreRejected() async {
        let cache = AssetURLCache()
        let asset = AssetReference(driveID: "d", itemID: "i", fileName: "v.mp4", byteSize: 1,
                                   sha256: String(repeating: "a", count: 64), contentType: "video/mp4")
        do {
            _ = try await cache.resolve(asset) { _ in URL(string: "http://cdn.example.test/video")! }
            XCTFail("A private asset must use HTTPS")
        } catch {}
    }

    func testConcurrentResolutionsCoalesceIntoOneNetworkRequest() async throws {
        let cache = AssetURLCache(ttl: 600)
        let count = Counter()
        let asset = AssetReference(driveID: "drive", itemID: "shared", fileName: "v.mp4", byteSize: 100,
                                   sha256: String(repeating: "c", count: 64), contentType: "video/mp4")
        let start = Date(timeIntervalSince1970: 500)
        let loader: @Sendable (AssetReference) async throws -> URL = { _ in
            try await Task.sleep(for: .milliseconds(40))
            let n = await count.increment()
            return URL(string: "https://cdn.example.test/shared?token=\(n)")!
        }
        async let first = cache.resolve(asset, at: start, loader: loader)
        async let second = cache.resolve(asset, at: start, loader: loader)
        async let third = cache.resolve(asset, at: start, loader: loader)
        let urls = try await [first, second, third]
        XCTAssertEqual(Set(urls).count, 1)
        let requests = await count.value
        XCTAssertEqual(requests, 1)
        let stillCached = try await cache.resolve(asset, at: start.addingTimeInterval(300), loader: loader)
        XCTAssertEqual(stillCached, urls[0])
        let afterReuse = await count.value
        XCTAssertEqual(afterReuse, 1)
    }

    func testCacheCapsUnexpiredEntriesAt256() async throws {
        let cache = AssetURLCache(ttl: 600)
        let count = Counter()
        let start = Date(timeIntervalSince1970: 1_000)
        let loader: @Sendable (AssetReference) async throws -> URL = { ref in
            let n = await count.increment()
            return URL(string: "https://cdn.example.test/\(ref.itemID)?n=\(n)")!
        }
        var assets: [AssetReference] = []
        for i in 0..<280 {
            let tail = String(i + 1, radix: 16)
            let hex = String(repeating: "0", count: max(0, 64 - tail.count)) + tail
            let asset = AssetReference(driveID: "drive", itemID: "item-\(i)", fileName: "v.mp4",
                                       byteSize: 100, sha256: hex, contentType: "video/mp4")
            assets.append(asset)
            _ = try await cache.resolve(asset, at: start.addingTimeInterval(Double(i) * 0.1), loader: loader)
        }
        let beforeEvictionCheck = await count.value
        XCTAssertEqual(beforeEvictionCheck, 280)
        // The oldest entry must have been evicted when the 256-entry cap triggered.
        _ = try await cache.resolve(assets[0], at: start.addingTimeInterval(30), loader: loader)
        let afterOldest = await count.value
        XCTAssertEqual(afterOldest, 281)
        // The newest entry must still be cached.
        _ = try await cache.resolve(assets[279], at: start.addingTimeInterval(30), loader: loader)
        let afterNewest = await count.value
        XCTAssertEqual(afterNewest, 281)
    }
}
