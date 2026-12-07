import Foundation
import UIKit
import AVFoundation
import PlayerCore

actor ArtworkStore {
    private let cloud: OneDriveClient
    private let session: URLSession
    private let cache = NSCache<NSString, UIImage>()
    private let directory = AppFiles.directory("Artwork", excludeFromBackup: true)
    private var inFlight: [String: Task<UIImage?, Never>] = [:]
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
        cache.countLimit = 80; cache.totalCostLimit = 16_000_000
    }

    func image(for item: MediaRecord) async -> UIImage? {
        guard let asset = item.artwork else { return nil }
        if let cached = cache.object(forKey: asset.sha256 as NSString) { return cached }
        let path = directory.appendingPathComponent(asset.sha256 + ".jpg")
        if let bytes = try? Data(contentsOf: path), let image = UIImage(data: bytes) {
            cache.setObject(image, forKey: asset.sha256 as NSString, cost: Int(image.size.width * image.size.height * 4))
            return image
        }
        if Task.isCancelled { return nil }
        if let existing = inFlight[asset.sha256] {
            return await existing.value
        }
        guard await acquireRemoteSlot() else { return nil }
        if Task.isCancelled {
            releaseRemoteSlot()
            return nil
        }
        if let cached = cache.object(forKey: asset.sha256 as NSString) {
            releaseRemoteSlot()
            return cached
        }
        if let existing = inFlight[asset.sha256] {
            releaseRemoteSlot()
            return await existing.value
        }
        let key = asset.sha256
        let cloud = self.cloud
        let session = self.session
        let task = Task<UIImage?, Never> {
            guard !Task.isCancelled else { return nil }
            guard let url = try? await cloud.downloadURL(asset) else { return nil }
            guard !Task.isCancelled else { return nil }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
            request.networkServiceType = .background
            guard let (data, response) = try? await session.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  Int64(data.count) == asset.byteSize else { return nil }
            do {
                try data.write(to: path, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                guard try AppFiles.hash(path).sha256 == asset.sha256 else {
                    try? FileManager.default.removeItem(at: path)
                    return nil
                }
            } catch { return nil }
            return UIImage(data: data)
        }
        inFlight[key] = task
        let image = await task.value
        inFlight.removeValue(forKey: key)
        releaseRemoteSlot()
        if let image {
            cache.setObject(image, forKey: key as NSString, cost: Int(image.size.width * image.size.height * 4))
        }
        return image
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
