import UIKit
import AVFoundation
import MediaPlayer

// MARK: - VideoPlayer
// App-wide singleton that owns the AVPlayer so playback (especially audio) survives
// navigating away from VideoPlayerVC. It also drives the lock-screen Now Playing info,
// handles remote-control transport, and persists resume positions for all videos.
// MiniPlayerBar and VideoPlayerVC are thin views onto this shared state.

class VideoPlayer {

    static let shared = VideoPlayer()
    private init() {}

    // Persistent layer — each VideoPlayerVC reattaches it into its own video container
    // (and the fullscreen overlay). Removing it from a superlayer does NOT stop audio.
    // A plain AVPlayerLayer: the stats overlay rides on it as a sublayer (StatsOverlay in
    // PlayerStats.swift). A Swift subclass of it crashed the app at launch on iOS 8.4.1.
    let layer = AVPlayerLayer()
    private let stats = PlayerStats()

    private(set) var player: AVPlayer?
    private(set) var item: AVPlayerItem?
    private(set) var currentVideo: Video?
    private(set) var isLocal = false

    private var pendingResume: Double = 0
    private var didApplyResume = false
    private var lastSavedPos: Double = 0
    private var markedWatched = false   // this load's video already marked watched
    private var artwork: UIImage?
    private var ticker: Timer?
    private var endObserver: NSObjectProtocol?   // AVPlayerItemDidPlayToEndTime for the current item
    private var lastLoadWasHLS = false           // content type of the last load() — see type-switch note in load()
    private var needsFreshPlayer = false         // an item failed on the current AVPlayer — see dead-player note in load()

    // MARK: - Playback watchdog
    // A streamed video can die mid-playback: googlevideo drops the transfer, or the network
    // goes away for a moment. StreamProxy already reconnects the upstream leg a few times,
    // but once those are spent the client socket closes and AVPlayer — which has no notion
    // of reconnecting — either stalls on a frozen frame or reads the short body as
    // end-of-stream. Nothing used to be watching after the initial load, so the only way out
    // was to quit the app and reopen the video. The 1 Hz ticker below now notices and
    // re-resolves the stream from the last position played.
    //
    // `wantsPlayback` is the user's intent, so a deliberate pause is never mistaken for a
    // drop. It is the singleton's own state rather than `player.rate` because AVPlayer drops
    // the rate to 0 on a stall too — the whole thing we are trying to detect.
    private(set) var wantsPlayback = false
    private var lastTickSeconds: Double = -1
    private var stalledTicks = 0
    private var recoveryAttempts = 0
    private(set) var recovering = false
    private var recoveryTimer: Timer?
    // A refusal already had its one fresh resolve (see beginRecovery). Kept across the reload a
    // recovery drives — the clock "moving" on the first tick after it resets recoveryAttempts,
    // so that counter cannot carry this — and cleared by any other load: a retry tap, another
    // video.
    private var refusalRetried = false

    // The URL the current item was loaded from: a StreamProxy route for a stream or a
    // downloaded HD bundle, a file URL otherwise. nil when nothing is loaded.
    private var loadedURL: URL?

    // Seconds of no progress before the stream is presumed dead. Generous enough to ride out
    // ordinary rebuffering on a slow connection, short enough not to feel like a hang.
    private static let stallTicks = 8
    // A stream on air is given longer. AVPlayer refills a live stream that ran dry by itself
    // (seen on iOS 5.1.1: 4-5 s gaps that picked up again on their own), and a reconnect costs
    // ~10 s of black screen anyway. A
    // slow start is the usual cause: the page loads its related videos right as playback
    // begins, and the stream starts only ~15 s behind live, so those 15 s are all it has.
    private static let liveStallTicks = 25
    private static let maxRecoveryAttempts = 3
    // Backoff between attempts. A drop is usually a blip, so try quickly first, then give a
    // genuinely-down network time to come back before spending the last attempt.
    private static let recoveryDelays: [TimeInterval] = [2, 5, 10]

    // The itag currently playing, as picked in the player UI — by hand from the quality sheet,
    // or by the Settings default when playback started. Recovery re-resolves the stream from
    // scratch, so without this it would re-apply the Settings default and silently drop the
    // viewer back to the app's default quality after every blip. Cleared when a *different*
    // video is loaded; deliberately kept across the reload a recovery drives.
    var activeItag: Int?

    // The audio track playing (VideoStream.audioKey: "" = the original), for the same reason as
    // activeItag: a recovery must come back in the same language, and a page reopened from the
    // mini bar must show — and keep playing — the track in effect, whether it was picked in the
    // Audio menu or by Settings > Language. nil = not known (a download, a live stream).
    // Cleared when a *different* video is loaded.
    var activeAudioKey: String?

    // The caption track the viewer turned on, here for the same reason as activeItag: tapping
    // Back destroys the player VC while playback carries on in the mini bar, so a selection
    // owned by the VC quietly switched itself off on the way back in. The parsed cues ride
    // along so re-entering costs no refetch and shows a line immediately. Cleared when a
    // *different* video is loaded. "" = turned off on purpose; nil = nothing chosen yet, which
    // leaves the Settings caption language free to pick a track.
    var activeCaptionKey: String?
    var activeCaptionCues: [CaptionCue] = []

    enum RecoveryState {
        case reconnecting(attempt: Int)
        case recovered
        case failed
        // googlevideo refused the stream (HTTP 403) on freshly resolved URLs too: YouTube is
        // limiting this video for now, which no reconnect changes (see beginRecovery).
        case refused
    }
    // Set by the frontmost player VC (last-writer-wins, like onAdvance) so it can say
    // "Reconnecting…" instead of showing a dead frame. Recovery runs with or without it.
    // Carries the video it is about: by .failed, abandonLoad has already cleared currentVideo.
    var onRecovery: ((_ videoId: String, RecoveryState) -> Void)?

    // Fired by reconcileRate when a chosen speed turns out not to hold on this stream, so the
    // VC can say so. The speed is refused after the fact rather than up front because the item
    // cannot be asked reliably beforehand — see supportsRate.
    var onRateReverted: (() -> Void)?

    // Fired when the player ends a hold-to-2x by itself (see beginBoost) — refused, stalled,
    // paused from elsewhere, ended, or another video loaded — so the VC can take its "2x"
    // pill down while the finger is still on the video. Never fired by endBoost().
    var onBoostEnded: (() -> Void)?

    // MARK: - Autoplay queue (playlists)
    // Set by PlaylistDetailVC before pushing the player. When the current item plays to the
    // end, the singleton auto-advances to the next queued video (stopping at the end — no
    // loop). Because the queue lives here, autoplay continues even after VideoPlayerVC is
    // popped and only the mini bar remains. onAdvance lets the frontmost VideoPlayerVC (if
    // any) swap its content to the new video — only if it was showing `from`, the queue entry
    // just left: a page opened over the queue (a related video tapped mid-play) stays put.
    private(set) var queue: [Video] = []
    private(set) var queueIndex = 0
    var onAdvance: ((_ from: String, _ to: Video) -> Void)?
    // The next video could not be resolved, so nothing was loaded and the queue is back where
    // it was. Set by the frontmost VideoPlayerVC, like onAdvance.
    var onAdvanceFailed: (() -> Void)?
    private var advanceWait: ReadyPoll?

    // True while the player is starting a video on its own — a queue advance or a recovery
    // reload — and waiting for it to become ready (waitForReadyThenPlay). onStartSettled fires
    // when that wait ends, played or given up; it is set by the frontmost VideoPlayerVC, which
    // holds its related-videos request back meanwhile (see its loadRelatedIfIdle).
    var isStarting: Bool { return advanceWait != nil }
    var onStartSettled: (() -> Void)?

    // MARK: - End of video (replay)
    // AVPlayer stops on the last frame and stays there: it does not rewind, so a later play()
    // sets a rate on an item with nothing left to play — nothing moves, and the button that
    // reads the rate flips to "pause". play() therefore starts a finished video over (replay),
    // which covers every caller at once: the page, the mini bar, Shorts, the lock screen and
    // the headphone button.
    //
    // `hasEnded`: the current video played to its end and no playlist video followed it. Set
    // by handlePlaybackEnded (or an autoplay that could not start); cleared by load, any seek,
    // replay and stop.
    private var hasEnded = false
    // Set by the frontmost VideoPlayerVC, like onAdvance, so it can offer a replay. Carries
    // the video it is about: a page opened over someone else's playback ignores it.
    var onEnded: ((_ videoId: String) -> Void)?

