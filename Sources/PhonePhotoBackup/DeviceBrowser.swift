import AppKit
import BackupCore
import CryptoKit
@preconcurrency import ImageCaptureCore
import Observation
import os

/// Phones and cameras connected over USB, found with ImageCaptureCore: iPhone and iPad, and
/// Android phones in "Transfer photos (PTP)" mode. Reads each device's file list and downloads
/// single files for the backup engine. Never deletes or changes anything on the device.
@MainActor @Observable
final class DeviceBrowser: NSObject {
    struct Device: Identifiable, Equatable {
        let id: String
        var name: String
        var icon: NSImage?
        var state: State
        /// Filled in a moment after connecting; stays nil for phones that are not from Apple.
        var productType: String?
        var systemVersion: String?
    }

    enum State: Equatable {
        /// Connected; the session is opening.
        case connecting
        /// An iPhone or iPad that is locked or does not trust this Mac yet.
        case locked
        /// Reading the file list; `count` items found so far.
        case reading(count: Int)
        /// The complete file list is available.
        case ready(count: Int)
        case failed(String)
    }

    enum DeviceError: LocalizedError {
        case disconnected, notReady, fileMissing

        var errorDescription: String? {
            switch self {
            case .disconnected: String(localized: "The phone was disconnected. Reconnect it and try again.")
            case .notReady: String(localized: "The phone is not ready yet. Unlock it and try again.")
            case .fileMissing: String(localized: "The file is no longer on the phone.")
            }
        }
    }

    private static let log = Logger(subsystem: "io.github.jasonhuzhensheng.PhonePhotoBackup", category: "device")

    private(set) var devices: [Device] = []
    /// Called after a device appears or disappears, with its id.
    @ObservationIgnored var onDeviceAdded: ((String) -> Void)?
    @ObservationIgnored var onDeviceRemoved: ((String) -> Void)?

    @ObservationIgnored private let browser = ICDeviceBrowser()
    @ObservationIgnored private var cameras: [String: ICCameraDevice] = [:]
    /// Relative path → file, filled by `catalog(of:)` and used by `download`.
    /// For each path, every file object the device lists for it, newest first. After a session
    /// restart a camera can list the same file again next to the old, no longer usable object.
    @ObservationIgnored private var catalogs: [String: [String: [ICCameraFile]]] = [:]
    /// "name|size" → paths in the current file list, to find files whose folder name changed.
    @ObservationIgnored private var pathsByNameSize: [String: [String: [String]]] = [:]
    /// Devices with a session request in flight.
    @ObservationIgnored private var opening: Set<String> = []
    /// Background loop that keeps sessions healthy (see `superviseSessions`).
    @ObservationIgnored private var watchdog: Task<Void, Never>?
    /// Pacing: when a session was last requested / restarted, and when the file count last moved.
    @ObservationIgnored private var lastOpen: [String: Date] = [:]
    @ObservationIgnored private var lastRestart: [String: Date] = [:]
    @ObservationIgnored private var progress: [String: (count: Int, since: Date)] = [:]
    /// Devices whose current session has delivered a complete file list.
    @ObservationIgnored private var catalogComplete: Set<String> = []
    /// File count of the last complete list, kept while the phone is away, so a reconnect is quick.
    @ObservationIgnored private var lastCount: [String: Int] = [:]
    /// Devices whose list grew and will be counted again in a moment (see `refreshSoon`).
    @ObservationIgnored private var refreshPending: Set<String> = []
    /// USB disconnects per phone, to point out a loose cable or a bad port.
    private(set) var drops: [String: ConnectionDrops] = [:]
    /// Device → path → how often the connection went away while that file was being read.
    private(set) var lostReading: [String: [String: Int]] = [:]

    func device(_ id: String) -> Device? { devices.first { $0.id == id } }

