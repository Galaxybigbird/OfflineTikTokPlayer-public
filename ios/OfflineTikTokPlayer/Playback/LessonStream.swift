import AVFoundation
import Foundation
import ObjectiveC
import PlayerCore
import UniformTypeIdentifiers

/// A small, volatile window of the original MP4. AVFoundation still selects the
/// samples and decodes the movie. No file, URL cache, cookies or new credentials.
/// All mutable stream state and delegate callbacks share one serial queue.
final class LessonStream: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    private struct Flight {
        let task: URLSessionDataTask
        let range: Range<Int64>
        var cursor: Int64
    }
    private static let scheme = "offline-lesson"
    private final class Association: Sendable {}
    private static let association = Association()
    private static var ownerKey: UnsafeRawPointer { UnsafeRawPointer(Unmanaged.passUnretained(association).toOpaque()) }
    private let url: URL
    private let size: Int64
    private let queue = DispatchQueue(label: "Playback.LessonStream", qos: .userInitiated)
    private let session: URLSession
    private var window = LessonByteWindow(limit: 24)
    private var requests: [ObjectIdentifier: AVAssetResourceLoadingRequest] = [:]
    private var flights: [Int: Flight] = [:]
    private var receivingPages: Set<Int64> { Set(flights.values.map { LessonByteWindow.base($0.cursor) }) }

    init(url: URL, size: Int64) {
        self.url = url
        self.size = size
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.httpMaximumConnectionsPerHost = 2
        config.timeoutIntervalForRequest = 10
        let callbacks = OperationQueue()
        callbacks.maxConcurrentOperationCount = 1
        callbacks.underlyingQueue = queue
        let bridge = NetworkDelegate()
        session = URLSession(configuration: config, delegate: bridge, delegateQueue: callbacks)
        super.init()
        bridge.owner = self
    }

    deinit { session.invalidateAndCancel() }

    static func resolve(url: URL, size: Int64, preparing: LessonStream?) -> LessonStream {
        if let preparing, preparing.url == url, preparing.size == size { return preparing }
        return LessonStream(url: url, size: size)
    }

    func makeAsset() -> AVURLAsset {
        // The synthetic URL is opaque even in AVFoundation diagnostics. The
        // loader delegate is weak, so bind its lifetime to this asset alone.
        let asset = AVURLAsset(url: URL(string: "\(Self.scheme)://stream/\(UUID().uuidString).mp4")!)
        objc_setAssociatedObject(asset, Self.ownerKey, self, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        asset.resourceLoader.setDelegate(self, queue: queue)
        return asset
    }

    static func attached(to asset: AVAsset) -> LessonStream? {
        guard (asset as? AVURLAsset)?.url.scheme == scheme else { return nil }
        return objc_getAssociatedObject(asset, ownerKey) as? LessonStream
    }

    func setWindow(active: Bool, conservingMemory: Bool = false) {
        queue.async { [weak self] in
            guard let self else { return }
            let megabytes = conservingMemory ? 1 : (active ? 16 : 3)
            self.window.limit = megabytes * 1_024 * 1_024 / Int(LessonByteWindow.pageSize)
            self.window.trim(protecting: self.receivingPages)
        }
    }

    #if DEBUG
    func debugRetainedBytes() async -> Int {
        await withCheckedContinuation { reply in queue.async { reply.resume(returning: self.window.byteCount) } }
    }
    #endif

    func resourceLoader(_ loader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard request.request.url?.scheme == Self.scheme else { return false }
        if let info = request.contentInformationRequest {
            info.contentType = UTType.mpeg4Movie.identifier
            info.contentLength = size
            info.isByteRangeAccessSupported = true
        }
        guard let data = request.dataRequest else { request.finishLoading(); return true }
        guard data.requestedOffset >= 0, data.requestedOffset <= size,
              data.requestsAllDataToEndOfResource || data.requestedLength >= 0 else {
            request.finishLoading(with: URLError(.badServerResponse))
            return true
        }
        requests[ObjectIdentifier(request)] = request
        serve()
        return true
    }

    func resourceLoader(_ loader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
        requests[ObjectIdentifier(request)] = nil
        serve()
    }

    /// Share an in-flight page across probes, playback and seeks. Serve data
    /// incrementally as it arrives, without waiting for a complete page.
    private func serve() {
        var needed: [Int64: Int64] = [:]
        for (id, request) in requests {
            guard !request.isCancelled, !request.isFinished, let data = request.dataRequest else {
                requests[id] = nil
                continue
            }
            let start = data.requestedOffset
            let end = data.requestsAllDataToEndOfResource ? size : start + min(size - start, Int64(data.requestedLength))
            var cursor = max(start, data.currentOffset)
            while cursor < end, let part = window.read(from: cursor, to: end) {
                data.respond(with: part)
                cursor += Int64(part.count)
            }
            if cursor == end {
                requests[id] = nil
                request.finishLoading()
            } else {
                let page = LessonByteWindow.base(cursor)
                needed[page] = max(needed[page] ?? 0, end)
            }
        }
        for (id, flight) in flights {
            if flight.cursor == flight.range.upperBound {
                flights[id] = nil
            } else if needed[LessonByteWindow.base(flight.cursor)] == nil {
                // Finish the tail of a short metadata probe if there's no
                // competing seek. Never carry a long obsolete transfer.
                if needed.isEmpty && flight.range.upperBound - flight.cursor <= LessonByteWindow.pageSize { continue }
                flights[id] = nil
                flight.task.cancel()
            }
        }
        for (page, target) in needed where flights.count < 2 {
            guard let range = window.missingRange(page: page, through: target, size: size,
                occupied: flights.values.map(\.range)) else { continue }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            let task = session.dataTask(with: request)
            flights[task.taskIdentifier] = Flight(task: task, range: range, cursor: range.lowerBound)
            task.resume()
        }
        window.trim(protecting: receivingPages)
    }

    private func fail(_ task: URLSessionTask) {
        guard let flight = flights.removeValue(forKey: task.taskIdentifier) else { return }
        task.cancel()
        for (id, request) in requests {
            guard let data = request.dataRequest,
                  flight.range.contains(max(data.requestedOffset, data.currentOffset)) else { continue }
            requests[id] = nil
            if !request.isCancelled { request.finishLoading(with: URLError(.badServerResponse)) }
        }
        serve()
    }

    // URLSession retains its delegate. Keep the reverse reference weak, and
    // reject a server that ignores Range before it can send a whole movie.
    private final class NetworkDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        weak var owner: LessonStream?
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
            guard let owner, let flight = owner.flights[dataTask.taskIdentifier] else {
                completionHandler(.cancel); return
            }
            guard let http = response as? HTTPURLResponse,
                  (http.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity",
                  LessonByteWindow.matches(range: flight.range, size: owner.size,
                status: http.statusCode, header: http.value(forHTTPHeaderField: "Content-Range")) else {
                completionHandler(.cancel)
                owner.fail(dataTask)
                return
            }
            completionHandler(.allow)
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard let owner, let flight = owner.flights[dataTask.taskIdentifier] else { return }
            guard Int64(data.count) <= flight.range.upperBound - flight.cursor,
                  owner.window.append(data, at: flight.cursor) else { owner.fail(dataTask); return }
            owner.flights[dataTask.taskIdentifier]?.cursor += Int64(data.count)
            owner.serve()
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            // Completed ranges were retired as soon as their last bytes
            // arrived. Only a short or failed response can remain here.
            owner?.fail(task)
        }
    }
}
