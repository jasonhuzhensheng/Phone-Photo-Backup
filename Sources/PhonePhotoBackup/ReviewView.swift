import AppKit
import BackupCore
import Observation
import SwiftUI

/// The step before a phone backup or a direct import into Photos: lists the largest videos and
/// exact duplicates so the user can pick what to delete. Deleting goes through Photos, so items go
/// to Recently Deleted.
@MainActor @Observable
final class ReviewSession {
    enum Stage: Equatable {
        case hashing(done: Int, total: Int)
        case ready
        case failed(String)
    }

    /// What happens after the review.
    enum Purpose { case backup, directImport }

    let deviceID: String
    let purpose: Purpose
    private(set) var stage = Stage.hashing(done: 0, total: 0)
    private(set) var largeVideos: [PhoneItem] = []
    private(set) var duplicates: [DuplicateGroup] = []
    var selected: Set<String> = [] { didSet { rows.markedChanged(to: selected) } }
    /// Also keep a backup copy of the selected items (recommended).
    var backUpSelected = true
    /// The list shows the duplicates page by page.
    private(set) var limit = pageSize
    private static let pageSize = 150
    var duplicatePage: [DuplicateGroup] { Array(duplicates.prefix(limit)) }
    var hasMore: Bool { limit < duplicates.count }
    func showMore() { if hasMore { limit += Self.pageSize } }
    /// True while selected items are being moved to Recently Deleted from the list.
    private(set) var isDeleting = false
    /// The result of the last "Delete Selected Now".
    private(set) var deletion: BackupModel.DeletionReport?
    @ObservationIgnored private var items: [String: PhoneItem] = [:]
    /// Items already deleted from this list; kept out of duplicate results that arrive later.
    @ObservationIgnored private var removed: Set<String> = []
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private let rows = MediaRowStates()
    @ObservationIgnored private var progressShown = ContinuousClock.now

    init(deviceID: String, purpose: Purpose) {
        self.deviceID = deviceID
        self.purpose = purpose
    }

    /// Made-up items for the snapshot check; nothing here comes from a phone.
    static func sample() -> ReviewSession {
        let review = ReviewSession(deviceID: "sample", purpose: .backup)
        func item(_ name: String, _ megabytes: Int64) -> PhoneItem {
            PhoneItem(relativePath: "DCIM/" + name, size: megabytes * 1_000_000, date: Date(timeIntervalSince1970: 1_700_000_000))
        }
        let shared = item("sample-1.mov", 420)
        review.largeVideos = [shared, item("sample-2.mov", 180), item("sample-3.mp4", 75)]
        review.duplicates = [
            DuplicateGroup(sha256: "a", files: [shared, item("sample-1 copy.mov", 420)]),
            DuplicateGroup(sha256: "b", files: [item("sample-4.heic", 3), item("sample-4 copy.heic", 3)]),
        ]
        let listed = review.largeVideos + review.duplicates.flatMap(\.files)
        review.items = Dictionary(listed.map { ($0.relativePath, $0) }, uniquingKeysWith: { a, _ in a })
        review.selected = Set(review.duplicateExtras.map(\.relativePath) + ["DCIM/sample-4.heic"])
        review.stage = .ready
        return review
    }

    var selectedItems: [PhoneItem] { selected.compactMap { items[$0] }.sorted { $0.relativePath < $1.relativePath } }
    var selectedBytes: Int64 { selectedItems.reduce(0) { $0 + $1.size } }

    func start(devices: DeviceBrowser) {
        let all = devices.items(of: deviceID)
        items = Dictionary(uniqueKeysWithValues: all.map { ($0.relativePath, $0) })
        largeVideos = PhoneReview.largestVideos(all)
        let id = deviceID
        task = Task {
            do {
                let groups = try await PhoneReview.findDuplicates(all, hash: { item in
                    try await devices.sha256(deviceID: id, path: item.relativePath, size: item.size)
                }, progress: { done, total in
                    Task { @MainActor in self.showProgress(done, total) }
                })
                await Task.yield()
                duplicates = groups.compactMap(withoutRemoved)
                // Suggest deleting every copy except the oldest; nothing else is pre-selected.
                selected.formUnion(duplicates.flatMap { $0.extras.map(\.relativePath) })
                stage = .ready
            } catch is CancellationError {
            } catch {
                stage = .failed(error.localizedDescription)
                ErrorReport.note("手机查重", error)
            }
        }
    }

