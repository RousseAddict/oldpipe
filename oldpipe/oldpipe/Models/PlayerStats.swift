import UIKit
import AVFoundation

// MARK: - Player stats ("stats for nerds", issue #40)
// Settings > Diagnostics > Player Stats lays five lines over the video, refreshed once a second by
// VideoPlayer's ticker:
//
//   136 720p avc1.4d401f 30fps + 140 mp4a.40.2 · HD transmux
//   1280×720 -> 320×180 · dropped 12 / ~3600
//   buffer 18 s · stalls 2 · reconnects 0
//   net 412 KB/s · 23 MB fetched
//   speed 1.5x (measured 1.00x) · mem 48 MB
//
// - Format and route: the googlevideo URL behind the player's URL (StreamProxy.source) and
//   that itag's entry in the remembered player answer (YoutubeAPI.recentStream).
// - Picture: the decoded size (AVPlayerItem.presentationSize) against the size on screen, and
//   the frames AVPlayer dropped (its access log). AVPlayer decodes outside the app, so there is
//   no decoder CPU to show, and the live frame rate is iOS 7+: the total is the time watched
//   times the stream's fps.
// - Buffer: seconds loaded past the playhead. Stalls: the clock standing still for 2 s or more
//   while it should be moving, seeks and reconnects aside. Reconnects: the watchdog's.
// - Net: what the stream proxy pulled off the network over the last 5 s (StreamMeter); for a
//   direct URL (iOS 7+ at 360p), AVPlayer's own byte count. It drops while the buffer is full:
//   the player stops reading, so the proxy stops fetching.
// - Speed: as chosen, and as measured off the clock. Mem: the app's resident memory.
//
// With Debug Logging on, each video also leaves one summary line in the log when it ends, is
// closed or is replaced (a quality switch included), so a "it stutters" report comes with
// numbers. With both switches off, tick() returns on its first line.
final class PlayerStats {

    private static var isActive: Bool {
        return AppSettings.playerStats || AppSettings.debugLoggingEnabled
    }

    // Monotonic, because every rate here is a difference of two readings and the wall clock can
    // be set back. On the emulator the network rate once read "-" with all its samples in place,
    // which only a clock going backwards explains.
    private static var clock: Double { return ProcessInfo.processInfo.systemUptime }

    private enum NetSource { case proxy, direct, none }

    // The session: one video at one quality, from its load to its end. The reload a reconnect
    // drives carries it on.
    private var videoId = ""
    private var format = ""
    private var fps = 0
    private var isFile = false          // a downloaded progressive file: fps from its track
    private var fpsProbed = false
    private var netSource = NetSource.proxy
    private var loadedAt: Double = 0
    private var firstFrameAt: Double = 0
    private var watched: Double = 0     // media seconds played
    private var stalls = 0
    private var reconnects = 0
    private var stuckTicks = 0
    private var seeking = false
    private var droppedKnown = false
    // Dropped frames and AVPlayer's byte count are per item: what earlier items of the session
    // counted (a reconnect replaces the item), and the current item's count when the session
    // began on it (a replay keeps the item).
    private var carriedDropped = 0, itemDroppedBase = 0, itemDropped = 0
    private var carriedBytes: Int64 = 0, itemBytesBase: Int64 = 0, itemBytes: Int64 = 0
    private var meterBase: Int64 = 0
    private var peakMem: UInt64 = 0
    private var summarized = true

    // Tick to tick.
    private var prevPos: Double = -1
    private var prevWall: Double = 0
    private var speeds: [Double] = []
    private var netSamples: [(t: Double, bytes: Int64)] = []
    private var startTimer: Timer?
    private var startPrevPos: Double = -1

