import Foundation
import Testing
@testable import BackupCore

@Suite struct LibraryDuplicatesTests {
    let day = Date(timeIntervalSince1970: 1_700_000_000)

    func photo(_ id: String, size: Int64 = 100, name: String = "IMG_0001.HEIC", at seconds: Double = 0,
               live: Int64? = nil, edited: Bool = false, favorite: Bool = false, location: Bool = false,
               albums: Set<String> = []) -> LibraryEntry {
        LibraryEntry(id: id, filename: name, isVideo: false, width: 4032, height: 3024,
                    date: day.addingTimeInterval(seconds),
                    originals: [.init(role: 1, size: size)] + (live.map { [.init(role: 9, size: $0)] } ?? []),
                    isEdited: edited, isFavorite: favorite, hasLocation: location, albums: albums)
    }

    @Test func onlyItemsWithTheSameFilesAreCandidates() {
        let sets = LibraryDuplicates.candidates([
            photo("a"), photo("b"), photo("c", size: 101),
            photo("live", live: 50),            // a Live Photo is not a copy of its still
            photo("unknown", size: 0), photo("unknown2", size: 0),
        ])
        #expect(sets.map { $0.map(\.id) } == [["a", "b"]])
    }

    @Test func sameSizeButOtherBytesIsNoDuplicate() {
        let set = [photo("a"), photo("b"), photo("c")]
        let groups = LibraryDuplicates.groups(in: set, digests: ["a": "1", "b": "2", "c": "1"])
        #expect(groups.count == 1)
        #expect(groups[0].items.map(\.id) == ["a", "c"])
        #expect(groups[0].certain.map(\.id) == ["c"])
    }

    @Test func itemsOnlyInICloudAreNeverCertain() {
        let set = [photo("a"), photo("b"), photo("later", at: 60)]
        let groups = LibraryDuplicates.groups(in: set, digests: [:])
        #expect(groups.map { $0.items.map(\.id) } == [["a", "b"]])
        #expect(groups[0].certain.isEmpty)
        #expect(groups[0].removable.map(\.id) == ["b"])

        let one = LibraryDuplicates.groups(in: set, digests: ["a": "1"])
        #expect(one[0].verified.isEmpty && one[0].certain.isEmpty)

        let mixed = LibraryDuplicates.groups(in: [photo("a"), photo("b"), photo("cloud", favorite: true)],
                                             digests: ["a": "1", "b": "1"])
        #expect(mixed[0].keeper.id == "a")
        #expect(mixed[0].certain.map(\.id) == ["b"])
        #expect(mixed[0].removable.map(\.id) == ["b", "cloud"])
    }

    @Test func theCopyWithMostOfTheUsersWorkStays() {
        func keeper(_ items: [LibraryEntry]) -> String {
            LibraryDuplicates.groups(in: items, digests: Dictionary(uniqueKeysWithValues: items.map { ($0.id, "1") }))[0].keeper.id
        }
        #expect(keeper([photo("a", favorite: true), photo("b", edited: true)]) == "b")
        #expect(keeper([photo("a", location: true, albums: ["x"]), photo("b", favorite: true)]) == "b")
        #expect(keeper([photo("a"), photo("b", albums: ["x"])]) == "b")
        #expect(keeper([photo("a", at: 5), photo("b")]) == "b")
    }

    @Test func editsAreNeverMarkedAutomatically() {
        let set = [photo("a", edited: true), photo("b", edited: true), photo("c")]
        let group = LibraryDuplicates.groups(in: set, digests: ["a": "1", "b": "1", "c": "1"])[0]
        #expect(group.certain.map(\.id) == ["c"])
        #expect(group.removable.map(\.id) == ["c"])
    }

    @Test func aGroupAlwaysKeepsOne() {
        let group = LibraryDuplicateGroup(items: [photo("a"), photo("b")], verified: ["a", "b"])
        // b was marked; marking a as well makes b the one that stays.
        #expect(LibraryDuplicates.keepingOne(["a", "b"], previous: ["b"], groups: [group]) == ["a"])
        #expect(LibraryDuplicates.keepingOne(["a", "b"], previous: [], groups: [group]) == ["b"])
        #expect(LibraryDuplicates.keepingOne(["b"], previous: [], groups: [group]) == ["b"])
        #expect(LibraryDuplicates.removals([group], marked: ["a", "b"]).isEmpty)
    }

    @Test func theKeptCopyTakesOverFavoriteAndAlbums() {
        let group = LibraryDuplicateGroup(items: [
            photo("a", albums: ["x"]),
            photo("b", name: "IMG_0001.JPG", favorite: true, albums: ["x", "y"]),
            photo("c", name: "photo-77.HEIC"),
        ], verified: [])
        let removal = LibraryDuplicates.removals([group], marked: ["b", "c"])[0]
        #expect(removal.keeper.id == "a")
        #expect(removal.becomesFavorite)
        #expect(removal.addedAlbums == ["y"])
        #expect(removal.unrecognized.map(\.id) == ["c"])
    }

    @Test func largerFilesComeFirstHoweverManyCopies() {
        let small = LibraryDuplicateGroup(items: ["a", "b", "c", "d"].map { photo($0, size: 60) }, verified: [])
        let large = LibraryDuplicateGroup(items: ["e", "f"].map { photo($0, size: 100) }, verified: [])
        #expect([small, large].sorted(by: LibraryDuplicateGroup.largerFirst).map(\.id) == ["e", "a"])
    }

    @Test func theTitleOnlyClaimsWhatWasCompared() {
        func match(_ items: [LibraryEntry], _ verified: Set<String>) -> LibraryDuplicateGroup.Match {
            LibraryDuplicateGroup(items: items, verified: verified).match
        }
        #expect(match([photo("a"), photo("b")], ["a", "b"]) == .identical)
        #expect(match([photo("a", edited: true), photo("b")], ["a", "b"]) == .sameOriginals)
        #expect(match([photo("a"), photo("b"), photo("c")], ["a", "b"]) == .partlyCompared)
        #expect(match([photo("a"), photo("b")], []) == .notCompared)
    }

    @Test func videosMatchByLengthToo() {
        #expect(LibraryDuplicates.Shape(isVideo: true, isLive: false, width: 1, height: 1, duration: 3.01)
                == .init(isVideo: true, isLive: false, width: 1, height: 1, duration: 3.02))
        #expect(LibraryDuplicates.Shape(isVideo: true, isLive: false, width: 1, height: 1, duration: 3)
                != .init(isVideo: true, isLive: false, width: 1, height: 1, duration: 4))
    }
}
