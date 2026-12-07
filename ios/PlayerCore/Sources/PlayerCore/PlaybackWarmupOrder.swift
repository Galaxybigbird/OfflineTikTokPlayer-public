import Foundation

public enum PlaybackWarmupOrder {
    public static func ids(current: String?, previous: String?, upcoming: [String], repeatingCurrent: Bool = false) -> [String] {
        var seen = Set<String>()
        let ordered: [String]
        if repeatingCurrent {
            ordered = [current].compactMap { $0 } + Array(upcoming.prefix(1)) + [previous].compactMap { $0 } + Array(upcoming.dropFirst())
        } else {
            ordered = Array(upcoming.prefix(1)) + [current, previous].compactMap { $0 } + Array(upcoming.dropFirst())
        }
        return ordered.filter { seen.insert($0).inserted }
    }
}
