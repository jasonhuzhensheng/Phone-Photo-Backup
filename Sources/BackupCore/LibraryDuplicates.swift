import Foundation

/// One photo or video in the Photos library, described by what is needed to find identical copies.
public struct LibraryEntry: Identifiable, Sendable, Hashable {
    /// An original file of the item. `role` tells a photo from its RAW file or Live Photo video.
    public struct Original: Sendable, Hashable, Comparable {
        public let role: Int
        public let size: Int64

        public init(role: Int, size: Int64) {
            self.role = role
            self.size = size
        }

        public static func < (a: Original, b: Original) -> Bool { (a.role, a.size) < (b.role, b.size) }
    }

    /// Photos `localIdentifier`.
    public let id: String
    public let filename: String
    public let isVideo: Bool
    public let width: Int
    public let height: Int
    public let duration: Double
    public let date: Date?
    /// The originals only. Files made by editing are left out, so an edited item still matches its original.
    public let originals: [Original]
    public let isEdited: Bool
    public var isFavorite: Bool
    public let hasLocation: Bool
    /// The user's own albums it is in.
    public var albums: Set<String>

    public init(id: String, filename: String, isVideo: Bool, width: Int, height: Int, duration: Double = 0,
                date: Date?, originals: [Original], isEdited: Bool = false, isFavorite: Bool = false,
                hasLocation: Bool = false, albums: Set<String> = []) {
        self.id = id
        self.filename = filename
        self.isVideo = isVideo
        self.width = width
        self.height = height
        self.duration = duration
        self.date = date
        self.originals = originals.sorted()
        self.isEdited = isEdited
        self.isFavorite = isFavorite
        self.hasLocation = hasLocation
        self.albums = albums
    }

    public var size: Int64 { originals.reduce(0) { $0 + $1.size } }
}

/// Copies of one photo or video. The first item is the suggested one to keep.
public struct LibraryDuplicateGroup: Identifiable, Sendable, Equatable {
    public let items: [LibraryEntry]
    /// Items whose originals were read and have the same bytes as the other verified ones.
    public let verified: Set<String>

    public var id: String { items[0].id }
    public var keeper: LibraryEntry { items[0] }

    /// Certain copies of the suggested keeper: same bytes, and no edit that would be lost.
    public var certain: [LibraryEntry] {
        guard verified.contains(keeper.id) else { return [] }
        return items.dropFirst().filter { verified.contains($0.id) && !$0.isEdited }
    }

    /// Everything but the keeper, except edited items: their edit exists nowhere else.
    public var removable: [LibraryEntry] { items.dropFirst().filter { !$0.isEdited } }

    /// How much is known about the group as a whole, for its title.
    public enum Match: Sendable { case identical, sameOriginals, partlyCompared, notCompared }
    public var match: Match {
        if verified.isEmpty { return .notCompared }
        if !items.allSatisfy({ verified.contains($0.id) }) { return .partlyCompared }
        return items.contains(where: \.isEdited) ? .sameOriginals : .identical
    }

    /// List order: the largest file first, however many copies there are. The copies of a group are the same size.
    public static func largerFirst(_ a: LibraryDuplicateGroup, _ b: LibraryDuplicateGroup) -> Bool {
        if a.keeper.size != b.keeper.size { return a.keeper.size > b.keeper.size }
        return a.items.count == b.items.count ? a.id < b.id : a.items.count > b.items.count
    }

    public init(items: [LibraryEntry], verified: Set<String>) {
        self.items = items
        self.verified = verified
    }
}

/// Finds identical photos and videos in the Photos library.
public enum LibraryDuplicates {
    /// What Photos knows about an item without opening its files. Items alone in their shape cannot
    /// have a copy, so their files are never looked up.
    public struct Shape: Hashable, Sendable {
        let isVideo: Bool
        let isLive: Bool
        let width: Int
        let height: Int
        let tenths: Int

        public init(isVideo: Bool, isLive: Bool, width: Int, height: Int, duration: Double) {
            self.isVideo = isVideo
            self.isLive = isLive
            self.width = width
            self.height = height
            tenths = isVideo ? Int(exactly: (duration * 10).rounded()) ?? 0 : 0
        }
    }

    private struct Signature: Hashable {
        let isVideo: Bool
        let width: Int
        let height: Int
        let originals: [LibraryEntry.Original]
    }

