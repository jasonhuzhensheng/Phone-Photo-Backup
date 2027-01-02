import AppKit
import BackupCore
import SwiftUI

struct ContentView: View {
    @Environment(BackupModel.self) private var model
    @Environment(Updater.self) private var updater
    @Environment(\.openWindow) private var openWindow
    /// Heights of everything between the header and the buttons, and of the part that shows it.
    @State private var middleHeight: CGFloat = 0
    @State private var visibleHeight: CGFloat = 0

    /// A backup and an import shown together need more room: the window grows downwards (then
    /// upwards) as far as its screen allows, and the middle scrolls beyond that.
    private func growWindow() {
        guard middleHeight > visibleHeight + 1, visibleHeight > 0,
              let window = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true }),
              !window.styleMask.contains(.fullScreen), let screen = window.screen?.visibleFrame else { return }
        var frame = window.frame
        let height = min(frame.height + middleHeight - visibleHeight, screen.height)
        guard height > frame.height else { return }
        frame.origin.y = max(screen.minY, frame.maxY - height)
        frame.size.height = height
        window.setFrame(frame, display: true)
    }

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 18) {
            header
            ScrollView {
                middle.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { middleHeight = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { visibleHeight = $0 }
            .onChange(of: middleHeight) { Task { growWindow() } }
            actions
        }
        .padding(24)
        .frame(minWidth: 620, idealWidth: 680, minHeight: 540)
        .task {
            SelfCheck.runIfRequested(model: model) { openWindow(id: BackupVideosView.windowID) } openLibrary: {
                openWindow(id: LibraryVideosView.windowID)
            } openDuplicates: {
                openWindow(id: DuplicatesView.windowID)
            } openPhones: {
                openWindow(id: PhonesView.windowID)
            } openUsage: {
                openWindow(id: BackupUsageView.windowID)
            }
            updater.checkAutomaticallyIfDue()
        }
        .sheet(isPresented: Binding(get: { updater.showingWindow && model.review == nil },
                                    set: { if !$0 { updater.later() } })) {
            UpdateSheet(updater: updater).environment(model)
        }
        .alert("Backup error", isPresented: Binding(get: { model.alertMessage != nil },
                                                   set: { if !$0 { model.alertMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: model.alertMessage ?? "")
        }
        .confirmationDialog("Start backup?", isPresented: $model.confirmingStart) {
            Button("Start Backup") { model.startBackup() }
            Button("Cancel", role: .cancel) {}
        } message: {
            if let plan = model.plan {
                let size = ByteCountFormatter.string(fromByteCount: plan.totalBytes, countStyle: .file)
                let dup = plan.likelyDuplicates
                let dupSize = ByteCountFormatter.string(fromByteCount: dup.bytes, countStyle: .file)
                switch (dup.count > 0, model.importToPhotos) {
                case (true, true):
                    Text("\(plan.files.count.formatted()) files, \(size), will be copied into:\n\(plan.backupDirectory.path)\n\nAbout \(dup.count.formatted()) of them (\(dupSize)) are already in other backups on this drive and will not be stored again.\n\nOriginal files will not be changed or deleted. Afterwards, photos and videos that are not in Photos yet will be imported.")
                case (true, false):
                    Text("\(plan.files.count.formatted()) files, \(size), will be copied into:\n\(plan.backupDirectory.path)\n\nAbout \(dup.count.formatted()) of them (\(dupSize)) are already in other backups on this drive and will not be stored again.\n\nOriginal files will not be changed or deleted.")
                case (false, true):
                    Text("\(plan.files.count.formatted()) files, \(size), will be copied into:\n\(plan.backupDirectory.path)\n\nOriginal files will not be changed or deleted. Afterwards, photos and videos that are not in Photos yet will be imported.")
                case (false, false):
                    Text("\(plan.files.count.formatted()) files, \(size), will be copied into:\n\(plan.backupDirectory.path)\n\nOriginal files will not be changed or deleted.")
                }
            }
        }
        .sheet(isPresented: Binding(
            get: { model.review != nil },
            set: { if !$0 { model.closeReview() } }
        )) {
            if let review = model.review {
                ReviewSheet(review: review).environment(model)
            }
        }
        .confirmationDialog("Import into Photos?", isPresented: Binding(
            get: { model.confirmingImport },
            set: { if !$0, model.confirmingImport { model.answerImport(false) } }
        )) {
            Button("Import") { model.answerImport(true) }
            Button("Cancel", role: .cancel) { model.answerImport(false) }
        } message: {
            if let pending = model.pendingImport {
                Text("Up to \(pending.count.formatted()) photos and videos (\(ByteCountFormatter.string(fromByteCount: pending.bytes, countStyle: .file))) will be added to Photos, in the album “\(PhotoLibraryImporter.albumName)”. Items already in Photos are skipped. With iCloud Photos turned on, they sync to your other devices.")
            }
        }
    }

    private var middle: some View {
        VStack(alignment: .leading, spacing: 18) {
            GroupBox {
                VStack(spacing: 0) {
                    SourceRow()
                    Divider().padding(.vertical, 8)
                    FolderRow(title: "Backup location", placeholder: "A separate folder or external drive",
                              systemImage: "externaldrive", url: model.destinationURL, disabled: model.isBusy,
                              choose: model.chooseDestination, drop: model.setDestination,
                              detail: AnyView(BackupUsageLine()))
                    Divider().padding(.vertical, 8)
                    ReferenceRow()
                }
                .padding(6)
            }
            options
            StatusPanel()
                .frame(maxWidth: .infinity, minHeight: model.isImporting ? nil : 116, alignment: .topLeading)
            ImportPanel()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var options: some View {
        @Bindable var model = model
        return VStack(alignment: .leading, spacing: 6) {
            Toggle("Import into Photos after each backup (iCloud Photos then syncs them to your other devices)",
                   isOn: $model.importToPhotos)
            Toggle("Before backing up or importing a phone, list the largest videos and duplicates to delete", isOn: $model.reviewBeforeBackup)
            Toggle("Start automatically when a new phone is connected (skips the list; phones done before wait for you)", isOn: $model.autoStart)
        }
        .toggleStyle(.checkbox)
        .disabled(model.isBusy)
        .padding(.horizontal, 4)
    }

    private var header: some View {
        HStack(spacing: 14) {
            Image(systemName: "photo.stack.fill")
                .font(.system(size: 34))
                .foregroundStyle(.tint)
                .frame(width: 48)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("AI照片备份").font(.title2.weight(.semibold))
                    Text("Version \(Updater.currentVersionText)")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .help("Build \(Updater.currentBuildText)")
                    if let offer = updater.availableOffer {
                        Button("Update to \(offer.version.description)") { updater.showingWindow = true }
                            .controlSize(.small)
                            .buttonStyle(.borderedProminent)
                    }
                }
                Text("Copies every file and verifies it with SHA-256. Originals are never changed or deleted; re-running skips unchanged files.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var actions: some View {
        ViewThatFits(in: .horizontal) {
            actionRow(compact: false)
            actionRow(compact: true)
        }
        .controlSize(.large)
    }

    /// In a narrow window the lists go into one menu, so the main buttons are never cut off.
    private func actionRow(compact: Bool) -> some View {
        HStack {
            Group {
                if model.importToPhotos {
                    Label("Backups stay on this Mac. Photos syncs imports through your own iCloud Photos.", systemImage: "lock.shield")
                } else {
                    Label("Everything stays on this Mac. No cloud upload.", systemImage: "lock.shield")
                }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            Spacer()
            switch model.phase {
            case .backingUp, .scanning:
                Button("Stop", role: .cancel) { model.cancel() }
                    .keyboardShortcut(.cancelAction)
            default:
                if compact {
                    Menu("More") {
                        OpenDuplicatesButton()
                        OpenLibraryVideosButton()
                        OpenBackupVideosButton()
                        OpenBackupUsageButton()
                        OpenPhonesButton()
                    }
                    .fixedSize()
                } else {
                    OpenPhonesButton()
                    OpenDuplicatesButton()
                    OpenLibraryVideosButton()
                    OpenBackupVideosButton()
                    OpenBackupUsageButton()
                }
                Menu("Import into Photos") {
                    Button("Import This Phone Directly (No Backup)…") { model.importPhoneDirectly() }
                        .disabled(!model.canImportPhone)
                    Button("Import All Backups…") { model.importAllBackups() }
                        .disabled(!model.canImport)
                }
                .fixedSize()
                .disabled(!model.canImport && !model.canImportPhone)
                .help("Add photos and videos to Photos, skipping ones already there: straight from the connected phone, or from all backups in the backup location")
                Button("Scan Source") { model.scan() }
                    .disabled(!model.canScan)
                    .keyboardShortcut(model.canStart ? nil : .defaultAction)
                Button("Start Backup") { model.requestStart() }
                    .disabled(!model.canStart)
                    .keyboardShortcut(model.canStart ? .defaultAction : nil)
            }
        }
    }
}

// MARK: - Source row

/// The source: a connected phone (picked from a menu) or a folder (picked or dropped).
private struct SourceRow: View {
    @Environment(BackupModel.self) private var model
    @State private var targeted = false

    var body: some View {
        HStack(spacing: 12) {
            icon.frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text("Source").font(.headline)
                subtitle
            }
            Spacer(minLength: 8)
            Menu {
                if model.devices.devices.isEmpty {
                    Text("No phone connected")
                }
                ForEach(model.devices.devices) { device in
                    Button {
                        model.setSourceDevice(device.id)
                    } label: {
                        if let phone = model.phone(device.id), phone.wasHandled {
                            Label("\(device.name) (\(phone.statusText))", systemImage: phone.isComplete ? "checkmark.circle" : "iphone")
                        } else {
                            Label(device.name, systemImage: "iphone")
                        }
                    }
                }
                Divider()
                Button("Folder…", action: model.chooseSource)
            } label: {
                Text(model.source == nil ? LocalizedStringKey("Choose…") : LocalizedStringKey("Change…"))
            }
            .menuStyle(.button)
            .fixedSize()
            .disabled(model.isBusy)
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 8).fill(targeted ? Color.accentColor.opacity(0.15) : .clear))
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { urls, _ in
            guard !model.isBusy, let folder = urls.first(where: \.hasDirectoryPath) ?? urls.first.flatMap(folderURL) else { return false }
            model.setSource(folder)
            return true
        } isTargeted: { targeted = $0 }
    }

    @ViewBuilder private var icon: some View {
        switch model.source {
        case .folder(let url):
            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable()
        case .device:
            if let image = model.sourceDevice?.icon {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                Image(systemName: "iphone").font(.title2).foregroundStyle(.tint)
            }
        case nil:
            Image(systemName: "iphone").font(.title2).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var subtitle: some View {
        switch model.source {
        case .folder(let url):
            Text(verbatim: url.path)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(url.path)
        case .device:
            if let device = model.sourceDevice {
                HStack(spacing: 6) {
                    Text(verbatim: device.name).font(.callout)
                    if let type = device.productType { Text(verbatim: AppleModels.name(of: type)).font(.callout).foregroundStyle(.secondary) }
                    DeviceStatus(state: device.state)
                    if let phone = model.sourcePhone { AIListTag(phone.statusText, color: phone.statusColor) }
                }
                .lineLimit(1)
            } else {
                Text("Phone not connected").font(.callout).foregroundStyle(.orange)
            }
        case nil:
            Text("Connect your phone with a USB cable, or choose an exported folder")
                .font(.callout).foregroundStyle(.tertiary)
        }
    }

    private func folderURL(_ url: URL) -> URL? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        return url
    }
}

/// One-line status of a connected phone.
struct DeviceStatus: View {
    let state: DeviceBrowser.State

    var body: some View {
        switch state {
        case .connecting:
            Text("· Connecting…").font(.callout).foregroundStyle(.secondary)
        case .locked:
            Text("· Unlock the phone and tap “Trust”").font(.callout).foregroundStyle(.orange)
        case .reading(let count):
            Text("· Reading file list… \(count.formatted()) items").font(.callout).foregroundStyle(.secondary)
        case .ready(let count):
            Text("· \(count.formatted()) items").font(.callout).foregroundStyle(.secondary)
        case .failed(let message):
            Text(verbatim: "· " + message).font(.callout).foregroundStyle(.red).help(message)
        }
    }
}

// MARK: - Folder row

/// Folders that are already backed up elsewhere; files found there are not backed up again.
private struct ReferenceRow: View {
    @Environment(BackupModel.self) private var model

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "square.stack.3d.up")
                .font(.title2)
                .foregroundStyle(.secondary)
                .frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 4) {
                Text("Compare with").font(.headline)
                if model.referenceFolders.isEmpty {
                    Text("Optional: folders already backed up (another drive, an older backup). Files found there are not backed up again. Other backups on the backup drive are always compared.")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    ForEach(model.referenceFolders, id: \.self) { url in
                        HStack(spacing: 6) {
                            Image(systemName: "folder").foregroundStyle(.secondary)
                            Text(verbatim: url.path)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(url.path)
                            Button {
                                model.removeReferenceFolder(url)
                            } label: {
                                Image(systemName: "minus.circle.fill")
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                            .help(Text("Remove"))
                            .disabled(model.isBusy)
                        }
                    }
                }
            }
            Spacer(minLength: 8)
            Button("Add…") { model.addReferenceFolders() }
                .disabled(model.isBusy)
        }
        .padding(6)
    }
}

private struct FolderRow: View {
    let title: LocalizedStringKey
    let placeholder: LocalizedStringKey
    let systemImage: String
    let url: URL?
    let disabled: Bool
    let choose: () -> Void
    let drop: (URL) -> Void
    var detail: AnyView?
    @State private var targeted = false

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let url {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable()
                } else {
                    Image(systemName: systemImage).font(.title2).foregroundStyle(.secondary)
                }
            }
            .frame(width: 32, height: 32)

            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                if let url {
                    Text(verbatim: url.path)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(url.path)
                    detail
                } else {
                    Text(placeholder).font(.callout).foregroundStyle(.tertiary)
                }
            }
            Spacer(minLength: 8)
            Button(url == nil ? LocalizedStringKey("Choose…") : LocalizedStringKey("Change…"), action: choose)
                .disabled(disabled)
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 8).fill(targeted ? Color.accentColor.opacity(0.15) : .clear))
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { urls, _ in
            guard !disabled, let folder = urls.first(where: \.hasDirectoryPath) ?? urls.first.flatMap(Self.folderURL) else { return false }
            drop(folder)
            return true
        } isTargeted: { targeted = $0 }
    }

    private static func folderURL(_ url: URL) -> URL? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        return url
    }
}

