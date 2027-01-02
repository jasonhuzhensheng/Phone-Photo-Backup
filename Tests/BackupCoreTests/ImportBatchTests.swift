import Foundation
import Testing
@testable import BackupCore

@Suite struct ImportBatchTests {
    private struct Refused: Error {}

    @Test func fillsByCountAndBySizeAndEmpties() {
        var batch = ImportBatch<Int>(maxCount: 3, maxBytes: 100)
        batch.append(1, filename: "IMG_1.HEIC", sha256: ["a"], size: 10)
        #expect(!batch.isFull)
        batch.append(2, filename: "IMG_2.MOV", sha256: ["b"], size: 90)
        #expect(batch.isFull)
        #expect(batch.take() == [1, 2])
        #expect(batch.isEmpty && !batch.isFull && batch.bytes == 0)
        #expect(!batch.mayRepeat(sha256: ["a"]) && !batch.mayRepeat(filename: "IMG_1.HEIC"))
        for i in 1...3 { batch.append(i, filename: "IMG_\(i).HEIC", sha256: ["\(i)"], size: 1) }
        #expect(batch.isFull)
    }

    @Test func noticesRepeatsOfWaitingItems() {
        var batch = ImportBatch<Int>()
        batch.append(1, filename: "IMG_1.HEIC", sha256: ["a", "b"], size: 1)
        #expect(batch.mayRepeat(filename: "img_1.mov"))
        #expect(batch.mayRepeat(sha256: ["x", "b"]))
        #expect(!batch.mayRepeat(filename: "IMG_2.HEIC"))
    }

    @Test func oneBadItemDoesNotHoldBackTheRest() async {
        var calls = 0
        let results = await ImportBatch<Int>.add([1, 2, 3], all: { _ -> [Int] in calls += 1; throw Refused() },
                                                 one: { if $0 == 2 { throw Refused() }; return $0 * 10 })
        #expect(calls == 1)
        #expect(results.map { try? $0.get() } == [10, nil, 30])
        let together = await ImportBatch<Int>.add([1, 2], all: { $0.map { $0 * 10 } }, one: { _ in throw Refused() })
        #expect(together.map { try? $0.get() } == [10, 20])
    }

    @Test func editedCopiesNameTheirOriginal() {
        #expect(PhotosImport.originalName(ofEdited: "IMG_E1234.HEIC") == "IMG_1234.HEIC")
        #expect(PhotosImport.originalName(ofEdited: "IMG_1234.HEIC") == nil)
        #expect(PhotosImport.originalName(ofEdited: "IMG_EDIT.JPG") == nil)
    }

    @Test func videosDeletedFromPhotosAreRemembered() throws {
        let f = try ImportFixture()
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        var ledger = ImportLedger()
        ledger.markDeleted([(filename: "IMG_7.MOV", date: date), (filename: "IMG_8.MOV", date: nil)])
        try ledger.write(to: f.destination)
        let library = TimeIndexedLibrary(dates: [], ids: []) { _ in nil }
        try ImportLedger.load(from: f.destination).deletedItems?.forEach { library.add(filename: $0.filename, date: $0.date) }
        #expect(library.contains(filename: "IMG_7.MOV", date: date))
        #expect(!library.contains(filename: "IMG_8.MOV", date: date))
    }
}
