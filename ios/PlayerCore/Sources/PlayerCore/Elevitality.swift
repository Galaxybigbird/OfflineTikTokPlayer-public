import Foundation

/// The helper publishes a separate catalog. Only stable, human-facing lesson
/// links cross devices. Media assets use the same OneDrive records as the feed.
public enum Elevitality {
    public static let catalogName = "elevitality-v1.json"
    public static let course = URL(string: "https://www.elevitality.com/products/elevitality-master-your-mind")!
    public static let sectionPrefix = "elevitality:section:"
    public static let lessonPrefix = "elevitality:lesson:"

    static func number(_ id: String, after prefix: String) -> String? {
        guard id.hasPrefix(prefix) else { return nil }
        let value = id.dropFirst(prefix.count)
        guard (1...20).contains(value.count), value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return String(value)
    }
}

/// Private catalog metadata, always tied to the bytes that were analyzed.
public struct LessonIntro: Codable, Hashable, Sendable {
    public let sourceSHA256: String
    public let endSeconds: Double

    public init(sourceSHA256: String, endSeconds: Double) {
        self.sourceSHA256 = sourceSHA256
        self.endSeconds = endSeconds
    }
}

/// The player and PCM renderer keep absolute source times. The scrubber and
/// system transport operate in the shorter, user-visible timeline.
public struct PlaybackRange: Equatable, Sendable {
    public let start: Double
    public let duration: Double

    public init(start: Double, duration: Double) {
        let total = duration.isFinite ? max(0, duration) : 0
        self.start = (0..<total).contains(start) ? start : 0
        self.duration = total - self.start
    }

    public func elapsed(at sourceTime: Double) -> Double {
        guard sourceTime.isFinite else { return 0 }
        return min(duration, max(0, sourceTime - start))
    }

    public func sourceTime(for elapsed: Double) -> Double {
        guard elapsed.isFinite else { return start }
        return start + min(duration, max(0, elapsed))
    }

    public func skipping(forward: Bool, from sourceTime: Double) -> Double {
        self.sourceTime(for: elapsed(at: sourceTime) + (forward ? 10 : -10))
    }
}

public extension MediaRecord {
    var isElevitalityLesson: Bool { id.hasPrefix(Elevitality.lessonPrefix) }

    var lessonStart: Double {
        guard isElevitalityLesson, status == .ready, kind == .video,
              let intro = lessonIntro, let asset, intro.sourceSHA256 == asset.sha256,
              intro.endSeconds > 0, intro.endSeconds <= 120, intro.endSeconds < duration - 1,
              duration.isFinite else { return 0 }
        return intro.endSeconds
    }

    // Some series put the date first, others last. Keep the printed day
    // unchanged across time zones, and leave undated lesson names intact.
    var lessonDate: String? {
        guard let range = title.range(of: #"\b[0-9]{4}-[0-9]{2}-[0-9]{2}\b"#, options: .regularExpression) else { return nil }
        return String(title[range])
    }

    var lessonHeading: String {
        guard let date = lessonDate else { return title }
        let heading = title.replacingOccurrences(of: date, with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: " |–—-").union(.whitespacesAndNewlines))
        return heading.isEmpty ? creator : heading
    }

    var elevitalityLink: URL? {
        guard let post = Elevitality.number(id, after: Elevitality.lessonPrefix) else { return nil }
        let prefix = Elevitality.course.absoluteString + "/categories/"
        guard sourceURL.hasPrefix(prefix) else { return nil }
        let parts = sourceURL.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[1] == "posts", parts[2] == post,
              Elevitality.number(String(parts[0]), after: "") != nil else { return nil }
        return URL(string: sourceURL)
    }
}

public extension PlaylistRecord {
    var isElevitalitySection: Bool { id.hasPrefix(Elevitality.sectionPrefix) }
}

public extension LibraryCatalog {
    var elevitalitySections: [PlaylistRecord] { playlists.filter(\.isElevitalitySection) }

    /// Only accept an outline from this library. Repeated category names are
    /// valid, so identity and ordering always come from the course, never titles.
    func replacingElevitality(with course: LibraryCatalog) throws -> LibraryCatalog {
        guard libraryID == course.libraryID, !course.playlists.isEmpty, !course.media.isEmpty,
              course.playlists.allSatisfy({
                  Elevitality.number($0.id, after: Elevitality.sectionPrefix) != nil &&
                  !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
              }),
              course.media.allSatisfy({
                  $0.elevitalityLink != nil && !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                  $0.kind == .video && ($0.status == .ready || $0.asset == nil)
              }),
              Set(course.playlists.flatMap(\.itemIDs)) == Set(course.mediaByID.keys) else {
            throw CatalogError.invalid("The Elevitality outline does not match this library.")
        }
        return try LibraryCatalog(libraryID: libraryID,
            media: media.filter { !$0.isElevitalityLesson } + course.media,
            playlists: playlists.filter { !$0.isElevitalitySection } + course.playlists,
            updatedAt: max(updatedAt, course.updatedAt))
    }

    func elevitalitySnapshot() throws -> LibraryCatalog {
        try LibraryCatalog(libraryID: libraryID, media: media.filter(\.isElevitalityLesson),
                           playlists: elevitalitySections, updatedAt: updatedAt)
    }

    /// Downloads should still have a previous/next lesson. The tapped lesson
    /// may itself be streaming while the offline copy finishes.
    func savedLessonQueue(containing id: String, saved: Set<String>) -> [String] {
        guard let section = elevitalitySections.first(where: { $0.itemIDs.contains(id) }) else { return [id] }
        return section.itemIDs.filter { $0 == id || saved.contains($0) }
    }

    /// Resolve in syllabus order, de-duplicate, and never enqueue a web-only lesson.
    func elevitalityDownloads(sectionID: String? = nil, selection: Set<String>? = nil,
                              excluding: Set<String> = []) -> [MediaRecord] {
        var seen = excluding
        return elevitalitySections.filter { sectionID == nil || $0.id == sectionID }
            .flatMap(\.itemIDs).compactMap { id in
                guard selection?.contains(id) ?? true, seen.insert(id).inserted,
                      let item = mediaByID[id], item.isElevitalityLesson,
                      item.status == .ready, item.asset != nil else { return nil }
                return item
            }
    }
}
