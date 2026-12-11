import Foundation
import Testing
@testable import BackupCore

@Suite struct BackupIndexTests {
    @Test func summarizesAndListsBackedUpFiles() throws {
        let f = try Fixture()
        try Data("simulated video".utf8).write(to: f.source.appendingPathComponent("DCIM/clip.mov"))
        _ = try f.backup()

        let summaries = BackupIndex.summaries(in: f.destination)
        #expect(summaries.count == 1)
        #expect(summaries[0].name == "Phone Export_backup")
        #expect(summaries[0].fileCount == 2)
        #expect(summaries[0].totalBytes == Int64(Fixture.originalBytes.count + 15))
        #expect(summaries[0].updatedAt != nil)

        let files = BackupIndex.files(in: f.destination)
        #expect(files.map(\.sourcePath) == ["DCIM/clip.mov", "DCIM/photo.jpg"])
        #expect(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        #expect(files[0].isVideo && files[1].isImage)
        #expect(files[1].firstBackedUp != nil)
    }

    @Test func emptyLocationHasNoBackups() throws {
        let f = try Fixture()
        #expect(BackupIndex.summaries(in: f.destination).isEmpty)
        #expect(BackupIndex.files(in: f.destination).isEmpty)
    }
}