    /// Self-check only: a made-up phone whose connection keeps dropping, perhaps because of `file`.
    func showSampleDrops(_ id: String, file: String? = nil) {
        guard SelfCheck.directory != nil else { return }
        for _ in 0..<4 { drops[id, default: ConnectionDrops()].record() }
        lostReading[id] = file.map { [$0: 2] }
    }

    func start() {
        guard !browser.isBrowsing else { return }
        browser.delegate = self
        let mask = ICDeviceTypeMask.camera.rawValue | ICDeviceLocationTypeMask.local.rawValue
        if let typeMask = ICDeviceTypeMask(rawValue: mask) {
            browser.browsedDeviceTypeMask = typeMask
        }
        browser.start()
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                self?.superviseSessions()
            }
        }
    }

    /// Runs every 2 s and nudges devices that are not getting anywhere, at a calm pace so that
    /// requests never pile up (an immediate reopen after a close gets "session already open"):
    /// - shown as locked but no longer restricted (the unlock callback was missed): restart;
    /// - no session and none requested: request one (every 4 s at most). While an iPhone is locked
    ///   this is what makes it report the unlock and show "Trust this computer?";
    /// - reading the file list with no progress for 45 s: restart.
    private func superviseSessions() {
        let now = Date()
        for entry in devices {
            guard let camera = cameras[entry.id] else { continue }
            let id = entry.id
            switch entry.state {
            case .ready, .failed:
                progress[id] = nil
                continue
            case .locked where !camera.isAccessRestrictedAppleDevice:
                Self.log.info("device unlocked without a callback; restarting session")
                restartSession(camera)
                continue
            case .reading(let count):
                let unchanged = progress[id].flatMap { $0.count == count ? now.timeIntervalSince($0.since) : nil } ?? 0
                if catalogComplete.contains(id),
                   FileListSettling.isSettled(count: count, unchangedFor: unchanged, lastCount: lastCount[id]) {
                    Self.log.notice("file list settled: \(count) files")
                    progress[id] = nil
                    lastCount[id] = count
                    update(id) { $0.state = .ready(count: count) }
                    continue
                }
                if let last = progress[id], last.count == count {
                    let stable = now.timeIntervalSince(last.since)
                    if catalogComplete.contains(id), count == 0, stable > 15, camera.hasOpenSession {
                        // An empty list right after (re)connecting is not real: read it again.
                        Self.log.info("empty file list; restarting session")
                        progress[id] = nil
                        restartSession(camera)
                        continue
                    }
                    if !catalogComplete.contains(id), stable > 45, camera.hasOpenSession {
                        Self.log.info("file list stalled; restarting session")
                        progress[id] = nil
                        restartSession(camera)
                        continue
                    }
                } else {
                    progress[id] = (count, now)
                }
            case .locked, .connecting:
                break
            }
            if !camera.hasOpenSession, !opening.contains(id),
               now.timeIntervalSince(lastOpen[id] ?? .distantPast) >= 4 {
                openSession(camera)
            }
        }
    }

    // MARK: Reading the file list

    /// Waits until the device has delivered its complete file list. Throws when the device is
    /// disconnected, fails, or the calling task is cancelled.
    func waitUntilReady(_ id: String) async throws {
        var retried = false
        while true {
            guard let device = device(id), let camera = cameras[id] else { throw DeviceError.disconnected }
            switch device.state {
            case .ready:
                return
            case .failed(let message):
                // Try once more: a freshly trusted iPhone often needs a new session.
                guard !retried else { throw FailedError(message: message) }
                retried = true
                restartSession(camera, force: true)
            case .connecting, .locked, .reading:
                break // superviseSessions keeps these moving
            }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    /// Lists every file on the device with a relative path that mirrors its folders.
    func catalog(of id: String) throws -> (name: String, files: [PlannedFile]) {
        guard let camera = cameras[id] else { throw DeviceError.disconnected }
        guard case .ready = device(id)?.state else { throw DeviceError.notReady }
        var byPath: [String: [ICCameraFile]] = [:]
        var files: [PlannedFile] = []

        func add(_ file: ICCameraFile, _ folders: [String]) {
            let path = BackupEngine.devicePath(folders + [file.name ?? "_"])
            if byPath[path] == nil {
                files.append(PlannedFile(relativePath: path, size: Int64(file.fileSize)))
            }
            if byPath[path]?.contains(where: { $0 === file }) != true {
                byPath[path, default: []].insert(file, at: 0) // later entries are the fresher ones
            }
        }
        func visit(_ items: [ICCameraItem]?, _ folders: [String]) {
            for item in items ?? [] {
                if let folder = item as? ICCameraFolder {
                    visit(folder.contents, folders + [folder.name ?? "_"])
                } else if let file = item as? ICCameraFile {
                    add(file, folders)
                    // Live Photo videos and edit files (.AAE) can be attached to the main file.
                    for case let sidecar as ICCameraFile in file.sidecarFiles ?? [] {
                        add(sidecar, folders)
                    }
                }
            }
        }
        visit(camera.contents, [])
        catalogs[id] = byPath
        var index: [String: [String]] = [:]
        for file in files {
            index["\((file.relativePath as NSString).lastPathComponent)|\(file.size)", default: []].append(file.relativePath)
        }
        pathsByNameSize[id] = index
        return (camera.name ?? String(localized: "Phone"), files)
    }

    // MARK: Review: hashing and thumbnails

    /// Every file in the last catalog, with its date and (for videos) length.
    func items(of id: String) -> [PhoneItem] {
        (catalogs[id] ?? [:]).compactMap { path, files in
            guard let file = files.first else { return nil }
            return PhoneItem(relativePath: path, size: Int64(file.fileSize), date: file.creationDate,
                      duration: file.duration > 0 ? file.duration : nil)
        }
    }

    /// SHA-256 of a file on the phone, read in chunks without saving it to disk.
    func sha256(deviceID: String, path: String, size expectedSize: Int64) async throws -> String {
        let file = try await availableFile(deviceID: deviceID, path: path, size: expectedSize)
        let size = Int64(file.fileSize)
        var hasher = StreamingSHA256()
        var offset: Int64 = 0
        let chunk: Int64 = 8 << 20
        while offset < size {
            try Task.checkCancellation()
            let length = min(chunk, size - offset)
            let data = try await file.requestReadData(atOffset: off_t(offset), length: off_t(length))
            guard !data.isEmpty else { throw BackupError(.downloadIncomplete) }
            hasher.update(data)
            offset += Int64(data.count)
        }
        return hasher.finalize()
    }

    /// A preview image of a file on the phone, at most `maxPixelSize` pixels wide or high.
    func thumbnail(deviceID: String, path: String, maxPixelSize: Int = 480) async -> NSImage? {
        guard let file = catalogs[deviceID]?[path]?.first,
              let data = try? await file.requestThumbnailData(options: [.imageSourceThumbnailMaxPixelSize: maxPixelSize])
        else { return nil }
        return NSImage(data: data)
    }

    /// Reads part of a file on the phone, so a video can be previewed without downloading it.
    /// Waits while the phone is locked or reconnecting, like a download.
    func readData(deviceID: String, path: String, size: Int64, offset: Int64, length: Int) async throws -> Data {
        let file = try await availableFile(deviceID: deviceID, path: path, size: size)
        let data = try await file.requestReadData(atOffset: off_t(offset), length: off_t(length))
        guard !data.isEmpty || length == 0 else { throw BackupError(.downloadIncomplete) }
        return data
    }

    // MARK: Downloading

    /// Downloads one file into `directory` and returns its URL.
    ///
    /// An iPhone that auto-locks or is briefly unplugged drops its connection. Instead of failing,
    /// this waits until the phone is back and unlocked, rereads its file list and carries on.
    /// The wait ends only when the file arrives, the file is gone from the phone, or the task is
    /// cancelled (the Stop button); for a file that broke the connection, see `ReconnectPatience`.
    /// If the connection goes away while this file is being read, it throws `ConnectionLost`,
    /// so that the file is put off and the others go on.
    func download(deviceID: String, path: String, size: Int64, into directory: URL) async throws -> URL {
        var failures = 0
        var tried: [ICCameraFile] = []
        while true {
            let file = try await availableFile(deviceID: deviceID, path: path, size: size, avoiding: tried)
            do {
                let url = try await requestDownload(file, path: path, into: directory)
                lostReading[deviceID]?[path] = nil
                return url
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                Self.log.error("download failed for \(path, privacy: .private): \(error.localizedDescription, privacy: .public)")
                tried.append(file)
                // Give the delegate callbacks a moment to report a lock or disconnect; the
                // phone can take a few seconds to go away after the read has failed.
                for _ in 0..<8 where isUsable(deviceID) { try await Task.sleep(for: .milliseconds(500)) }
                guard isUsable(deviceID) else {
                    lostReading[deviceID, default: [:]][path, default: 0] += 1
                    throw ConnectionLost()
                }
                failures += 1
                guard failures < 5 else { throw error }
                // The object may be left over from an earlier session: read the file list
                // again and try another object for the same path.
                catalogs[deviceID] = nil
            }
        }
    }

    /// True while the device is connected, unlocked and has a current file list.
    func isUsable(_ id: String) -> Bool {
        guard let camera = cameras[id], !camera.isAccessRestrictedAppleDevice, catalogs[id] != nil,
              case .ready = device(id)?.state else { return false }
        return true
    }

    /// Waits until `path` can be downloaded from the device, rereading the file list if needed.
    private func availableFile(deviceID id: String, path: String, size: Int64,
                               avoiding tried: [ICCameraFile] = []) async throws -> ICCameraFile {
        var waitingSince: Date?
        while true {
            if let camera = cameras[id], !camera.isAccessRestrictedAppleDevice, case .ready = device(id)?.state {
                if catalogs[id] == nil { _ = try catalog(of: id) }
                var candidates = catalogs[id]?[path] ?? []
                if candidates.isEmpty {
                    // The phone may have moved the file to another folder (folder names shift
                    // while a large library is listed): find it by name and size.
                    let key = "\((path as NSString).lastPathComponent)|\(size)"
                    candidates = (pathsByNameSize[id]?[key] ?? []).flatMap { catalogs[id]?[$0] ?? [] }
                }
                guard !candidates.isEmpty else { throw DeviceError.fileMissing }
                // Prefer an object not tried yet; if all were tried, retry the freshest.
                let file = candidates.first { candidate in !tried.contains { $0 === candidate } } ?? candidates[0]
                if let waitingSince {
                    Self.log.notice("device back after \(Date().timeIntervalSince(waitingSince), format: .fixed(precision: 1))s")
                }
                return file
            }
            if waitingSince == nil {
                waitingSince = Date()
                Self.log.notice("waiting for the device to reconnect or unlock")
            }
            if ReconnectPatience.isOver(waited: -waitingSince!.timeIntervalSinceNow,
                                        breaks: lostReading[id]?[path] ?? 0) {
                Self.log.notice("giving up waiting for a file that keeps breaking the connection")
                throw ConnectionLost()
            }
            if let camera = cameras[id], case .connecting = device(id)?.state { openSession(camera) }
            try await Task.sleep(for: .milliseconds(500))
        }
    }

    private func requestDownload(_ file: ICCameraFile, path: String, into directory: URL) async throws -> URL {
        let ext = (path as NSString).pathExtension
        let name = UUID().uuidString.lowercased() + (ext.isEmpty ? "" : "." + ext)
        let options: [ICDownloadOption: Any] = [
            .downloadsDirectoryURL: directory,
            .saveAsFilename: name,
            .overwrite: false,
        ]
        let once = ResumeOnce<URL>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                once.continuation = continuation
                let progress = file.requestDownload(options: options) { filename, error in
                    if let error {
                        once.resume(.failure(error))
                    } else {
                        let saved = filename ?? name
                        let url = saved.hasPrefix("/") ? URL(fileURLWithPath: saved)
                                                       : directory.appendingPathComponent(saved)
                        once.resume(.success(url))
                    }
                }
                once.progress = progress
                if progress == nil, !once.isFinished {
                    once.resume(.failure(DeviceError.notReady))
                }
            }
        } onCancel: {
            once.cancel()
        }
    }

    // MARK: Device bookkeeping (main thread)

    private static func identifier(_ device: ICDevice) -> String {
        device.uuidString ?? String(UInt(bitPattern: ObjectIdentifier(device).hashValue))
    }

    /// Asks the device to open a session unless one is open or already requested. Uses the
    /// delegate-based call; inside async code Swift would otherwise pick the async overload.
    private func openSession(_ device: ICDevice) {
        let id = Self.identifier(device)
        guard !device.hasOpenSession, !opening.contains(id) else { return }
        opening.insert(id)
        lastOpen[id] = Date()
        catalogComplete.remove(id)
        device.requestOpenSession()
    }

    private func update(_ id: String, _ change: (inout Device) -> Void) {
        guard let index = devices.firstIndex(where: { $0.id == id }) else { return }
        change(&devices[index])
    }

    /// Asks the phone for its model and system version; nil when it has none to tell.
    func readInfo(_ id: String) async -> PhoneInfo.Info? {
        guard let camera = cameras[id], let info = await PhoneInfo.read(id: id, location: UInt32(bitPattern: camera.usbLocationID))
        else { return nil }
        update(id) { $0.productType = info.productType; $0.systemVersion = info.systemVersion }
        return info
    }

    private func added(_ camera: ICCameraDevice) {
        let id = Self.identifier(camera)
        Self.log.info("added \(camera.name ?? "?", privacy: .public) restricted=\(camera.isAccessRestrictedAppleDevice)")
        if let existing = cameras[id] {
            guard existing !== camera else { return }
            // The system re-announced the same phone with a new object: switch to it.
            existing.delegate = nil
            catalogs[id] = nil
            opening.remove(id)
        }
        cameras[id] = camera
        camera.delegate = self
        let icon = camera.icon.map { NSImage(cgImage: $0, size: .zero) }
        let state: State = camera.isAccessRestrictedAppleDevice ? .locked : .connecting
        if devices.contains(where: { $0.id == id }) {
            update(id) { $0.state = state; $0.icon = icon ?? $0.icon }
        } else {
            devices.append(Device(id: id, name: camera.name ?? String(localized: "Phone"), icon: icon, state: state))
        }
        // Back up originals (HEIC/HEVC), not JPEG/H.264 conversions.
        if camera.capabilities.contains(ICDeviceCapability.cameraDeviceSupportsHEIF.rawValue) {
            camera.mediaPresentation = .originalAssets
        }
        // Opening a session starts reading the file list (and shows "Trust this computer?" on iPhone).
        openSession(camera)
        onDeviceAdded?(id)
    }

    private func removed(_ device: ICDevice) {
        let id = Self.identifier(device)
        // Ignore a stale object for a phone that has already been re-announced.
        guard let current = cameras[id], current === device else { return }
        drops[id, default: ConnectionDrops()].record()
        Self.log.notice("removed \(device.name ?? "?", privacy: .public)")
        cameras[id] = nil
        catalogs[id] = nil
        opening.remove(id)
        devices.removeAll { $0.id == id }
        onDeviceRemoved?(id)
    }

    /// An iPhone announces its files in very many small steps, and counting tens of thousands of
    /// files at each of them slows the listing down: count at most twice a second.
    private func refreshSoon(_ device: ICDevice) {
        let id = Self.identifier(device)
        guard refreshPending.insert(id).inserted else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self else { return }
            self.refreshPending.remove(id)
            if self.cameras[id] === device { self.refresh(device) }
        }
    }

    private func refresh(_ device: ICDevice, catalogComplete: Bool = false) {
        let id = Self.identifier(device)
        guard let camera = cameras[id] else { return }
        // Count each file once: after a session restart a camera may list files twice.
        let count = Set((camera.mediaFiles ?? []).map { "\($0.parentFolder?.name ?? "")/\($0.name ?? "")" }).count
        update(id) { entry in
            if camera.isAccessRestrictedAppleDevice {
                entry.state = .locked
            } else if catalogComplete {
                // The "complete" callback comes long before an iPhone with a large library has
                // listed everything (seen: 9,366 items at 0.5 s, 97,840 after 20 s), and folder
                // names shift while it grows. superviseSessions marks it ready once it is stable.
                entry.state = .reading(count: count)
            } else if case .ready(let old) = entry.state {
                if count != old {
                    // The list changed: read it again once it has settled.
                    catalogs[id] = nil
                    entry.state = .reading(count: count)
                }
            } else if camera.hasOpenSession {
                entry.state = .reading(count: count)
            }
        }
    }

    private func failed(_ device: ICDevice, _ error: Error) {
        Self.log.error("device error: \(error.localizedDescription, privacy: .public)")
        let id = Self.identifier(device)
        opening.remove(id)
        // "Please unlock" (-9943) and any error while the phone is restricted mean "locked",
        // not a failure: waitUntilReady keeps retrying until the phone is unlocked.
        let code = (error as NSError).code
        let isICC = (error as NSError).domain == "com.apple.ImageCaptureCore"
        if isICC, code == -21347 || code == -9914 {
            // "Session already open": not a failure. Keep waiting for the file list; if none comes,
            // superviseSessions restarts the session after a pause.
            let count = (device as? ICCameraDevice)?.mediaFiles?.count ?? 0
            update(id) { entry in
                if case .ready = entry.state { return }
                entry.state = device.hasOpenSession ? .reading(count: count) : .connecting
            }
        } else if (isICC && code == -9943) || (device as? ICCameraDevice)?.isAccessRestrictedAppleDevice == true {
            update(id) { $0.state = .locked }
        } else {
            update(id) { $0.state = .failed(error.localizedDescription) }
        }
    }

    /// Closes the current session (didCloseSession reopens it after a pause) or opens a new one.
    /// At most once every 10 s per device unless `force` is set.
    private func restartSession(_ device: ICDevice, force: Bool = false) {
        let id = Self.identifier(device)
        if !force, Date().timeIntervalSince(lastRestart[id] ?? .distantPast) < 10 { return }
        lastRestart[id] = Date()
        catalogs[id] = nil
        update(id) { $0.state = .connecting }
        if device.hasOpenSession {
            device.requestCloseSession()
        } else {
            opening.remove(id)
            openSession(device)
        }
    }

    private func sessionClosed(_ device: ICDevice) {
        let id = Self.identifier(device)
        guard cameras[id] === device else { return }
        Self.log.info("session closed")
        catalogComplete.remove(id)
        catalogs[id] = nil
        opening.remove(id)
        let locked = (device as? ICCameraDevice)?.isAccessRestrictedAppleDevice ?? false
        update(id) { $0.state = locked ? .locked : .connecting }
        // Reopen after a short pause (an immediate reopen is refused with "session already open"),
        // also when the phone looks locked: that flag can be stale, and only a session reports the
        // unlock. superviseSessions retries if this request is lost.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard let self, self.cameras[id] === device else { return }
            self.openSession(device)
        }
    }

    private func renamed(_ device: ICDevice) {
        update(Self.identifier(device)) { $0.name = device.name ?? $0.name }
    }
}

