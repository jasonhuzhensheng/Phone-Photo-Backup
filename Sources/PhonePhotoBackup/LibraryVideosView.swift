import AppKit
import BackupCore
import Observation
@preconcurrency import Photos
import SwiftUI

/// One video in the Photos library of this Mac.
struct LibraryVideo: Identifiable, Sendable, Hashable {
    /// Photos `localIdentifier`.
    let id: String
    let filename: String
    /// All files Photos keeps for it: the original plus an edited version.
    let size: Int64
    let date: Date?
    let duration: Double

    var details: String {
        var parts: [String] = []
        if let date { parts.append(date.formatted(date: .abbreviated, time: .shortened)) }
        if duration > 0 {
            parts.append(Duration.seconds(duration).formatted(.time(pattern: duration >= 3600 ? .hourMinuteSecond : .minuteSecond)))
        }
        return parts.joined(separator: " · ")
    }
}

/// The videos in the Photos library, largest first. Marked ones go to Recently Deleted in Photos,
/// where they can be recovered for 30 days; macOS asks before anything is deleted.
@MainActor @Observable
final class LibraryVideoBrowser {
    enum Stage: Equatable {
        case idle
        case scanning(done: Int, total: Int)
        case ready
        case failed(String)
    }

    private(set) var stage = Stage.idle
    private(set) var videos: [LibraryVideo] = [] { didSet { refresh() } }
    var order = BackupVideoBrowser.Order.size { didSet { refresh() } }
    private(set) var listed: [LibraryVideo] = []
    private(set) var listedBytes: Int64 = 0
    /// What the list shows after searching; it gets them page by page.
    private(set) var shown: [LibraryVideo] = []
    private(set) var limit = pageSize
    private static let pageSize = 300
    var marked: Set<String> = [] { didSet { rows.markedChanged(to: marked) } }
    var selection: Set<String> = []
    var search = "" { didSet { if search != oldValue { find() } } }
    private(set) var deleting = false
    private(set) var deleteResult: (count: Int, bytes: Int64)?
    private(set) var deleteError: String?
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private let rows = MediaRowStates()

    var markedVideos: [LibraryVideo] { videos.filter { marked.contains($0.id) } }
    var page: [LibraryVideo] { Array(shown.prefix(limit)) }
    var hasMore: Bool { limit < shown.count }
    func showMore() { if hasMore { limit += Self.pageSize } }
    func state(of video: LibraryVideo) -> MediaRowState { rows.state(video.id, marked: marked.contains(video.id)) }
    var isScanning: Bool { if case .scanning = stage { true } else { false } }

    func mark(_ list: [LibraryVideo], _ on: Bool) {
        if on { marked.formUnion(list.map(\.id)) } else { marked.subtract(list.map(\.id)) }
    }