    // True when play() would start the video over rather than carry on: it played to its end,
    // or it sits paused on its very last frame (scrubbed there, say).
    var isFinished: Bool {
        guard isReady, !isPlaying else { return false }
        if hasEnded { return true }
        let d = durationSeconds
        return d > 0 && currentSeconds >= d - 0.25
    }

    func setQueue(_ videos: [Video], startIndex: Int) {
        queue = videos
        queueIndex = startIndex
        queuedEnd = 0
        resolvingNext = false
    }

    func clearQueue() {
        queue = []
        queueIndex = 0
        queuedEnd = 0
        resolvingNext = false
        advanceWait?.cancel(); advanceWait = nil
    }

    // MARK: - Queued by hand ("Add to Queue")
    // Videos the user adds ride in the same queue as a playlist's, so autoplay, Up next, every
    // Next (page, fullscreen, lock screen) and autoplay on the TV treat them alike. They play
    // in the order added, right after the video playing and ahead of whatever a playlist still
    // has left: `queuedEnd` is the index just past the last one added, where the next one goes.
    // Memory only, like the rest of the queue: closing the mini bar clears it, and a playlist,
    // Shuffle or Shorts replaces it with a queue of their own.
    private var queuedEnd = 0
    // A queue advance is asking YouTube for its video: queueIndex has already moved onto it,
    // while currentVideo is still the one it left.
    private var resolvingNext = false

    // What a queued video plays after: the video a queue advance is starting, else the TV's
    // while casting, else the phone's. nil when nothing is playing.
    var queueAnchor: Video? {
        if resolvingNext, queueIndex < queue.count { return queue[queueIndex] }
        let cast = CastController.shared
        if cast.isActive { return cast.video }
        return currentVideo
    }

    // Where the videos added by hand that are still to play sit in the queue. Empty when the
    // queue has moved past them, or follows another video than `anchorId`.
    private func queuedRange(after anchorId: String) -> Range<Int> {
        guard queueIndex < queue.count, queue[queueIndex].id == anchorId else { return 0..<0 }
        let lo = queueIndex + 1, hi = min(queuedEnd, queue.count)
        return hi > lo ? lo..<hi : 0..<0
    }

    // How many videos added by hand are waiting.
    var queuedCount: Int {
        guard let a = queueAnchor else { return 0 }
        return queuedRange(after: a.id).count
    }

    func isQueued(_ videoId: String) -> Bool {
        guard let a = queueAnchor else { return false }
        return queuedRange(after: a.id).contains(where: { queue[$0].id == videoId })
    }

    // Adds `video` behind the ones already added. False when nothing plays for it to follow,
    // it is that video, or it is already waiting. A queue that follows another video (a
    // playlist left for a related one) starts over from the one playing. When that one already
    // played to its end with nothing after it, the added video starts at once — it would
    // otherwise wait for an end that has been and gone.
    @discardableResult
    func enqueue(_ video: Video) -> Bool {
        guard let anchor = queueAnchor, anchor.id != video.id, !isQueued(video.id) else { return false }
        if queueIndex >= queue.count || queue[queueIndex].id != anchor.id {
            queue = [anchor]
            queueIndex = 0
            queuedEnd = 0
        }
        let at = max(queueIndex + 1, min(queuedEnd, queue.count))
        queue.insert(video, at: at)
        queuedEnd = at + 1
        DebugLog.log("VideoPlayer", "queued id=\(video.id) after=\(anchor.id) at=\(at) waiting=\(queuedCount)")
        let cast = CastController.shared
        if cast.isActive {
            if cast.phase == .finished { cast.skipToNext(from: anchor.id) }
        } else if currentVideo?.id == anchor.id, isFinished {
            skipToNext(from: anchor.id)
        }
        return true
    }

    func removeFromQueue(_ videoId: String) {
        guard let a = queueAnchor,
              let i = queuedRange(after: a.id).first(where: { queue[$0].id == videoId }) else { return }
        queue.remove(at: i)
        queuedEnd -= 1
        DebugLog.log("VideoPlayer", "unqueued id=\(videoId) waiting=\(queuedCount)")
    }

    // A video played by hand that the queue does not hold where it stands: it plays now, and
    // the videos added by hand that were still waiting follow it, so playing something else
    // does not lose them. With none waiting the queue is left alone (a playlist's goes stale,
    // as it always has). Called for every start, by load() and CastController.cast; a queue
    // advance, a recovery and a playlist start all find their video in place.
    func carryQueue(into video: Video) {
        guard queueIndex < queue.count, queue[queueIndex].id != video.id else { return }
        let lo = queueIndex + 1, hi = min(queuedEnd, queue.count)
        guard hi > lo else { return }
        let waiting = queue[lo..<hi].filter { $0.id != video.id }
        queue = [video] + waiting
        queueIndex = 0
        queuedEnd = queue.count
        DebugLog.log("VideoPlayer", "queue carried into id=\(video.id) waiting=\(waiting.count)")
    }

    // The video queued after `videoId`, when `videoId` is the queue's current entry.
    func nextInQueue(after videoId: String) -> Video? {
        guard queueIndex >= 0, queueIndex + 1 < queue.count,
              queue[queueIndex].id == videoId else { return nil }
        return queue[queueIndex + 1]
    }

    // Moves the queue on without playing anything here — CastController plays the video on the
    // TV instead. nil when `videoId` is not the queue's current entry or nothing follows it.
    func takeNextInQueue(after videoId: String) -> Video? {
        guard let next = nextInQueue(after: videoId) else { return nil }
        queueIndex += 1
        return next
    }

    // The Next button and the lock screen's next track. `videoId` is the video the caller is
    // showing, which is not always the one in the player: a page opened from a playlist can be
    // skipped before its own video has started, or after it failed to. Whatever IS playing
    // keeps its position, as on a pause. Refused while a start the player made by itself is
    // still waiting, so a double tap skips once.
    @discardableResult
    func skipToNext(from videoId: String) -> Bool {
        guard nextInQueue(after: videoId) != nil, !isStarting else { return false }
        DebugLog.log("VideoPlayer", "skip to next from id=\(videoId)")
        // Before the sound stops, which is what lets iOS suspend us — see holdAwake.
        let hold = holdAwake("skip")
        // A recovery's detached item has no position worth keeping (see checkPlaybackAlive).
        if !recovering { saveResume() }
        cancelRecovery()
        wantsPlayback = false
        player?.pause()
        // Frees the lane for the next video's requests. Routes stay valid, so playing this
        // one again after a failed skip reconnects.
        if !isLocal { StreamProxy.shared.closeCurrentStream() }
        // A lock-screen Next can wake the app from a suspension without it ever becoming
        // active, so AppDelegate's resume check has not run: a listener iOS reclaimed while we
        // were suspended would take the next video's stream down with it.
        StreamProxy.shared.resetIfDead()
        updateNowPlayingInfo()
        advanceQueue(hold: hold)
        return true
    }

    // MARK: - Load / state

