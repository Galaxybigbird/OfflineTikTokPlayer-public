import Foundation
import UIKit
import AVFoundation
import ImageIO
import PlayerCore

actor ArtworkStore {
    private let cloud: OneDriveClient
    private let session: URLSession
    private let cache = NSCache<NSString, UIImage>()
    private let directory = AppFiles.directory("Artwork", excludeFromBackup: true)
    private var inFlight: [String: Task<Data?, Never>] = [:]
    private let maxConcurrentRemote = 4
    private var activeRemote = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    init(cloud: OneDriveClient) {
        self.cloud = cloud
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = 4
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.urlCache = nil
        self.session = URLSession(configuration: configuration)
        cache.countLimit = 80; cache.totalCostLimit = 12_000_000
    }

    func clearMemoryCache() {
        cache.removeAllObjects()
    }

    func image(for item: MediaRecord, maxPixelSize: Int = 320) async -> UIImage? {
        guard let asset = item.artwork else { return nil }
        let boundedPixels = max(64, min(1080, maxPixelSize))
        let cacheKey = "\(asset.sha256)@\(boundedPixels)" as NSString
        if let cached = cache.object(forKey: cacheKey) { return cached }
        let path = directory.appendingPathComponent(asset.sha256 + ".jpg")
        if let image = Self.decodeThumbnail(at: path, maxPixelSize: boundedPixels) {
            cache.setObject(image, forKey: cacheKey, cost: Self.decodedCost(of: image))
            return image
        }
        if Task.isCancelled { return nil }
        let data: Data?
        if let existing = inFlight[asset.sha256] {
            data = await existing.value
        } else {
            guard await acquireRemoteSlot() else { return nil }
            if Task.isCancelled {
                releaseRemoteSlot()
                return nil
            }
            if let cached = cache.object(forKey: cacheKey) {
                releaseRemoteSlot()
                return cached
            }
            if let existing = inFlight[asset.sha256] {
                releaseRemoteSlot()
                data = await existing.value
            } else {
                let key = asset.sha256
                let cloud = self.cloud
                let session = self.session
                let task = Task<Data?, Never> {
                    guard !Task.isCancelled else { return nil }
                    guard let url = try? await cloud.downloadURL(asset) else { return nil }
                    guard !Task.isCancelled else { return nil }
                    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
                    request.networkServiceType = .background
                    guard let (fetched, response) = try? await session.data(for: request),
                          (response as? HTTPURLResponse)?.statusCode == 200,
                          Int64(fetched.count) == asset.byteSize else { return nil }
                    do {
                        try fetched.write(to: path, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                        guard try AppFiles.hash(path).sha256 == asset.sha256 else {
                            try? FileManager.default.removeItem(at: path)
                            return nil
                        }
                    } catch { return nil }
                    return fetched
                }
                inFlight[key] = task
                data = await task.value
                inFlight.removeValue(forKey: key)
                releaseRemoteSlot()
            }
        }
        guard !Task.isCancelled, let data,
              let image = Self.decodeThumbnail(from: data, maxPixelSize: boundedPixels) else { return nil }
        cache.setObject(image, forKey: cacheKey, cost: Self.decodedCost(of: image))
        return image
    }

    private nonisolated static func decodedCost(of image: UIImage) -> Int {
        if let cgImage = image.cgImage {
            return max(1, cgImage.bytesPerRow * cgImage.height)
        }
        return max(1, Int(image.size.width * image.size.height * image.scale * image.scale * 4))
    }

    private nonisolated static func decodeThumbnail(at url: URL, maxPixelSize: Int) -> UIImage? {
        autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
                return nil
            }
            return thumbnail(from: source, maxPixelSize: maxPixelSize)
        }
    }

    private nonisolated static func decodeThumbnail(from data: Data, maxPixelSize: Int) -> UIImage? {
        autoreleasepool {
            guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
                return UIImage(data: data)
            }
            return thumbnail(from: source, maxPixelSize: maxPixelSize) ?? UIImage(data: data)
        }
    }

    private nonisolated static func thumbnail(from source: CGImageSource, maxPixelSize: Int) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    private func acquireRemoteSlot() async -> Bool {
        if Task.isCancelled { return false }
        if activeRemote < maxConcurrentRemote {
            activeRemote += 1
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else if activeRemote < maxConcurrentRemote {
                    activeRemote += 1
                    continuation.resume(returning: true)
                } else {
                    waiters.append((id, continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }
    }

    private func cancelWaiter(id: UUID) {
        if let index = waiters.firstIndex(where: { $0.id == id }) {
            let waiter = waiters.remove(at: index)
            waiter.continuation.resume(returning: false)
        }
    }

    private func releaseRemoteSlot() {
        while !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume(returning: true)
            return
        }
        activeRemote = max(0, activeRemote - 1)
    }
}
