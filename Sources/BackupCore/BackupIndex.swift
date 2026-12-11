import Foundation

/// Read-only view of the backups in a backup location, built from their manifests only
/// (no media file is opened). Used by the MCP tools to report status and find backed-up files.
public enum BackupIndex {
    public struct Summary: Sendable {
        public let name: String
        public let path: String
        /// Distinct files recorded in the manifest (by SHA-256).
        public let fileCount: Int
        public let totalBytes: Int64
        public let updatedAt: Date?
    }

    public struct File: Sendable {
        /// Absolute path of the stored copy.
        public let path: String
        /// Path on the phone or in the source folder.
        public let sourcePath: String
        /// The backup folder that recorded it.
        public let backup: String
        public let size: Int64
        /// When this content was first backed up.
        public let firstBackedUp: Date?
        public var filename: String { (path as NSString).lastPathComponent }
        public var isVideo: Bool { PhotosImport.videoExtensions.contains((path as NSString).pathExtension.lowercased()) }
        public var isImage: Bool { PhotosImport.imageExtensions.contains((path as NSString).pathExtension.lowercased()) }
    }

    public static func summaries(in destination: URL) -> [Summary] {
        PhotosImport.backupFolders(in: destination).compactMap { folder in
            guard let manifest = try? Manifest.read(from: folder.appendingPathComponent(BackupEngine.manifestName).path)
            else { return nil }
            var sizes: [String: Int64] = [:]
            for version in manifest.files.values.flatMap({ $0 }) { sizes[version.sha256] = version.sizeBytes }
            return Summary(name: folder.lastPathComponent, path: folder.path, fileCount: sizes.count,
                           totalBytes: sizes.values.reduce(0, +), updatedAt: manifest.updatedAt.flatMap(parseDate))
        }
    }

    /// Every stored copy in the backup location, one entry per stored path, sorted by source path.
    public static func files(in destination: URL) -> [File] {
        var seen = Set<String>()
        var out: [File] = []
        for folder in PhotosImport.backupFolders(in: destination) {
            guard let manifest = try? Manifest.read(from: folder.appendingPathComponent(BackupEngine.manifestName).path)
            else { continue }
            for (source, versions) in manifest.files {
                for version in versions {
                    let path = BackupEngine.normalized(folder.appendingPathComponent(version.backupPath).path)
                    guard seen.insert(path).inserted else { continue }
                    out.append(File(path: path, sourcePath: source, backup: folder.lastPathComponent,
                                    size: version.sizeBytes, firstBackedUp: parseDate(version.firstSeen)))
                }
            }
        }
        return out.sorted { $0.sourcePath.localizedStandardCompare($1.sourcePath) == .orderedAscending }
    }

    static func parseDate(_ s: String) -> Date? {
        (try? Date(s, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            ?? (try? Date(s, strategy: Date.ISO8601FormatStyle()))
    }
}