    func scan() {
        scanTask?.cancel()
        // The self-check must not touch the real library or ask for access to it.
        if SelfCheck.directory != nil {
            videos = Self.sample
            marked = [videos[0].id, videos[2].id]
            stage = .ready
            return
        }
        stage = .scanning(done: 0, total: 0)
        deleteResult = nil
        deleteError = nil
        scanTask = Task {
            do {
                try await PhotoLibraryImporter.authorize()
                for try await step in PhotoLibraryImporter.videos() {
                    switch step {
                    case .progress(let done, let total): stage = .scanning(done: done, total: total)
                    case .finished(let found):
                        videos = found
                        let ids = Set(found.map(\.id))
                        marked.formIntersection(ids)
                        selection.formIntersection(ids)
                        stage = .ready
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                stage = .failed(error.localizedDescription)
                if !(error is PhotoLibraryImporter.ImportError) { ErrorReport.note("读取照片图库里的视频", error) }
            }
        }
    }

    func stop() {
        guard isScanning else { return }
        scanTask?.cancel()
        stage = .idle
    }

    func loadThumbnail(_ video: LibraryVideo) {
        guard SelfCheck.directory == nil, rows.request(video.id) else { return }
        let id = video.id
        PhotoLibraryImporter.thumbnail(of: id) { image in
            Task { @MainActor in self.rows.setThumbnail(image, of: id) }
        }
    }

    /// Moves videos to Recently Deleted and records them, so that
    /// importing a backup or an old phone later does not bring them back.
    func delete(_ list: [LibraryVideo], record: ([(filename: String, date: Date?)]) throws -> Void) async {
        guard !deleting, !list.isEmpty else { return }
        deleting = true
        deleteResult = nil
        deleteError = nil
        defer { deleting = false }
        do {
            _ = try await PhotoLibraryImporter.moveToRecentlyDeleted(list.map(\.id))
        } catch let error as PHPhotosError where error.code == .userCancelled {
            return
        } catch {
            deleteError = error.localizedDescription
            ErrorReport.note("把图库视频移到最近删除", error)
            return
        }
        let gone = Set(list.map(\.id))
        marked.subtract(gone)
        selection.subtract(gone)
        videos.removeAll { gone.contains($0.id) }
        deleteResult = (list.count, list.reduce(0) { $0 + $1.size })
        do {
            try record(list.map { (filename: $0.filename, date: $0.date) })
        } catch {
            deleteError = error.localizedDescription
            ErrorReport.note("记录已删除的图库视频", error)
        }
    }

    private func refresh() {
        listed = switch order {
        case .size: videos.sorted { $0.size == $1.size ? $0.id < $1.id : $0.size > $1.size }
        case .date: videos.sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
        case .name: videos.sorted { $0.filename.localizedStandardCompare($1.filename) == .orderedAscending }
        }
        listedBytes = listed.reduce(0) { $0 + $1.size }
        find()
    }

    private func find() {
        limit = Self.pageSize
        shown = AIListFilter.terms(search).isEmpty ? listed : listed.filter { AIListFilter.matches($0.filename, search) }
    }

    private static let sample: [LibraryVideo] = (0..<12).map { (i: Int) -> LibraryVideo in
        let size = Int64(9_400_000_000 / (i + 1))
        let date = Date(timeIntervalSince1970: 1_700_000_000 + Double(i) * 1_234_567)
        return LibraryVideo(id: "sample-\(i)", filename: "IMG_\(4210 + i * 37).MOV", size: size,
                            date: date, duration: 5400 / Double(i + 1))
    }
}

struct LibraryVideosView: View {
    static let windowID = "library-videos"

    @Environment(BackupModel.self) private var model
    @State private var browser = LibraryVideoBrowser()
    @State private var previewing: PreviewTarget?

    var body: some View {
        content
            .frame(minWidth: 760, minHeight: 560)
            .navigationTitle(Text("Videos in Photos"))
            .toolbar {
                ToolbarItemGroup {
                    Picker("Sort by", selection: $browser.order) {
                        ForEach(BackupVideoBrowser.Order.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .help("Sort by")
                    Button { browser.scan() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                        .help("Look for videos again")
                        .disabled(browser.isScanning || browser.deleting)
                }
            }
            .onAppear { if browser.stage != .ready { browser.scan() } }
            .onDisappear { browser.stop() }
            .sheet(item: $previewing) { target in
                let entries = browser.shown.map {
                    PreviewEntry(id: $0.id, filename: $0.filename, size: $0.size, details: $0.details,
                                 isVideo: true, fileURL: nil, assetID: $0.id)
                }
                MediaPreviewSheet(entries: entries,
                                  index: entries.firstIndex { $0.id == target.id } ?? 0,
                                  marked: $browser.marked)
                    .environment(model)
            }
    }

    @ViewBuilder private var content: some View {
        switch browser.stage {
        case .idle:
            Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
        case .scanning(let done, let total):
            Group {
                if total > 0 {
                    ProgressView(value: Double(done), total: Double(total)) {
                        Text("Reading video sizes: \(done.formatted()) of \(total.formatted())")
                    }
                    .frame(width: 320)
                } else {
                    ProgressView("Looking for videos…")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            ContentUnavailableView("Cannot read the Photos library", systemImage: "exclamationmark.triangle",
                                   description: Text(verbatim: message))
        case .ready:
            VStack(spacing: 0) {
                AIRows(id: "library-videos", rows: browser.page, selection: .multi($browser.selection)) { video in
                    LibraryVideoRow(video: video, state: browser.state(of: video), browser: browser) { play([video]) }
                }
                .search(text: $browser.search, prompt: String(localized: "Search videos"))
                .counts(shown: browser.shown.count, total: browser.listed.count)
                .loadMore(hasMore: browser.hasMore) { browser.showMore() }
                .typeSelect { $0.filename }
                .rowMenu { videos in menu(videos) }
                .onOpen(play)
                .onSpace(play)
                .onDelete(delete)
                .empty(String(localized: "No videos here"), systemImage: "video.slash")
                Divider()
                footer.padding(12)
            }
        }
    }

    @ViewBuilder private func menu(_ videos: [LibraryVideo]) -> some View {
        Button("Play") { play(videos) }
        Divider()
        Button("Mark") { browser.mark(videos, true) }
            .disabled(videos.allSatisfy { browser.marked.contains($0.id) })
        Button("Unmark") { browser.mark(videos, false) }
            .disabled(!videos.contains { browser.marked.contains($0.id) })
        Divider()
        Button("Delete from Photos…", role: .destructive) { delete(videos) }.disabled(!canDelete)
    }

    /// A running backup or import does not matter: the deletion is added to the import's own record.
    private var canDelete: Bool { !browser.deleting && model.phase != .deleting }

    private func play(_ videos: [LibraryVideo]) {
        if let first = videos.first { previewing = PreviewTarget(id: first.id) }
    }

    private func delete(_ videos: [LibraryVideo]) {
        guard canDelete else { return }
        Task { await browser.delete(videos) { try model.recordDeletion($0) } }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Deleted videos go to Recently Deleted in Photos and can be recovered for 30 days; the space is freed after that, or when you empty it. With iCloud Photos on, they are also deleted from your iPhone and other devices.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(browser.listed.count.formatted()) videos, \(bytes(browser.listedBytes))")
                    if let result = browser.deleteResult {
                        Text("Moved \(result.count.formatted()) videos (\(bytes(result.bytes))) to Recently Deleted.")
                            .foregroundStyle(.secondary)
                    }
                    if let error = browser.deleteError {
                        Text(verbatim: error).foregroundStyle(.red).textSelection(.enabled)
                    }
                }
                .font(.callout)
                Spacer()
                if browser.deleting { ProgressView().controlSize(.small) }
                if !browser.marked.isEmpty {
                    let marked = browser.markedVideos
                    Text("Marked: \(marked.count.formatted()) videos, \(bytes(marked.reduce(0) { $0 + $1.size }))")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button("Clear") { browser.marked = [] }
                }
                Button("Delete from Photos…", role: .destructive) { delete(browser.markedVideos) }
                    .disabled(browser.marked.isEmpty || !canDelete)
                    .help("Move the marked videos to Recently Deleted in Photos")
            }
            .controlSize(.large)
        }
    }

    private func bytes(_ count: Int64) -> String { ByteCountFormatter.string(fromByteCount: count, countStyle: .file) }
}

private struct LibraryVideoRow: View {
    let video: LibraryVideo
    let state: MediaRowState
    let browser: LibraryVideoBrowser
    let play: () -> Void

    var body: some View {
        VideoRow(filename: video.filename, details: video.details, size: video.size, thumbnail: state.thumbnail,
                 marked: Binding(get: { state.marked }, set: { browser.mark([video], $0) }), preview: play)
            .onAppear { browser.loadThumbnail(video) }
    }
}

/// Opens the window listing the videos in Photos (menu item and main-window button).
struct OpenLibraryVideosButton: View {
    @Environment(\.openWindow) private var openWindow
    var title: LocalizedStringKey = "Videos in Photos"

    var body: some View {
        Button(title) { openWindow(id: LibraryVideosView.windowID) }
            .help("List the videos in the Photos library by size, preview them and delete large ones")
    }
}
