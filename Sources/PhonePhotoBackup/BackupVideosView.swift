import AppKit
import AVFoundation
import BackupCore
import Observation
import QuickLookThumbnailing
import SwiftUI

/// The videos in the backup location, largest first, by folder. Videos can be previewed and
/// moved to the Trash (never deleted outright).
@MainActor @Observable
final class BackupVideoBrowser {
    enum Stage: Equatable {
        case idle
        case scanning
        case ready
        case failed(String)
    }

    enum Order: String, CaseIterable, Identifiable {
        case size, date, name
        var id: Self { self }
        var title: LocalizedStringKey {
            switch self {
            case .size: "Size"
            case .date: "Date"
            case .name: "Name"
            }
        }
    }

    private(set) var root: URL?
    private(set) var stage = Stage.idle
    private(set) var videos: [BackupVideo] = [] { didSet { refresh() } }
    var showLivePhotoVideos = false { didSet { refresh() } }
    /// The folder shown on the right ("" for everything).
    var folder: String? = "" { didSet { refresh() } }
    var order = Order.size { didSet { refresh() } }
    /// Videos marked to be moved to the Trash, by relative path.
    var marked: Set<String> = [] { didSet { rows.markedChanged(to: marked) } }
    private(set) var tree: VideoFolder?
    private(set) var listed: [BackupVideo] = []
    private(set) var listedBytes: Int64 = 0
    /// What the list shows after searching, in list order; the preview pages through these.
    private(set) var shown: [BackupVideo] = []
    /// The list gets its rows page by page.
    private(set) var limit = pageSize
    private static let pageSize = 300
    private(set) var trashResult: (count: Int, bytes: Int64, errors: [String])?
    /// Highlighted rows; separate from `marked`, which is what the check boxes show.
    var selection: Set<String> = []
    var search = "" { didSet { if search != oldValue { find() } } }
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private let rows = MediaRowStates()

    var markedVideos: [BackupVideo] { videos.filter { marked.contains($0.id) } }
    var markedBytes: Int64 { markedVideos.reduce(0) { $0 + $1.size } }
    var page: [BackupVideo] { Array(shown.prefix(limit)) }
    var hasMore: Bool { limit < shown.count }
    func showMore() { if hasMore { limit += Self.pageSize } }
    func state(of video: BackupVideo) -> MediaRowState { rows.state(video.id, marked: marked.contains(video.id)) }

    func searchText(of video: BackupVideo) -> String { video.filename + " " + video.folder }

    func mark(_ list: [BackupVideo], _ on: Bool) {
        if on { marked.formUnion(list.map(\.id)) } else { marked.subtract(list.map(\.id)) }
    }

    func scan(_ root: URL) {
        task?.cancel()
        self.root = root
        stage = .scanning
        marked = []
        selection = []
        trashResult = nil
        task = Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try BackupVideos.scan(root) }
            }.value
            guard !Task.isCancelled else { return }
            switch result {
            case .success(let found):
                videos = found
                let paths = Set(found.map(\.folder))
                if let folder, !folder.isEmpty, !paths.contains(where: { $0 == folder || $0.hasPrefix(folder + "/") }) {
                    self.folder = ""
                }
                stage = .ready
            case .failure(let error):
                videos = []
                stage = .failed(error.localizedDescription)
                ErrorReport.note("扫描备份里的视频", error)
            }
        }
    }

    func rescan() {
        if let root { scan(root) }
    }

    /// Thumbnail and length of a video, loaded when its row first appears.
    func loadDetails(_ video: BackupVideo) {
        guard rows.request(video.id) else { return }
        let url = video.url
        let id = video.id
        Task {
            let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 160, height: 90),
                                                       scale: 2, representationTypes: .thumbnail)
            if let representation = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request) {
                rows.setThumbnail(representation.nsImage, of: id)
            }
            if let duration = try? await AVURLAsset(url: url).load(.duration), duration.seconds.isFinite {
                rows.setDuration(duration.seconds, of: id)
            }
        }
    }

    func details(of video: BackupVideo) -> String {
        var parts: [String] = []
        if let date = video.date { parts.append(date.formatted(date: .abbreviated, time: .shortened)) }
        if let duration = state(of: video).duration, duration > 0 {
            parts.append(Duration.seconds(duration).formatted(.time(pattern: duration >= 3600 ? .hourMinuteSecond : .minuteSecond)))
        }
        if !video.folder.isEmpty { parts.append(video.folder) }
        return parts.joined(separator: " · ")
    }

    /// Moves videos to the Trash, where they can be put back until it is emptied.
    func moveToTrash(_ list: [BackupVideo]) {
        var gone: Set<String> = []
        var bytes: Int64 = 0
        var errors: [String] = []
        for video in list {
            do {
                try FileManager.default.trashItem(at: video.url, resultingItemURL: nil)
                gone.insert(video.id)
                bytes += video.size
            } catch {
                errors.append("\(video.relativePath): \(error.localizedDescription)")
            }
        }
        ErrorReport.noteFileErrors("把备份视频移到废纸篓", errors, total: gone.count + errors.count)
        marked.subtract(gone)
        selection.subtract(gone)
        videos.removeAll { gone.contains($0.id) }
        trashResult = (gone.count, bytes, errors)
        if !gone.isEmpty { BackupUsageBrowser.shared.rescan() }
    }

    private func refresh() {
        let included = showLivePhotoVideos ? videos : videos.filter { !$0.isLivePhotoVideo }
        tree = root.map { BackupVideos.folderTree(included, rootName: $0.lastPathComponent) }
        var list = BackupVideos.videos(included, in: folder ?? "")
        switch order {
        case .size:
            list.sort { $0.size == $1.size ? $0.relativePath < $1.relativePath : $0.size > $1.size }
        case .date:
            list.sort { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
        case .name:
            list.sort { $0.filename.localizedStandardCompare($1.filename) == .orderedAscending }
        }
        listed = list
        listedBytes = list.reduce(0) { $0 + $1.size }
        find()
    }

    private func find() {
        limit = Self.pageSize
        shown = AIListFilter.terms(search).isEmpty ? listed : listed.filter { AIListFilter.matches(searchText(of: $0), search) }
    }
}

