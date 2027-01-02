import Foundation

/// How much room the backups take and what kinds of files they hold, counted from the files on disk.
public struct BackupUsage: Sendable, Hashable, Identifiable {
    public enum Kind: String, Sendable, CaseIterable {
        case photo, video, edit, other

        init(fileExtension ext: String) {
            if PhotosImport.imageExtensions.contains(ext) { self = .photo }
            else if PhotosImport.videoExtensions.contains(ext) { self = .video }
            else { self = ext == "aae" ? .edit : .other }
        }
    }

    /// The files with one extension.
    public struct FileType: Sendable, Hashable, Identifiable {
        /// Uppercase extension, "" for files without one.
        public let name: String
        public let kind: Kind
        public let count: Int
        public let bytes: Int64
        public var id: String { name }
    }

    /// Name of the backup folder ("" for all backups together).
    public let name: String
    public let url: URL
    /// Largest first.
    public let types: [FileType]
    /// Files of this phone that another backup already had, so they are not stored again here.
    public let storedElsewhere: Int

    public var id: String { name }
    public var count: Int { types.reduce(0) { $0 + $1.count } }
    public var bytes: Int64 { types.reduce(0) { $0 + $1.bytes } }
    public func count(of kind: Kind) -> Int { types.reduce(0) { $0 + ($1.kind == kind ? $1.count : 0) } }

    /// One entry per backup folder in `destination`, by name. Hidden files (manifests, unfinished copies)
    /// are left out and symbolic links are not followed.
    public static func scan(_ destination: URL, isCancelled: () -> Bool = { false }) throws -> [BackupUsage] {
        // A disconnected drive is an error, not "no backups".
        _ = try FileManager.default.contentsOfDirectory(atPath: destination.path)
        return try PhotosImport.backupFolders(in: destination).map { folder in
            var counts: [String: (count: Int, bytes: Int64)] = [:]
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
            guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys),
                                                             options: .skipsHiddenFiles)
            else { throw CocoaError(.fileReadUnknown) }
            for case let url as URL in files {
                if isCancelled() { throw CancellationError() }
                guard let values = try? url.resourceValues(forKeys: keys),
                      values.isRegularFile == true, values.isSymbolicLink != true else { continue }
                counts[url.pathExtension.lowercased(), default: (0, 0)].count += 1
                counts[url.pathExtension.lowercased()]?.bytes += Int64(values.fileSize ?? 0)
            }
            let manifest = try? Manifest.read(from: folder.appendingPathComponent(BackupEngine.manifestName).path)
            let elsewhere = Set((manifest?.files.values.flatMap { $0 } ?? []).map(\.backupPath).filter { $0.hasPrefix("../") })
            return BackupUsage(name: folder.lastPathComponent, url: folder, types: fileTypes(counts), storedElsewhere: elsewhere.count)
        }
    }

    /// All of `list` together.
    public static func total(_ list: [BackupUsage], at destination: URL) -> BackupUsage {
        var counts: [String: (count: Int, bytes: Int64)] = [:]
        for type in list.flatMap(\.types) {
            counts[type.name.lowercased(), default: (0, 0)].count += type.count
            counts[type.name.lowercased()]?.bytes += type.bytes
        }
        return BackupUsage(name: "", url: destination, types: fileTypes(counts), storedElsewhere: 0)
    }

    private static func fileTypes(_ counts: [String: (count: Int, bytes: Int64)]) -> [FileType] {
        counts.map { FileType(name: $0.key.uppercased(), kind: Kind(fileExtension: $0.key), count: $0.value.count, bytes: $0.value.bytes) }
            .sorted { $0.bytes == $1.bytes ? $0.name < $1.name : $0.bytes > $1.bytes }
    }
}
