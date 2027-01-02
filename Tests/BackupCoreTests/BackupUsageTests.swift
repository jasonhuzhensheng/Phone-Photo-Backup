import Foundation
import Testing
@testable import BackupCore

@Suite struct BackupUsageTests {
    private func write(_ root: URL, _ path: String, size: Int) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 7, count: size).write(to: url)
    }

    @Test func countsFilesByTypeForEachBackup() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ppb-usage-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try write(root, "A_backup/DCIM/100APPLE/IMG_1.HEIC", size: 10)
        try write(root, "A_backup/DCIM/100APPLE/IMG_2.heic", size: 20)
        try write(root, "A_backup/DCIM/100APPLE/IMG_2.MOV", size: 300)
        try write(root, "A_backup/DCIM/100APPLE/IMG_2.AAE", size: 1)
        try write(root, "A_backup/README", size: 2)
        try write(root, "A_backup/.phone-photo-backup-staging/IMG_9.MOV", size: 999)
        try write(root, "B_backup/IMG_3.mov", size: 40)
        try write(root, "Not a backup/IMG_4.JPG", size: 999)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("B_backup/link.mov"),
                                                   withDestinationURL: root.appendingPathComponent("B_backup/IMG_3.mov"))
        var manifest = Manifest(schemaVersion: BackupEngine.schemaVersion, sourceName: "A", updatedAt: nil, files: [:])
        try manifest.write(to: root.appendingPathComponent("A_backup/\(BackupEngine.manifestName)").path)
        // The same stored file seen under two names counts once.
        manifest.record("x/IMG_1.HEIC", sha256: "1", size: 10, backupPath: "../A_backup/DCIM/100APPLE/IMG_1.HEIC")
        manifest.record("y/IMG_1.HEIC", sha256: "1", size: 10, backupPath: "../A_backup/DCIM/100APPLE/IMG_1.HEIC")
        manifest.record("x/IMG_3.mov", sha256: "3", size: 40, backupPath: "IMG_3.mov")
        try manifest.write(to: root.appendingPathComponent("B_backup/\(BackupEngine.manifestName)").path)

        let list = try BackupUsage.scan(root)
        #expect(list.map(\.name) == ["A_backup", "B_backup"])
        #expect(list[0].types.map(\.name) == ["MOV", "HEIC", "", "AAE"])
        #expect(list[0].types.map(\.count) == [1, 2, 1, 1])
        #expect(list[0].types.map(\.bytes) == [300, 30, 2, 1])
        #expect(list[0].types.map(\.kind) == [.video, .photo, .other, .edit])
        #expect(list[0].count == 5 && list[0].bytes == 333 && list[0].count(of: .photo) == 2)
        #expect(list.map(\.storedElsewhere) == [0, 1])
        #expect(list[1].count == 1 && list[1].bytes == 40)

        let total = BackupUsage.total(list, at: root)
        #expect(total.count == 6 && total.bytes == 373)
        #expect(total.types.first?.name == "MOV" && total.types.first?.bytes == 340)

        #expect(throws: CancellationError.self) { try BackupUsage.scan(root, isCancelled: { true }) }
        #expect(throws: (any Error).self) { try BackupUsage.scan(root.appendingPathComponent("unplugged")) }
    }
}