struct BackupVideosView: View {
    @Environment(BackupModel.self) private var model
    @State private var browser = BackupVideoBrowser()
    @State private var previewing: PreviewTarget?
    @State private var confirmingTrash = false
    /// What the open confirmation is about: the marked videos, or the rows picked with ⌫ or the menu.
    @State private var trashing: [BackupVideo] = []
    @State private var showingTrashErrors = false

    var body: some View {
        NavigationSplitView {
            sidebar.navigationSplitViewColumnWidth(min: 220, ideal: 280, max: 420)
        } detail: {
            detail
        }
        .frame(minWidth: 900, minHeight: 560)
        .navigationTitle(Text("Backup Videos"))
        .toolbar {
            ToolbarItemGroup {
                Picker("Sort by", selection: $browser.order) {
                    ForEach(BackupVideoBrowser.Order.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .help("Sort by")
                Toggle("Live Photo videos", isOn: $browser.showLivePhotoVideos)
                    .toggleStyle(.checkbox)
                    .help("Also list the short videos that belong to Live Photos")
                Button { browser.rescan() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    .help("Look for videos again")
                    .disabled(browser.stage == .scanning)
            }
        }
        .task(id: model.destinationURL) {
            if let url = model.destinationURL { browser.scan(url) }
        }
        .sheet(item: $previewing) { target in
            let entries = browser.shown.map {
                PreviewEntry(id: $0.id, filename: $0.filename, size: $0.size,
                             details: browser.details(of: $0), isVideo: true, fileURL: $0.url)
            }
            MediaPreviewSheet(entries: entries,
                              index: entries.firstIndex { $0.id == target.id } ?? 0,
                              marked: $browser.marked,
                              markedText: "Will be moved to the Trash")
                .environment(model)
        }
        .confirmationDialog("Move these videos to the Trash?", isPresented: $confirmingTrash) {
            Button("Move to Trash", role: .destructive) { browser.moveToTrash(trashing) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("\(trashing.count.formatted()) videos (\(bytes(trashing.reduce(0) { $0 + $1.size }))) will be moved to the Trash. You can put them back until you empty the Trash. A video that is still on a phone is copied again by that phone's next backup; videos already imported into Photos stay there.")
        }
    }

    // MARK: Folders

    private var sidebar: some View {
        List(selection: $browser.folder) {
            if let tree = browser.tree {
                FolderRow(name: Text("All backups"), bytes: tree.bytes, count: tree.count, systemImage: "externaldrive")
                    .tag(Optional(""))
                OutlineGroup(tree.children ?? [], children: \.children) { node in
                    FolderRow(name: Text(verbatim: node.name), bytes: node.bytes, count: node.count, systemImage: "folder")
                        .tag(Optional(node.path))
                }
            }
        }
        .listStyle(.sidebar)
    }

    // MARK: Videos

    @ViewBuilder private var detail: some View {
        if model.destinationURL == nil {
            ContentUnavailableView("No backup location", systemImage: "externaldrive",
                                   description: Text("Choose a backup location in the main window first."))
        } else {
            switch browser.stage {
            case .idle, .scanning:
                ProgressView("Looking for videos…").frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let message):
                ContentUnavailableView("Cannot read the backup location", systemImage: "exclamationmark.triangle",
                                       description: Text(verbatim: message))
            case .ready:
                VStack(spacing: 0) {
                    AIRows(id: "backup-videos", rows: browser.page, selection: .multi($browser.selection)) { video in
                        BackupVideoRow(video: video, state: browser.state(of: video), browser: browser) { play([video]) }
                    }
                    .search(text: $browser.search, prompt: String(localized: "Search videos"))
                    .counts(shown: browser.shown.count, total: browser.listed.count)
                    .loadMore(hasMore: browser.hasMore) { browser.showMore() }
                    .typeSelect { $0.filename }
                    .rowMenu { videos in
                        Button("Play") { play(videos) }
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(videos.map(\.url)) }
                        Divider()
                        Button("Mark") { browser.mark(videos, true) }
                            .disabled(videos.allSatisfy { browser.marked.contains($0.id) })
                        Button("Unmark") { browser.mark(videos, false) }
                            .disabled(!videos.contains { browser.marked.contains($0.id) })
                        Divider()
                        Button("Move to Trash…", role: .destructive) { askToTrash(videos) }.disabled(model.isWorking)
                    }
                    .onOpen(play)
                    .onSpace(play)
                    .onDelete(askToTrash)
                    .empty(String(localized: "No videos here"), systemImage: "video.slash")
                    Divider()
                    footer.padding(12)
                }
            }
        }
    }

    private func play(_ videos: [BackupVideo]) {
        if let first = videos.first { previewing = PreviewTarget(id: first.id) }
    }

    private func askToTrash(_ videos: [BackupVideo]) {
        guard !videos.isEmpty, !model.isWorking else { return }
        trashing = videos
        confirmingTrash = true
    }

    private var footer: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(browser.listed.count.formatted()) videos, \(bytes(browser.listedBytes))")
                if let result = browser.trashResult {
                    HStack(spacing: 6) {
                        Text("Moved \(result.count.formatted()) videos (\(bytes(result.bytes))) to the Trash.")
                        if !result.errors.isEmpty {
                            Button("\(result.errors.count.formatted()) could not be moved") { showingTrashErrors = true }
                                .buttonStyle(.link)
                                .popover(isPresented: $showingTrashErrors) {
                                    ScrollView {
                                        Text(verbatim: result.errors.joined(separator: "\n"))
                                            .font(.caption).textSelection(.enabled).padding()
                                    }
                                    .frame(width: 460, height: 220)
                                }
                        }
                    }
                    .foregroundStyle(.secondary)
                }
            }
            .font(.callout)
            Spacer()
            if !browser.marked.isEmpty {
                Text("Marked: \(browser.marked.count.formatted()) videos, \(bytes(browser.markedBytes))")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Button("Clear") { browser.marked = [] }
            }
            Button("Move to Trash…", role: .destructive) { askToTrash(browser.markedVideos) }
                .disabled(browser.marked.isEmpty || model.isWorking)
                .help(model.isWorking ? "Wait until the backup or import has finished" : "Move the marked videos to the Trash")
        }
        .controlSize(.large)
    }

    private func bytes(_ count: Int64) -> String { ByteCountFormatter.string(fromByteCount: count, countStyle: .file) }
}