    /// At most five times a second: a phone has tens of thousands of files, and each update redraws the list.
    private func showProgress(_ done: Int, _ total: Int) {
        guard case .hashing = stage else { return }
        let now = ContinuousClock.now
        guard done == 0 || done == total || now - progressShown > .milliseconds(200) else { return }
        progressShown = now
        stage = .hashing(done: done, total: total)
    }

    func state(of item: PhoneItem) -> MediaRowState {
        rows.state(item.relativePath, marked: selected.contains(item.relativePath))
    }

    func cancel() { task?.cancel() }

    func beginDeletion() {
        isDeleting = true
        deletion = nil
    }

    /// Takes the deleted items out of the list and the selection.
    func finishDeletion(_ result: BackupModel.DeletionReport, removed paths: Set<String>) {
        isDeleting = false
        deletion = result
        removed.formUnion(paths)
        largeVideos.removeAll { paths.contains($0.relativePath) }
        duplicates = duplicates.compactMap(withoutRemoved)
        selected.subtract(paths)
        for path in paths { items[path] = nil }
    }

    func select(_ list: [PhoneItem], _ on: Bool) {
        let paths = list.map(\.relativePath)
        if on { selected.formUnion(paths) } else { selected.subtract(paths) }
    }

    /// All copies of every duplicate group except the oldest.
    var duplicateExtras: [PhoneItem] { duplicates.flatMap(\.extras) }

    private func withoutRemoved(_ group: DuplicateGroup) -> DuplicateGroup? {
        let files = group.files.filter { !removed.contains($0.relativePath) }
        return files.count > 1 ? DuplicateGroup(sha256: group.sha256, files: files) : nil
    }

    func loadThumbnail(_ path: String, devices: DeviceBrowser) {
        guard rows.request(path) else { return }
        Task {
            if let image = await devices.thumbnail(deviceID: deviceID, path: path) {
                rows.setThumbnail(image, of: path)
            }
        }
    }

    /// Every listed item once, in list order: the largest videos, then the duplicates.
    var previewItems: [PhoneItem] {
        var seen: Set<String> = []
        return (largeVideos + duplicates.flatMap(\.files)).filter { seen.insert($0.relativePath).inserted }
    }

    var lineCount: Int { largeVideos.count + duplicates.reduce(0) { $0 + $1.files.count } }

    func isWholeGroupSelected(_ group: DuplicateGroup) -> Bool {
        group.files.allSatisfy { selected.contains($0.relativePath) }
    }
}

/// The item a preview opens on.
struct PreviewTarget: Identifiable {
    let id: String
}

struct ReviewSheet: View {
    @Environment(BackupModel.self) private var model
    @Bindable var review: ReviewSession
    @State private var confirmingDelete = false
    @State private var previewing: PreviewTarget?
    /// Highlighted lines; what gets deleted is `review.selected`, shown by the check boxes.
    @State private var highlighted: Set<String> = []
    @State private var confirmingDeleteFirst = false
    @State private var confirmingDeleteThenImport = false
    /// How many of the selected items already have a backup copy (shown when deleting first).
    @State private var selectedBackedUp = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                if isImport {
                    Text("Review before importing into Photos").font(.title2.weight(.semibold))
                    Text("Click a picture to watch the video or see the photo full size. Pick what you don't want, then delete it and import the rest. Selected items that are already in Photos go to Recently Deleted, where they can be recovered for 30 days, and iCloud Photos removes them from the phone too. Selected items are not imported either way.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Review before backup").font(.title2.weight(.semibold))
                    Text("Click a picture to watch the video or see the photo full size. Pick what to delete, then either delete first and back up the rest, or back up first and delete afterwards. Deleted items go to Recently Deleted in Photos, where they can be recovered for 30 days; iCloud Photos then removes them from the phone too.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            AIRows(id: "review", sections: sections, selection: .multi($highlighted)) { row in
                ItemRow(row: row, state: review.state(of: row.item), review: review, preview: preview)
            }
            .loadMore(hasMore: review.hasMore) { review.showMore() }
            .counts(shown: review.lineCount, total: review.lineCount)
            .manySections()
            .typeSelect { $0.item.filename }
            .rowMenu { rows in
                let items = rows.map(\.item)
                Button(items.first?.isVideo == false ? "Show Full Size" : "Play") { preview(items) }
                Divider()
                Button("Mark") { review.select(items, true) }
                    .disabled(items.allSatisfy { review.selected.contains($0.relativePath) })
                Button("Unmark") { review.select(items, false) }
                    .disabled(!items.contains { review.selected.contains($0.relativePath) })
            }
            .onOpen { preview($0.map(\.item)) }
            .onSpace { preview($0.map(\.item)) }
            .frame(minHeight: 320)

            if review.isDeleting {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Finding the selected items in Photos… Click Cancel to stop; nothing is deleted until macOS asks you to confirm.")
                        .foregroundStyle(.secondary)
                }
            } else if let result = review.deletion {
                DeletionSummary(result: result)
            }