/// Incremental SHA-256 for data read from the phone in pieces.
struct StreamingSHA256 {
    private var hasher = CryptoKit.SHA256()
    mutating func update(_ data: Data) { hasher.update(data: data) }
    func finalize() -> String { hasher.finalize().map { String(format: "%02x", $0) }.joined() }
}

private struct FailedError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Resumes a continuation exactly once, whether the download finishes or the task is cancelled.
private final class ResumeOnce<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    var continuation: CheckedContinuation<Value, Error>?
    var progress: Progress?

    var isFinished: Bool { lock.withLock { finished } }

    func resume(_ result: Result<Value, Error>) {
        let continuation: CheckedContinuation<Value, Error>? = lock.withLock {
            guard !finished else { return nil }
            finished = true
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume(with: result)
    }

    func cancel() {
        let progress = lock.withLock { self.progress }
        progress?.cancel()
        resume(.failure(CancellationError()))
    }
}

// MARK: - ImageCaptureCore delegates

/// ImageCaptureCore calls its delegates on the main thread on macOS; hop there if it ever does not.
private func onMain(_ body: @escaping @MainActor @Sendable () -> Void) {
    if Thread.isMainThread {
        MainActor.assumeIsolated(body)
    } else {
        DispatchQueue.main.async(execute: body)
    }
}

