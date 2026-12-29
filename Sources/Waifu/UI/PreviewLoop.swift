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
    @Published private(set) var showsHelp = false
    @Published private(set) var range: PreviewLoopRange?
    // Keep the exponent integral so opposite steps always cancel exactly.
    @Published private var speedStep = 0
    var speed: Float { Float(pow(1.0618, Double(speedStep))) }
    @Published private(set) var positioned = false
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
        unloadPlayer()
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
        guard active else { return false }
        if key == "?" {
            if !repeated { showsHelp.toggle() }
            return true
        }
        if key == "-" || key == "=" || key == "0" {
            // Bound held-key repeats to roughly 1/16× through 16×.
            speedStep = key == "0" ? 0 : min(46, max(-46, speedStep + (key == "=" ? 1 : -1)))
            if playing && seekID == nil { player?.rate = speed }
            return true
        }
        guard ["[", "]", ",", ".", "<", ">", "r"].contains(key) else { return false }
        syncFrame()
        switch key {
        case "[", "]":
            guard !repeated else { return true }
            range?.mark(start: key == "[")
        case "r":
            guard !repeated else { return true }
            speedStep = 0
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
                guard finished else { return }
                if !self.positioned { self.positioned = true }
                if self.playing { self.player?.rate = self.speed }
            }
        }
    }

    func stop() {
        unloadPlayer()
        showsHelp = false
        speedStep = 0
        playing = false
        active = false
    }

    private func unloadPlayer() {
        loading?.cancel()
        loading = nil
        seekID = nil
        failure = nil
        if let tick { player?.removeTimeObserver(tick) }
        if let ended { NotificationCenter.default.removeObserver(ended) }
        tick = nil
        ended = nil
        player?.pause()
        positioned = false
        player = nil
        source = nil
        range = nil
    }
}

struct PreviewLoopOverlay: View {
    @ObservedObject var loop: PreviewLoop

    var body: some View {
        if loop.active {
            ZStack(alignment: .bottomTrailing) {
                Color.clear
                if let player = loop.player, let range = loop.range {
                    if loop.positioned {
                        LoopVideoSurface(player: player).id(ObjectIdentifier(player))
                    }
                    Text("\(loop.playing ? "" : "Ⅱ  ")#\(range.current)   A \(range.a)   B \(range.b)   \(loop.speed, specifier: "%.4f")×")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.68))
                        .padding(5).background(.black.opacity(0.4), in: RoundedRectangle(cornerRadius: 4))
                        .padding(10)
                }
            }
            .overlay(alignment: .topLeading) {
                if loop.showsHelp {
                    PreviewLoopHelp().padding(12).allowsHitTesting(false)
                }
            }
        }
    }
}

private struct PreviewLoopHelp: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("A–B PLAYBACK").fontWeight(.semibold)
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 4) {
                shortcut("Space", "Pause / resume")
                shortcut("[  ]", "Set start / end")
                shortcut(",  .", "Step back / forward 1 frame")
                shortcut("<  >", "Jump back / forward 3 s")
                shortcut("←  →", "Play previous / next thumbnail")
                shortcut("-  =", "Speed ÷ / × 1.0618")
                shortcut("0", "Reset speed to 1×")
                shortcut("R", "Reset loop and speed")
                shortcut("Esc", "Return to still preview")
                shortcut("?", "Show / hide this help")
            }
        }
        .font(.system(size: 12, weight: .medium, design: .monospaced))
        .foregroundStyle(.white)
        .shadow(color: .black, radius: 1, x: 1, y: 1)
        .padding(10)
        .background(.black.opacity(0.75))
    }

    private func shortcut(_ keys: String, _ action: String) -> some View {
        GridRow {
            Text(keys).foregroundStyle(Color(red: 0.60, green: 0.95, blue: 1))
            Text(action)
        }
    }
}

private struct LoopVideoSurface: NSViewRepresentable {
    let player: AVPlayer

    // Keep the original preview underneath until the first positioned frame
    // is drawable. Reveal the picture and its letterbox background together.
    final class Surface: NSView {
        var readiness: NSKeyValueObservation?
    }

    func makeNSView(context: Context) -> Surface {
        let view = Surface()
        let layer = AVPlayerLayer(player: player)
        layer.opacity = 0
        layer.backgroundColor = NSColor.black.cgColor
        view.layer = layer
        view.wantsLayer = true
        view.readiness = layer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak view] _, _ in
            Task { @MainActor in
                guard let layer = view?.layer as? AVPlayerLayer, layer.isReadyForDisplay else { return }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                layer.opacity = 1
                CATransaction.commit()
                view?.readiness = nil
            }
        }
        return view
    }

    func updateNSView(_ view: Surface, context: Context) {}
}
