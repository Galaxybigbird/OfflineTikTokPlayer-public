import AVFoundation
import Foundation
import ObjectiveC
import UniformTypeIdentifiers

/// A small, volatile window of the original MP4. AVFoundation still selects the
/// samples and decodes the movie. No file, URL cache, cookies or new credentials.
/// All mutable stream state and delegate callbacks share one serial queue.
final class LessonStream: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let pageSize: Int64 = 512 * 1_024
    private static func base(_ offset: Int64) -> Int64 { offset - offset % pageSize }

    struct Window {
        var limit: Int
        private var pages: [Int64: Data] = [:]
        private var recent: [Int64] = []
        init(limit: Int) { self.limit = limit }
        var byteCount: Int { pages.values.reduce(0) { $0 + $1.count } }
        func length(at base: Int64) -> Int64 { Int64(pages[base]?.count ?? 0) }

        private mutating func touch(_ base: Int64) {
            if recent.last == base { return }
            recent.removeAll { $0 == base }
            recent.append(base)
        }
        mutating func append(_ data: Data, at offset: Int64) {
            let base = LessonStream.base(offset)
            guard base + length(at: base) == offset, Int64(data.count) <= pageSize - (offset - base) else { return }
            pages[base, default: Data()].append(data)
            touch(base)
        }
        mutating func read(from offset: Int64, to end: Int64) -> Data? {
            let base = LessonStream.base(offset)
            guard let page = pages[base], offset >= 0, end > offset else { return nil }
            let lower = Int(offset - base), upper = Int(min(end - base, Int64(page.count)))
            guard lower < upper else { return nil }
            touch(base)
            return page.subdata(in: lower..<upper)
        }
        mutating func trim(protecting inFlight: Set<Int64>) {
            while pages.count > limit, let base = recent.first(where: { !inFlight.contains($0) }) {
                recent.removeAll { $0 == base }
                pages[base] = nil
            }
        }
    }

    private struct Flight {
        let task: URLSessionDataTask
        let range: Range<Int64>
    }
    private static let scheme = "offline-lesson"
    private final class Association: Sendable {}
    private static let association = Association()
    private static var ownerKey: UnsafeRawPointer { UnsafeRawPointer(Unmanaged.passUnretained(association).toOpaque()) }
    private let url: URL
    private let size: Int64
    private let queue = DispatchQueue(label: "Playback.LessonStream", qos: .userInitiated)
    private let session: URLSession
    private var window = Window(limit: 6)
    private var requests: [ObjectIdentifier: AVAssetResourceLoadingRequest] = [:]
    private var flights: [Int64: Flight] = [:]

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
            self.window.limit = conservingMemory ? 2 : (active ? 32 : 6)
            self.window.trim(protecting: Set(self.flights.keys))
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
        var needed = Set<Int64>()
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
                needed.insert(Self.base(cursor))
            }
        }
        for (page, flight) in flights where !needed.contains(page) {
            flights[page] = nil
            flight.task.cancel()
        }
        for page in needed where flights[page] == nil && flights.count < 2 {
            let first = page + window.length(at: page)
            let end = page + min(Self.pageSize, size - page)
            guard first < end else { continue }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            request.setValue("bytes=\(first)-\(end - 1)", forHTTPHeaderField: "Range")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            let task = session.dataTask(with: request)
            flights[page] = Flight(task: task, range: first..<end)
            task.resume()
        }
        window.trim(protecting: Set(flights.keys))
    }

    static func matches(range: Range<Int64>, size: Int64, status: Int, header: String?) -> Bool {
        status == 206 && header?.lowercased() == "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(size)"
    }

    private func fail(_ page: Int64) {
        flights.removeValue(forKey: page)?.task.cancel()
        for (id, request) in requests {
            guard let data = request.dataRequest,
                  Self.base(max(data.requestedOffset, data.currentOffset)) == page else { continue }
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
            guard let owner, let (page, flight) = owner.flights.first(where: { $0.value.task === dataTask }) else {
                completionHandler(.cancel); return
            }
            guard let http = response as? HTTPURLResponse, LessonStream.matches(range: flight.range, size: owner.size,
                status: http.statusCode, header: http.value(forHTTPHeaderField: "Content-Range")) else {
                completionHandler(.cancel)
                owner.fail(page)
                return
            }
            completionHandler(.allow)
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard let owner, let (page, flight) = owner.flights.first(where: { $0.value.task === dataTask }) else { return }
            let offset = page + owner.window.length(at: page)
            guard Int64(data.count) <= flight.range.upperBound - offset else { owner.fail(page); return }
            owner.window.append(data, at: offset)
            owner.serve()
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            guard let owner, let (page, flight) = owner.flights.first(where: { $0.value.task === task }) else { return }
            guard error == nil, page + owner.window.length(at: page) == flight.range.upperBound else {
                owner.fail(page); return
            }
            owner.flights[page] = nil
            owner.serve()
        }
    }
}
