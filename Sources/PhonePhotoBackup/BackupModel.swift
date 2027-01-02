import AppKit
import BackupCore
import Foundation
import Observation

@MainActor @Observable
final class BackupModel {
    enum Phase: Equatable {
        case idle, scanning, ready, backingUp, deleting, finished
    }

    struct DeletionReport {
        var requested = 0
        var deleted = 0
        /// Selected, but without a verified backup copy, so not deleted.
        var notBackedUp: [String] = []
        /// Selected, but not matched to exactly one item in Photos, so not deleted.
        var notInPhotos: [String] = []
        var error: String?
        /// Phone paths of the items that were moved to Recently Deleted.
        var deletedPaths: [String] = []
    }

    enum ImportStage: Equatable {
        case preparing, checkingLibrary, importing
    }

    struct ImportReport {
        var imported = 0
        var alreadyInPhotos = 0
        var duplicates = 0
        var previouslyImported = 0
        var errors: [String] = []
        var cancelled = false
    }

    /// Work for the import lane, which runs next to scanning and backing up.
    struct ImportJob: Identifiable {
        enum Work {
            case backups(folders: [URL], destination: URL)
            case phone(id: String, excluding: [String: String])
        }
        let id = UUID()
        var name: String
        var work: Work
        var confirm: Bool
        /// What was moved to Recently Deleted right before, shown with the result.
        var deletion: DeletionReport?
        var readsPhone: Bool { if case .phone = work { true } else { false } }
    }

    /// Where files are read from: a folder on this Mac, or a phone connected over USB.
    enum Source: Equatable {
        case folder(URL)
        case device(String)
    }

    let devices = DeviceBrowser()
    private(set) var source: Source?
    private(set) var destinationURL: URL?
    private(set) var plan: BackupPlan?
    private(set) var phase: Phase = .idle
    private(set) var processedFiles = 0
    private(set) var processedBytes: Int64 = 0
    private(set) var currentFile = ""
    private(set) var report: BackupReport?
    @ObservationIgnored private var backupClock = WorkClock()
    /// Time left for the running backup; nil until there is a speed to go by.
    private(set) var timeLeft: TimeLeft?
    /// Backups that were interrupted and go on when their phone (or folder) and drive are there.
    private(set) var unfinished: [PendingBackup] = []
    /// The running (or just finished) backup continues an interrupted one.
    private(set) var isResuming = false
    /// Items chosen for deletion before the interruption were left alone.
    private(set) var resumedWithoutDeleting = false
    @ObservationIgnored private var excludedPaths: Set<String> = []
    var alertMessage: String?
    var confirmingStart = false
    /// Folders already backed up elsewhere (another drive, an old export…) to compare with.
    private(set) var referenceFolders: [URL] = []
    /// Free space on the backup volume, measured when scanning.
    private(set) var freeSpace: Int64?

    // Review before backup and deleting through Photos
    private(set) var review: ReviewSession?
    private(set) var deletionReport: DeletionReport?
    @ObservationIgnored private var pendingDeletion: (items: [PhoneItem], requireBackup: Bool)?
    /// "Delete first" in progress from the review list; Cancel stops it before anything is deleted.
    @ObservationIgnored private var deletionTask: Task<Void, Never>?
    /// Show the largest videos and duplicates before backing up a phone.
    var reviewBeforeBackup: Bool {
        didSet { UserDefaults.standard.set(reviewBeforeBackup, forKey: Self.reviewKey) }
    }

    // Importing into Photos. This lane has its own task, queue and progress: phones can be
    // plugged in, scanned and backed up while it runs.
    private(set) var currentImport: ImportJob?
    private(set) var importQueue: [ImportJob] = []
    /// Imports that go on after a restart or when the backup drive is back.
    private(set) var unfinishedImports: [PendingImport] = []
    private(set) var importFile = ""
    private(set) var importTimeLeft: TimeLeft?
    @ObservationIgnored private var importClock = WorkClock()
    @ObservationIgnored private var importTask: Task<Void, Never>?
    /// Deletions noted in the import record while an import holds its own copy of that record.
    @ObservationIgnored private var deletedMeanwhile: [(ImportLedger) -> ImportLedger] = []
    private(set) var importDeletion: DeletionReport?
    private(set) var importStage = ImportStage.preparing
    private(set) var importDone = 0
    private(set) var importTotal = 0
    private(set) var importReport: ImportReport?
    /// Item count and size shown while asking whether to import.
    private(set) var pendingImport: (count: Int, bytes: Int64)?
    var confirmingImport = false
    @ObservationIgnored private var importDecision: CheckedContinuation<Bool, Never>?

    /// Import new photos and videos into Photos after each backup.
    var importToPhotos: Bool {
        didSet { UserDefaults.standard.set(importToPhotos, forKey: Self.importKey) }
    }
    /// Scan, back up (and import) as soon as a phone is connected, with no questions.
    var autoStart: Bool {
        didSet {
            UserDefaults.standard.set(autoStart, forKey: Self.autoStartKey)
            if autoStart, case .device(let id) = source { runAutomaticallyIfNeeded(id) }
        }
    }
    /// Phones already handled automatically since the app started.
    @ObservationIgnored private var autoRan: Set<String> = []
    /// Phones plugged in while the app was busy.
    @ObservationIgnored private var waitingPhones: Set<String> = []
    /// The developer self-check must never touch a real phone or the Photos library.
    private let isSelfCheck = SelfCheck.directory != nil

    private var task: Task<Void, Never>?
    /// Looking for phones backed up earlier; nothing starts by itself until that is known.
    private var discovery: Task<Void, Never>?
    private var discoveryCount = 0
    private static let sourceKey = "sourcePath", destinationKey = "destinationPath", referencesKey = "referencePaths"
    /// Every phone backed up or imported so far, the latest first.
    private(set) var phones: [PhoneRecord] = []
    private static let phonesKey = "phoneRecords"
    private static let importKey = "importToPhotos", autoStartKey = "autoStartOnConnect"
    private static let reviewKey = "reviewBeforeBackup"

