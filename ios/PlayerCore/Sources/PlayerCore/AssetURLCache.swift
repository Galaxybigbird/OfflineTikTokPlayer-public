import Foundation

/// Only an in-memory convenience cache. Catalogs persist asset identities, never signed URLs.
public actor AssetURLCache {
    private struct Entry { let url: URL; let validUntil: Date }
    private struct Flight { let id: UUID; let task: Task<URL, Error> }
    private let ttl: TimeInterval
    private var entries: [AssetReference: Entry] = [:]
    private var inFlight: [AssetReference: Flight] = [:]

    public init(ttl: TimeInterval = 120) {
        self.ttl = max(1, ttl)
    }

    public func resolve(_ asset: AssetReference, at now: Date = Date(), forceRefresh: Bool = false,
                        loader: @escaping @Sendable (AssetReference) async throws -> URL) async throws -> URL {
        if !forceRefresh, let entry = entries[asset], entry.validUntil > now { return entry.url }
        if !forceRefresh, let flight = inFlight[asset] { return try await flight.task.value }
        let id = UUID()
        let task = Task<URL, Error> {
            let url = try await loader(asset)
            guard url.scheme == "https", url.host != nil else {
                throw CatalogError.invalid("The media service returned an insecure URL.")
            }
            return url
        }
        inFlight[asset] = Flight(id: id, task: task)
        do {
            let url = try await task.value
            if inFlight[asset]?.id == id { inFlight.removeValue(forKey: asset) }
            if entries.count >= 256 {
                entries = entries.filter { $0.value.validUntil > now }
                if entries.count >= 256 {
                    let dropCount = entries.count - 191
                    for (key, _) in entries.sorted(by: { $0.value.validUntil < $1.value.validUntil }).prefix(dropCount) {
                        entries.removeValue(forKey: key)
                    }
                }
            }
            entries[asset] = Entry(url: url, validUntil: now.addingTimeInterval(ttl))
            return url
        } catch {
            if inFlight[asset]?.id == id { inFlight.removeValue(forKey: asset) }
            throw error
        }
    }

    public func invalidate(_ asset: AssetReference) {
        entries.removeValue(forKey: asset)
        inFlight.removeValue(forKey: asset)
    }
    public func clear() {
        entries.removeAll()
        inFlight.removeAll()
    }
}
