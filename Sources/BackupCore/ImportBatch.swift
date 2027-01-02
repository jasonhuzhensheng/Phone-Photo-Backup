import Foundation

/// Items waiting to be added to Photos together: one change for many items is much faster than
/// one change each. Flush when `isFull`, at the end, and before looking at an item that could be
/// a repeat of one still waiting (`mayRepeat`).
public struct ImportBatch<Element> {
    private let maxCount: Int
    private let maxBytes: Int64
    public private(set) var elements: [Element] = []
    public private(set) var bytes: Int64 = 0
    private var stems: Set<String> = []
    private var hashes: Set<String> = []

    public init(maxCount: Int = 50, maxBytes: Int64 = 1 << 30) {
        self.maxCount = maxCount
        self.maxBytes = maxBytes
    }

    public var isEmpty: Bool { elements.isEmpty }
    public var isFull: Bool { elements.count >= maxCount || bytes >= maxBytes }

    public mutating func append(_ element: Element, filename: String, sha256: [String], size: Int64) {
        elements.append(element)
        bytes += size
        stems.insert(LibraryIndex.stem(filename))
        hashes.formUnion(sha256)
    }

    public func mayRepeat(filename: String) -> Bool { stems.contains(LibraryIndex.stem(filename)) }
    public func mayRepeat(sha256: [String]) -> Bool { sha256.contains(where: hashes.contains) }

    /// Empties the batch and returns what was in it.
    public mutating func take() -> [Element] {
        defer { self = ImportBatch(maxCount: maxCount, maxBytes: maxBytes) }
        return elements
    }

    /// Adds `items` with one call to `all`. When that fails nothing was added, so each item is tried
    /// on its own with `one`: a single bad file must not hold back the rest. Results in input order.
    public static func add<ID>(_ items: [Element], all: ([Element]) async throws -> [ID],
                               one: (Element) async throws -> ID) async -> [Result<ID, Error>] {
        if items.count > 1, let ids = try? await all(items), ids.count == items.count {
            return ids.map { .success($0) }
        }
        var results: [Result<ID, Error>] = []
        for item in items {
            do { results.append(.success(try await one(item))) } catch { results.append(.failure(error)) }
        }
        return results
    }
}