            HStack {
                if !isImport {
                    Toggle("Also back up the selected items (recommended)", isOn: $review.backUpSelected)
                        .toggleStyle(.checkbox)
                        .help("Applies to “Back Up, Then Delete Selected”. Items deleted first are not backed up.")
                }
                Spacer()
                Text("Selected: \(review.selected.count.formatted()) items, \(ByteCountFormatter.string(fromByteCount: review.selectedBytes, countStyle: .file))")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Button("Cancel", role: .cancel) { model.closeReview() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Group {
                    if isImport {
                        Button("Import Without Deleting") { model.importAfterReview() }
                        Button("Delete Selected, Then Import…", role: .destructive) { confirmingDeleteThenImport = true }
                            .keyboardShortcut(.defaultAction)
                            .disabled(review.selected.isEmpty)
                            .help("Move the selected items to Recently Deleted in Photos, then import the rest of the phone")
                    } else {
                        Button("Back Up Without Deleting") { model.finishReview(delete: false) }
                        Button("Delete Selected, Then Back Up…", role: .destructive) {
                            selectedBackedUp = model.plan.map { PhoneReview.backedUp(review.selectedItems, in: $0.backupDirectory).safe.count } ?? 0
                            confirmingDeleteFirst = true
                        }
                        .disabled(review.selected.isEmpty)
                        .help("Move the selected items to Recently Deleted in Photos first, then back up the rest of the phone")
                        Button("Back Up, Then Delete Selected") { confirmingDelete = true }
                            .keyboardShortcut(.defaultAction)
                            .disabled(review.selected.isEmpty)
                    }
                }
                .disabled(review.isDeleting) // Cancel stays available to stop a deletion
            }
        }
        .padding(20)
        .frame(minWidth: 760, idealWidth: 860, minHeight: 640)
        .sheet(item: $previewing) { target in
            let entries = review.previewItems.map {
                PreviewEntry(id: $0.relativePath, filename: $0.filename, size: $0.size,
                             details: $0.reviewDetails, isVideo: $0.isVideo, fileURL: nil)
            }
            MediaPreviewSheet(entries: entries,
                              index: entries.firstIndex { $0.id == target.id } ?? 0,
                              marked: $review.selected,
                              phone: PreviewPhone(deviceID: review.deviceID,
                                                  backupDirectory: model.plan?.backupDirectory))
                .environment(model)
        }
        .confirmationDialog("Delete the selected items, then import?", isPresented: $confirmingDeleteThenImport) {
            Button("Delete, Then Import", role: .destructive) { model.deleteSelectedThenImport() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("\(review.selected.count.formatted()) items (\(ByteCountFormatter.string(fromByteCount: review.selectedBytes, countStyle: .file))) are not imported. Those already in Photos are moved to Recently Deleted now and can be recovered there for 30 days; there is no backup copy. Those not in Photos stay on the phone; delete them there if you don't want them. Later imports of this phone leave them out too. Then the rest of the phone is imported into Photos.")
        }
        .confirmationDialog("Delete the selected items first?", isPresented: $confirmingDeleteFirst) {
            Button("Delete, Then Back Up", role: .destructive) { model.deleteSelectedThenBackUp() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("\(review.selected.count.formatted()) items (\(ByteCountFormatter.string(fromByteCount: review.selectedBytes, countStyle: .file))) are moved to Recently Deleted in Photos now and are not backed up; \(selectedBackedUp.formatted()) of them already have a backup copy from an earlier backup. They can be recovered from Recently Deleted for 30 days. Then the rest of the phone is backed up. Items not found in Photos are left on the phone and backed up.")
        }
        .confirmationDialog("Delete the selected items?", isPresented: $confirmingDelete) {
            Button("Back Up, Then Delete", role: .destructive) { model.finishReview(delete: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            if review.backUpSelected {
                Text("\(review.selected.count.formatted()) items (\(ByteCountFormatter.string(fromByteCount: review.selectedBytes, countStyle: .file))) will be backed up first. Only items with a verified backup copy are then moved to Recently Deleted in Photos. Items not found in Photos are left alone.")
            } else {
                Text("\(review.selected.count.formatted()) items (\(ByteCountFormatter.string(fromByteCount: review.selectedBytes, countStyle: .file))) will NOT be backed up. They are moved to Recently Deleted in Photos and can be recovered there for 30 days only. Items not found in Photos are left alone.")
            }
        }
    }

    private var sections: [AIListSection<ReviewRow>] {
        [
            AIListSection(String(localized: "Largest videos"), id: "large",
                          rows: review.largeVideos.map { ReviewRow(id: "large/" + $0.id, item: $0) })
                .accessory {
                    HStack(spacing: 12) {
                        Button("Select All") { review.select(review.largeVideos, true) }
                        Button("Select None") { review.select(review.largeVideos, false) }
                    }
                    .disabled(review.largeVideos.isEmpty)
                }
                .note {
                    if review.largeVideos.isEmpty {
                        Text("No videos larger than 50 MB.").foregroundStyle(.secondary)
                    }
                },
            AIListSection(String(localized: "Exact duplicates"), id: "duplicates",
                          rows: review.duplicatePage.flatMap { group in
                              group.files.map { ReviewRow(id: "duplicate/" + $0.id, item: $0, group: group) }
                          })
                .accessory {
                    HStack(spacing: 12) {
                        Button("Select Extra Copies") { review.select(review.duplicateExtras, true) }
                            .help("Select every copy except the oldest one in each group")
                        Button("Select None") { review.select(review.duplicates.flatMap(\.files), false) }
                    }
                    .disabled(review.duplicates.isEmpty)
                }
                .note { duplicateStatus },
        ]
    }

    @ViewBuilder private var duplicateStatus: some View {
        switch review.stage {
        case .hashing(let done, let total):
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Looking for duplicates… \(done.formatted()) of \(total.formatted())")
                    .foregroundStyle(.secondary)
            }
        case .failed(let message):
            Text(verbatim: message).foregroundStyle(.red)
        case .ready:
            if review.duplicates.isEmpty {
                Text("No duplicates found.").foregroundStyle(.secondary)
            }
        }
    }

    private var isImport: Bool { review.purpose == .directImport }

    private func preview(_ items: [PhoneItem]) {
        if let first = items.first { previewing = PreviewTarget(id: first.relativePath) }
    }
}

/// One line of the review list. The same item can be a large video and a duplicate, so the
/// section is part of the id.
private struct ReviewRow: Identifiable {
    let id: String
    let item: PhoneItem
    /// The duplicate group this line belongs to; nil among the largest videos.
    var group: DuplicateGroup?

    var isOldestCopy: Bool { group?.keep == item }
    var isLastInGroup: Bool { group?.files.last == item }
}

private struct ItemRow: View {
    @Environment(BackupModel.self) private var model
    let row: ReviewRow
    let state: MediaRowState
    let review: ReviewSession
    let preview: ([PhoneItem]) -> Void

    private var item: PhoneItem { row.item }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            line
            if row.isLastInGroup, let group = row.group, review.isWholeGroupSelected(group) {
                Label("Every copy in this group is selected.", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
        // Extra copies are indented under the oldest one, so each group reads as a block.
        .padding(.leading, row.group != nil && !row.isOldestCopy ? 24 : 0)
    }

    private var line: some View {
        HStack(spacing: 10) {
            Toggle("", isOn: Binding(
                get: { state.marked },
                set: { if $0 { review.selected.insert(item.relativePath) } else { review.selected.remove(item.relativePath) } }
            ))
            .labelsHidden()
            .toggleStyle(.checkbox)

            Button { preview([item]) } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: 6).fill(.quaternary)
                    if let image = state.thumbnail {
                        Image(nsImage: image).resizable().scaledToFill()
                    } else {
                        Image(systemName: item.isVideo ? "video" : "photo")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                    }
                    if item.isVideo {
                        Image(systemName: "play.circle.fill")
                            .font(.system(size: 30))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, .black.opacity(0.45))
                    }
                }
                .frame(width: 160, height: 90)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(item.isVideo ? "Play this video" : "Show this photo full size")
            .onAppear { review.loadThumbnail(item.relativePath, devices: model.devices) }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(verbatim: item.filename).font(.body.weight(.medium))
                    if row.isOldestCopy {
                        Text("Oldest copy").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text(verbatim: item.reviewDetails)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Text(verbatim: ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                .font(.body.monospacedDigit())
        }
    }
}
