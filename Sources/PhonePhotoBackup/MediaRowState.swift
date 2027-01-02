import AppKit
import Observation

/// What changes in one row while the list stays the same. Each row watches only its own, so a check
/// box or a thumbnail redraws one row and not the whole list.
@MainActor @Observable
final class MediaRowState {
    fileprivate(set) var marked: Bool
    fileprivate(set) var thumbnail: NSImage?
    fileprivate(set) var duration: Double?

    init(marked: Bool) { self.marked = marked }
}

/// The row states of one list, made when a row is first shown. Only the most recent thumbnails are kept.
@MainActor
final class MediaRowStates {
    private static let keptThumbnails = 400
    private var states: [String: MediaRowState] = [:]
    private var requested: Set<String> = []
    private var loaded: [String] = []

    func state(_ id: String, marked: Bool) -> MediaRowState {
        if let state = states[id] { return state }
        let state = MediaRowState(marked: marked)
        states[id] = state
        return state
    }

    func markedChanged(to new: Set<String>) {
        for (id, state) in states where state.marked != new.contains(id) { state.marked.toggle() }
    }

    /// True when the thumbnail still has to be loaded.
    func request(_ id: String) -> Bool { requested.insert(id).inserted }

    func setThumbnail(_ image: NSImage?, of id: String) {
        guard let image, let state = states[id] else { return }
        state.thumbnail = image
        loaded.append(id)
        if loaded.count > Self.keptThumbnails {
            let oldest = loaded.removeFirst()
            states[oldest]?.thumbnail = nil
            requested.remove(oldest)
        }
    }

    func setDuration(_ seconds: Double, of id: String) { states[id]?.duration = seconds }
}