    private static let hasPresentationSize =
        AVPlayerItem.instancesRespond(to: #selector(getter: AVPlayerItem.presentationSize))

    // MARK: Session

    // Every load, whatever the switches say: it costs a lookup, and the overlay can be turned
    // on in the middle of a video.
    func begin(video: Video, url: URL, isLocal: Bool, continuing: Bool) {
        if continuing && video.id == videoId {
            carriedDropped += max(itemDropped - itemDroppedBase, 0)
            carriedBytes += max(itemBytes - itemBytesBase, 0)
            itemDropped = 0; itemDroppedBase = 0; itemBytes = 0; itemBytesBase = 0
            prevPos = -1; stuckTicks = 0; speeds = []
            describe(video: video, url: url, isLocal: isLocal)
            return
        }
        finish(video.id == videoId ? "reloaded" : "next video")
        videoId = video.id
        describe(video: video, url: url, isLocal: isLocal)
        fpsProbed = false
        droppedKnown = false
        itemDropped = 0; itemBytes = 0
        reset()
    }

    // The same item from the top (VideoPlayer.replay).
    func restart() {
        guard !videoId.isEmpty else { return }
        finish("replay")
        reset()
    }

    func noteSeek() { seeking = true; stuckTicks = 0; speeds = [] }
    func noteReconnect() { reconnects += 1 }

    // Writes the summary line, once per session. The overlay stays up (a finished video keeps
    // its last numbers on screen).
    func finish(_ reason: String) {
        stopStartWatch()
        guard !summarized, !videoId.isEmpty else { return }
        summarized = true
        guard AppSettings.debugLoggingEnabled else { return }
        let now = PlayerStats.clock
        var p = ["id=\(videoId)", format]
        p.append(firstFrameAt > 0 ? String(format: "start %.1fs", firstFrameAt - loadedAt) : "start -")
        p.append("watched \(clockText(watched))")
        p.append(droppedText())
        p.append("stalls \(stalls)")
        p.append("reconnects \(reconnects)")
        if let b = netTotal() {
            p.append("net \(PlayerStats.mbText(b)) avg \(PlayerStats.rateText(Double(b) / max(now - loadedAt, 1)))")
        }
        p.append("peak mem \(peakMem / 1_048_576) MB")
        p.append("end: \(reason)")
        DebugLog.log("Stats", p.joined(separator: " · "))
    }

    // The box over the video, on the player's own layer (StatsOverlay below).
    private static let overlay = StatsOverlay()
    private static func showOverlay(_ text: String?) {
        overlay.show(text, on: VideoPlayer.shared.layer)
    }

    // The player is closed or gave up: summary, and the overlay comes down.
    func close(_ reason: String) {
        finish(reason)
        videoId = ""
        PlayerStats.showOverlay(nil)
    }

    func settingChanged() {
        if AppSettings.playerStats { tick() } else { PlayerStats.showOverlay(nil) }
    }

    private func reset() {
        loadedAt = PlayerStats.clock
        firstFrameAt = 0
        watched = 0
        stalls = 0
        reconnects = 0
        stuckTicks = 0
        seeking = false
        carriedDropped = 0; itemDroppedBase = itemDropped
        carriedBytes = 0; itemBytesBase = itemBytes
        meterBase = StreamMeter.total
        peakMem = 0
        prevPos = -1
        speeds = []
        netSamples = []
        summarized = false
        startWatch()
    }

    // MARK: Once a second

    func tick() {
        guard PlayerStats.isActive, !videoId.isEmpty else { return }
        let vp = VideoPlayer.shared
        guard let item = vp.item else { return }
        let now = PlayerStats.clock
        // Nothing but the status is asked of an item that is still loading. On iOS 5 an item
        // asked for its clock, access log and picture size while loading timed out 4 times in 5
        // on the emulator, and played at once with the switches off; the player's own code
        // leaves the item alone until it is ready too. Until then the overlay shows the format,
        // network and memory.
        let ready = item.status == .readyToPlay
        let pos = ready ? vp.currentSeconds : 0
        let dur = ready ? vp.durationSeconds : 0

        if ready, let events = item.accessLog()?.events {
            var dropped = 0, bytes: Int64 = 0
            for e in events {
                // Negative = unknown.
                if e.numberOfDroppedVideoFrames >= 0 { droppedKnown = true; dropped += e.numberOfDroppedVideoFrames }
                if e.numberOfBytesTransferred > 0 { bytes += e.numberOfBytesTransferred }
            }
            itemDropped = dropped
            itemBytes = bytes
        }

        if ready, prevPos >= 0, now - prevWall > 0.2 {
            let dt = now - prevWall, dp = pos - prevPos
            let wanted = vp.wantsPlayback && ready && !vp.recovering
            // A jump further than the speed allows is a seek, not playback.
            if wanted, dp >= 0, dp < dt * Double(max(vp.effectiveRate, 1)) * 2 + 0.5 {
                if dp > 0.02 { watched += dp; seeking = false }
                speeds.append(dp / dt)
                if speeds.count > 3 { speeds.removeFirst() }
            } else if !wanted {
                speeds = []
            }
            // AVPlayer drops its rate to 0 on a stall, so "should be moving" is the user's intent.
            let shouldMove = wanted && !seeking && watched > 0.5 && !(dur > 0 && pos >= dur - 2)
            if shouldMove && abs(dp) < 0.02 {
                stuckTicks += 1
                if stuckTicks == 2 { stalls += 1 }
            } else {
                stuckTicks = 0
            }
        }
        prevPos = ready ? pos : -1
        prevWall = now

        if let b = netTotal() {
            netSamples.append((now, b))
            if netSamples.count > 6 { netSamples.removeFirst() }
        }

        let mem = oldpipe_resident_bytes()
        if mem > peakMem { peakMem = mem }

        if fps == 0, isFile, ready, !fpsProbed {
            fpsProbed = true
            if let t = item.asset.tracks(withMediaType: AVMediaType.video).first, t.nominalFrameRate > 0 {
                fps = Int(t.nominalFrameRate.rounded())
            }
        }

        guard AppSettings.playerStats else { return }
        PlayerStats.showOverlay(overlayText(item: item, pos: pos, ready: ready, mem: mem))
    }

    private func overlayText(item: AVPlayerItem, pos: Double, ready: Bool, mem: UInt64) -> String {
        let vp = VideoPlayer.shared

        var picture = "-"
        if ready, PlayerStats.hasPresentationSize {
            let s = item.presentationSize
            if s.width > 0, s.height > 0 { picture = "\(Int(s.width))×\(Int(s.height))" }
        }
        // "->", not an arrow glyph: Helvetica has none, and the fallback font made the line taller.
        let view = vp.layer.bounds.size
        picture += " -> \(Int(view.width))×\(Int(view.height)) · " + droppedText()

        // No isPlaybackBufferEmpty: iOS 5 said "empty" with 109 s loaded ahead.
        let buffer = "buffer " + (ready ? String(format: "%.0f s", PlayerStats.bufferAhead(item, pos)) : "-")
            + " · stalls \(stalls) · reconnects \(reconnects)"

        let net: String
        if let b = netTotal() {
            net = "net \(netRate().map { PlayerStats.rateText($0) } ?? "-") · \(PlayerStats.mbText(b)) fetched"
        } else {
            net = "net - (local file)"
        }

        var speed: String
        if vp.isLiveStream {
            speed = "speed 1x (live)"
        } else {
            speed = "speed " + String(format: "%gx", Double(vp.effectiveRate))
            if vp.recovering {
                speed += " · reconnecting"
            } else if !ready {
                speed += " · starting"
            } else if !vp.wantsPlayback {
                speed += " · paused"
            } else if !speeds.isEmpty {
                speed += String(format: " (measured %.2fx)", speeds.reduce(0, +) / Double(speeds.count))
            }
        }
        speed += " · mem \(mem / 1_048_576) MB"

        return [format, picture, buffer, net, speed].joined(separator: "\n")
    }

    // MARK: Helpers

    private func droppedText() -> String {
        guard droppedKnown else { return "dropped n/a" }
        var t = "dropped \(carriedDropped + max(itemDropped - itemDroppedBase, 0))"
        if fps > 0, watched >= 1 { t += " / ~\(Int(watched * Double(fps)))" }
        return t
    }

    // Bytes fetched for this session so far; nil when it plays off the device.
    private func netTotal() -> Int64? {
        switch netSource {
        case .proxy:  return max(StreamMeter.total - meterBase, 0)
        case .direct: return carriedBytes + max(itemBytes - itemBytesBase, 0)
        case .none:   return nil
        }
    }

    // Bytes per second over the samples kept (the last 5 s).
    private func netRate() -> Double? {
        guard let a = netSamples.first, let b = netSamples.last, b.t - a.t > 0.5 else { return nil }
        return Double(b.bytes - a.bytes) / (b.t - a.t)
    }

    // What the player's URL stands for: line 1, the frame rate, and where the bytes come from.
    private func describe(video: Video, url: URL, isLocal: Bool) {
        fps = 0
        isFile = url.isFileURL
        netSource = .proxy
        var route: String
        var vURL = "", aURL = "", live = ""
        if url.isFileURL {
            route = "downloaded file"; netSource = .none
        } else if let s = StreamProxy.shared.source(for: url) {
            switch s.kind {
            case .mp4:        route = "via proxy"; vURL = s.videoURL
            case .hls:        route = "HD transmux"; vURL = s.videoURL; aURL = s.audioURL
            case .hdMP4:      route = "HD as one MP4"; vURL = s.videoURL; aURL = s.audioURL
            case .offlineHLS: route = "downloaded HD"; netSource = .none
            case .live:
                route = "live HLS"
                live = "live \(s.liveHeight)p\(s.liveFps)"
                fps = s.liveFps
            }
        } else if isLocal {
            route = "downloaded"; netSource = .none
        } else {
            route = "direct"; vURL = url.absoluteString; netSource = .direct
        }
        var parts: [String] = []
        if !live.isEmpty { parts.append(live) }
        if let v = streamText(vURL, videoId: video.id, isVideo: true) { parts.append(v) }
        if let a = streamText(aURL, videoId: video.id, isVideo: false) { parts.append("+ " + a) }
        format = parts.isEmpty ? route : parts.joined(separator: " ") + " · " + route
    }

    // "136 720p avc1.4d401f 30fps" for a googlevideo URL: the itag from the URL, the rest from
    // the remembered player answer, or just the itag once that has been dropped.
    private func streamText(_ url: String, videoId: String, isVideo: Bool) -> String? {
        guard !url.isEmpty, let itag = PlayerStats.itag(in: url) else { return nil }
        guard let s = YoutubeAPI.recentStream(videoId: videoId, itag: itag) else { return "itag \(itag)" }
        var t = "\(itag)"
        if isVideo, !s.quality.isEmpty { t += " " + s.quality }
        if let c = PlayerStats.codecs(in: s.mimeType) { t += " " + c }
        if isVideo, s.fps > 0 {
            fps = s.fps
            if !s.quality.hasSuffix("p\(s.fps)") { t += " \(s.fps)fps" }
        }
        return t
    }

    private static func itag(in url: String) -> Int? {
        guard let q = url.range(of: "?") else { return nil }
        for pair in url[q.upperBound...].split(separator: "&") where pair.hasPrefix("itag=") {
            return Int(pair.dropFirst(5))
        }
        return nil
    }

    // `video/mp4; codecs="avc1.4d401f"` -> "avc1.4d401f"; a muxed format's two -> "a+b".
    private static func codecs(in mime: String) -> String? {
        guard let r = mime.range(of: "codecs=\"") else { return nil }
        let c = mime[r.upperBound...].prefix { $0 != "\"" }
        return c.isEmpty ? nil : c.replacingOccurrences(of: ", ", with: "+")
    }

    private static func bufferAhead(_ item: AVPlayerItem, _ pos: Double) -> Double {
        for v in item.loadedTimeRanges {
            let r = v.timeRangeValue
            let s = CMTimeGetSeconds(r.start), e = s + CMTimeGetSeconds(r.duration)
            if s.isFinite, e.isFinite, pos >= s - 0.5, pos <= e + 0.5 { return max(e - pos, 0) }
        }
        return 0
    }

    private static func rateText(_ bytesPerSecond: Double) -> String {
        if bytesPerSecond < 1_048_576 { return "\(Int(max(bytesPerSecond, 0) / 1024)) KB/s" }
        return String(format: "%.1f MB/s", bytesPerSecond / 1_048_576)
    }

    private static func mbText(_ bytes: Int64) -> String {
        let mb = Double(bytes) / 1_048_576
        return mb < 10 ? String(format: "%.1f MB", mb) : "\(Int(mb)) MB"
    }

    // MARK: Time to first frame
    // The clock's first move after the load, polled every 0.2 s: the 1 s ticker would only say
    // so to the nearest second. Runs from a load until playback starts (90 s at most), and only
    // with one of the switches on.

    private func startWatch() {
        stopStartWatch()
        guard PlayerStats.isActive else { return }
        startPrevPos = -1
        let t = Timer(timeInterval: 0.2, target: StatsTimerTarget { [weak self] in self?.watchStart() },
                      selector: #selector(StatsTimerTarget.fire), userInfo: nil, repeats: true)
        RunLoop.main.add(t, forMode: .common)
        startTimer = t
    }

    private func stopStartWatch() {
        startTimer?.invalidate()
        startTimer = nil
    }

    private func watchStart() {
        let vp = VideoPlayer.shared
        let now = PlayerStats.clock
        if now - loadedAt > 90 { stopStartWatch(); return }
        // Status only until the item is ready, as in tick().
        guard vp.isReady else { startPrevPos = -1; return }
        let pos = vp.currentSeconds
        // Under a second: the resume seek jumps the clock without anything playing.
        if vp.isPlaying, startPrevPos >= 0, pos - startPrevPos > 0.02, pos - startPrevPos < 1 {
            firstFrameAt = now
            stopStartWatch()
            return
        }
        startPrevPos = pos
    }
}

private final class StatsTimerTarget: NSObject {
    let block: () -> Void
    init(_ b: @escaping () -> Void) { block = b }
    @objc func fire() { block() }
}

// MARK: - StatsOverlay
// The stats box, a sublayer of the layer every screen hosts for video (VideoPlayer.layer).
// Screens only set that layer's frame, gravity and superlayer, so the box rides along into
// fullscreen, Shorts and the iPad card without any of them knowing: no extra view to move in
// and out of fullscreen. It hides while the picture is under 150 pt tall (the mini bar), where
// it would cover all of it.
//
// It was first a Swift subclass of AVPlayerLayer, laid out from layoutSublayers. On iOS 8.4.1
// (iPad mini) that killed the app at launch: SIGSEGV in libobjc, inside -[AVPlayerLayer init]
// called as the subclass's super.init(), while iOS 5 and 7 ran it fine. So the layer is a plain
// AVPlayerLayer again and the box is only its sublayer. Without that override the box is placed
// on each refresh (once a second): after the picture changes size it can sit a second as it was.
final class StatsOverlay {
    private let box = CALayer()
    private let text = CATextLayer()
    private var size = CGSize.zero
    private var on = false

    init() {
        // No implicit animations: each second's numbers replace the last, not cross-fade.
        let still: [String: CAAction] = ["bounds": NSNull(), "position": NSNull(), "hidden": NSNull(),
                                         "contents": NSNull(), "string": NSNull()]
        box.actions = still
        box.backgroundColor = UIColor(white: 0, alpha: 0.6).cgColor
        box.zPosition = 10
        box.isHidden = true
        text.actions = still
        text.fontSize = 9
        text.foregroundColor = UIColor.white.cgColor
        text.contentsScale = UIScreen.main.scale
        text.truncationMode = .end
        box.addSublayer(text)
    }

    // `t` over `host`; nil takes the box down.
    func show(_ t: String?, on host: CALayer) {
        on = t != nil
        if let t = t {
            if box.superlayer !== host { host.addSublayer(box) }
            text.string = t
            let s = text.preferredFrameSize()
            size = s.width > 0
                ? CGSize(width: ceil(s.width), height: ceil(s.height))
                : CGSize(width: 1000, height: CGFloat(t.components(separatedBy: "\n").count) * 11)
        }
        let bounds = host.bounds
        let shown = on && bounds.height >= 150
        if box.isHidden == shown { box.isHidden = !shown }
        guard shown else { return }
        let pad: CGFloat = 3
        let w = min(size.width + 2 * pad, bounds.width - 8)
        box.frame = CGRect(x: 4, y: 4, width: w, height: size.height + 2 * pad)
        text.frame = CGRect(x: pad, y: pad, width: w - 2 * pad, height: size.height)
    }
}
