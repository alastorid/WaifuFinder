import AVFoundation
import SwiftUI

/// Markers are inclusive indices into the member video's presentation timeline.
struct PreviewLoopRange {
    let timeline: SourceFrameTimeline
    let anchor: Int
    var a: Int
    var b: Int
    var current: Int

    init(timeline: SourceFrameTimeline, seconds: Double) {
        self.timeline = timeline
        anchor = timeline.index(at: seconds)
        a = anchor
        current = anchor
        b = timeline.timestamps.count - 1
    }

    mutating func reset() {
        current = anchor
        a = anchor
        b = timeline.timestamps.count - 1
    }

    mutating func mark(start: Bool) {
        if start {
            a = current
            if b < a { b = timeline.timestamps.count - 1 }
        } else {
            b = current
            if a > b { a = 0 }
        }
    }

    mutating func move(_ direction: Int, bySeconds: Bool) {
        current = bySeconds
            ? timeline.index(at: timeline.timestamps[current] + Double(direction * 3))
            : min(timeline.timestamps.count - 1, max(0, current + direction))
    }

    func displayedIndex(at seconds: Double) -> Int {
        let nearest = timeline.index(at: seconds)
        return timeline.timestamps[nearest] > seconds + 0.000001 ? max(0, nearest - 1) : nearest
    }

    func time(_ index: Int) -> CMTime {
        // Round up so a fractional timestamp never lands on the preceding frame.
        CMTime(value: Int64(ceil(timeline.timestamps[index] * 1_000_000_000)), timescale: 1_000_000_000)
    }

    var exclusiveEnd: CMTime {
        b + 1 < timeline.timestamps.count ? time(b + 1) : .invalid
    }
}

@MainActor
final class PreviewLoop: ObservableObject {
    @Published private(set) var active = false
    @Published private(set) var playing = false
    @Published private(set) var range: PreviewLoopRange?
    private(set) var player: AVPlayer?
    private var source: URL?
    private var selectedSeconds = 0.0
    private var loading: Task<Void, Never>?
    private var tick: Any?
    private var ended: NSObjectProtocol?
    private var failure: NSKeyValueObservation?
    private var seekID: UUID?

    func select(_ frame: AnalyzedFrame?, in video: URL?) {
        guard let frame, let video else { stop(); return }
        let (url, seconds) = VideoCollection.get(video)?.resolve(frame: frame.id, seconds: frame.timeSeconds)
            ?? PhotosMedia.shared.resolve(video, seconds: frame.timeSeconds)
        guard !PhotosMedia.shared.isStill(url) else { stop(); return }
        selectedSeconds = seconds
        if source == url {
            playing = true
            // A new thumbnail can arrive while the same video's timestamps load.
            if let range {
                self.range = PreviewLoopRange(timeline: range.timeline, seconds: seconds)
                seek()
            }
            return
        }
        stop()
        active = true
        playing = true
        source = url
        loading = Task { [weak self] in
            do {
                let asset = try await PhotosMedia.asset(url)
                let timeline = try await SourceFrameTimeline.load(asset: asset.value)
                guard !Task.isCancelled, let self else { return }
                self.install(asset.value)
                self.range = PreviewLoopRange(timeline: timeline, seconds: self.selectedSeconds)
                self.seek()
            } catch {
                if !Task.isCancelled { self?.stop() }
            }
        }
    }

    private func install(_ asset: AVAsset) {
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        self.player = player
        failure = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            Task { @MainActor in
                if self?.player?.currentItem === item { self?.stop() }
            }
        }
        tick = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 60), queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncFrame() }
        }
        ended = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item, queue: .main) { [weak self, weak player] _ in
            MainActor.assumeIsolated {
                guard let self, self.player === player, self.playing, self.seekID == nil,
                      let range = self.range else { return }
                self.range?.current = range.a
                self.seek()
            }
        }
    }

    private func syncFrame() {
        guard seekID == nil, playing, let range, let seconds = player?.currentTime().seconds,
              seconds.isFinite else { return }
        let index = min(range.b, range.displayedIndex(at: seconds))
        if index != range.current { self.range?.current = index }
    }

    func toggle() {
        if playing {
            player?.pause()
            syncFrame()
            playing = false
        } else {
            playing = true
            if let range, !(range.a...range.b).contains(range.current) { self.range?.current = range.a }
        }
        seek()
    }

    func handle(_ key: String, repeated: Bool) -> Bool {
        guard active, ["[", "]", ",", ".", "<", ">", "r"].contains(key) else { return false }
        syncFrame()
        switch key {
        case "[", "]":
            guard !repeated else { return true }
            range?.mark(start: key == "[")
        case "r":
            guard !repeated else { return true }
            range?.reset()
        default:
            let jump = key == "<" || key == ">"
            range?.move(key == "," || key == "<" ? -1 : 1, bySeconds: jump)
            if !jump { playing = false }
            if let range, !(range.a...range.b).contains(range.current) { playing = false }
        }
        seek()
        return true
    }

    private func seek() {
        guard let player, let range else { return }
        let id = UUID()
        seekID = id
        player.pause()
        // Paused inspection can go outside the loop to refine either marker.
        player.currentItem?.forwardPlaybackEndTime = playing ? range.exclusiveEnd : .invalid
        player.seek(to: range.time(range.current), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor in
                guard let self, self.seekID == id else { return }
                self.seekID = nil
                if finished && self.playing { self.player?.play() }
            }
        }
    }

    func stop() {
        loading?.cancel()
        loading = nil
        seekID = nil
        failure = nil
        if let tick { player?.removeTimeObserver(tick) }
        if let ended { NotificationCenter.default.removeObserver(ended) }
        tick = nil
        ended = nil
        player?.pause()
        player = nil
        source = nil
        range = nil
        playing = false
        active = false
    }
}

struct PreviewLoopOverlay: View {
    @ObservedObject var loop: PreviewLoop

    var body: some View {
        if loop.active {
            ZStack(alignment: .bottomTrailing) {
                if let player = loop.player, let range = loop.range {
                    Color.black
                    LoopVideoSurface(player: player)
                    Text("\(loop.playing ? "" : "Ⅱ  ")#\(range.current)   A \(range.a)   B \(range.b)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.68))
                        .padding(5).background(.black.opacity(0.4), in: RoundedRectangle(cornerRadius: 4))
                        .padding(10)
                } else {
                    ProgressView().padding()
                }
            }
        }
    }
}

private struct LoopVideoSurface: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.layer = AVPlayerLayer(player: player)
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        if let layer = view.layer as? AVPlayerLayer, layer.player !== player {
            layer.player = player
        }
    }
}
