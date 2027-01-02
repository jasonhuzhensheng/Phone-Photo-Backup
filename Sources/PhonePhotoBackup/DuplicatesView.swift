import AppKit
import BackupCore
import Observation
@preconcurrency import Photos
import SwiftUI

/// Identical photos and videos in the Photos library. Certain copies are marked after the scan, so
/// one click removes them; the kept copy takes over favorite and albums.
@MainActor @Observable
final class DuplicateBrowser {
    static let shared = DuplicateBrowser()

    enum Stage: Equatable {
        case idle
        case reading(done: Int, total: Int)
        case comparing(done: Int, total: Int)
        case ready
        case failed(String)
    }

    enum Kind: String, CaseIterable, Identifiable {
        case all, photos, videos
        var id: String { rawValue }
        var title: LocalizedStringKey {
            switch self {
            case .all: "All"
            case .photos: "Photos"
            case .videos: "Videos"
            }
        }
    }

    private(set) var stage = Stage.idle
    private(set) var groups: [LibraryDuplicateGroup] = [] { didSet { refresh() } }
    var kind = Kind.all { didSet { refresh() } }
    /// Groups of the chosen kind, and of those the ones the search finds.
    private(set) var shown: [LibraryDuplicateGroup] = []
    private(set) var listed: [LibraryDuplicateGroup] = []
    private(set) var groupOf: [String: LibraryDuplicateGroup] = [:]
    private(set) var scanned = 0
    private(set) var unreadable = 0
    /// Items to delete. At least one item of every group always stays unmarked.
    private(set) var marked: Set<String> = []
    var selection: Set<String> = []
    var search = "" { didSet { if search != oldValue { refresh() } } }
    private(set) var thumbnails: [String: NSImage] = [:]
    private(set) var deleting = false
    private(set) var result: (count: Int, bytes: Int64, skipped: Int)?
    private(set) var deleteError: String?
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var requested: Set<String> = []

    var isScanning: Bool {
        switch stage {
        case .reading, .comparing: true
        default: false
        }
    }
    /// What the delete button acts on: only what is listed, so the All / Photos / Videos choice and the search count.
    var markedItems: [LibraryEntry] { listed.flatMap(\.items).filter { marked.contains($0.id) } }
    var certain: [LibraryEntry] { listed.flatMap(\.certain) }
    var uncompared: [LibraryEntry] {
        listed.flatMap { group in
            let certain = Set(group.certain.map(\.id))
            return group.removable.filter { !certain.contains($0.id) }
        }
    }

    func setMarked(_ new: Set<String>) {
        marked = LibraryDuplicates.keepingOne(new, previous: marked, groups: groups)
    }

    func mark(_ items: [LibraryEntry], _ on: Bool) {
        let ids = items.map(\.id)
        setMarked(on ? marked.union(ids) : marked.subtracting(ids))
    }

    /// Keeps this one and marks the other copies in its group.
    func keepOnly(_ item: LibraryEntry) {
        guard let group = groupOf[item.id] else { return }
        var new = marked.union(group.items.map(\.id))
        new.remove(item.id)
        setMarked(new)
    }

    func markCertain() { marked = marked.subtracting(listed.flatMap { $0.items.map(\.id) }).union(certain.map(\.id)) }

    func markUncomparedToo() {
        // Start from the suggestion in each group, so the suggested copy is the one that stays.
        marked = marked.subtracting(listed.flatMap { $0.items.map(\.id) }).union(listed.flatMap { $0.removable.map(\.id) })
    }

    func clearMarks() { marked = marked.subtracting(listed.flatMap { $0.items.map(\.id) }) }

    /// A search finds whole groups, so no copy about to be deleted is out of sight.
    func searchText(_ item: LibraryEntry) -> String {
        (groupOf[item.id]?.items ?? [item]).map(\.filename).joined(separator: "\n")
    }

