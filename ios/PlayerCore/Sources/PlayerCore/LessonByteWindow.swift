import Foundation

/// Bounded LRU pages for one progressive movie. Only compressed MP4 bytes are retained.
public struct LessonByteWindow: Sendable {
    // Small alignments limit the over-read before a distant seek. Consecutive
    // pages share one HTTP round trip when the decoder is reading forward.
    public static let pageSize: Int64 = 128 * 1_024
    public static func base(_ offset: Int64) -> Int64 { offset - offset % pageSize }

    /// Capacity in pages, with incomplete network pages protected during a trim.
    public var limit: Int
    private var pages: [Int64: Data] = [:]
    private var recent: [Int64] = []
    public init(limit: Int) { self.limit = limit }
    public var byteCount: Int { pages.values.reduce(0) { $0 + $1.count } }
    private func length(at base: Int64) -> Int64 { Int64(pages[base]?.count ?? 0) }

    private mutating func touch(_ base: Int64) {
        if recent.last == base { return }
        recent.removeAll { $0 == base }
        recent.append(base)
    }
    @discardableResult
    public mutating func append(_ data: Data, at offset: Int64) -> Bool {
        guard offset >= 0, offset <= Int64.max - Int64(data.count) else { return false }
        var consumed = 0
        while consumed < data.count {
            let cursor = offset + Int64(consumed)
            let base = Self.base(cursor)
            guard length(at: base) == cursor - base else { return false }
            let count = min(data.count - consumed, Int(Self.pageSize - (cursor - base)))
            let start = data.startIndex + consumed
            pages[base, default: Data()].append(data[start..<(start + count)])
            touch(base)
            consumed += count
        }
        return true
    }

    public func missingRange(page: Int64, through target: Int64, size: Int64,
                             occupied: [Range<Int64>]) -> Range<Int64>? {
        guard page >= 0, page < size, page == Self.base(page), length(at: page) <= size - page else { return nil }
        let first = page + length(at: page)
        guard first < target, first < size, !occupied.contains(where: { $0.contains(first) }) else { return nil }
        let cap = page + min(2 * 1_024 * 1_024, size - page)
        var end = page
        repeat {
            end += min(Self.pageSize, cap - end)
        } while end < target && end < cap && pages[end] == nil && !occupied.contains(where: { $0.contains(end) })
        return first < end ? first..<end : nil
    }
    public mutating func read(from offset: Int64, to end: Int64) -> Data? {
        let base = Self.base(offset)
        guard let page = pages[base], offset >= 0, end > offset else { return nil }
        let lower = Int(offset - base), upper = Int(min(end - base, Int64(page.count)))
        guard lower < upper else { return nil }
        touch(base)
        return page.subdata(in: lower..<upper)
    }
    public mutating func trim(protecting inFlight: Set<Int64>) {
        while pages.count > limit, let base = recent.first(where: { !inFlight.contains($0) }) {
            recent.removeAll { $0 == base }
            pages[base] = nil
        }
    }

    public static func matches(range: Range<Int64>, size: Int64, status: Int, header: String?) -> Bool {
        !range.isEmpty && range.lowerBound >= 0 && range.upperBound <= size && status == 206 &&
            header?.lowercased() == "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(size)"
    }
}