    /// Sets of items with the same dimensions and the same original files by size. Items Photos gives
    /// no sizes for are left out: nothing can be said about them.
    public static func candidates(_ items: [LibraryEntry]) -> [[LibraryEntry]] {
        var sets: [Signature: [LibraryEntry]] = [:]
        for item in items where !item.originals.isEmpty && item.originals.allSatisfy({ $0.size > 0 }) {
            sets[Signature(isVideo: item.isVideo, width: item.width, height: item.height,
                           originals: item.originals), default: []].append(item)
        }
        return sets.values.filter { $0.count > 1 }.sorted { $0[0].id < $1[0].id }
    }

    /// Groups one candidate set. `digests` holds a hash of the originals of every item that could be
    /// read on this Mac. Items missing there (the original is only in iCloud) join a group only when
    /// taken within the same second, and are never reported as verified.
    public static func groups(in set: [LibraryEntry], digests: [String: String]) -> [LibraryDuplicateGroup] {
        var byDigest: [String: [LibraryEntry]] = [:]
        for item in set { if let digest = digests[item.id] { byDigest[digest, default: []].append(item) } }
        var clusters = byDigest.values.sorted { $0[0].id < $1[0].id }
        var unread: [[LibraryEntry]] = []
        for item in set where digests[item.id] == nil {
            func sameTime(_ cluster: [LibraryEntry]) -> Bool {
                cluster.contains { other in
                    guard let a = item.date, let b = other.date else { return false }
                    return abs(a.timeIntervalSince(b)) < 1
                }
            }
            if let index = clusters.firstIndex(where: sameTime) {
                clusters[index].append(item)
            } else if let index = unread.firstIndex(where: sameTime) {
                unread[index].append(item)
            } else {
                unread.append([item])
            }
        }
        return (clusters + unread).filter { $0.count > 1 }.map { cluster in
            let read = cluster.filter { digests[$0.id] != nil }
            // One file read on its own proves nothing; it takes two to compare.
            let verified = read.count > 1 ? Set(read.map(\.id)) : []
            let sorted = cluster.sorted { better($0, $1, verified: verified) }
            return LibraryDuplicateGroup(items: sorted, verified: verified)
        }
    }

    /// Which copy to keep: an edited one, then one that was compared, then the one that carries the
    /// most of the user's own work, then the earliest.
    static func better(_ a: LibraryEntry, _ b: LibraryEntry, verified: Set<String>) -> Bool {
        func rank(_ item: LibraryEntry) -> [Int] {
            [item.isEdited ? 1 : 0, verified.contains(item.id) ? 1 : 0, item.isFavorite ? 1 : 0,
             item.hasLocation ? 1 : 0, item.albums.count]
        }
        let (x, y) = (rank(a), rank(b))
        if x != y { return y.lexicographicallyPrecedes(x) }
        let (p, q) = (a.date ?? .distantFuture, b.date ?? .distantFuture)
        return p == q ? a.id < b.id : p < q
    }

    /// Makes sure every group keeps at least one item. When a change marked all of them, the best item
    /// that was marked before the change stays instead, or the suggested one when they all were new.
    public static func keepingOne(_ marked: Set<String>, previous: Set<String>, groups: [LibraryDuplicateGroup]) -> Set<String> {
        var result = marked
        for group in groups where group.items.allSatisfy({ marked.contains($0.id) }) {
            let keep = group.items.first { previous.contains($0.id) } ?? group.keeper
            result.remove(keep.id)
        }
        return result
    }

    /// What deleting the marked items means for each group: the copies to delete, the one that stays,
    /// and what it takes over from them.
    public struct Removal: Sendable, Equatable {
        public var keeper: LibraryEntry
        public var delete: [LibraryEntry]
        public var becomesFavorite: Bool { !keeper.isFavorite && delete.contains(where: \.isFavorite) }
        public var addedAlbums: Set<String> {
            delete.reduce(into: Set<String>()) { $0.formUnion($1.albums) }.subtracting(keeper.albums)
        }
        /// Deleted items a later import would not recognize by the kept item's name and time.
        public var unrecognized: [LibraryEntry] {
            delete.filter { item in
                guard LibraryIndex.stem(item.filename) == LibraryIndex.stem(keeper.filename),
                      let a = item.date, let b = keeper.date else { return true }
                return abs(a.timeIntervalSince(b)) > 2
            }
        }
    }

    /// Groups without an unmarked item are left out, so the last copy is never deleted.
    public static func removals(_ groups: [LibraryDuplicateGroup], marked: Set<String>) -> [Removal] {
        groups.compactMap { group in
            let delete = group.items.filter { marked.contains($0.id) }
            guard !delete.isEmpty, let keeper = group.items.first(where: { !marked.contains($0.id) }) else { return nil }
            return Removal(keeper: keeper, delete: delete)
        }
    }
}