// MARK: - Status

private struct StatusPanel: View {
    @Environment(BackupModel.self) private var model

    var body: some View {
        GroupBox {
            Group {
                switch model.phase {
                case .idle:
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(model.unfinished) { UnfinishedRow(pending: $0) }
                        if let phone = model.sourcePhone { PhoneCard(phone: phone) } else { hint }
                    }
                case .scanning:
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        if let device = model.sourceDevice {
                            Text("Reading the file list from \(device.name)…")
                            DeviceStatus(state: device.state)
                        } else {
                            Text("Scanning source files…")
                        }
                    }
                case .ready:
                    if let plan = model.plan { PlanSummary(plan: plan) }
                case .backingUp:
                    progress
                case .deleting:
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Moving the selected items to Recently Deleted in Photos…")
                    }
                case .finished:
                    VStack(alignment: .leading, spacing: 14) {
                        if let report = model.report { ReportSummary(report: report) }
                        if model.resumedWithoutDeleting { DeletionSkippedNotice() }
                        if let deletion = model.deletionReport { DeletionSummary(result: deletion) }
                        if let phone = model.sourcePhone, model.report?.cancelled != true {
                            Divider()
                            PhoneCard(phone: phone)
                        }
                        if case .device = model.source, model.report?.cancelled != true, model.sourcePhone?.hasErrors == true {
                            Label("Some files are still missing. Do not erase or sell this phone until you have them.", systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                        } else if model.autoStart, case .device = model.source {
                            Label("Done. You can unplug this phone and connect the next one.", systemImage: "arrow.triangle.2.circlepath")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
    }

    private var hint: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Connect your phone with a USB cable and unlock it. On iPhone tap “Trust”; on Android choose “Transfer photos (PTP)”.", systemImage: "1.circle")
            Label("Choose the phone (or a folder exported from it) and a separate backup location.", systemImage: "2.circle")
            Label("Scan to review the file count and size, then start the backup.", systemImage: "3.circle")
        }
        .foregroundStyle(.secondary)
    }

    private var progress: some View {
        VStack(alignment: .leading, spacing: 8) {
            ProgressView(value: model.fractionComplete)
            HStack {
                Text("\(model.processedFiles.formatted()) of \((model.plan?.files.count ?? 0).formatted()) files")
                Spacer()
                Text(verbatim: wholePercent(model.fractionComplete).formatted(.percent))
                    .monospacedDigit()
            }
            .font(.callout)
            TimeLeftLine(left: model.timeLeft, paused: model.isWaitingForPhone)
            Text(verbatim: model.isWaitingForPhone ? " " : model.currentFile) // already done: not what it waits for
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            if model.isResuming {
                Label("Continuing the interrupted backup. Files already saved are not copied again.", systemImage: "arrow.clockwise")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if model.resumedWithoutDeleting { DeletionSkippedNotice() }
            if case .device = model.source {
                deviceNotice
                cableNotice
            }
        }
    }

    /// Said during a pause and after it: otherwise the cause looks like a fault of the app.
    @ViewBuilder private var cableNotice: some View {
        if case .device(let id) = model.source, let path = model.devices.lostReading[id]?.first(where: { $0.value > 1 })?.key {
            Label("The phone breaks the connection when \((path as NSString).lastPathComponent) is read. It is not the cable: this file is tried last, and the backup finishes without it if that does not work.",
                  systemImage: "doc.badge.clock")
                .font(.caption).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        } else if case .device(let id) = model.source, let drops = model.devices.drops[id], drops.isUnstable() {
            Label("The USB connection dropped \(drops.recent()) times in the last 10 minutes. Try another cable or another port on the Mac; the backup goes on by itself.",
                  systemImage: "cable.connector.slash")
                .font(.caption).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var deviceNotice: some View {
        if let device = model.sourceDevice {
            switch device.state {
            case .ready:
                Label("Keep the phone unlocked and connected until the backup finishes.", systemImage: "iphone")
                    .font(.caption).foregroundStyle(.secondary)
            case .locked:
                Label("Paused: the phone is locked. Unlock it to continue.", systemImage: "lock.iphone")
                    .font(.caption).foregroundStyle(.orange)
            default:
                Label("Paused: reconnecting to the phone…", systemImage: "iphone.radiowaves.left.and.right")
                    .font(.caption).foregroundStyle(.orange)
            }
        } else {
            Label("Paused: the phone was disconnected. Reconnect and unlock it to continue.", systemImage: "cable.connector.slash")
                .font(.caption).foregroundStyle(.orange)
        }
    }
}

/// The import into Photos: a lane of its own below the backup, so the next phone can be backed up meanwhile.
private struct ImportPanel: View {
    @Environment(BackupModel.self) private var model

    /// Interrupted imports whose backup drive is missing; the others are running or lined up.
    private var waiting: [PendingImport] {
        model.unfinishedImports.filter { !model.isRunningOrQueued($0) }
    }

    var body: some View {
        if model.isImporting || model.importReport != nil || model.importDeletion != nil || !waiting.isEmpty {
            GroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    if let job = model.currentImport {
                        HStack {
                            Text("Importing “\(job.name)” into Photos").font(.headline)
                            Spacer()
                            Button("Stop Import", role: .cancel) { model.stopImport() }
                        }
                        importProgress
                        if !model.importQueue.isEmpty {
                            Text("Next: \(model.importQueue.map(\.name).joined(separator: ", "))")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        if job.readsPhone {
                            Label("Keep the phone unlocked and connected until the import finishes.", systemImage: "iphone")
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            Label("You can unplug the phone and back up the next one while this runs.", systemImage: "arrow.triangle.2.circlepath")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if let deletion = model.importDeletion { DeletionSummary(result: deletion) }
                    if !model.isImporting, let result = model.importReport { ImportSummary(result: result) }
                    ForEach(waiting) { pending in
                        HStack {
                            Label("The import of “\(pending.name)” into Photos was interrupted. It continues by itself when the backup drive is connected.",
                                  systemImage: "arrow.clockwise.circle")
                            Spacer()
                            Button("Don’t Continue") { model.forgetImport(pending.id) }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            }
        }
    }

    @ViewBuilder private var importProgress: some View {
        switch model.importStage {
        case .preparing:
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Finding photos and videos to import…")
            }
        case .checkingLibrary:
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Checking which photos are already in Photos…")
            }
        case .importing:
            VStack(alignment: .leading, spacing: 8) {
                ProgressView(value: model.importFraction)
                HStack {
                    Text("Importing into Photos: \(model.importDone.formatted()) of \(model.importTotal.formatted())")
                    Spacer()
                    Text(verbatim: wholePercent(model.importFraction).formatted(.percent))
                        .monospacedDigit()
                }
                .font(.callout)
                TimeLeftLine(left: model.importTimeLeft, paused: model.importIsWaitingForPhone)
                Text(verbatim: model.importFile)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }
}

/// Time left, finish time and speed below every progress bar.
private struct TimeLeftLine: View {
    let left: TimeLeft?
    var paused = false

    var body: some View {
        HStack {
            if let left {
                if paused {
                    Text("About \(left.durationText) left once the phone is back")
                } else {
                    Text("About \(left.durationText) left, done around \(left.finishText)")
                    Spacer()
                    if let speed = left.bytesPerSecond {
                        Text("\(ByteCountFormatter.string(fromByteCount: Int64(speed), countStyle: .file))/s")
                    }
                }
            } else {
                Text("Estimating the time left…")
            }
        }
        .font(.callout)
        .monospacedDigit()
        .foregroundStyle(.secondary)
    }
}

private struct DeletionSkippedNotice: View {
    var body: some View {
        Label("The items you had chosen to delete were not deleted, because the backup was interrupted.", systemImage: "info.circle")
            .font(.caption).foregroundStyle(.secondary)
    }
}

private struct UnfinishedRow: View {
    @Environment(BackupModel.self) private var model
    let pending: PendingBackup

    var body: some View {
        HStack {
            Label("The backup of \(pending.name) was interrupted. It continues by itself when the source and the backup drive are connected.",
                  systemImage: "arrow.clockwise.circle")
            Spacer()
            Button("Don’t Continue") { model.forgetUnfinished(pending.id) }
        }
    }
}

private struct PlanSummary: View {
    @Environment(BackupModel.self) private var model
    let plan: BackupPlan

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
            GridRow {
                Text("Files").foregroundStyle(.secondary)
                Text(verbatim: plan.files.count.formatted()).monospacedDigit()
            }
            GridRow {
                Text("Size").foregroundStyle(.secondary)
                Text(verbatim: ByteCountFormatter.string(fromByteCount: plan.totalBytes, countStyle: .file))
            }
            if !plan.existing.isEmpty {
                let dup = plan.likelyDuplicates
                GridRow {
                    Text("Already backed up").foregroundStyle(.secondary)
                    Text("\(dup.count.formatted()) files · \(Self.bytes(dup.bytes))").monospacedDigit()
                }
                GridRow {
                    Text("New").foregroundStyle(.secondary)
                    Text("\((plan.files.count - dup.count).formatted()) files · \(Self.bytes(plan.totalBytes - dup.bytes))")
                        .monospacedDigit()
                        .fontWeight(.semibold)
                }
            }
            if let free = model.freeSpace {
                // Estimate: new files by name and size. Exact duplicates found during the backup
                // make the real amount smaller.
                let needed = plan.totalBytes - plan.likelyDuplicates.bytes
                GridRow {
                    Text("Free on drive").foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        Text(verbatim: Self.bytes(free)).monospacedDigit()
                        if needed > free {
                            Label("Not enough space for about \(Self.bytes(needed)) of new files", systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                        }
                    }
                }
            }
            GridRow {
                Text("Backup folder").foregroundStyle(.secondary)
                Text(verbatim: plan.backupDirectory.path)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            if !plan.existing.isEmpty {
                GridRow {
                    Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                    Text("Compared with \(plan.existing.folders.joined(separator: ", ")) by name and size. During the backup every file is checked with SHA-256; files already stored there are not stored again.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    static func bytes(_ count: Int64) -> String { ByteCountFormatter.string(fromByteCount: count, countStyle: .file) }
}

struct DeletionSummary: View {
    @State private var showDetails = false
    let result: BackupModel.DeletionReport

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                Text("\(result.deleted.formatted()) of \(result.requested.formatted()) selected items moved to Recently Deleted in Photos")
                    .font(.headline)
            } icon: {
                Image(systemName: "trash").foregroundStyle(result.deleted == result.requested ? .green : .orange)
            }
            if let error = result.error {
                Text(verbatim: error).font(.callout).foregroundStyle(.red)
            }
            if !result.notBackedUp.isEmpty || !result.notInPhotos.isEmpty {
                DisclosureGroup("Show items that were not deleted", isExpanded: $showDetails) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            if !result.notBackedUp.isEmpty {
                                Text("No verified backup copy:").font(.caption.weight(.semibold))
                                Text(verbatim: result.notBackedUp.joined(separator: "\n")).font(.caption.monospaced())
                            }
                            if !result.notInPhotos.isEmpty {
                                Text("Not found in Photos (delete these on the phone yourself):").font(.caption.weight(.semibold))
                                Text(verbatim: result.notInPhotos.joined(separator: "\n")).font(.caption.monospaced())
                            }
                        }
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 120)
                }
            }
        }
    }
}

private struct ImportSummary: View {
    let result: BackupModel.ImportReport

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label {
                Text(title).font(.headline)
            } icon: {
                Image(systemName: icon).foregroundStyle(color)
            }
            HStack(spacing: 24) {
                stat("Imported", result.imported)
                stat("Already in Photos", result.alreadyInPhotos + result.previouslyImported)
                stat("Duplicates skipped", result.duplicates)
                stat("Errors", result.errors.count)
                Spacer()
            }
            if !result.errors.isEmpty {
                ErrorList(errors: result.errors)
            }
        }
    }

    private var title: LocalizedStringKey {
        if result.cancelled { return "Import stopped. Run it again to continue." }
        return result.errors.isEmpty ? "Imported into Photos" : "Import finished with errors"
    }

    private var icon: String {
        result.cancelled ? "pause.circle.fill" : result.errors.isEmpty ? "photo.on.rectangle.angled" : "exclamationmark.triangle.fill"
    }

    private var color: Color {
        result.cancelled ? .secondary : result.errors.isEmpty ? .green : .orange
    }

    private func stat(_ label: LocalizedStringKey, _ value: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: value.formatted()).font(.title3.monospacedDigit())
        }
    }
}

private struct ReportSummary: View {
    @Environment(BackupModel.self) private var model
    let report: BackupReport

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label {
                Text(title).font(.headline)
            } icon: {
                Image(systemName: icon).foregroundStyle(color)
            }
            HStack(spacing: 24) {
                stat("Copied", report.copied.formatted())
                stat("Unchanged", report.unchanged.formatted())
                if report.duplicates > 0 {
                    stat("Duplicates skipped", report.duplicates.formatted())
                }
                stat("Errors", report.errors.count.formatted())
                stat("Data copied", ByteCountFormatter.string(fromByteCount: report.bytesCopied, countStyle: .file))
                Spacer()
                Button("Show in Finder") { model.revealBackupFolder() }
            }
            if !report.errors.isEmpty {
                ErrorList(errors: report.errors)
            }
        }
    }

    private var title: LocalizedStringKey {
        if report.cancelled { return "Backup stopped. Run it again to continue." }
        return report.errors.isEmpty ? "Backup complete" : "Backup finished with errors"
    }

    private var icon: String {
        report.cancelled ? "pause.circle.fill" : report.errors.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
    }

    private var color: Color {
        report.cancelled ? .secondary : report.errors.isEmpty ? .green : .orange
    }

    private func stat(_ label: LocalizedStringKey, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: value).font(.title3.monospacedDigit())
        }
    }
}

/// What went wrong, file by file. A few errors are shown right away; a long list opens on demand.
private struct ErrorList: View {
    let errors: [String]
    @State private var showErrors = false

    var body: some View {
        if errors.count <= 3 {
            text
        } else {
            DisclosureGroup("Show errors", isExpanded: $showErrors) {
                ScrollView { text }.frame(maxHeight: 120)
            }
        }
    }

    private var text: some View {
        Text(verbatim: errors.joined(separator: "\n"))
            .font(.caption.monospaced())
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