    init() {
        let defaults = UserDefaults.standard
        source = Self.existingFolder(defaults.string(forKey: Self.sourceKey)).map(Source.folder)
        destinationURL = Self.existingFolder(defaults.string(forKey: Self.destinationKey))
        referenceFolders = (defaults.stringArray(forKey: Self.referencesKey) ?? []).compactMap(Self.existingFolder)
        importToPhotos = defaults.bool(forKey: Self.importKey)
        autoStart = defaults.bool(forKey: Self.autoStartKey)
        reviewBeforeBackup = defaults.object(forKey: Self.reviewKey) as? Bool ?? true
        devices.onDeviceAdded = { [weak self] id in
            self?.deviceConnected(id)
            self?.readPhoneInfo(id)
        }
        devices.onDeviceRemoved = { [weak self] id in self?.deviceDisconnected(id) }
        if !isSelfCheck {
            unfinished = PendingBackup.load()
            unfinishedImports = PendingImport.load()
            phones = PhoneRecords.decode(defaults.data(forKey: Self.phonesKey))
            findEarlierPhones()
            queueImportsOfEarlierVersion()
            devices.start()
            // The drive may be plugged in (again) later than the phone.
            NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didMountNotification, object: nil,
                                                              queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.findEarlierPhones()
                    self?.resumeUnfinished()
                    self?.resumeImports()
                }
            }
            Task {
                self.resumeUnfinished()
                self.resumeImports()
            }
        }
    }

    var sourceURL: URL? {
        if case .folder(let url) = source { url } else { nil }
    }

    var sourceDevice: DeviceBrowser.Device? {
        if case .device(let id) = source { devices.device(id) } else { nil }
    }

    /// Scanning, backing up or deleting: the source cannot be changed. An import does not count.
    var isBusy: Bool { phase == .scanning || phase == .backingUp || phase == .deleting }
    var isImporting: Bool { currentImport != nil }
    /// Anything running at all: quitting, updating and deleting files wait for it.
    var isWorking: Bool { isBusy || isImporting }
    var canScan: Bool {
        if case .device(let id) = source, importReadsPhone(id) { return false }
        return !isBusy && source != nil && destinationURL != nil
    }
    var canImport: Bool { !isImporting && destinationURL != nil }
    private var importsAfterBackup: Bool { importToPhotos && !isSelfCheck }
    var canStart: Bool { !isBusy && plan != nil && phase == .ready }

    var fractionComplete: Double {
        guard let plan else { return 0 }
        if plan.totalBytes > 0 { return min(1, Double(processedBytes) / Double(plan.totalBytes)) }
        return plan.files.isEmpty ? 1 : Double(processedFiles) / Double(plan.files.count)
    }

    /// The phone is locked or unplugged, so nothing moves and no finish time can be given.
    var isWaitingForPhone: Bool {
        guard case .device(let id) = source else { return false }
        return !isReady(id)
    }

    /// The same for an import that reads the phone itself.
    var importIsWaitingForPhone: Bool {
        guard case .phone(let id, _)? = currentImport?.work else { return false }
        return !isReady(id)
    }

    private func isReady(_ id: String) -> Bool {
        if case .ready = devices.device(id)?.state { return true }
        return false
    }

    var importFraction: Double { importTotal > 0 ? Double(importDone) / Double(importTotal) : 0 }

    // MARK: Folder selection

    /// With `remember: false` (a folder given through MCP) the saved source folder is left as it is.
    func setSource(_ url: URL, remember: Bool = true) {
        guard !isBusy else { return }
        source = .folder(url)
        if remember { UserDefaults.standard.set(url.path, forKey: Self.sourceKey) }
        invalidatePlan()
    }

    func setSourceDevice(_ id: String) {
        guard !isBusy, source != .device(id) else { return }
        source = .device(id)
        invalidatePlan()
    }

    /// A phone that is plugged in while the app is idle becomes the source. In automatic mode it
    /// is then scanned, backed up and (if chosen) imported into Photos right away.
    private func deviceConnected(_ id: String) {
        // Back again: nothing left for the user to do about it.
        if alertMessage == DeviceBrowser.DeviceError.disconnected.localizedDescription { alertMessage = nil }
        guard !isBusy else { return waitForTurn(id) }
        if resumeUnfinished() { return }
        if sourceDevice == nil || autoStart || phase == .finished { setSourceDevice(id) }
        runAutomaticallyIfNeeded(id)
    }

    /// A phone plugged in while another one is being handled gets its turn afterwards.
    private func waitForTurn(_ id: String) {
        guard autoStart, source != .device(id), waitingPhones.insert(id).inserted else { return }
        Task {
            while isBusy {
                await task?.value
                try? await Task.sleep(for: .seconds(1))
            }
            waitingPhones.remove(id)
            if devices.device(id) != nil { deviceConnected(id) }
        }
    }

    private func runAutomaticallyIfNeeded(_ id: String) {
        guard autoStart, !isSelfCheck, !isBusy, source == .device(id), destinationURL != nil,
              !autoRan.contains(id), startsByItself(id) else { return }
        if let discovery {
            Task {
                await discovery.value
                runAutomaticallyIfNeeded(id)
            }
            return
        }
        autoRan.insert(id)
        scan()
        let scanning = task
        Task {
            await scanning?.value
            guard phase == .ready, source == .device(id) else { return }
            startBackup()
        }
    }

    // MARK: Phones backed up before

    func phone(_ id: String) -> PhoneRecord? { phones.first { $0.id == id } }

    /// The record of the phone chosen as the source, when it was backed up or imported before.
    var sourcePhone: PhoneRecord? {
        guard case .device(let id) = source, let phone = phone(id), phone.wasHandled else { return nil }
        return phone
    }

    /// A phone that was backed up or imported before only runs again when the user asks for it.
    private func startsByItself(_ id: String) -> Bool { phone(id)?.wasHandled != true }

    /// "Back Up Again": reads the phone's list, then asks like any backup the user starts.
    func backUpAgain(_ id: String) {
        guard devices.device(id) != nil, !isBusy else { return }
        setSourceDevice(id)
        guard canScan else { return }
        scan()
        let scanning = task
        Task {
            await scanning?.value
            if phase == .ready, source == .device(id) { requestStart() }
        }
    }

    func canBackUpAgain(_ id: String) -> Bool { devices.device(id) != nil && !isBusy && destinationURL != nil && !importReadsPhone(id) }

    /// "Import Again": from the phone's backup when it is there, otherwise from the phone itself.
    func importAgain(_ record: PhoneRecord) {
        guard canImportAgain(record) else { return }
        if let folder = Self.existingFolder(record.backupFolder) {
            addImport(ImportJob(name: record.name, work: .backups(
                folders: [folder], destination: folder.deletingLastPathComponent()), confirm: true))
        } else {
            addImport(phoneImport(record.id, confirm: true))
        }
    }

    func canImportAgain(_ record: PhoneRecord) -> Bool {
        guard !isImporting, !isSelfCheck else { return false }
        return Self.existingFolder(record.backupFolder) != nil
            || (devices.device(record.id) != nil && !(isBusy && source == .device(record.id)))
    }

    private func updatePhone(_ id: String, _ change: (inout PhoneRecord) -> Void) {
        var record = phone(id) ?? PhoneRecord(id: id, name: devices.device(id)?.name ?? String(localized: "Phone"))
        if let device = devices.device(id) {
            record.name = device.name
            record.productType = device.productType ?? record.productType
            record.systemVersion = device.systemVersion ?? record.systemVersion
        }
        change(&record)
        guard record != phone(id) else { return }
        phones = [record] + phones.filter { $0.id != id }
        savePhones()
    }

    private func savePhones() {
        guard !isSelfCheck else { return }
        UserDefaults.standard.set(try? PhoneRecords.encode(phones), forKey: Self.phonesKey)
        // The copy next to the backups is a convenience; without the drive it is written next time.
        if let destination = destinationURL, FileManager.default.fileExists(atPath: destination.path) {
            try? PhoneRecords.save(PhoneRecords.merge(phones, adding: PhoneRecords.load(from: destination)), to: destination)
        }
    }

    private func readPhoneInfo(_ id: String) {
        guard !isSelfCheck else { return }
        Task {
            guard await devices.readInfo(id) != nil, phone(id) != nil else { return }
            updatePhone(id) { _ in }
        }
    }

    /// Records kept next to the backups, and backups made before records were kept.
    private func findEarlierPhones() {
        guard !isSelfCheck, let destination = destinationURL else { return }
        phones = PhoneRecords.merge(phones, adding: PhoneRecords.load(from: destination))
        let skipping = Set(phones.map(\.id)).union(unfinished.compactMap(\.deviceID))
        let previous = discovery
        discoveryCount += 1
        let number = discoveryCount
        discovery = Task {
            await previous?.value
            defer { if number == discoveryCount { discovery = nil } }
            let known = phones
            let (found, recounted) = await Task.detached(priority: .utility) {
                let found = PhoneRecords.discover(in: destination, skipping: skipping)
                guard known.contains(where: { $0.importedAt != nil }), let ledger = try? ImportLedger.load(from: destination) else { return (found, known) }
                return (found, known.map { PhoneRecords.recounted($0, ledger: ledger) })
            }.value
            for (old, new) in zip(known, recounted) where old != new && phone(old.id) == old {
                phones = phones.map { $0.id == new.id ? new : $0 }
            }
            let importing = Set(unfinishedImports.flatMap(\.folders))
            phones = PhoneRecords.merge(phones, adding: found.map { record in
                var record = record
                if let folder = record.backupFolder, importing.contains(folder), let date = record.backedUpAt {
                    record.noteImportStarted(at: date)
                }
                return record
            })
            savePhones()
            for device in devices.devices where phone(device.id) != nil { updatePhone(device.id) { _ in } }
        }
    }

    /// For MCP: until the phones backed up earlier are known.
    func waitForEarlierPhones() async { await discovery?.value }

    private func noteBackup(_ id: String, plan: BackupPlan, report: BackupReport) async {
        let folder = report.backupDirectory
        let pending = await Task.detached(priority: .utility) { PhoneRecords.pendingImport(of: folder) }.value
        updatePhone(id) {
            $0.noteBackup(folder: report.backupDirectory.path, files: report.copied + report.unchanged + report.duplicates,
                          bytes: plan.totalBytes, copied: report.copied, pending: pending, errors: report.errors.count)
        }
    }

    private func noteImportStarted(_ folders: [URL], at date: Date) {
        for folder in folders {
            if let id = PhoneRecords.owner(ofBackup: folder), phone(id) != nil { updatePhone(id) { $0.noteImportStarted(at: date) } }
        }
    }

    private func noteImport(_ folders: [URL], ledger: ImportLedger, errors: [String], started: Date) async {
        for folder in folders {
            guard let id = PhoneRecords.owner(ofBackup: folder), let record = phone(id) else { continue }
            let since = record.importStartedAt ?? started
            guard let counts = await Task.detached(priority: .utility, operation: {
                let run = PhoneRecords.importCounts(of: folder, ledger: ledger, since: since)
                let all = PhoneRecords.importCounts(of: folder, ledger: ledger, since: nil)
                return run.flatMap { run in all.map { (added: run.new, new: $0.new, known: $0.known) } }
            }).value else { continue }
            updatePhone(id) {
                $0.noteImport(new: counts.new, known: counts.known, added: counts.added,
                              errors: errors.filter { $0.hasPrefix(folder.path + "/") }.count)
            }
        }
    }

    // MARK: Continuing an interrupted backup

    /// Continues an interrupted backup whose phone or folder and backup location are both there.
    /// Files already stored are not read again. Nothing is ever deleted by a continued backup.
    @discardableResult
    private func resumeUnfinished() -> Bool {
        guard !isSelfCheck, !isBusy, review == nil, !confirmingStart, !confirmingImport else { return false }
        for pending in unfinished {
            guard let destination = Self.existingFolder(pending.destination) else { continue }
            let from: Source
            if let id = pending.deviceID {
                guard devices.device(id) != nil else { continue }
                from = .device(id)
                autoRan.insert(id)
            } else if let folder = Self.existingFolder(pending.folder) {
                from = .folder(folder)
            } else { continue }
            source = from
            destinationURL = destination
            invalidatePlan()
            scan()
            isResuming = true
            let scanning = task
            Task {
                await scanning?.value
                guard phase == .ready, source == from, let plan else { return }
                excludedPaths = Set(pending.excluded)
                if !excludedPaths.isEmpty { self.plan = plan.excluding(excludedPaths) }
                resumedWithoutDeleting = pending.hadDeletion
                startBackup()
            }
            return true
        }
        return false
    }

    private func rememberUnfinished(_ plan: BackupPlan) {
        guard !isSelfCheck else { return }
        let pending = PendingBackup(name: plan.sourceName, deviceID: plan.deviceID, folder: plan.sourceDirectory?.path,
                                    destination: plan.backupDirectory.deletingLastPathComponent().path,
                                    excluded: excludedPaths.sorted(),
                                    hadDeletion: pendingDeletion != nil || resumedWithoutDeleting)
        unfinished.removeAll { $0.id == pending.id }
        unfinished.append(pending)
        PendingBackup.save(unfinished)
    }

    /// The backup is done, or the user does not want it to go on.
    func forgetUnfinished(_ id: String) {
        guard unfinished.contains(where: { $0.id == id }) else { return }
        unfinished.removeAll { $0.id == id }
        PendingBackup.save(unfinished)
    }

    private var currentUnfinishedID: String? {
        switch source {
        case .device(let id): "device:" + id
        case .folder(let url): "folder:" + url.path
        case nil: nil
        }
    }

    private func deviceDisconnected(_ id: String) {
        guard source == .device(id) else { return }
        // A running backup waits for the phone to come back (see DeviceBrowser.download).
        // An import is a lane of its own and is not touched here.
        if phase == .backingUp || phase == .deleting { return }
        if phase == .scanning {
            task?.cancel()
            // An interrupted backup starts again by itself once the phone is back.
            if !isResuming { alertMessage = DeviceBrowser.DeviceError.disconnected.localizedDescription }
            return
        }
        source = Self.existingFolder(UserDefaults.standard.string(forKey: Self.sourceKey)).map(Source.folder)
        if let other = devices.devices.first { source = .device(other.id) }
        invalidatePlan()
    }

    func setDestination(_ url: URL) {
        guard !isBusy else { return }
        // Choosing another place also means the interrupted backup should not go on in the old one.
        if url != destinationURL, let id = currentUnfinishedID { forgetUnfinished(id) }
        destinationURL = url
        UserDefaults.standard.set(url.path, forKey: Self.destinationKey)
        invalidatePlan()
        findEarlierPhones()
    }

    func chooseSource() {
        let start = sourceURL ?? Self.existingFolder(UserDefaults.standard.string(forKey: Self.sourceKey))
        if let url = Self.pickFolder(message: String(localized: "Choose the folder exported from your phone."),
                                     startingAt: start, allowCreate: false) {
            setSource(url)
        }
    }

    func chooseDestination() {
        if let url = Self.pickFolder(message: String(localized: "Choose where the backup folder should be created."),
                                     startingAt: destinationURL, allowCreate: true) {
            setDestination(url)
        }
    }

    // MARK: Reference folders

    func addReferenceFolders() {
        guard !isBusy else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.message = String(localized: "Choose folders that are already backed up. Files found in them are not backed up again.")
        panel.prompt = String(localized: "Add")
        guard panel.runModal() == .OK else { return }
        for url in panel.urls where !referenceFolders.contains(url) { referenceFolders.append(url) }
        saveReferences()
    }

    func removeReferenceFolder(_ url: URL) {
        guard !isBusy else { return }
        referenceFolders.removeAll { $0 == url }
        saveReferences()
    }

    private func saveReferences() {
        UserDefaults.standard.set(referenceFolders.map(\.path), forKey: Self.referencesKey)
        invalidatePlan()
    }

    private func invalidatePlan() {
        plan = nil
        report = nil
        deletionReport = nil
        clearResumeState()
        phase = .idle
    }

    private func clearResumeState() {
        isResuming = false
        resumedWithoutDeleting = false
        excludedPaths = []
        timeLeft = nil
        backupClock = WorkClock()
    }

    // MARK: Actions

    func scan() {
        guard canScan, let source, let destination = destinationURL else { return }
        let references = referenceFolders.filter { FileManager.default.fileExists(atPath: $0.path) }
        freeSpace = (try? destination.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
        plan = nil
        report = nil
        deletionReport = nil
        clearResumeState()
        phase = .scanning
        task = Task {
            let result: Result<BackupPlan, Error>
            switch source {
            case .folder(let folder):
                result = await Task.detached(priority: .userInitiated) {
                    Result { try BackupEngine.makePlan(source: folder, destination: destination, references: references) }
                }.value
            case .device(let id):
                do {
                    try await devices.waitUntilReady(id)
                    let catalog = try devices.catalog(of: id)
                    // Indexing reference folders can take a moment: do it off the main thread.
                    result = .success(await Task.detached(priority: .userInitiated) {
                        BackupEngine.makeDevicePlan(deviceName: catalog.name, deviceID: id, files: catalog.files,
                                                    destination: destination, references: references)
                    }.value)
                } catch {
                    result = .failure(error)
                }
            }
            guard !Task.isCancelled, phase == .scanning else {
                if phase == .scanning { phase = .idle }
                return
            }
            switch result {
            case .success(let plan):
                self.plan = plan
                self.phase = .ready
            case .failure(let error):
                self.phase = .idle
                if !(error is CancellationError) { self.alertMessage = error.localizedDescription }
                ErrorReport.note("扫描要备份的文件", error)
            }
        }
    }

    /// For a phone, opens the review of large videos and duplicates first (when turned on);
    /// otherwise asks to confirm the backup.
    func requestStart() {
        guard canStart else { return }
        if reviewBeforeBackup, !isSelfCheck, case .device(let id) = source {
            let session = ReviewSession(deviceID: id, purpose: .backup)
            review = session
            session.start(devices: devices)
        } else {
            confirmingStart = true
        }
    }

    func closeReview() {
        deletionTask?.cancel()
        deletionTask = nil
        review?.cancel()
        review = nil
    }

    /// Ends the review and starts the backup. With `delete`, the selected items are deleted
    /// through Photos once the backup has finished (or are left out of the backup, if chosen).
    func finishReview(delete: Bool) {
        guard let review, let plan else { return }
        review.cancel()
        self.review = nil
        pendingDeletion = nil
        if delete, !review.selected.isEmpty {
            pendingDeletion = (review.selectedItems, review.backUpSelected)
            if !review.backUpSelected {
                excludedPaths = Set(review.selected)
                self.plan = plan.excluding(review.selected)
            }
        }
        startBackup()
    }

    func startBackup() {
        guard canStart, let plan else { return }
        phase = .backingUp
        processedFiles = 0
        processedBytes = 0
        currentFile = ""
        report = nil
        deletionReport = nil
        timeLeft = nil
        backupClock = WorkClock()
        rememberUnfinished(plan)
        let unfinishedID = currentUnfinishedID

        task = Task {
            // Keep the Mac awake while copying.
            let activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled],
                reason: "Backing up phone photos")
            defer { ProcessInfo.processInfo.endActivity(activity) }

            let toRead = await Task.detached(priority: .userInitiated) { BackupEngine.filesToRead(plan) }.value
            let rateKey = plan.deviceID == nil ? "backupRate.folder" : "backupRate.device"
            self.backupClock.start(files: toRead.count, bytes: toRead.reduce(0) { $0 + $1.size }, rateKey: rateKey)
            self.timeLeft = self.backupClock.timeLeft
            let progress: BackupProgress = { index, _, file, outcome in
                let now = Date.now
                Task { @MainActor in self.recordProgress(index: index, file: file, outcome: outcome, at: now) }
            }
            let deviceID: String? = if case .device(let id) = source { id } else { nil }
            let devices = self.devices
            let worker = Task.detached(priority: .userInitiated) { () -> Result<BackupReport, Error> in
                do {
                    if let deviceID {
                        return .success(try await BackupEngine.runStaged(plan, fetch: { file, directory in
                            try await devices.download(deviceID: deviceID, path: file.relativePath, size: file.size, into: directory)
                        }, isCancelled: { Task.isCancelled }, progress: progress))
                    }
                    return .success(try BackupEngine.run(plan, isCancelled: { Task.isCancelled }, progress: progress))
                } catch {
                    return .failure(error)
                }
            }
            let result = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            await Task.yield() // let queued progress updates land first
            self.backupClock.end(save: !self.isSelfCheck)
            self.timeLeft = nil
            switch result {
            case .success(let report):
                self.report = report
                ErrorReport.noteFileErrors(deviceID == nil ? "备份文件夹" : "从手机备份", report.errors,
                                           total: report.copied + report.unchanged + report.duplicates + report.errors.count)
                if let pending = self.pendingDeletion, !report.cancelled, let destination = self.destinationURL {
                    self.pendingDeletion = nil
                    await self.performDeletion(pending.items, requireBackup: pending.requireBackup,
                                               backupDirectory: report.backupDirectory, destination: destination)
                }
                self.pendingDeletion = nil
                let importedBefore = deviceID.flatMap { self.phone($0) }?.importedAt != nil
                if let deviceID, !report.cancelled { await self.noteBackup(deviceID, plan: plan, report: report) }
                // The import reads the backup, not the phone: it goes on by itself in its own lane,
                // and the next phone can be backed up meanwhile. A phone that was imported before is
                // imported again only when the user asks for it.
                if self.importsAfterBackup, !report.cancelled, !importedBefore {
                    let folder = report.backupDirectory
                    self.addImport(ImportJob(name: plan.sourceName, work: .backups(
                        folders: [folder], destination: folder.deletingLastPathComponent()), confirm: false))
                }
                self.phase = .finished
                self.announceFinished()
                if let unfinishedID { self.forgetUnfinished(unfinishedID) }
            case .failure(let error):
                self.pendingDeletion = nil
                self.phase = .ready
                self.alertMessage = error.localizedDescription
                // An unplugged drive is not a fault of the app; the backup goes on when it is back.
                if (error as? BackupError)?.kind != .destinationGone {
                    ErrorReport.note(deviceID == nil ? "备份文件夹" : "从手机备份", error)
                }
            }
        }
    }

    // MARK: Deleting through Photos

    /// Moves the selected items to Recently Deleted in Photos (recoverable for 30 days); iCloud
    /// Photos then removes them from the phone. With `requireBackup`, only items whose backup copy
    /// is verified are deleted. Items are matched to Photos by name and capture time; anything
    /// without exactly one match is left alone.
    private func performDeletion(_ items: [PhoneItem], requireBackup: Bool, backupDirectory: URL, destination: URL) async {
        phase = .deleting
        deletionReport = await deleteThroughPhotos(items, requireBackup: requireBackup,
                                                   backupDirectory: backupDirectory, destination: destination)
    }

    /// "Delete first, then back up": moves the selected items to Recently Deleted in Photos, takes
    /// the deleted ones out of the backup and then backs up the rest of the phone. Items not found
    /// in Photos stay on the phone and are backed up. If deleting fails (no permission, the macOS
    /// prompt was declined) the list stays open with the error and nothing is backed up.
    func deleteSelectedThenBackUp() {
        guard let review, !review.isDeleting, !review.selected.isEmpty else { return }
        let items = review.selectedItems
        let backupDirectory = plan?.backupDirectory
        let destination = destinationURL
        review.beginDeletion()
        deletionTask = Task {
            let result = await deleteThroughPhotos(items, requireBackup: false,
                                                   backupDirectory: backupDirectory, destination: destination)
            let removed = Set(result.deletedPaths)
            if let plan = self.plan, !removed.isEmpty {
                self.plan = plan.excluding(removed)
                excludedPaths.formUnion(removed)
            }
            review.finishDeletion(result, removed: removed)
            guard result.error == nil, self.review === review else { return }
            review.cancel()
            self.review = nil
            self.pendingDeletion = nil
            self.startBackup()
            self.deletionReport = result // shown with the backup result
        }
    }

    /// Finds `items` in Photos (one strict match each) and moves them to Recently Deleted.
    /// With `requireBackup`, only items with a verified copy in `backupDirectory` are deleted.
    private func deleteThroughPhotos(_ items: [PhoneItem], requireBackup: Bool,
                                     backupDirectory: URL?, destination: URL?) async -> DeletionReport {
        var result = DeletionReport(requested: items.count)
        do {
            try await PhotoLibraryImporter.authorize()
            var candidates = items
            if requireBackup {
                let split = backupDirectory.map { PhoneReview.backedUp(items, in: $0) } ?? (safe: [], missing: items)
                candidates = split.safe
                result.notBackedUp = split.missing.map(\.relativePath)
            }
            let lookup = candidates.map { (path: $0.relativePath, filename: $0.filename, date: $0.date) }
            let finder = Task.detached(priority: .userInitiated) { try PhotoLibraryImporter.uniqueMatches(for: lookup) }
            let found = try await withTaskCancellationHandler { try await finder.value } onCancel: { finder.cancel() }
            try Task.checkCancellation() // the user can still stop here; nothing has been deleted yet
            var identifiers: [String] = []
            var matched: [PhoneItem] = []
            for item in candidates {
                if let id = found[item.relativePath] {
                    identifiers.append(id)
                    matched.append(item)
                } else {
                    result.notInPhotos.append(item.relativePath)
                }
            }
            if !identifiers.isEmpty {
                result.deleted = try await PhotoLibraryImporter.moveToRecentlyDeleted(identifiers)
                result.deletedPaths = matched.map(\.relativePath)
                // Keep a later import from putting backed-up copies back into Photos.
                if let destination, let backupDirectory {
                    var ledger = try ImportLedger.load(from: destination)
                    let hashes = Array(PhoneReview.backupHashes(of: matched, in: backupDirectory).values)
                    hashes.forEach { ledger.markDeleted($0) }
                    try ledger.write(to: destination)
                    noteDeletion { var l = $0; hashes.forEach { l.markDeleted($0) }; return l }
                }
            }
        } catch {
            result.error = error.localizedDescription
            ErrorReport.note("在照片图库里删除", error)
        }
        return result
    }

    // MARK: Importing into Photos

    /// Imports every backup in the backup location into Photos, after showing what will be added.
    func importAllBackups() {
        guard canImport, let destination = destinationURL else { return }
        let folders = PhotosImport.backupFolders(in: destination)
        guard !folders.isEmpty else {
            alertMessage = String(localized: "There are no backups in the backup location yet.")
            return
        }
        addImport(ImportJob(name: destination.lastPathComponent, work: .backups(folders: folders, destination: destination), confirm: true))
    }

    /// True when the source is a phone and nothing else is running.
    var canImportPhone: Bool {
        guard !isBusy, !isSelfCheck, case .device(let id) = source, !importReadsPhone(id) else { return false }
        return true
    }

    /// Imports the phone's photos and videos straight into Photos, without saving a backup. When
    /// the review is turned on, the largest videos and duplicates are listed first so some can be
    /// deleted before importing.
    func importPhoneDirectly() {
        guard canImportPhone, case .device(let id) = source else { return }
        guard reviewBeforeBackup, !isSelfCheck else {
            addImport(phoneImport(id, confirm: true))
            return
        }
        let previous = phase
        phase = .scanning
        task = Task {
            do {
                try await devices.waitUntilReady(id)
                _ = try devices.catalog(of: id)
                phase = previous
                try Task.checkCancellation()
                let session = ReviewSession(deviceID: id, purpose: .directImport)
                review = session
                session.start(devices: devices)
            } catch {
                phase = previous
                if !(error is CancellationError) { alertMessage = error.localizedDescription }
            }
        }
    }

    /// Ends the review before a direct import and imports everything, deleting nothing.
    func importAfterReview() {
        guard let review, review.purpose == .directImport else { return }
        review.cancel()
        self.review = nil
        addImport(phoneImport(review.deviceID))
    }

    /// "Delete first, then import": moves the selected items to Recently Deleted in Photos (those
    /// already there), then imports the rest of the phone. Selected items are not imported, whether
    /// or not they were found in Photos, and the import record remembers them so a later direct
    /// import leaves them out too. If deleting fails the list stays open with the error.
    func deleteSelectedThenImport() {
        guard let review, review.purpose == .directImport, !review.isDeleting, !review.selected.isEmpty else { return }
        let items = review.selectedItems
        review.beginDeletion()
        deletionTask = Task {
            let result = await deleteThroughPhotos(items, requireBackup: false, backupDirectory: nil, destination: nil)
            review.finishDeletion(result, removed: Set(result.deletedPaths))
            guard result.error == nil, self.review === review else { return }
            review.cancel()
            self.review = nil
            let deleted = Set(result.deletedPaths)
            let excluded = Dictionary(uniqueKeysWithValues: items.map {
                ($0.relativePath, deleted.contains($0.relativePath) ? ImportLedger.deletedInReview : ImportLedger.skippedInReview)
            })
            self.addImport(self.phoneImport(review.deviceID, excluding: excluded, deletion: result))
        }
    }

    private func phoneImport(_ id: String, excluding: [String: String] = [:], confirm: Bool = false,
                             deletion: DeletionReport? = nil) -> ImportJob {
        ImportJob(name: devices.device(id)?.name ?? "", work: .phone(id: id, excluding: excluding),
                  confirm: confirm, deletion: deletion)
    }

    /// A direct import is reading this phone, or is about to: no backup of it at the same time.
    private func importReadsPhone(_ id: String) -> Bool {
        ([currentImport].compactMap { $0 } + importQueue).contains {
            if case .phone(let phone, _) = $0.work { phone == id } else { false }
        }
    }

    // MARK: Import lane

    /// Starts an import, or lines it up behind the running one. Backups and scans are not affected.
    private func addImport(_ job: ImportJob) {
        if case .backups(let folders, let destination) = job.work {
            if importQueue.contains(where: {
                if case .backups(folders, destination) = $0.work { true } else { false }
            }) { return }
            if !job.confirm { rememberImport(job) }
        }
        importQueue.append(job)
        runImports()
    }

    private func runImports() {
        guard currentImport == nil, !importQueue.isEmpty else { return }
        let job = importQueue.removeFirst()
        currentImport = job
        importTask = Task {
            let activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled], reason: "Importing into Photos")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            deletedMeanwhile = []
            importDeletion = job.deletion
            let done: Bool
            switch job.work {
            case .backups(let folders, let destination):
                done = await performImport(job, folders: folders, destination: destination)
            case .phone(let id, let excluding):
                await performDirectImport(deviceID: id, excluding: excluding, confirm: job.confirm)
                done = true
            }
            if done { forgetImport(of: job) }
            importTimeLeft = nil
            importFile = ""
            currentImport = nil
            importTask = nil
            runImports()
        }
    }

    /// Stops the running import and the ones behind it. Stopped imports do not start by themselves.
    func stopImport() {
        let waiting = importQueue
        importQueue = []
        waiting.forEach { forgetImport(of: $0) }
        if let currentImport { forgetImport(of: currentImport) }
        if confirmingImport { answerImport(false) }
        importTask?.cancel()
    }

    private func rememberImport(_ job: ImportJob) {
        guard !isSelfCheck, case .backups(let folders, let destination) = job.work else { return }
        let pending = PendingImport(name: job.name, folders: folders.map(\.path), destination: destination.path)
        guard !unfinishedImports.contains(where: { $0.id == pending.id }) else { return }
        unfinishedImports.append(pending)
        PendingImport.save(unfinishedImports)
    }

    private func forgetImport(of job: ImportJob) {
        guard case .backups(let folders, _) = job.work else { return }
        // Another run of the same backup may be waiting behind this one.
        guard !importQueue.contains(where: {
            if case .backups(folders, _) = $0.work { true } else { false }
        }) else { return }
        forgetImport(PendingImport.id(of: folders.map(\.path)))
    }

    func forgetImport(_ id: String) {
        guard unfinishedImports.contains(where: { $0.id == id }) else { return }
        unfinishedImports.removeAll { $0.id == id }
        PendingImport.save(unfinishedImports)
    }

    /// Continues interrupted imports whose backup drive is there. The phone is not needed.
    private func resumeImports() {
        guard !isSelfCheck else { return }
        for pending in unfinishedImports {
            let folders = pending.folders.compactMap(Self.existingFolder)
            guard let destination = Self.existingFolder(pending.destination), folders.count == pending.folders.count,
                  !isRunningOrQueued(pending)
            else { continue }
            addImport(ImportJob(name: pending.name, work: .backups(folders: folders, destination: destination), confirm: false))
        }
    }

    func isRunningOrQueued(_ pending: PendingImport) -> Bool {
        ([currentImport].compactMap { $0 } + importQueue).contains { isSame($0, pending) }
    }

    private func isSame(_ job: ImportJob, _ pending: PendingImport) -> Bool {
        if case .backups(let folders, _) = job.work { PendingImport.id(of: folders.map(\.path)) == pending.id } else { false }
    }

    /// Up to 2.11 an interrupted import was remembered as its backup and needed the phone again.
    private func queueImportsOfEarlierVersion() {
        let key = "importLaneMigrated"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        guard importToPhotos else { return }
        for pending in unfinished where !pending.hadDeletion {
            let destination = URL(fileURLWithPath: pending.destination, isDirectory: true)
            for folder in PhotosImport.backupFolders(in: destination)
            where folder.lastPathComponent == BackupEngine.safeFolderName(pending.name) + "_backup" {
                rememberImport(ImportJob(name: pending.name, work: .backups(folders: [folder], destination: destination), confirm: false))
            }
        }
    }

    /// Something was deleted from Photos and written to the import record. The running import
    /// writes its own copy of that record later and must not lose the note.
    private func noteDeletion(_ change: @escaping (ImportLedger) -> ImportLedger) {
        if isImporting { deletedMeanwhile.append(change) }
    }

    private func writeRecord(_ ledger: inout ImportLedger, to folder: URL) throws {
        for change in deletedMeanwhile { ledger = change(ledger) }
        deletedMeanwhile = []
        try ledger.write(to: folder)
    }

    /// Where the import record is kept: the backup location when one is chosen (shared with
    /// imports from backups), otherwise the app's own folder in Application Support.
    private func importRecordFolder() throws -> URL {
        if let destinationURL { return destinationURL }
        return try localRecordFolder()
    }

    /// Records items deleted from Photos in a library list, so no later import brings them back.
    /// Always kept on this Mac; also in the backup location when that can be written (the drive may
    /// not be connected). Imports read both.
    func recordDeletion(_ items: [(filename: String, date: Date?)]) throws {
        noteDeletion { var ledger = $0; ledger.markDeleted(items); return ledger }
        func add(to folder: URL) throws {
            var ledger = try ImportLedger.load(from: folder)
            ledger.markDeleted(items)
            try ledger.write(to: folder)
        }
        if let destinationURL { try? add(to: destinationURL) }
        try add(to: localRecordFolder())
    }

    /// Deleted items from the import record in use and from the one on this Mac.
    private func deletedItems(_ ledger: ImportLedger) -> [ImportLedger.DeletedItem] {
        let local = (try? localRecordFolder()).flatMap { try? ImportLedger.load(from: $0) }
        return (ledger.deletedItems ?? []) + (local?.deletedItems ?? [])
    }

    private func localRecordFolder() throws -> URL {
        let folder = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true)
            .appendingPathComponent("Phone Photo Backup", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Phone → Photos without a backup. For each photo, video or Live Photo, oldest first:
    /// 1. skipped without reading it when an earlier direct import handled it (import record);
    /// 2. skipped without reading it when Photos already has the same name and capture time
    ///    (time from the phone's file list);
    /// 3. otherwise read from the phone into a temporary folder, checked again with the capture
    ///    time from the file itself and against the import record by SHA-256 (the same bytes
    ///    from a backup import or in another folder), then added to Photos;
    /// 4. the temporary copy is removed. Nothing is written to the backup location except the
    ///    import record.
    /// `excluding` maps phone paths chosen in the review to their import-record value; those items
    /// (a Live Photo when either half is chosen) are recorded and not imported.
    private func performDirectImport(deviceID id: String, excluding: [String: String], confirm: Bool) async {
        importStage = .preparing
        importDone = 0
        importTotal = 0
        importFile = ""
        importReport = nil
        var result = ImportReport()
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("PhonePhotoBackup-import-\(getpid())-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        do {
            try await PhotoLibraryImporter.authorize()
            let recordFolder = try importRecordFolder()
            var ledger = try ImportLedger.load(from: recordFolder)
            try await devices.waitUntilReady(id)
            _ = try devices.catalog(of: id)
            let split = PhotosImport.split(PhotosImport.phoneItems(devices.items(of: id)), excluding: Set(excluding.keys))
            for item in split.excluded {
                let value = item.files.lazy.compactMap { excluding[$0.relativePath] }.first ?? ImportLedger.skippedInReview
                ledger.recordPhone(item, deviceID: id, as: value)
            }
            let all = split.kept
            let todo = all.filter { !ledger.handled($0, deviceID: id) }
            result.previouslyImported = all.count - todo.count

            if !todo.isEmpty {
                if confirm, !(await askToImport(count: todo.count, bytes: todo.reduce(0) { $0 + $1.size })) {
                    return
                }
                importStage = .checkingLibrary
                let library = await Task.detached(priority: .userInitiated) { PhotoLibraryImporter.libraryLookup() }.value
                deletedItems(ledger).forEach { library.add(filename: $0.filename, date: $0.date) }
                importStage = .importing
                importTotal = todo.count
                startImportClock(files: todo.count, bytes: todo.reduce(0) { $0 + $1.size }, rateKey: "importRate2.device")
                defer { importClock.end(save: true) }
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
                var seen: Set<String> = []

                typealias Waiting = (phone: PhoneImportItem, item: ImportItem, hashes: [String: String], files: [URL])
                var batch = ImportBatch<Waiting>()
                var written = Date.now
                /// Adds what is waiting; the temporary copies go once Photos has them.
                func flush() async {
                    let waiting = batch.take()
                    guard !waiting.isEmpty else { return }
                    for (entry, outcome) in zip(waiting, await PhotoLibraryImporter.add(waiting.map(\.item))) {
                        switch outcome {
                        case .success(let assetID):
                            ledger.record(entry.item, assetID: assetID, existing: false)
                            ledger.recordPhone(entry.phone, deviceID: id, sha256: entry.hashes)
                            library.add(filename: entry.item.primary.filename, date: entry.phone.primary.date, id: assetID)
                            seen.formUnion(entry.item.files.map(\.sha256))
                            result.imported += 1
                        case .failure(let error):
                            result.errors.append("\(entry.phone.primary.relativePath): \(error.localizedDescription)")
                        }
                        entry.files.forEach { try? FileManager.default.removeItem(at: $0) }
                    }
                    recordImport(size: waiting.reduce(0) { $0 + $1.phone.size }, files: waiting.count)
                }

                var queue = PatientQueue(todo)
                while let item = queue.next() {
                    if Task.isCancelled {
                        result.cancelled = true
                        break
                    }
                    importFile = item.primary.filename
                    if Date.now.timeIntervalSince(written) >= Self.ledgerInterval {
                        await flush()
                        try? writeRecord(&ledger, to: recordFolder)
                        written = .now
                    }
                    // The same name may be the same picture in another folder: settle it first.
                    if batch.mayRepeat(filename: item.primary.filename) { await flush() }
                    if library.contains(filename: item.primary.filename, date: item.primary.date)
                        || PhotoLibraryImporter.hasEdit(filename: item.primary.filename, date: item.primary.date) {
                        ledger.recordPhone(item, deviceID: id, sha256: [:])
                        result.alreadyInPhotos += 1
                        recordImport(size: item.size)
                        continue
                    }
                    var downloaded: [URL] = []
                    var waiting = false, postponed = false
                    defer {
                        if !waiting {
                            downloaded.forEach { try? FileManager.default.removeItem(at: $0) }
                            if !postponed { recordImport(size: item.size) }
                        }
                    }
                    do {
                        var files: [String: ImportFile] = [:]
                        var hashes: [String: String] = [:]
                        for file in item.files {
                            let url = try await devices.download(deviceID: id, path: file.relativePath, size: file.size, into: staging)
                            downloaded.append(url)
                            let sha = try await Task.detached { try BackupEngine.sha256(of: url.path) }.value
                            files[file.relativePath] = ImportFile(url: url, sha256: sha, size: file.size)
                            hashes[file.relativePath] = sha
                        }
                        let importItem = ImportItem(photo: item.photo.flatMap { files[$0.relativePath] },
                                                    video: item.video.flatMap { files[$0.relativePath] })
                        let shas = importItem.files.map(\.sha256)
                        if batch.mayRepeat(sha256: shas) { await flush() }
                        if shas.allSatisfy({ seen.contains($0) }) {
                            result.duplicates += 1
                        } else if shas.allSatisfy(ledger.contains) {
                            result.previouslyImported += 1
                        } else if library.contains(filename: importItem.primary.filename,
                                                   date: await PhotoLibraryImporter.captureDate(of: importItem.primary.url)) {
                            ledger.record(importItem, assetID: nil, existing: true)
                            result.alreadyInPhotos += 1
                        } else {
                            waiting = true
                            batch.append((item, importItem, hashes, downloaded), filename: importItem.primary.filename,
                                         sha256: shas, size: importItem.size)
                            if batch.isFull { await flush() }
                            continue
                        }
                        seen.formUnion(shas)
                        ledger.recordPhone(item, deviceID: id, sha256: hashes)
                    } catch is CancellationError {
                        result.cancelled = true
                        break
                    } catch is ConnectionLost where queue.postpone() {
                        postponed = true
                    } catch {
                        result.errors.append("\(item.primary.relativePath): \(error.localizedDescription)")
                    }
                }
                await flush()
            }
            do {
                try writeRecord(&ledger, to: recordFolder)
            } catch {
                result.errors.append(String(localized: "The import record could not be saved: \(error.localizedDescription)"))
            }
            importReport = result
            if !result.cancelled {
                updatePhone(id) {
                    $0.noteImport(new: $0.importedNew + result.imported,
                                  known: max(0, result.alreadyInPhotos + result.previouslyImported + result.duplicates - $0.importedNew),
                                  added: result.imported, errors: result.errors.count)
                }
            }
            ErrorReport.noteFileErrors("从手机导入照片图库", result.errors, total: result.imported + result.alreadyInPhotos + result.errors.count)
            announceFinished()
        } catch {
            importReport = result
            if !(error is CancellationError) { alertMessage = error.localizedDescription }
            ErrorReport.note("从手机导入照片图库", error)
        }
    }

    func answerImport(_ yes: Bool) {
        confirmingImport = false
        importDecision?.resume(returning: yes)
        importDecision = nil
    }

    private func askToImport(count: Int, bytes: Int64) async -> Bool {
        pendingImport = (count, bytes)
        return await withCheckedContinuation { continuation in
            importDecision = continuation
            confirmingImport = true
        }
    }

    /// Adds the photos and videos in `folders` that are not in Photos yet. Identical files in
    /// several backups are added once; files already imported (recorded in the ledger) or already
    /// in the library (same name and capture time) are skipped. False when the backup drive went
    /// away: the import then goes on when it is back.
    private func performImport(_ job: ImportJob, folders: [URL], destination: URL) async -> Bool {
        guard !isSelfCheck else { return true }
        importStage = .preparing
        importDone = 0
        importTotal = 0
        importFile = ""
        importReport = nil
        var result = ImportReport()
        let started = Date.now
        do {
            try await PhotoLibraryImporter.authorize()
            var ledger = try ImportLedger.load(from: destination)
            let snapshot = ledger
            let plan = try await Task.detached(priority: .userInitiated) {
                try PhotosImport.makePlan(backupFolders: folders, ledger: snapshot)
            }.value
            result.duplicates = plan.duplicateFiles
            result.previouslyImported = plan.previouslyImportedFiles

            if !plan.items.isEmpty {
                if job.confirm, !(await askToImport(count: plan.items.count, bytes: plan.totalBytes)) { return true }
                if job.confirm, !Task.isCancelled { rememberImport(job) }
                noteImportStarted(folders, at: started)
                importStage = .checkingLibrary
                let index = await Task.detached(priority: .userInitiated) { PhotoLibraryImporter.libraryLookup() }.value
                deletedItems(ledger).forEach { index.add(filename: $0.filename, date: $0.date) }
                importStage = .importing
                importTotal = plan.items.count
                startImportClock(files: plan.items.count, bytes: plan.totalBytes, rateKey: "importRate2.backup")
                defer { importClock.end(save: true) }

                var batch = ImportBatch<ImportItem>()
                var written = Date.now
                func flush() async {
                    let items = batch.take()
                    guard !items.isEmpty else { return }
                    for (item, outcome) in zip(items, await PhotoLibraryImporter.add(items)) {
                        switch outcome {
                        case .success(let id):
                            ledger.record(item, assetID: id, existing: false)
                            result.imported += 1
                        case .failure(let error):
                            result.errors.append("\(item.primary.url.path): \(error.localizedDescription)")
                        }
                    }
                    recordImport(size: items.reduce(0) { $0 + $1.size }, files: items.count)
                }

                for item in plan.items {
                    if Task.isCancelled {
                        result.cancelled = true
                        break
                    }
                    guard FileManager.default.fileExists(atPath: destination.path) else { throw BackupError(.destinationGone) }
                    importFile = item.primary.filename
                    let date = await PhotoLibraryImporter.captureDate(of: item.primary.url)
                    if index.contains(filename: item.primary.filename, date: date)
                        || PhotoLibraryImporter.hasEdit(filename: item.primary.filename, date: date) {
                        ledger.record(item, assetID: nil, existing: true)
                        result.alreadyInPhotos += 1
                        recordImport(size: item.size)
                    } else {
                        batch.append(item, filename: item.primary.filename, sha256: item.files.map(\.sha256), size: item.size)
                        if batch.isFull { await flush() }
                    }
                    if Date.now.timeIntervalSince(written) >= Self.ledgerInterval {
                        await flush()
                        try? writeRecord(&ledger, to: destination)
                        written = .now
                    }
                }
                await flush()
            }
            do {
                try writeRecord(&ledger, to: destination)
            } catch {
                result.errors.append(String(localized: "The import record could not be saved: \(error.localizedDescription)"))
            }
            importReport = result
            if !result.cancelled { await noteImport(folders, ledger: ledger, errors: result.errors, started: started) }
            ErrorReport.noteFileErrors("把备份导入照片图库", result.errors, total: result.imported + result.alreadyInPhotos + result.errors.count)
            announceFinished()
            return true
        } catch {
            importReport = result
            alertMessage = error.localizedDescription
            if !FileManager.default.fileExists(atPath: destination.path) { return false }
            ErrorReport.note("把备份导入照片图库", error)
            return true
        }
    }

    private func announceFinished() {
        NSApp.requestUserAttention(.informationalRequest)
        if autoStart { NSSound(named: "Glass")?.play() }
    }

    /// Stops the scan or backup. A backup stopped by the user does not start again by itself.
    /// A running import is not touched: see `stopImport`.
    func cancel() {
        if phase == .backingUp || isResuming, let id = currentUnfinishedID { forgetUnfinished(id) }
        task?.cancel()
    }

    // MARK: Time left

    /// Adding an item to Photos takes about as long as reading this many bytes.
    private static let importOverhead: Int64 = 4 << 20
    /// Seconds between writes of the import record, which grows to tens of megabytes.
    private static let ledgerInterval = 20.0

    private func startImportClock(files: Int, bytes: Int64, rateKey: String) {
        importClock.start(files: files, bytes: bytes, rateKey: rateKey, overhead: Self.importOverhead, window: 1800)
        importTimeLeft = importClock.timeLeft
    }

    /// Items already in Photos count as work too: most of an old phone is often there already, and
    /// an estimate from the newly added ones alone came out many times too long.
    private func recordImport(size: Int64, files: Int = 1) {
        importDone += files
        importClock.add(size: size, files: files)
        importTimeLeft = importClock.timeLeft
    }

    /// Self-check only: a backup and an import in the middle of their runs, for the window snapshots.
    func showSampleProgress(_ show: Bool, importing: Bool = false) {
        guard isSelfCheck, let plan else { return }
        phase = show ? .backingUp : .finished
        processedFiles = plan.files.count / 3
        processedBytes = plan.totalBytes / 3
        currentFile = plan.files.first?.relativePath ?? ""
        isResuming = show
        timeLeft = show ? TimeLeft(seconds: 9000, finish: .now.addingTimeInterval(9000), bytesPerSecond: 38_000_000) : nil
        currentImport = importing ? sampleImport("iPhone A") : nil
        importQueue = importing ? [sampleImport("iPhone B")] : []
        importStage = .importing
        (importDone, importTotal) = (12_340, 41_500)
        importFile = "IMG_0042.HEIC"
        importTimeLeft = importing ? TimeLeft(seconds: 5400, finish: .now.addingTimeInterval(5400), bytesPerSecond: 9_000_000) : nil
    }

    /// Self-check only: a backup from a phone whose USB connection keeps dropping.
    func showSampleUnstablePhone(file: String? = nil) {
        guard isSelfCheck else { return }
        let sample = plan
        source = .device("sample-cable")
        plan = sample
        devices.showSampleDrops("sample-cable", file: file)
        showSampleProgress(true)
    }

    /// Self-check only: made-up phones for the window pictures.
    func showSamplePhones() {
        report = nil
        guard isSelfCheck else { return }
        let day = Date(timeIntervalSince1970: 1_798_800_000)
        var done = PhoneRecord(id: "sample-1", name: "iPhone A"), behind = PhoneRecord(id: "sample-2", name: "iPhone B")
        var partial = PhoneRecord(id: "sample-3", name: "iPhone B")
        (done.productType, done.systemVersion) = ("iPhone16,2", "27.2.1")
        (behind.productType, behind.systemVersion) = ("iPhone14,5", "26.1")
        done.noteBackup(folder: "/nowhere/A_backup", files: 44_330, bytes: 412_000_000_000, copied: 44_330, errors: 0, at: day)
        done.noteImport(new: 5718, known: 38_612, errors: 0, at: day.addingTimeInterval(9000))
        behind.noteBackup(folder: "/nowhere/B_backup", files: 12_020, bytes: 96_000_000_000, copied: 12_020, errors: 0, at: day)
        partial.noteBackup(folder: "/nowhere/B 2_backup", files: 8000, bytes: 52_000_000_000, copied: 8000, errors: 3, at: day)
        phones = [done, behind, partial]
        source = .device(done.id)
        phase = .idle
    }

    /// Self-check only: a finished backup with one file that could not be read.
    func showSampleMissingFile() {
        guard isSelfCheck else { return }
        var phone = PhoneRecord(id: "sample-4", name: "iPhone C"), made = BackupReport(backupDirectory: URL(fileURLWithPath: "/nowhere/C_backup"))
        phone.noteBackup(folder: "/nowhere/C_backup", files: 8000, bytes: 52_000_000_000, copied: 8000, errors: 1)
        made.unchanged = 8000
        made.errors = ["DCIM/100APPLE/IMG_0042.DNG: " + (ConnectionLost().errorDescription ?? "")]
        phones = [phone]
        source = .device(phone.id)
        report = made
        phase = .finished
    }

    private func sampleImport(_ name: String) -> ImportJob {
        let folder = URL(fileURLWithPath: "/nowhere/\(name)")
        return ImportJob(name: name, work: .backups(folders: [folder], destination: folder.deletingLastPathComponent()), confirm: false)
    }

    /// Self-check only: phones coming and going and the next backup must not disturb an import.
    func checkPhoneEvents() async -> [String] {
        guard isSelfCheck else { return [] }
        let before = (source, phase, autoStart)
        var lines: [String] = []
        func expect(_ name: String, _ ok: Bool) { lines.append((ok ? "ok " : "FAIL ") + name) }
        for busy in [Phase.backingUp, .deleting] {
            source = .device("sample-a")
            phase = busy
            deviceDisconnected("sample-a")
            expect("unplugged while \(busy)", phase == busy && source == .device("sample-a"))
        }
        phase = .scanning
        isResuming = true
        deviceDisconnected("sample-a")
        expect("no alert when a continued backup loses the phone", alertMessage == nil)
        isResuming = false
        deviceDisconnected("sample-a")
        expect("alert when a new scan loses the phone", alertMessage != nil)
        phase = .backingUp
        deviceConnected("sample-a")
        expect("the alert goes when the phone is back", alertMessage == nil)
        autoStart = true
        deviceConnected("sample-a")
        expect("same phone back: not queued", waitingPhones.isEmpty)
        deviceConnected("sample-b")
        expect("second phone waits for the backup", waitingPhones == ["sample-b"] && source == .device("sample-a"))
        phase = .finished
        try? await Task.sleep(for: .seconds(3))
        expect("its turn comes afterwards", waitingPhones.isEmpty)

        // Phones that were dealt with before
        phones = [PhoneRecord(id: "sample-new", name: "n")]
        updatePhone("sample-done") { $0.noteBackup(folder: "/nowhere/x", files: 1, bytes: 1, copied: 1, errors: 0) }
        expect("a phone backed up before does not start by itself", !startsByItself("sample-done"))
        expect("other phones do", startsByItself("sample-new") && startsByItself("sample-unknown"))
        phones = []

        // While an import runs
        currentImport = sampleImport("a")
        importDone = 5
        phase = .finished
        source = .device("sample-a")
        expect("import does not block the next backup", !isBusy && isWorking && canScan == (destinationURL != nil))
        deviceConnected("sample-b")
        expect("next phone taken right away", waitingPhones.isEmpty && source == .device("sample-b"))
        deviceDisconnected("sample-b")
        expect("unplugged while importing", isImporting && importDone == 5 && source != .device("sample-b"))
        addImport(sampleImport("b"))
        addImport(sampleImport("b"))
        expect("next import lines up once", importQueue.map(\.name) == ["b"] && currentImport?.name == "a")
        cancel()
        expect("stopping the backup leaves the import", isImporting && importQueue.count == 1)
        currentImport = ImportJob(name: "", work: .phone(id: "sample-c", excluding: [:]), confirm: false)
        source = .device("sample-c")
        expect("no backup of a phone being imported", !canScan && !canImportPhone)
        stopImport()
        expect("stopping the import empties the line", importQueue.isEmpty)
        currentImport = nil
        // A real pass through the lane (the self-check never touches Photos, so it ends at once)
        addImport(sampleImport("c"))
        addImport(sampleImport("d"))
        try? await Task.sleep(for: .seconds(1))
        expect("the lane runs empty", !isImporting && importQueue.isEmpty && importTask == nil)
        importDone = 0
        autoStart = before.2
        source = before.0
        phase = before.1
        return lines
    }

    private func recordProgress(index: Int, file: PlannedFile, outcome: FileOutcome, at now: Date) {
        backupClock.add(size: file.size, skipped: outcome == .skipped, at: now)
        if phase == .backingUp { timeLeft = backupClock.timeLeft }
        guard phase == .backingUp, index > processedFiles else { return }
        processedFiles = index
        processedBytes += file.size
        currentFile = file.relativePath
    }

    func revealBackupFolder() {
        guard let url = report?.backupDirectory ?? plan?.backupDirectory else { return }
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else if let destinationURL {
            NSWorkspace.shared.activateFileViewerSelecting([destinationURL])
        }
    }

    // MARK: Helpers

    private static func existingFolder(_ path: String?) -> URL? {
        guard let path else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    private static func pickFolder(message: String, startingAt url: URL?, allowCreate: Bool) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = allowCreate
        panel.message = message
        panel.prompt = String(localized: "Choose")
        panel.directoryURL = url
        return panel.runModal() == .OK ? panel.url : nil
    }
}