extension DeviceBrowser: ICDeviceBrowserDelegate {
    nonisolated func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        guard let camera = device as? ICCameraDevice else { return }
        onMain { self.added(camera) }
    }

    nonisolated func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        onMain { self.removed(device) }
    }

    nonisolated func deviceBrowser(_ browser: ICDeviceBrowser, deviceDidChangeName device: ICDevice) {
        onMain { self.renamed(device) }
    }
}

extension DeviceBrowser: ICCameraDeviceDelegate {
    nonisolated func didRemove(_ device: ICDevice) {
        onMain { self.removed(device) }
    }

    nonisolated func device(_ device: ICDevice, didOpenSessionWithError error: (any Error)?) {
        onMain {
            if let error {
                self.failed(device, error)
            } else {
                self.opening.remove(Self.identifier(device))
                self.refresh(device)
            }
        }
    }

    nonisolated func device(_ device: ICDevice, didCloseSessionWithError error: (any Error)?) {
        onMain { self.sessionClosed(device) }
    }

    nonisolated func device(_ device: ICDevice, didEncounterError error: (any Error)?) {
        guard let error else { return }
        onMain { self.failed(device, error) }
    }

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {
        onMain { self.refreshSoon(camera) }
    }

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {
        onMain { self.refreshSoon(camera) }
    }

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?,
                                  for item: ICCameraItem, error: (any Error)?) {}

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?,
                                  for item: ICCameraItem, error: (any Error)?) {}

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}

    nonisolated func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {}

    nonisolated func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {
        onMain {
            Self.log.info("file list complete: \(device.mediaFiles?.count ?? 0) files")
            self.catalogComplete.insert(Self.identifier(device))
            self.refresh(device, catalogComplete: true)
        }
    }

    nonisolated func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {
        onMain {
            // Unlocked and trusted. Start a fresh session so the complete file list is read again;
            // file objects from before the lock may no longer work.
            let id = Self.identifier(device)
            if self.catalogComplete.contains(id) {
                // Unlocked again after a lock during this session: file objects from before the
                // lock may no longer work, so read the file list again with a fresh session.
                Self.log.info("access restriction removed after a lock; restarting session")
                self.restartSession(device, force: true)
            } else {
                // Part of opening a session: an iPhone reports "please unlock" and then lifts the
                // restriction right away. Keep the session and wait for the file list.
                Self.log.info("access restriction removed; waiting for the file list")
                self.refresh(device)
            }
        }
    }

    nonisolated func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {
        onMain {
            Self.log.info("access restriction enabled (phone locked)")
            self.catalogs[Self.identifier(device)] = nil
            self.refresh(device)
        }
    }
}