private struct BackupVideoRow: View {
    let video: BackupVideo
    let state: MediaRowState
    let browser: BackupVideoBrowser
    let play: () -> Void

    var body: some View {
        VideoRow(filename: video.filename, isLivePhotoVideo: video.isLivePhotoVideo, details: browser.details(of: video),
                 size: video.size, thumbnail: state.thumbnail,
                 marked: Binding(get: { state.marked }, set: { browser.mark([video], $0) }), preview: play)
            .onAppear { browser.loadDetails(video) }
    }
}

private struct FolderRow: View {
    let name: Text
    let bytes: Int64
    let count: Int
    let systemImage: String

    var body: some View {
        HStack {
            Label { name.lineLimit(1).truncationMode(.middle) } icon: { Image(systemName: systemImage) }
            Spacer(minLength: 8)
            Text(verbatim: ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .help(Text("\(count.formatted()) videos"))
    }
}

/// One video in a list: check box, thumbnail that plays it, name, details and size.
struct VideoRow: View {
    let filename: String
    var isLivePhotoVideo = false
    var isVideo = true
    let details: String
    let size: Int64
    let thumbnail: NSImage?
    @Binding var marked: Bool
    let preview: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Toggle("", isOn: $marked)
                .labelsHidden()
                .toggleStyle(.checkbox)

            Button(action: preview) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6).fill(.quaternary)
                    if let thumbnail {
                        Image(nsImage: thumbnail).resizable().scaledToFill()
                    } else {
                        Image(systemName: isVideo ? "video" : "photo").font(.title2).foregroundStyle(.secondary)
                    }
                    if isVideo {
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
            .help(isVideo ? "Play this video" : "Show this photo")

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(verbatim: filename).font(.body.weight(.medium))
                    if isLivePhotoVideo {
                        Text("Live Photo").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text(verbatim: details)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Text(verbatim: ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                .font(.body.monospacedDigit())
        }
    }
}

/// Opens the backup videos window (menu item and main-window button).
struct OpenBackupVideosButton: View {
    @Environment(BackupModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    var title: LocalizedStringKey = "Backup Videos"

    var body: some View {
        Button(title) { openWindow(id: BackupVideosView.windowID) }
            .disabled(model.destinationURL == nil)
            .help("List the videos in the backup location by size, preview them and move unwanted ones to the Trash")
    }
}

extension BackupVideosView {
    static let windowID = "backup-videos"
}