    // Load a new item. Does not seek/play until applyResumeAndPlay() is called (the VC
    // waits for readiness first — iOS 6 won't reliably auto-start before tracks load).
    func load(video: Video, url: URL, isLocal: Bool, resume: Double, artwork: UIImage?) {
        DebugLog.log("VideoPlayer", "load id=\(video.id) isLocal=\(isLocal) resume=\(resume) url=\(url.absoluteString)")
        // Must be read before currentVideo is reassigned below. A recovery reloads the SAME
        // video (quality is kept — that is the point); anything else is a new video.
        let isSameVideo = (currentVideo?.id == video.id)
        // Played by hand over a queue that follows something else: the queue comes along.
        if !isSameVideo { carryQueue(into: video) }
        // A recovery's reload carries on the stats of the stream it replaces.
        let continuesStats = recovering && isSameVideo
        // load() can hold the main thread for seconds on iOS 6 (see VideoPlayerVC.playTapped);
        // these timings say which step does it.
        let t0 = CFAbsoluteTimeGetCurrent()
        configureAudioSession()
        let tAudio = CFAbsoluteTimeGetCurrent()
        // iOS 6 AVPlayer cannot replaceCurrentItem across content types (progressive MP4
        // <-> HLS): the new HLS item probes the playlist then fails with bare -11800
        // without ever requesting a segment. Recreate the player on a type switch.
        let isHLS = url.absoluteString.hasSuffix(".m3u8")
        // A failed AVPlayer is dead for good on iOS 6: every item handed to it afterwards fails
        // within ~250ms with bare -11800 — local files included — until the app is killed. Its
        // own status does not reliably say so, so an item that failed on it counts too.
        // Recreating is cheap, and harmless when it was the item that was bad.
        let playerFailed = player?.status == .failed
        let itemFailed = item?.status == .failed
        let playerDead = playerFailed || itemFailed || needsFreshPlayer
        if player != nil && (isHLS != lastLoadWasHLS || playerDead) {
            if playerDead {
                DebugLog.log("VideoPlayer", "rebuilding AVPlayer playerFailed=\(playerFailed) itemFailed=\(itemFailed) flagged=\(needsFreshPlayer)")
            }
            player?.pause()
            player?.replaceCurrentItem(with: nil)
            player = nil
        }
        needsFreshPlayer = false
        lastLoadWasHLS = isHLS
        isLiveStream = url.path.hasPrefix("/live/")
        if player == nil {
            let p = AVPlayer()
            player = p
            layer.player = p
            layer.videoGravity = AVLayerVideoGravity.resizeAspect
        }
        let tPlayer = CFAbsoluteTimeGetCurrent()
        let newItem = AVPlayerItem(url: url)
        let tItem = CFAbsoluteTimeGetCurrent()
        item = newItem
        player?.replaceCurrentItem(with: newItem)
        let tReplace = CFAbsoluteTimeGetCurrent()
        DebugLog.log("VideoPlayer", "load timings ms audioSession=\(Int((tAudio - t0) * 1000)) player=\(Int((tPlayer - tAudio) * 1000)) item=\(Int((tItem - tPlayer) * 1000)) replace=\(Int((tReplace - tItem) * 1000))")
        // Close the proxy stream when this item plays to the end (see handlePlaybackEnded).
        if let obs = endObserver { NotificationCenter.default.removeObserver(obs) }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: newItem, queue: OperationQueue.main) { [weak self] _ in
            self?.handlePlaybackEnded()
        }
        currentVideo = video
        loadedURL = url
        self.isLocal = isLocal
        self.artwork = artwork
        pendingResume = resume
        didApplyResume = false
        lastSavedPos = resume
        markedWatched = false
        hasEnded = false
        // A recovery reloads the same video and keeps a hold going (every start reads
        // effectiveRate); a different video starts at the chosen speed.
        if isBoosting, !isSameVideo { dropBoost("new video") }
        resetTailWatch()
        // Watchdog state is per-load, except the attempt counter during a recovery — that one
        // has to survive the reload it is driving, or every attempt would look like the first.
        // Loading a *different* video supersedes a recovery outright.
        if recovering, !isSameVideo { cancelRecovery() }
        // A quality or caption track chosen in the player UI belongs to the video it was
        // chosen for.
        if !isSameVideo {
            activeItag = nil
            activeAudioKey = nil
            activeCaptionKey = nil
            activeCaptionCues = []
        }
        wantsPlayback = false
        lastTickSeconds = -1
        stalledTicks = 0
        rateZeroTicks = 0
        if !recovering {
            recoveryAttempts = 0
            refusalRetried = false
        }
        stats.begin(video: video, url: url, isLocal: isLocal, continuing: continuesStats)
        updateNowPlayingInfo()
        startTicker()
    }

    var isReady: Bool { return item?.status == .readyToPlay }
    var isFailed: Bool { return item?.status == .failed }
    // The AVPlayerItem's error, when status == .failed. AVPlayerItem failures otherwise surface
    // nowhere in the UI (silent on iOS 6) — this is what DebugLog call sites report.
    var currentItemError: Error? { return item?.error }

    // Everything AVFoundation will say about a failure, for DebugLog. localizedDescription
    // alone ("Cannot Complete Action") is the same string for every -11800, so it cannot tell
    // a dead player from a bad stream; the statuses, codes, underlying error and the item's
    // error log can.
    var failureDiagnostics: String {
        var parts = ["playerStatus=\(player.map { String($0.status.rawValue) } ?? "nil")",
                     "itemStatus=\(item.map { String($0.status.rawValue) } ?? "nil")",
                     "playerError=\(VideoPlayer.describe(player?.error))",
                     "itemError=\(VideoPlayer.describe(item?.error))"]
        if let ev = item?.errorLog()?.events.last {
            parts.append("errorLog=[\(ev.errorDomain) \(ev.errorStatusCode) \(ev.errorComment ?? "")]")
        }
        return parts.joined(separator: " ")
    }

    private static func describe(_ error: Error?) -> String {
        guard let e = error as NSError? else { return "none" }
        var s = "\(e.domain)/\(e.code)"
        if let u = e.userInfo[NSUnderlyingErrorKey] as? NSError { s += " underlying=\(u.domain)/\(u.code)" }
        if let r = e.localizedFailureReason { s += " reason=\"\(r)\"" }
        return s
    }

    // True when the current video's display size is taller than wide (e.g. a Short).
    // Uses the asset track's naturalSize + preferredTransform — iOS 4+ safe, unlike
    // AVPlayerItem.presentationSize / AVPlayerLayer.videoRect (both iOS 7+).
    var isPortraitVideo: Bool {
        guard let track = item?.asset.tracks(withMediaType: AVMediaType.video).first else { return false }
        let size = track.naturalSize.applying(track.preferredTransform)
        return abs(size.height) > abs(size.width)
    }
    func isActive(_ videoId: String) -> Bool { return currentVideo?.id == videoId && item != nil }
    var isPlaying: Bool { return (player?.rate ?? 0) > 0 }

    // Seek to the saved resume point (once) and begin playback. Call when isReady.
    func applyResumeAndPlay() {
        guard let p = player, let it = item else { return }
        if !didApplyResume {
            didApplyResume = true
            let dur = CMTimeGetSeconds(it.duration)
            if pendingResume > 5, !(dur.isFinite && dur > 0 && pendingResume >= dur - 5) {
                p.seek(to: CMTimeMakeWithSeconds(pendingResume, preferredTimescale: 600))
            }
            if let v = currentVideo { HistoryManager.record(v) }
        }
        wantsPlayback = true
        p.rate = effectiveRate
        updateNowPlayingInfo()
    }

    func play() {
        if isFinished { replay(); return }
        if reloadIfProxyMoved() { return }
        wantsPlayback = true; player?.rate = effectiveRate; updateNowPlayingInfo()
    }
    func pause() {
        // The lock screen or the headphones can pause while a finger is held on the video.
        if isBoosting { dropBoost("paused") }
        wantsPlayback = false; player?.pause(); saveResume(); updateNowPlayingInfo()
    }
    func togglePlayPause() { if isPlaying { pause() } else { play() } }

    // Start the current video over from the top, in place: the item is still loaded, so this
    // is a seek and a play, not a reload. A stream's transfer was closed at the end, but its
    // proxy route stays valid (as for any scrub back); a URL that expired while the video sat
    // finished is the watchdog's to deal with, as it would be mid-video.
    func replay() {
        guard isReady, let p = player, let v = currentVideo else { return }
        DebugLog.log("VideoPlayer", "replay id=\(v.id)")
        if reloadIfProxyMoved(from: 0) { return }
        hasEnded = false
        resetTailWatch()
        stats.restart()
        p.seek(to: CMTime.zero, toleranceBefore: CMTime.zero, toleranceAfter: CMTime.zero)
        wantsPlayback = true
        p.rate = effectiveRate
        updateNowPlayingInfo()
    }

    // MARK: - Playback speed
    // Setting a non-zero rate is what starts playback, so `play()` is really "rate = 1.0" —
    // which means every start (resume, remote control, post-recovery reload) would silently
    // reset the chosen speed. Hence the speed lives here and is re-applied at each start
    // rather than being set once on the AVPlayer.
    //
    // Pitch correction is deliberately left alone: AVPlayerItem defaults to the spectral
    // (pitch-preserving) algorithm on iOS 7+, and `audioTimePitchAlgorithm` does not exist at
    // all on iOS 6 — both the selector and its constants are iOS 7 symbols, so referencing
    // them would risk a bind failure on the oldest target for no gain.
    //
    // The speed is intentionally sticky across videos (including queue auto-advance) for the
    // rest of the session, and not persisted to disk.
    private(set) var playbackRate: Float = 1.0
    // A stream on air (StreamProxy's /live/ route). It plays at
    // normal speed whatever speed is chosen: faster runs into the live edge, where there is
    // nothing more to play, and slower falls behind until YouTube drops the part being
    // played. The chosen speed is kept for the next video.
    private(set) var isLiveStream = false
    // Consecutive ticks the player has sat at rate 0 while an off-speed rate was asked for.
    private var rateZeroTicks = 0

    // Not every item can be played off-speed, but canPlayFastForward is a much narrower claim
    // than it looks: QA1772 specifies that a readyToPlay item plays at any rate in 1.0...2.0
    // even when that flag is false — it only speaks for rates ABOVE 2.0, which the speed menu
    // never offers. Gating the fast options on it refused 2x on streams that play it perfectly
    // well: the transmuxed HD tiers report false and hold 2x anyway (confirmed on iOS 8 at
    // 1080p, where reconcileRate never fired). So the fast side is allowed up to 2.0 and the
    // flag is consulted only past it. canPlaySlowForward IS the right property for the sub-1.0
    // options, so that one still decides.
    // Before the item is ready neither flag is meaningful, so assume it is allowed.
    func supportsRate(_ rate: Float) -> Bool {
        guard let it = item, it.status == .readyToPlay else { return true }
        #if IOS5_TARGET
        // Both flags are iOS 6 selectors on an iOS 4 class, so the signature is legal on every
        // target and only the send is fatal: picking 0.5x on a 4 running 5.1.1 aborted the app
        // out of the speed sheet with -[AVPlayerItem canPlaySlowForward]: unrecognized selector.
        // Nothing can be asked up front here, so treat every offered rate as allowed — the same
        // assumption the not-yet-ready case above already makes — and leave it to reconcileRate
        // to walk back a rate the stream turns out not to hold, which is how the fast options
        // are handled on the other targets anyway.
        return true
        #else
        if rate < 1.0 { return it.canPlaySlowForward }
        if rate > 2.0 { return it.canPlayFastForward }
        return true
        #endif
    }

    @discardableResult
    func setPlaybackRate(_ rate: Float) -> Bool {
        guard !isLiveStream else { return false }
        guard supportsRate(rate) else {
            DebugLog.log("VideoPlayer", "rate \(rate) unsupported by item (hls=\(lastLoadWasHLS))")
            return false
        }
        playbackRate = rate
        // Only push it to the player when something is actually running — assigning a rate to
        // a paused player would start playback behind the user's back.
        if isPlaying { player?.rate = effectiveRate }
        updateNowPlayingInfo()
        return true
    }

    // MARK: - Hold to speed up (2x while a finger is held on the video)
    // A temporary speed laid OVER the chosen one rather than replacing it: playbackRate keeps
    // what the Speed menu says, and letting go goes back to it. Every start reads
    // effectiveRate, so a reconnect during the hold keeps the boost.
    static let boostRate: Float = 2.0
    private(set) var isBoosting = false
    var effectiveRate: Float {
        if isLiveStream { return 1.0 }
        return isBoosting ? VideoPlayer.boostRate : playbackRate
    }

    // Before iOS 7 an HLS item refuses every rate but 1.0, and says so straight away (iOS 6.1.3
    // log, 2026-11-08: canPlayFastForward=no, 1.25x reverted to 1.0 within a second). That is
    // every quality above 360p and every HD download on iOS 5/6, so the hold is not even tried
    // there. Read from lastLoadWasHLS rather than the flag, which iOS 5 cannot be asked for.
    // Anything else is tried, and reconcileRate ends a boost that does not hold.
    private static let osMajor = Int((UIDevice.current.systemVersion as NSString).intValue)

    var canBoost: Bool {
        guard isReady, wantsPlayback, isPlaying, !recovering, !isBoosting, !isLiveStream,
              playbackRate < VideoPlayer.boostRate else { return false }
        return !(lastLoadWasHLS && VideoPlayer.osMajor < 7)
    }

    @discardableResult
    func beginBoost() -> Bool {
        guard canBoost, let p = player else { return false }
        isBoosting = true
        rateZeroTicks = 0
        p.rate = VideoPlayer.boostRate
        DebugLog.log("VideoPlayer", "boost on (from \(playbackRate), hls=\(lastLoadWasHLS))")
        updateNowPlayingInfo()
        return true
    }

    // The finger lifted: back to the chosen speed. Only a running player gets a rate — the
    // video may have been paused or finished meanwhile, and a rate would restart it.
    func endBoost() {
        guard isBoosting else { return }
        isBoosting = false
        rateZeroTicks = 0
        if isPlaying { player?.rate = playbackRate }
        DebugLog.log("VideoPlayer", "boost off (released)")
        updateNowPlayingInfo()
    }

    // The player ends the boost by itself. Quietly: no alert, the chosen speed is untouched,
    // and the caller decides what rate the player gets.
    private func dropBoost(_ why: String) {
        isBoosting = false
        rateZeroTicks = 0
        DebugLog.log("VideoPlayer", "boost dropped (\(why), hls=\(lastLoadWasHLS))")
        updateNowPlayingInfo()
        onBoostEnded?()
    }

    // An item may accept the assignment and then quietly revert, in which case only the
    // running player can tell us. Checked once per tick so the stored speed keeps matching
    // what is actually being played (and the player sheet stops claiming a speed that isn't
    // in effect). Now that the fast options are no longer refused up front, this is THE check
    // that catches a stream which cannot really sustain the rate.
    //
    // Two shapes of revert. Dropping to a different non-zero rate is unambiguous and acted on
    // at once. Dropping to zero is not — ordinary rebuffering looks identical — so it has to
    // persist, and the window sits short of stallTicks on purpose: a stream struggling at 2x
    // should fall back to normal speed (which also halves what it has to pull) rather than be
    // torn down and reconnected at a rate it was never going to hold.
    private static let rateZeroGraceTicks = 5
    // A hold gives up sooner: the finger is down and waiting, and the chosen speed asks the
    // stream for less.
    private static let boostZeroGraceTicks = 2

    // A boost that fails is ended quietly and the chosen speed is left as it was; only a speed
    // picked in the Speed menu is walked back to Normal with an alert.
    private func reconcileRate() {
        let target = effectiveRate
        guard target != 1.0, wantsPlayback, let p = player else { rateZeroTicks = 0; return }
        if p.rate == 0 {
            rateZeroTicks += 1
            let grace = isBoosting ? VideoPlayer.boostZeroGraceTicks : VideoPlayer.rateZeroGraceTicks
            guard rateZeroTicks >= grace else { return }
            DebugLog.log("VideoPlayer", "rate \(target) collapsed to 0 for \(rateZeroTicks)s (hls=\(lastLoadWasHLS))")
            if isBoosting { dropBoost("stalled") } else { revertRate() }
            p.rate = playbackRate   // the player is parked — restart it at the chosen speed
            return
        }
        rateZeroTicks = 0
        guard abs(p.rate - target) > 0.01 else { return }
        DebugLog.log("VideoPlayer", "rate \(target) reverted by player to \(p.rate) (hls=\(lastLoadWasHLS))")
        if isBoosting {
            dropBoost("refused")
            if abs(p.rate - playbackRate) > 0.01 { p.rate = playbackRate }
        } else {
            revertRate()
        }
    }

    private func revertRate() {
        playbackRate = 1.0
        rateZeroTicks = 0
        updateNowPlayingInfo()
        onRateReverted?()
    }

    func seek(toFraction f: Double) {
        guard let it = item else { return }
        let dur = CMTimeGetSeconds(it.duration)
        guard dur.isFinite, dur > 0 else { return }
        hasEnded = false   // scrubbed back: play carries on from there (see isFinished)
        stats.noteSeek()
        player?.seek(to: CMTimeMakeWithSeconds(f * dur, preferredTimescale: 600))
        updateNowPlayingInfo()
    }

    // Absolute seek (chapter jump, double-tap skip). Clamps to [0, duration]; seeking a
    // streamed video just issues a new Range request through the proxy.
    //
    // Seeks here are EXACT (both tolerances zero) because the caller is aiming at a specific
    // frame. The default no-tolerance overload is kCMTimePositiveInfinity on both sides — it
    // lets AVPlayer land wherever is cheapest, and above 360p "cheapest" is the head of the
    // enclosing HLS segment, i.e. one whole DASH fragment (~5.6s) early. Zeroing only
    // toleranceBefore would be worse, not better: it forbids landing early but still allows
    // the next segment boundary, so a chapter would start up to a fragment LATE, past the
    // content it was pointing at. The cost is decoding from the segment's keyframe up to the
    // target, which is one segment's worth of work on an A5.
    func seek(toSeconds t: Double) {
        guard isReady else { return }
        let dur = durationSeconds
        var target = t
        if target < 0 { target = 0 }
        if dur > 0, target > dur { target = dur }
        hasEnded = false
        stats.noteSeek()
        player?.seek(to: CMTimeMakeWithSeconds(target, preferredTimescale: 600),
                     toleranceBefore: CMTime.zero, toleranceAfter: CMTime.zero)
        updateNowPlayingInfo()
    }

    // Relative skip (double-tap seek).
    func seek(bySeconds delta: Double) {
        guard isReady else { return }
        seek(toSeconds: currentSeconds + delta)
    }

    var currentSeconds: Double {
        guard let it = item else { return 0 }
        let c = CMTimeGetSeconds(it.currentTime())
        return c.isFinite ? c : 0
    }
    var durationSeconds: Double {
        guard let it = item else { return 0 }
        let d = CMTimeGetSeconds(it.duration)
        return d.isFinite ? d : 0
    }

    // Full teardown — used by the mini bar's close button. Casting tears the phone's player
    // down the same way but keeps the queue, which goes on driving Next and autoplay on the TV.
    func stop(keepQueue: Bool = false) {
        stats.close("closed")
        if isBoosting { dropBoost("stopped") }
        saveResume()
        if !keepQueue { clearQueue() }
        cancelRecovery()
        releaseAwake()
        wantsPlayback = false
        hasEnded = false
        ticker?.invalidate(); ticker = nil
        if let obs = endObserver { NotificationCenter.default.removeObserver(obs); endObserver = nil }
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        layer.removeFromSuperlayer()
        StreamProxy.shared.closeCurrentStream()   // abort the libcurl transfer promptly
        item = nil
        currentVideo = nil
        loadedURL = nil
        artwork = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        VideoPlayer.setSessionActive(false)
    }

    // Abandon a load that never became ready (stream fallback path). Unlike stop() there is
    // no position to save (nothing ever played) and the queue is left alone. Removing the item
    // matters twice over: (1) a timed-out-but-not-failed item keeps AVPlayer fetching in the
    // background — for HLS that means segment transmux fetches holding the feed turnstile and
    // competing with the fallback download; (2) isActive() checks `item != nil`, so a lingering
    // item makes the download-completion handler skip auto-play and freeze at "Downloading 100%".
    func abandonLoad() {
        stats.close("abandoned")
        if isBoosting { dropBoost("load abandoned") }
        cancelRecovery()
        wantsPlayback = false
        hasEnded = false
        ticker?.invalidate(); ticker = nil
        if let obs = endObserver { NotificationCenter.default.removeObserver(obs); endObserver = nil }
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        StreamProxy.shared.closeCurrentStream()   // abort in-flight proxy/HLS transfers promptly
        // The failed item is dropped right here, so load() could no longer see it — remember.
        if item?.status == .failed || player?.status == .failed { needsFreshPlayer = true }
        item = nil
        currentVideo = nil
        loadedURL = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    // The current item reached its end. Tear down the underlying proxy stream so a finished
    // stream's libcurl transfer doesn't linger blocked in a socket send() holding a worker
    // thread. Routes stay valid (see closeCurrentStream), so a scrub-back reconnect still works.
    // `frozenTail`: called by checkStuckAtEnd rather than by the end notice.
    private func handlePlaybackEnded(frozenTail: Bool = false) {
        // A stream that died mid-file leaves AVPlayer reading a short body, which it reports
        // as a clean end-of-stream — indistinguishable from a finished video except by the
        // clock. Anything ending materially early is a drop, not an ending, so recover instead
        // of marking it watched and advancing the playlist past it.
        if !isLocal, wantsPlayback, durationSeconds > 0, currentSeconds < durationSeconds - 5 {
            beginRecovery(reason: "premature end")
            return
        }
        DebugLog.log("VideoPlayer", "ended id=\(currentVideo?.id ?? "nil") via=\(frozenTail ? "frozen tail" : "end notice") at=\(String(format: "%.1f/%.1f", currentSeconds, durationSeconds))s")
        stats.finish("ended")
        if isBoosting { dropBoost("ended") }
        wantsPlayback = false
        resetTailWatch()
        // A frozen tail is still nominally playing, and the end notice is not guaranteed to be
        // delivered after the rate has dropped: stopped here either way, so isFinished — which
        // the replay arrow keys off — holds from the moment onEnded fires.
        player?.pause()
        if !isLocal { StreamProxy.shared.closeCurrentStream() }
        updateNowPlayingInfo()
        if advanceQueueIfPossible() { return }
        markEnded()
    }

    // Nothing follows the video that just finished: play starts it over from here on.
    private func markEnded() {
        guard let id = currentVideo?.id else { return }
        hasEnded = true
        onEnded?(id)
    }

    // MARK: - Stuck at the end
    // The end notice is what says a video finished. Should a stream never send it — the clock
    // playing its way into the last moments and freezing there, the player still nominally
    // playing — that counts as the end as well, rather than a frame that sits there "playing"
    // for good. The watchdog cannot catch this: it reads the last seconds as the video ending.
    // "Playing its way in" is the point of `tailArrived`: a replay's seek back to the top
    // leaves the clock parked on the end for a moment too, and that is not a stuck stream.
    private static let tailWindow: Double = 1.5   // seconds before the end
    private static let tailStillTicks = 4         // ticks (seconds) frozen in that window
    private var tailPrevSeconds: Double = -1
    private var tailArrived = false
    private var tailFrozenTicks = 0

    private func resetTailWatch() {
        tailPrevSeconds = -1
        tailArrived = false
        tailFrozenTicks = 0
    }

    // Once a tick, with the item ready. Returns true when it ended the video.
    private func checkStuckAtEnd() -> Bool {
        let cur = currentSeconds, dur = durationSeconds
        let prev = tailPrevSeconds
        tailPrevSeconds = cur
        guard wantsPlayback, dur > 0, cur >= dur - VideoPlayer.tailWindow else {
            tailArrived = false
            tailFrozenTicks = 0
            return false
        }
        if prev >= 0, cur - prev > 0.05 {
            tailArrived = true
            tailFrozenTicks = 0
            return false
        }
        guard tailArrived else { return false }
        tailFrozenTicks += 1
        guard tailFrozenTicks >= VideoPlayer.tailStillTicks else { return false }
        handlePlaybackEnded(frozenTail: true)
        return true
    }

    // MARK: - Recovery

    // Called once per tick while a stream is supposed to be playing. Returns true when a
    // recovery was started, so the caller skips its normal bookkeeping for this tick.
    private func checkPlaybackAlive() -> Bool {
        // A recovery in flight must not retrigger itself, and the detached item it left behind
        // must not be mined for a resume position — report "handled" so the tick stops there.
        if recovering { return true }
        // Only streams can drop: a local file cannot, and a paused video is not expected to advance.
        guard wantsPlayback, !isLocal, item != nil, currentVideo != nil else {
            lastTickSeconds = -1
            stalledTicks = 0
            return false
        }
        if isFailed {
            beginRecovery(reason: "item failed")
            return true
        }
        let cur = currentSeconds, dur = durationSeconds
        // Sitting on the last few seconds is the video ending, not a stall.
        if dur > 0, cur >= dur - 2 { stalledTicks = 0; return false }
        // Compare on absolute movement so a backwards seek counts as progress too —
        // otherwise rewinding would look like a stall until playback caught up again.
        // Scaled by the playback speed: at 0.5x a healthy second of playback only advances
        // the clock half a second, which a fixed 0.25s floor would read as a stall.
        let threshold = 0.25 * Double(min(effectiveRate, 1.0))
        let moved = lastTickSeconds < 0 || abs(cur - lastTickSeconds) > threshold
        lastTickSeconds = cur
        if moved {
            if isLiveStream, stalledTicks >= 3 {
                DebugLog.log("VideoPlayer", "live resumed by itself after \(stalledTicks)s at \(Int(cur))s")
            }
            stalledTicks = 0
            recoveryAttempts = 0   // playback is healthy again — a later drop starts fresh
            return false
        }
        stalledTicks += 1
        // Stopped where googlevideo refused the stream: that is not going to clear by itself,
        // so there is nothing to wait out the usual 8 s for. Two ticks, not one, so a refusal
        // the player is merely approaching while it re-buffers is not taken for one it hit.
        if stalledTicks >= 2, let seg = refusedSegment {
            beginRecovery(reason: "stopped at seg \(seg), refused by YouTube")
            return true
        }
        // A live stream that ran dry, for the debug trail (it usually picks up by itself).
        if isLiveStream, stalledTicks == 3 || stalledTicks % 5 == 0 {
            DebugLog.log("VideoPlayer", "live stalled \(stalledTicks)s at \(Int(cur))s (keepUp=\(item?.isPlaybackLikelyToKeepUp ?? false) empty=\(item?.isPlaybackBufferEmpty ?? false) rate=\(player?.rate ?? -1))")
        }
        guard stalledTicks >= (isLiveStream ? VideoPlayer.liveStallTicks : VideoPlayer.stallTicks) else { return false }
        beginRecovery(reason: "stalled \(stalledTicks)s at \(Int(cur))s")
        return true
    }

    // Tear down the dead stream and schedule a re-resolve from the position we got to.
    private func beginRecovery(reason: String) {
        guard let video = currentVideo, !isLocal else { return }
        // googlevideo refused the stream (HTTP 403, see StreamProxy.makeSegment). A refusal can
        // be an expired URL — a video left paused for hours — which the fresh resolve below
        // cures, so the first one is reconnected like any drop. One that comes back on the fresh
        // URLs is YouTube limiting this video, which refuses everything past the first minute for
        // a while: another reconnect would only be refused again, and the viewer was left
        // watching a frame that never moved. Stop, keep the position, and say so — the
        // download path's rule too (OfflineDownloader: a 403 that survives one refresh).
        if let seg = refusedSegment {
            if refusalRetried {
                DebugLog.log("VideoPlayer", "refused by YouTube id=\(video.id) at seg \(seg) on fresh urls too — stopping at \(Int(currentSeconds))s")
                saveResume()
                abandonLoad()
                releaseAwake()
                onRecovery?(video.id, .refused)
                return
            }
            refusalRetried = true
        }
        guard recoveryAttempts < VideoPlayer.maxRecoveryAttempts else {
            DebugLog.log("VideoPlayer", "recovery GIVING UP id=\(video.id) after \(recoveryAttempts) attempts")
            // Unlike a load that never started, this video did play — keep the position so
            // reopening it later resumes at the drop rather than from the beginning.
            saveResume()
            // Then tear down as abandonLoad does: a dead item left in place keeps AVPlayer
            // fetching against it and makes isActive() lie to the mini bar and the player VC.
            abandonLoad()
            releaseAwake()
            onRecovery?(video.id, .failed)
            return
        }
        // The backoff below and the re-resolve both run with the sound stopped.
        holdAwake("reconnect")
        recovering = true
        recoveryAttempts += 1
        stalledTicks = 0
        stats.noteReconnect()
        // The answer this stream came from is now suspect (its URLs are tied to an IP that may
        // have changed), so a page reopened meanwhile must not be handed it back; the re-resolve
        // below fetches afresh and leaves its own answer in its place.
        YoutubeAPI.forgetAnswer(for: video.id)
        let attempt = recoveryAttempts
        let at = currentSeconds
        DebugLog.log("VideoPlayer", "recovery id=\(video.id) attempt=\(attempt) reason=\(reason) at=\(Int(at))s")
        onRecovery?(video.id, .reconnecting(attempt: attempt))
        // Detach the dead item so AVPlayer stops fetching against it in the background — on
        // iOS 6 those fetches otherwise compete with the replacement stream through the proxy.
        // `item` itself is deliberately left set: isActive() keys off it, and nilling it here
        // would make the mini bar and the player VC think playback had been closed.
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        StreamProxy.shared.closeCurrentStream()
        let delay = VideoPlayer.recoveryDelays[min(attempt - 1, VideoPlayer.recoveryDelays.count - 1)]
        recoveryTimer?.invalidate()
        let t = Timer(timeInterval: delay, target: TickProxy { [weak self] in
            self?.performRecovery(video: video, at: at)
        }, selector: #selector(TickProxy.fire), userInfo: nil, repeats: false)
        RunLoop.main.add(t, forMode: .common)
        recoveryTimer = t
    }

    // Re-resolve and reload. Resolving again rather than reusing the old URL is what makes
    // this work for the two common causes at once: it mints a fresh proxy route (the old
    // one's connection is gone) and picks up a new googlevideo URL if the previous one expired.
    private func performRecovery(video: Video, at: Double) {
        recoveryTimer = nil
        // The user may have closed, paused, or switched video during the backoff.
        guard recovering, currentVideo?.id == video.id else { recovering = false; return }
        // Re-resolve at the quality that was actually playing, not the Settings default:
        // reconnecting must be invisible to the viewer, and switching them back down (or up)
        // mid-video is exactly what they notice.
        StreamResolver.resolve(video, preferredItag: activeItag, audioKey: activeAudioKey) { [weak self] resolved in
            guard let self = self else { return }
            guard self.recovering, self.currentVideo?.id == video.id else {
                self.recovering = false
                return
            }
            guard let r = resolved else {
                DebugLog.log("VideoPlayer", "recovery resolve FAILED id=\(video.id)")
                self.recovering = false
                self.beginRecovery(reason: "resolve failed")
                return
            }
            self.load(video: video, url: r.url, isLocal: r.isLocal, resume: at, artwork: self.artwork)
            self.wantsPlayback = true
            self.waitForReadyThenPlay(onReady: { [weak self] in
                guard let self = self else { return }
                self.recovering = false
                self.lastTickSeconds = -1
                self.stalledTicks = 0
                DebugLog.log("VideoPlayer", "recovery OK id=\(video.id) resumed at \(Int(at))s")
                self.onRecovery?(video.id, .recovered)
            }, onFail: { [weak self] in
                guard let self = self else { return }
                self.recovering = false
                self.beginRecovery(reason: "reload never became ready")
            })
        }
    }

    private func cancelRecovery() {
        recoveryTimer?.invalidate(); recoveryTimer = nil
        recovering = false
        recoveryAttempts = 0
        stalledTicks = 0
        lastTickSeconds = -1
    }

    // The segment googlevideo refused on the stream playing, once the player has reached it
    // (StreamProxy.refusal); nil otherwise, and always for a local file.
    private var refusedSegment: Int? {
        guard !isLocal, let url = loadedURL else { return nil }
        return StreamProxy.shared.refusal(for: url)
    }

    // MARK: - Proxy listener moved
    // A proxied item — a stream, or a downloaded HD bundle served back through StreamProxy —
    // holds URLs on the proxy's loopback port. iOS reclaims that listener while the app sits
    // suspended, which is exactly what a video paused in the background lets happen. StreamProxy
    // reopens it on the same port, so those URLs work again by themselves; but should the port
    // be gone, the item is left asking one nobody listens on, and nothing brought it back: the
    // watchdog leaves local files alone and stands down on every pause, so play did nothing
    // until the video was closed and opened again. A start therefore makes sure the listener is
    // up first and, when it came back elsewhere, reloads the item there at the same position.
    // `from` overrides that position (a replay starts at 0). True when it took the start over:
    // the reload plays as soon as it is ready.
    private func reloadIfProxyMoved(from position: Double? = nil) -> Bool {
        guard let url = loadedURL, url.host == "127.0.0.1", let old = url.port,
              let video = currentVideo else { return false }
        StreamProxy.shared.resetIfDead()
        // Built by hand: URLComponents is iOS 7+. Every proxy route is a bare path.
        guard let port = StreamProxy.shared.listeningPort, Int(port) != old,
              let moved = URL(string: "http://127.0.0.1:\(port)\(url.path)") else { return false }
        let at = position ?? (didApplyResume ? currentSeconds : pendingResume)
        DebugLog.log("VideoPlayer", "proxy moved from port \(old) to \(port) — reloading id=\(video.id) at \(Int(at))s")
        // A lock-screen play: nothing sounds until the reload is ready, see holdAwake.
        let hold = holdAwake("proxy moved")
        load(video: video, url: moved, isLocal: isLocal, resume: at, artwork: artwork)
        wantsPlayback = true
        waitForReadyThenPlay(onFail: { [weak self] in self?.releaseAwake(hold) })
        return true
    }

    // MARK: - Autoplay advance

    // Advance to the next queued video, if the video that just ended is still the current
    // queue item (guards against having navigated to a non-queue video) and a next item
    // exists (stop at the end — no loop). False when nothing was started.
    private func advanceQueueIfPossible() -> Bool {
        guard let id = currentVideo?.id, nextInQueue(after: id) != nil else { return false }
        advanceQueue(hold: holdAwake("autoplay"), fromEnd: true)
        return true
    }

    // Move the queue on by one and start that video. Callers have checked there is one, and
    // took `hold` for it; a start that gets nowhere gives it back. `fromEnd`: an autoplay off
    // a finished video, rather than a Next.
    private func advanceQueue(hold: Int, fromEnd: Bool = false) {
        // The queue entry, not currentVideo: a page can be skipped before its video started.
        let from = queue[queueIndex].id
        queueIndex += 1
        let next = queue[queueIndex]
        resolvingNext = true
        StreamResolver.resolve(next) { [weak self] resolved in
            guard let self = self else { return }
            self.resolvingNext = false
            // Bail if the queue changed or was cleared while resolving.
            guard !self.queue.isEmpty, self.queueIndex < self.queue.count,
                  self.queue[self.queueIndex].id == next.id else {
                self.releaseAwake(hold)
                return
            }
            guard let r = resolved else {
                DebugLog.log("VideoPlayer", "autoplay-advance FAILED to resolve id=\(next.id) — stopping queue")
                // Back to where the queue was, so it still matches the page and Next can retry.
                self.queueIndex -= 1
                self.releaseAwake(hold)
                // The video it left is still sitting finished: a replay, before the failure is
                // reported over it.
                if fromEnd, self.currentVideo?.id == from { self.markEnded() }
                self.onAdvanceFailed?()
                return
            }
            let resume = DownloadManager.position(for: next.id)
            self.load(video: next, url: r.url, isLocal: r.isLocal, resume: resume, artwork: nil)
            // Waiting first, so the page sees isStarting while it swaps its content in.
            self.waitForReadyThenPlay(onFail: { [weak self] in self?.releaseAwake(hold) })
            self.onAdvance?(from, next)   // let the frontmost VideoPlayerVC swap its content
        }
    }

    // MARK: - Staying awake through a start (lock screen)
    // Background audio keeps the app running only while something is PLAYING. A skip, an
    // end-of-video advance and a reconnect all stop the sound and then go to the network, so on
    // the lock screen iOS suspended the app mid-resolve and the next video only started once the
    // phone was unlocked. A background task covers the gap: taken when such a start begins,
    // given back once the new video is seen playing (its audio holds the app from there) or the
    // start gets nowhere. iOS 6 grants about ten minutes, iOS 7+ three; a start needs seconds.
    private var awakeTask = UIBackgroundTaskIdentifier.invalid
    // The start the hold belongs to — the latest one to ask. A start superseded by a newer one
    // must not give back the hold the newer one is relying on.
    private var awakeOwner = 0
    private var awakeLastSeconds: Double = -1
    private var awakeMovingTicks = 0

    @discardableResult
    private func holdAwake(_ why: String) -> Int {
        awakeOwner += 1
        awakeLastSeconds = -1
        awakeMovingTicks = 0
        if awakeTask == .invalid {
            awakeTask = UIApplication.shared.beginBackgroundTask(expirationHandler: { [weak self] in
                DebugLog.log("VideoPlayer", "background hold expired")
                self?.releaseAwake()
            })
            DebugLog.log("VideoPlayer", "background hold taken for \(why) inBackground=\(UIApplication.shared.applicationState == .background)")
        }
        return awakeOwner
    }

    // Without an owner, gives the hold back whoever has it.
    private func releaseAwake(_ owner: Int? = nil) {
        guard awakeTask != .invalid, owner == nil || owner == awakeOwner else { return }
        UIApplication.shared.endBackgroundTask(awakeTask)
        awakeTask = .invalid
        DebugLog.log("VideoPlayer", "background hold released")
    }

    // Once a tick, with the item ready. Playing means the clock moving on two ticks running,
    // not one: the resume seek moves it once by itself, before any sound has come out.
    private func releaseAwakeOncePlaying() {
        guard awakeTask != .invalid else { return }
        let cur = currentSeconds
        if isPlaying, awakeLastSeconds >= 0, cur - awakeLastSeconds > 0.1 {
            awakeMovingTicks += 1
        } else {
            awakeMovingTicks = 0
        }
        awakeLastSeconds = cur
        if awakeMovingTicks >= 2 { releaseAwake() }
    }

    // Poll the new item's status and begin playback once ready. UI-independent counterpart
    // of VideoPlayerVC.pollUntilReady — used when the queue auto-advances with no VC driving
    // the load. maxTicks in 0.25s units (80 = 20s, matching the iOS 6 proxy path).
    private func waitForReadyThenPlay(maxTicks: Int = 80,
                                      onReady: (() -> Void)? = nil,
                                      onFail: (() -> Void)? = nil) {
        advanceWait?.cancel()
        advanceWait = ReadyPoll(maxTicks: maxTicks) { [weak self] outcome in
            guard let self = self else { return }
            self.advanceWait = nil
            if outcome == .ready {
                self.applyResumeAndPlay()
                onReady?()
            } else {
                onFail?()
            }
            self.onStartSettled?()
        }
    }

    func setArtwork(_ img: UIImage?) {
        guard let img = img else { return }
        artwork = img
        updateNowPlayingInfo()
    }

    func reactivateSession() { VideoPlayer.setSessionActive(true) }

    // MARK: - Audio session activation (iOS 5 selector split)

    // `AVAudioSession.setActive(_:)` LOOKS like the old iOS 3 API, but the iOS 15.2 SDK
    // declares a single method with a defaulted argument:
    //
    //     func setActive(_ active: Bool, options: SetActiveOptions = []) throws
    //
    // so it compiles to setActive:withOptions:error: — which is **iOS 6.0**. iOS 5 only
    // has setActive:error:, so the call is an unrecognized selector there. That raises an
    // NSException, NOT a Swift error, which means the `try?` around it catches nothing and
    // the process aborts. It is the same default-argument trap as DispatchQueue.global()
    // in CLAUDE.md, and it is invisible on iOS 6+ because the selector exists there.
    //
    // zirk-a's build, which runs on iOS 5, emits setActive:error: — that is the difference.
    private static func setSessionActive(_ active: Bool) {
        let session = AVAudioSession.sharedInstance()
        #if IOS5_TARGET
        // Reach the iOS 3-era selector through the runtime: the SDK no longer exposes it.
        let sel = NSSelectorFromString("setActive:error:")
        guard session.responds(to: sel) else { return }
        typealias SetActiveFn = @convention(c)
            (AnyObject, Selector, ObjCBool, UnsafeMutableRawPointer?) -> ObjCBool
        let fn = unsafeBitCast(session.method(for: sel), to: SetActiveFn.self)
        _ = fn(session, sel, ObjCBool(active), nil)
        #else
        try? session.setActive(active)
        #endif
    }

    // MARK: - Audio session

    // Playback category keeps audio going when the screen is locked / app backgrounded
    // (paired with the UIBackgroundModes "audio" Info.plist key patched in build.sh).
    private func configureAudioSession() {
        let s = AVAudioSession.sharedInstance()
        try? s.setCategory(.playback)
        VideoPlayer.setSessionActive(true)
    }

    // MARK: - Ticker (now-playing + resume persistence, independent of any VC)

    // Settings > Diagnostics > Player Stats was switched: show or take down the overlay now rather
    // than at the next tick.
    func statsSettingChanged() { stats.settingChanged() }

    private func startTicker() {
        ticker?.invalidate()
        let t = Timer(timeInterval: 1.0, target: TickProxy { [weak self] in self?.tick() },
                      selector: #selector(TickProxy.fire), userInfo: nil, repeats: true)
        RunLoop.main.add(t, forMode: .common)
        ticker = t
    }

    private func tick() {
        stats.tick()
        if checkPlaybackAlive() { return }
        guard item?.status == .readyToPlay else { return }
        if checkStuckAtEnd() { return }
        reconcileRate()
        releaseAwakeOncePlaying()
        refreshNowPlayingElapsed()
        saveResumeThrottled()
    }

    // MARK: - Resume persistence (all videos — streamed and downloaded)

    private func saveResumeThrottled() {
        guard let v = currentVideo else { return }
        let cur = currentSeconds, dur = durationSeconds
        if dur > 0, cur >= dur - 2 {
            // Once: the ticker keeps running while a finished video sits in the mini bar (or one
            // is paused in its last seconds), and this used to rewrite the positions and watched
            // stores every second until something else was played.
            if !markedWatched { DownloadManager.markWatched(v.id); markedWatched = true }
            lastSavedPos = 0
        } else if abs(cur - lastSavedPos) >= 5 {
            lastSavedPos = cur; DownloadManager.savePosition(cur, for: v.id)
            markedWatched = false   // savePosition clears the watched mark, so the end counts again
        }
    }

    private func saveResume() {
        guard let v = currentVideo else { return }
        let cur = currentSeconds, dur = durationSeconds
        guard cur > 5 else { return }
        // Keeps saveResumeThrottled's bookkeeping in step, or a pause mid-video right after a
        // finish would leave markedWatched set and the next end would not be marked.
        if dur > 0, cur >= dur - 5 {
            DownloadManager.markWatched(v.id); markedWatched = true
        } else {
            DownloadManager.savePosition(cur, for: v.id); markedWatched = false; lastSavedPos = cur
        }
    }

    // MARK: - Now Playing (lock screen)

    func updateNowPlayingInfo() {
        guard let v = currentVideo else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [:]
        info[MPMediaItemPropertyTitle] = v.title
        info[MPMediaItemPropertyArtist] = v.channelName
        if durationSeconds > 0 { info[MPMediaItemPropertyPlaybackDuration] = durationSeconds }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentSeconds
        info[MPNowPlayingInfoPropertyPlaybackRate] = (player?.rate ?? 0)
        if let img = artwork { info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(image: img) }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        noteNowPlayingSent(position: currentSeconds, rate: player?.rate ?? 0)
    }

    // What the lock screen was last told. It runs its own clock from there (elapsed time plus
    // the rate, iOS 5+), so the tick only has to correct it when the two part: the rate changed
    // (a stall, a speed pick the item refused) or the position drifted (a seek, a slow buffer).
    // It used to resend the whole dictionary, artwork included, every second, paused or not —
    // a system round trip per second that a single-core iPhone 4 pays for in app time.
    private var npSentPosition: Double = 0
    private var npSentRate: Float = 0
    private var npSentAt: TimeInterval = 0

    private func noteNowPlayingSent(position: Double, rate: Float) {
        npSentPosition = position
        npSentRate = rate
        npSentAt = ProcessInfo.processInfo.systemUptime
    }

    private func refreshNowPlayingElapsed() {
        let rate = player?.rate ?? 0
        let cur = currentSeconds
        let predicted = npSentPosition + (ProcessInfo.processInfo.systemUptime - npSentAt) * Double(npSentRate)
        guard rate != npSentRate || abs(cur - predicted) > 1.5 else { return }
        guard var info = MPNowPlayingInfoCenter.default().nowPlayingInfo else { return }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = cur
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        noteNowPlayingSent(position: cur, rate: rate)
    }

    // MARK: - Remote control (forwarded from PlayerWindow / AppDelegate)

    func handleRemoteControl(_ subtype: UIEvent.EventSubtype) {
        switch subtype {
        case .remoteControlPlay:            play()
        case .remoteControlPause:           pause()
        case .remoteControlTogglePlayPause: togglePlayPause()
        // Lock screen and headphone remote. Does nothing outside a playlist.
        case .remoteControlNextTrack:       if let id = currentVideo?.id { skipToNext(from: id) }
        default: break
        }
    }
}

// Tiny target wrapper so the repeating Timer doesn't retain the singleton via a selector.
private class TickProxy: NSObject {
    let block: () -> Void
    init(_ b: @escaping () -> Void) { block = b }
    @objc func fire() { block() }
}

// MARK: - ReadyPoll
// Waits for the shared player's new item to turn ready or failed — the one wait behind every
// start: a page's play tap (VideoPlayerVC), a Short (ShortsPlayerVC), a queue advance or a
// recovery (VideoPlayer). A 0.25 s poll left an item that was already ready sitting paused
// until the next tick, 1/8 s on average before the first frame of every start. So the first
// two seconds, when most items turn ready, are checked at 20 Hz; then the caller's interval
// takes over. Only `status` is read: it is all iOS 5 can be asked of an item still loading.
//
// The budget is maxTicks × interval of POLL time, counted per tick rather than by the clock,
// so a main thread too busy to tick stretches it exactly as the old tick counters did.
// Main thread only. The owner keeps it; dropping it stops the timer.
final class ReadyPoll {
    enum Outcome { case ready, failed, timedOut }

    private static let fastStep: TimeInterval = 0.05
    private static let fastWindow: TimeInterval = 2.0

    private let interval: TimeInterval
    private let budget: TimeInterval
    private var spent: TimeInterval = 0
    private var timer: Timer?
    private var onDone: ((Outcome) -> Void)?

    init(maxTicks: Int, interval: TimeInterval = 0.25, onDone: @escaping (Outcome) -> Void) {
        self.interval = interval
        self.budget = Double(maxTicks) * interval
        self.onDone = onDone
        arm(min(ReadyPoll.fastStep, interval))
    }

    deinit { timer?.invalidate() }

    // Stops without reporting.
    func cancel() {
        timer?.invalidate()
        timer = nil
        onDone = nil
    }

    private func arm(_ step: TimeInterval) {
        timer?.invalidate()
        let t = Timer(timeInterval: step, target: TickProxy { [weak self] in self?.fire(step) },
                      selector: #selector(TickProxy.fire), userInfo: nil, repeats: true)
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func fire(_ step: TimeInterval) {
        spent += step
        let sp = VideoPlayer.shared
        let outcome: Outcome?
        if sp.isReady {
            outcome = .ready
        } else if sp.isFailed {
            outcome = .failed
        } else if spent > budget {
            outcome = .timedOut
        } else {
            outcome = nil
        }
        if let o = outcome {
            let done = onDone
            cancel()
            done?(o)
        } else if step < interval, spent >= ReadyPoll.fastWindow {
            arm(interval)
        }
    }
}
