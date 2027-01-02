import AppKit
import BackupCore
import CryptoKit
import Foundation
@preconcurrency import Photos

/// Finding identical items in the Photos library and removing the extra copies.
extension PhotoLibraryImporter {
    enum DuplicateScan: Sendable {
        case reading(done: Int, total: Int)
        case comparing(done: Int, total: Int)
        case finished(DuplicateResult)
    }

    struct DuplicateResult: Sendable {
        var groups: [LibraryDuplicateGroup] = []
        /// Items looked at.
        var scanned = 0
        /// Items Photos gave no file sizes for, so nothing can be said about them.
        var unreadable = 0
    }

    /// Identical photos and videos. File details are read only for items that share their dimensions
    /// with another one, and contents only for items whose files have the same sizes. Nothing is
    /// downloaded from iCloud. Hidden items and bursts are left out.
    static func duplicates() -> AsyncThrowingStream<DuplicateScan, Error> {
        AsyncThrowingStream { continuation in
            let task = Task.detached(priority: .userInitiated) {
                do {
                    let (items, scanned, unreadable) = try readItems { continuation.yield(.reading(done: $0, total: $1)) }
                    let sets = LibraryDuplicates.candidates(items)
                    let digests = try await digests(of: sets.flatMap { $0 }) { continuation.yield(.comparing(done: $0, total: $1)) }
                    let groups = sets.flatMap { LibraryDuplicates.groups(in: $0, digests: digests) }
                    continuation.yield(.finished(DuplicateResult(groups: groups, scanned: scanned, unreadable: unreadable)))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func readItems(progress: (Int, Int) -> Void) throws -> ([LibraryEntry], scanned: Int, unreadable: Int) {
        let options = PHFetchOptions()
        options.includeAssetSourceTypes = [.typeUserLibrary]
        let assets = PHAsset.fetchAssets(with: options)
        func shape(_ asset: PHAsset) -> LibraryDuplicates.Shape? {
            guard asset.mediaType == .image || asset.mediaType == .video, asset.burstIdentifier == nil else { return nil }
            return .init(isVideo: asset.mediaType == .video, isLive: asset.mediaSubtypes.contains(.photoLive),
                         width: asset.pixelWidth, height: asset.pixelHeight, duration: asset.duration)
        }
        var byShape: [LibraryDuplicates.Shape: [Int]] = [:]
        var scanned = 0
        assets.enumerateObjects { asset, position, stop in
            if Task.isCancelled { stop.pointee = true }
            guard let shape = shape(asset) else { return }
            scanned += 1
            byShape[shape, default: []].append(position)
        }
        try Task.checkCancellation()
        let positions = byShape.values.filter { $0.count > 1 }.flatMap { $0 }.sorted()
        let albums = try albumMembership()
        var items: [LibraryEntry] = []
        items.reserveCapacity(positions.count)
        var unreadable = 0
        for (done, position) in positions.enumerated() {
            try Task.checkCancellation()
            if done % 100 == 0 { progress(done, positions.count) }
            autoreleasepool {
                let asset = assets.object(at: position)
                let resources = originals(of: asset)
                let sizes = resources.map { LibraryEntry.Original(role: $0.type.rawValue, size: size(of: $0)) }
                if sizes.isEmpty || sizes.contains(where: { $0.size <= 0 }) { unreadable += 1; return }
                let primary = resources.first { $0.type == .photo || $0.type == .video } ?? resources[0]
                items.append(LibraryEntry(id: asset.localIdentifier, filename: primary.originalFilename,
                                         isVideo: asset.mediaType == .video, width: asset.pixelWidth, height: asset.pixelHeight,
                                         duration: asset.duration, date: asset.creationDate, originals: sizes,
                                         isEdited: asset.hasAdjustments, isFavorite: asset.isFavorite,
                                         hasLocation: asset.location != nil, albums: albums[asset.localIdentifier] ?? []))
            }
        }
        return (items, scanned, unreadable)
    }

    /// The files as they came from the camera, in a fixed order, without what editing added.
    private static func originals(of asset: PHAsset) -> [PHAssetResource] {
        let kinds: Set<PHAssetResourceType> = [.photo, .video, .audio, .alternatePhoto, .pairedVideo]
        return PHAssetResource.assetResources(for: asset).filter { kinds.contains($0.type) }
            .sorted { ($0.type.rawValue, size(of: $0)) < ($1.type.rawValue, size(of: $1)) }
    }

    /// The user's own albums of each item. The album this app collects imports in does not count.
    private static func albumMembership() throws -> [String: Set<String>] {
        var result: [String: Set<String>] = [:]
        var albums: [PHAssetCollection] = []
        PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
            .enumerateObjects { album, _, _ in albums.append(album) }
        for album in albums where album.localizedTitle != albumName && album.canPerform(.addContent) {
            try Task.checkCancellation()
            PHAsset.fetchAssets(in: album, options: nil).enumerateObjects { asset, _, _ in
                result[asset.localIdentifier, default: []].insert(album.localIdentifier)
            }
        }
        return result
    }

    /// A hash of the originals of every item whose files are on this Mac.
    private static func digests(of items: [LibraryEntry], progress: (Int, Int) -> Void) async throws -> [String: String] {
        var result: [String: String] = [:]
        var done = 0
        progress(0, items.count)
        try await withThrowingTaskGroup(of: (String, String?).self) { group in
            var waiting = items.makeIterator()
            func next() {
                guard let id = waiting.next()?.id else { return }
                group.addTask { (id, try await digest(of: id)) }
            }
            for _ in 0..<4 { next() }
            while let (id, digest) = try await group.next() {
                result[id] = digest
                done += 1
                if done % 20 == 0 || done == items.count { progress(done, items.count) }
                next()
            }
        }
        return result
    }

    /// Nil when a file is not on this Mac or cannot be read.
    private static func digest(of identifier: String) async throws -> String? {
        try Task.checkCancellation()
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject else { return nil }
        var parts: [String] = []
        for resource in originals(of: asset) {
            guard let hash = await LocalResourceHash().run(resource) else {
                try Task.checkCancellation()
                return nil
            }
            parts.append("\(resource.type.rawValue):\(hash)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// Moves the extra copies to Recently Deleted in one change; macOS asks the user first. The kept
    /// copy takes over favorite and albums in the same change, so cancelling changes nothing. Groups
    /// that changed in Photos since the scan are left alone. Returns the identifiers deleted.
    static func remove(_ removals: [LibraryDuplicates.Removal]) async throws -> Set<String> {
        var assets: [String: PHAsset] = [:]
        PHAsset.fetchAssets(withLocalIdentifiers: removals.flatMap { [$0.keeper.id] + $0.delete.map(\.id) }, options: nil)
            .enumerateObjects { asset, _, _ in assets[asset.localIdentifier] = asset }
        func unchanged(_ item: LibraryEntry) -> Bool {
            guard let asset = assets[item.id] else { return false }
            return asset.hasAdjustments == item.isEdited && !asset.isHidden
        }
        // Favorites and albums may have changed since the scan; what the kept copy takes over is worked out now.
        let membership = try albumMembership()
        func current(_ item: LibraryEntry) -> LibraryEntry {
            var item = item
            item.isFavorite = assets[item.id]?.isFavorite ?? item.isFavorite
            item.albums = membership[item.id] ?? []
            return item
        }
        let valid = removals.filter { removal in
            unchanged(removal.keeper) && removal.delete.allSatisfy { unchanged($0) && assets[$0.id]!.canPerform(.delete) }
        }.map { removal in
            var removal = removal
            removal.keeper = current(removal.keeper)
            removal.delete = removal.delete.map(current)
            return removal
        }
        let gone = valid.flatMap { $0.delete.map(\.id) }
        guard !gone.isEmpty else { return [] }
        let doomed = gone.compactMap { assets[$0] }
        let favorites = valid.filter(\.becomesFavorite).compactMap { assets[$0.keeper.id] }.filter { $0.canPerform(.properties) }
        var additions: [String: [PHAsset]] = [:]
        for removal in valid {
            for album in removal.addedAlbums { additions[album, default: []].append(assets[removal.keeper.id]!) }
        }
        var albums: [(PHAssetCollection, [PHAsset])] = []
        PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: Array(additions.keys), options: nil)
            .enumerateObjects { album, _, _ in
                if album.canPerform(.addContent) { albums.append((album, additions[album.localIdentifier] ?? [])) }
            }
        let targets = albums
        try await PHPhotoLibrary.shared().performChanges {
            for asset in favorites { PHAssetChangeRequest(for: asset).isFavorite = true }
            for (album, kept) in targets { PHAssetCollectionChangeRequest(for: album)?.addAssets(kept as NSArray) }
            PHAssetChangeRequest.deleteAssets(doomed as NSArray)
        }
        return Set(gone)
    }

    static func image(of identifier: String) async throws -> sending NSImage {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject else {
            throw ImportError.notInLibrary
        }
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        let data: Data = try await withCheckedThrowingContinuation { continuation in
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, info in
                if let data {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: info?[PHImageErrorKey] as? Error ?? ImportError.notInLibrary)
                }
            }
        }
        guard let image = NSImage(data: data) else { throw ImportError.notInLibrary }
        return image
    }
}

/// Hashes one library file without downloading it. Gives up when Photos goes quiet for 30 seconds.
private final class LocalResourceHash: @unchecked Sendable {
    private let lock = NSLock()
    private var hasher = SHA256()
    private var received = 0
    private var request: PHAssetResourceDataRequestID?
    private var continuation: CheckedContinuation<String?, Never>?
    private var finished = false

    func run(_ resource: PHAssetResource) async -> String? {
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = false
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let cancelled = lock.withLock { () -> Bool in
                    if finished { return true }
                    self.continuation = continuation
                    return false
                }
                if cancelled { return continuation.resume(returning: nil) }
                let id = PHAssetResourceManager.default().requestData(for: resource, options: options) { data in
                    self.lock.withLock {
                        self.hasher.update(data: data)
                        self.received += data.count
                    }
                } completionHandler: { error in
                    self.finish(success: error == nil)
                }
                // Stopped before the request was known: cancel it here, or a large video is read to the end.
                let stopped = lock.withLock { () -> Bool in
                    request = id
                    return finished
                }
                if stopped { PHAssetResourceManager.default().cancelDataRequest(id) }
                watch(since: 0)
            }
        } onCancel: {
            self.finish(success: false)
        }
    }

    private func watch(since count: Int) {
        DispatchQueue.global().asyncAfter(deadline: .now() + 30) {
            let (done, now) = self.lock.withLock { (self.finished, self.received) }
            if done { return }
            if now == count { self.finish(success: false) } else { self.watch(since: now) }
        }
    }

    private func finish(success: Bool) {
        let (waiting, hash, id) = lock.withLock { () -> (CheckedContinuation<String?, Never>?, String?, PHAssetResourceDataRequestID?) in
            guard !finished else { return (nil, nil, nil) }
            finished = true
            defer { continuation = nil }
            let hash = success && received > 0 ? hasher.finalize().map { String(format: "%02x", $0) }.joined() : nil
            return (continuation, hash, success ? nil : request)
        }
        if let id { PHAssetResourceManager.default().cancelDataRequest(id) }
        waiting?.resume(returning: hash)
    }
}