    func scan() {
        guard !isScanning, !deleting else { return }
        scanTask?.cancel()
        result = nil
        deleteError = nil
        // The self-check must not touch the real library or ask for access to it.
        if SelfCheck.directory != nil { return show(Self.sample) }
        stage = .reading(done: 0, total: 0)
        scanTask = Task {
            do {
                try await PhotoLibraryImporter.authorize()
                for try await step in PhotoLibraryImporter.duplicates() {
                    try Task.checkCancellation()
                    switch step {
                    case .reading(let done, let total): stage = .reading(done: done, total: total)
                    case .comparing(let done, let total): stage = .comparing(done: done, total: total)
                    case .finished(let found): show(found)
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                stage = .failed(error.localizedDescription)
                if !(error is PhotoLibraryImporter.ImportError) { ErrorReport.note("在照片图库里找重复", error) }
            }
        }
    }

    private func show(_ found: PhotoLibraryImporter.DuplicateResult) {
        marked = []
        selection = []
        scanned = found.scanned
        unreadable = found.unreadable
        groups = found.groups.sorted { a, b in
            let (x, y) = (a.removable.reduce(0) { $0 + $1.size }, b.removable.reduce(0) { $0 + $1.size })
            return x == y ? a.id < b.id : x > y
        }
        marked = Set(groups.flatMap { $0.certain.map(\.id) })
        stage = .ready
    }

    func stop() {
        guard isScanning else { return }
        scanTask?.cancel()
        stage = .idle
    }

    func loadThumbnail(_ id: String) {
        guard SelfCheck.directory == nil, requested.insert(id).inserted else { return }
        PhotoLibraryImporter.thumbnail(of: id) { image in
            Task { @MainActor in self.thumbnails[id] = image }
        }
    }

    /// Moves the marked copies to Recently Deleted. Copies that differ in name or time from the kept
    /// one are recorded, so a later import does not bring them back.
    func delete(record: ([(filename: String, date: Date?)]) throws -> Void) async {
        let removals = LibraryDuplicates.removals(listed, marked: marked)
        guard SelfCheck.directory == nil, !deleting, !removals.isEmpty else { return }
        deleting = true
        result = nil
        deleteError = nil
        defer { deleting = false }
        let gone: Set<String>
        do {
            gone = try await PhotoLibraryImporter.remove(removals)
        } catch let error as PHPhotosError where error.code == .userCancelled {
            return
        } catch {
            deleteError = error.localizedDescription
            ErrorReport.note("把重复的照片视频移到最近删除", error)
            return
        }
        let all = removals.flatMap(\.delete)
        let deleted = all.filter { gone.contains($0.id) }
        result = (deleted.count, deleted.reduce(0) { $0 + $1.size }, all.count - deleted.count)
        marked.subtract(gone)
        selection.subtract(gone)
        groups = groups.compactMap { group in
            let left = group.items.filter { !gone.contains($0.id) }
            return left.count > 1 ? LibraryDuplicateGroup(items: left, verified: group.verified.subtracting(gone)) : nil
        }
        let items = removals.flatMap(\.unrecognized).filter { gone.contains($0.id) }.map { (filename: $0.filename, date: $0.date) }
        guard !items.isEmpty else { return }
        do {
            try record(items)
        } catch {
            deleteError = error.localizedDescription
            ErrorReport.note("记录去重删掉的项目", error)
        }
    }

    private func refresh() {
        groupOf = [:]
        for group in groups { for item in group.items { groupOf[item.id] = group } }
        shown = groups.filter { group in
            switch kind {
            case .all: true
            case .photos: !group.keeper.isVideo
            case .videos: group.keeper.isVideo
            }
        }
        listed = shown.filter { AIListFilter.matches(searchText($0.keeper), search) }
    }

    private static let sample: PhotoLibraryImporter.DuplicateResult = {
        let day = Date(timeIntervalSince1970: 1_700_000_000)
        func item(_ id: String, _ name: String, video: Bool = false, mb: Double, at hours: Double,
                  edited: Bool = false, favorite: Bool = false) -> LibraryEntry {
            LibraryEntry(id: id, filename: name, isVideo: video, width: video ? 3840 : 4032, height: video ? 2160 : 3024,
                        duration: video ? 754 : 0, date: day.addingTimeInterval(hours * 3600),
                        originals: [.init(role: video ? 2 : 1, size: Int64(mb * 1_000_000))],
                        isEdited: edited, isFavorite: favorite)
        }
        let items = [item("v1", "IMG_4210.MOV", video: true, mb: 4820, at: 0, favorite: true),
                     item("v2", "IMG_4210.MOV", video: true, mb: 4820, at: 0),
                     item("p1", "IMG_0371.HEIC", mb: 3.4, at: 50, edited: true),
                     item("p2", "IMG_0371.HEIC", mb: 3.4, at: 50), item("p3", "IMG_0371 2.HEIC", mb: 3.4, at: 50),
                     item("c1", "IMG_1188.HEIC", mb: 2.7, at: 90), item("c2", "IMG_1188.HEIC", mb: 2.7, at: 90)]
        let digests = ["v1": "v", "v2": "v", "p1": "p", "p2": "p", "p3": "p"]
        let groups = LibraryDuplicates.candidates(items).flatMap { LibraryDuplicates.groups(in: $0, digests: digests) }
        return .init(groups: groups, scanned: 81_956, unreadable: 0)
    }()

    /// Developer check on the sample data: what is marked, and that a group never loses its last copy.
    func selfChecks() -> [String] {
        func check(_ name: String, _ ok: Bool) -> String { (ok ? "ok " : "FAIL ") + name }
        scan()
        var out = [check("dedupe marks only certain copies", marked == ["v2", "p2", "p3"])]
        mark(groupOf["v1"]!.items, true)
        out.append(check("dedupe keeps one of a fully marked group", marked.intersection(["v1", "v2"]).count == 1))
        markCertain()
        mark([groupOf["v1"]!.items[0]], true)
        out.append(check("dedupe swaps the kept copy", marked.contains("v1") && !marked.contains("v2")))
        markUncomparedToo()
        out.append(check("dedupe can add uncompared copies", marked == ["v2", "p2", "p3", "c2"]))
        kind = .videos
        out.append(check("dedupe deletes only what is listed", markedItems.map(\.id) == ["v2"]))
        kind = .all
        markCertain()
        search = "0371 2"
        out.append(check("dedupe search limits the deletion to whole groups found",
                         listed.map(\.items.count) == [3] && Set(markedItems.map(\.id)) == ["p2", "p3"]))
        search = ""
        out.append(check("dedupe search leaves other marks alone", marked == ["v2", "p2", "p3"]))
        return out
    }

    /// For the MCP: starts a scan when there is none, else reports the last one. Never asks for access.
    func mcp(_ body: [String: Any]) -> [String: Any] {
        if SelfCheck.directory == nil, PHPhotoLibrary.authorizationStatus(for: .readWrite) != .authorized {
            return ["error": "还没有「照片」的访问权限。请在 App 里打开「重复的照片和视频」窗口，允许访问后再查。"]
        }
        if deleting { return ["state": "正在删除重复项，稍后再查"] }
        let again = body["rescan"] as? Bool ?? false
        switch stage {
        case .idle, .failed: scan()
        case .ready where again: scan()
        default: break
        }
        func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
        switch stage {
        case .reading(let done, let total): return ["state": "正在读取图库", "done": done, "total": total, "next": "过一两分钟再调一次看结果"]
        case .comparing(let done, let total): return ["state": "正在比对内容", "done": done, "total": total, "next": "过一两分钟再调一次看结果"]
        case .failed(let message): return ["error": message]
        case .idle: return ["state": "没在查"]
        case .ready: break
        }
        let limit = min(max(body["limit"] as? Int ?? 20, 0), 200)
        let sure = groups.flatMap(\.certain)
        let unsure = groups.flatMap { group in group.removable.filter { item in !group.certain.contains { $0.id == item.id } } }
        return [
            "state": "查完了", "scanned": scanned, "groups": groups.count, "size_unknown": unreadable,
            "identical_copies": sure.count, "identical_size": bytes(sure.reduce(0) { $0 + $1.size }),
            "not_compared_copies": unsure.count, "not_compared_size": bytes(unsure.reduce(0) { $0 + $1.size }),
            "largest_groups": groups.prefix(limit).map { group in
                ["type": group.keeper.isVideo ? "video" : "photo", "identical": group.match == .identical,
                 "items": group.items.map { item in
                     ["name": item.filename, "size": bytes(item.size), "suggested": item.id == group.keeper.id ? "keep" : "copy",
                      "date": item.date.map { $0.formatted(.iso8601) } ?? "unknown"]
                 }] as [String: Any]
            },
            "next": "删除只能由用户在 App 的「重复的照片和视频」窗口里点。",
        ]
    }
}

struct DuplicatesView: View {
    static let windowID = "library-duplicates"

    @Environment(BackupModel.self) private var model
    @State private var browser = DuplicateBrowser.shared
    @State private var previewing: PreviewTarget?

    var body: some View {
        content
            .frame(minWidth: 800, minHeight: 560)
            .navigationTitle(Text("Duplicates in Photos"))
            .toolbar {
                ToolbarItemGroup {
                    Picker("Show", selection: $browser.kind) {
                        ForEach(DuplicateBrowser.Kind.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .help("Show")
                    Button { browser.scan() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                        .help("Look for duplicates again")
                        .disabled(browser.isScanning || browser.deleting)
                }
            }
            .onAppear { if browser.stage == .idle { browser.scan() } }
            .sheet(item: $previewing) { target in
                let entries = (browser.groupOf[target.id]?.items ?? []).map {
                    PreviewEntry(id: $0.id, filename: $0.filename, size: $0.size, details: details($0),
                                 isVideo: $0.isVideo, fileURL: nil, assetID: $0.id)
                }
                MediaPreviewSheet(entries: entries, index: entries.firstIndex { $0.id == target.id } ?? 0,
                                  marked: Binding(get: { browser.marked }, set: { browser.setMarked($0) }))
                    .environment(model)
            }
    }

    @ViewBuilder private var content: some View {
        switch browser.stage {
        case .idle:
            ContentUnavailableView {
                Label("Search stopped", systemImage: "square.on.square")
            } actions: {
                Button("Look for Duplicates") { browser.scan() }
            }
        case .reading(let done, let total):
            progress("Reading the library: \(done.formatted()) of \(total.formatted())", done, total)
        case .comparing(let done, let total):
            progress("Comparing files: \(done.formatted()) of \(total.formatted())", done, total)
        case .failed(let message):
            ContentUnavailableView {
                Label("Cannot read the Photos library", systemImage: "exclamationmark.triangle")
            } description: {
                Text(verbatim: message)
            } actions: {
                Button("Try Again") { browser.scan() }
            }
        case .ready:
            VStack(spacing: 0) {
                AIRows(id: "library-duplicates", sections: sections, selection: .multi($browser.selection)) { item in
                    row(item)
                }
                .search(text: $browser.search, prompt: String(localized: "Search duplicates")) { browser.searchText($0) }
                .typeSelect { $0.filename }
                .rowMenu { items in menu(items) }
                .onOpen(open)
                .onSpace(open)
                .onDelete { browser.mark($0, true) }
                .empty(String(localized: "No duplicates found"), systemImage: "checkmark.circle")
                Divider()
                footer.padding(12)
            }
        }
    }

    private func progress(_ text: LocalizedStringKey, _ done: Int, _ total: Int) -> some View {
        VStack(spacing: 12) {
            if total > 0 {
                ProgressView(value: Double(done), total: Double(total)) { Text(text).monospacedDigit() }
            } else {
                ProgressView("Looking for duplicates…")
            }
            Button("Stop") { browser.stop() }
        }
        .frame(width: 320)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var sections: [AIListSection<LibraryEntry>] {
        browser.shown.map { group in
            let count = group.items.count.formatted()
            let title = switch group.match {
            case .identical: String(localized: "\(count) copies")
            case .sameOriginals: String(localized: "\(count) copies of the same original, some edited")
            case .partlyCompared: String(localized: "\(count) copies, some not compared")
            case .notCompared: String(localized: "\(count) copies, probably identical")
            }
            return AIListSection(title, id: group.id, systemImage: group.keeper.isVideo ? "video" : "photo",
                                 showsCount: false, rows: group.items)
        }
    }

    private func row(_ item: LibraryEntry) -> some View {
        let group = browser.groupOf[item.id]
        let marked = Binding<Bool>(get: { browser.marked.contains(item.id) }, set: { browser.mark([item], $0) })
        return HStack(spacing: 10) {
            VideoRow(filename: item.filename, isVideo: item.isVideo, details: details(item), size: item.size,
                     thumbnail: browser.thumbnails[item.id], marked: marked) { open([item]) }
            Group {
                if marked.wrappedValue {
                    Text("Delete").foregroundStyle(.red)
                } else {
                    Text("Keep").foregroundStyle(.green)
                }
            }
            .font(.callout)
            .frame(width: 52, alignment: .trailing)
        }
        .help(group?.verified.contains(item.id) == false
              ? Text("Same size, dimensions and time, but the originals were not compared because they are not all on this Mac.")
              : Text("Same content, compared byte for byte."))
        .onAppear { browser.loadThumbnail(item.id) }
    }

    private func details(_ item: LibraryEntry) -> String {
        var parts: [String] = []
        if let date = item.date { parts.append(date.formatted(date: .abbreviated, time: .shortened)) }
        if item.duration > 0 {
            parts.append(Duration.seconds(item.duration).formatted(.time(pattern: item.duration >= 3600 ? .hourMinuteSecond : .minuteSecond)))
        }
        parts.append("\(item.width)×\(item.height)")
        if item.isEdited { parts.append(String(localized: "Edited")) }
        if item.isFavorite { parts.append(String(localized: "Favorite")) }
        if !item.albums.isEmpty { parts.append(String(localized: "In \(item.albums.count.formatted()) albums")) }
        if browser.groupOf[item.id]?.verified.contains(item.id) == false { parts.append(String(localized: "Not compared")) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private func menu(_ items: [LibraryEntry]) -> some View {
        Button("Preview") { open(items) }
        Divider()
        if items.count == 1 { Button("Keep Only This One") { browser.keepOnly(items[0]) } }
        Button("Mark") { browser.mark(items, true) }
            .disabled(items.allSatisfy { browser.marked.contains($0.id) })
        Button("Unmark") { browser.mark(items, false) }
            .disabled(!items.contains { browser.marked.contains($0.id) })
    }

    private func open(_ items: [LibraryEntry]) {
        if let first = items.first { previewing = PreviewTarget(id: first.id) }
    }

    private var footer: some View {
        let marked = browser.markedItems
        let uncompared = browser.uncompared.filter { !browser.marked.contains($0.id) }
        return VStack(alignment: .leading, spacing: 8) {
            Text("Copies with exactly the same content are marked; one of each stays and takes over favorite and albums. Deleted copies go to Recently Deleted in Photos and can be recovered for 30 days. With iCloud Photos on, they are also deleted from your iPhone and other devices. Hidden photos and bursts are not checked.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !uncompared.isEmpty {
                HStack(spacing: 8) {
                    Text("\(uncompared.count.formatted()) more (\(bytes(uncompared))) have the same size, dimensions and time, but their originals are not all on this Mac and were not compared.")
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Mark These Too") { browser.markUncomparedToo() }.controlSize(.small)
                }
            }
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Checked \(browser.scanned.formatted()) items, \(browser.shown.count.formatted()) with copies")
                    if browser.unreadable > 0 {
                        Text("\(browser.unreadable.formatted()) items could not be checked because Photos gave no file size.")
                            .foregroundStyle(.secondary)
                    }
                    if let result = browser.result {
                        Text("Moved \(result.count.formatted()) copies (\(size(result.bytes))) to Recently Deleted.")
                            .foregroundStyle(.secondary)
                        if result.skipped > 0 {
                            Text("\(result.skipped.formatted()) were left alone because they changed in Photos. Look again to check them.")
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let error = browser.deleteError {
                        Text(verbatim: error).foregroundStyle(.red).textSelection(.enabled)
                    }
                }
                .font(.callout)
                Spacer()
                if browser.deleting { ProgressView().controlSize(.small) }
                if marked.isEmpty {
                    if !browser.certain.isEmpty { Button("Mark Identical Copies") { browser.markCertain() } }
                } else {
                    Button("Clear") { browser.clearMarks() }
                }
                Button(marked.isEmpty ? "Remove Duplicates" : "Remove \(marked.count.formatted()) Duplicates, Free \(bytes(marked))") {
                    Task { await browser.delete { try model.recordDeletion($0) } }
                }
                .buttonStyle(.borderedProminent)
                .disabled(marked.isEmpty || browser.deleting || model.phase == .deleting)
                .help("Move the marked copies to Recently Deleted in Photos")
            }
            .controlSize(.large)
        }
    }

    private func bytes(_ items: [LibraryEntry]) -> String { size(items.reduce(0) { $0 + $1.size }) }
    private func size(_ count: Int64) -> String { ByteCountFormatter.string(fromByteCount: count, countStyle: .file) }
}

/// Opens the duplicates window (menu item and main-window button).
struct OpenDuplicatesButton: View {
    @Environment(\.openWindow) private var openWindow
    var title: LocalizedStringKey = "Remove Duplicates"

    var body: some View {
        Button(title) { openWindow(id: DuplicatesView.windowID) }
            .help("Find identical photos and videos in the Photos library and remove the extra copies")
    }
}
