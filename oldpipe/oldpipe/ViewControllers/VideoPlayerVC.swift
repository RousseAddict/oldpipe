import UIKit
import AVFoundation

// VideoPlayerVC is a thin view onto VideoPlayer.shared. It does NOT own the AVPlayer —
// the singleton does, so audio keeps playing when this VC is popped (the mini bar takes
// over). On appear it attaches the shared AVPlayerLayer into its video container; on
// disappear it detaches the layer (does NOT stop playback). Audio session, Now Playing
// metadata, remote-control transport, and resume persistence all live in the singleton.

class VideoPlayerVC: UIViewController, UIActionSheetDelegate, UIAlertViewDelegate, UIScrollViewDelegate {

    private(set) var video: Video   // read by Navigator to find this page in the stack
    private var streams: [VideoStream] = []
    private var didRequestStreams = false
    // True while a player request is in flight. An empty `streams` alone can't tell "still
    // loading" from "loaded, nothing to play" — reading it as the latter is what flashed
    // "No streams available" at a > tap made before the response arrived.
    private var streamsLoading = false
    // YouTube's reason the last player response had nothing to play, "" when it had streams.
    private var streamsFailure = ""
    // A > tap made while the player request was in flight; loadStreams starts it on arrival.
    private var playWhenStreamsLoad = false
    // True while pollUntilReady waits for a play attempt to become ready or fail.
    private var playAttemptPending = false
    private var readyPoll: ReadyPoll?
    // Set when an attempt failed hard (AVPlayerItem.status == .failed), which usually means
    // the resolved URL itself is bad (expired signature, unplayable format), or when the
    // response had nothing to play (often a dropped connection). The next play tap then
    // re-resolves the player response instead of replaying the same broken result.
    private var streamsStale = false


    // Add-to-playlist chooser state (index → playlist mapping for the action sheet).
    private var pendingPlaylists: [Playlist] = []
    // Its first row while another video plays: "Queue", or QueueMenu.removeTitle when this
    // video is already waiting. nil = no such row, and the playlists start at row 0.
    private var pendingQueueRow: String?

    // Chromecast. The connection and cast mode belong to CastController.shared; this page only
    // shows them. castDevices maps the picker action-sheet indices to devices.
    private var cast: CastController { return CastController.shared }
    private var castDevices: [CastDevice] = []
    // Cast control panel overlaid on the video area while this page's video is on the TV.
    private var castPanel: UIView?
    private var castIcon: UIImageView?
    private var castTitleLabel: UILabel?
    private var castStopBtn: UIButton?
    private var castPlayPauseBtn: UIButton?
    private var castRewindBtn: UIButton?
    private var castForwardBtn: UIButton?
    private var castPanelSpinner: UIActivityIndicatorView?
    private var castVolumeIcon: UIImageView?
    private var castVolume: UISlider?
    private var castBar: UIView?
    private var castScrubber: UISlider?
    private var castCurLabel: UILabel?
    private var castDurLabel: UILabel?
    private var castIsScrubbing = false
    private var castVolumeDragging = false
    // Cast button: a square beside Download, filled icon while casting. A spinner sits in it
    // while the first device search runs.
    private var castBtn: UIButton?
    private var castBtnSpinner: UIActivityIndicatorView?
    private var castPickerPending = false
    // Which glyph the cast button shows (nil = the spinner or not set yet).
    private var castBtnShowsOn: Bool?
    // Quality picker (HLS transmux): "hd" button in the control bar + the HLS-capable
    // video-only streams backing the last-shown sheet (index-aligned with its buttons).
    private var hdBtn: UIButton?
    private var pendingHLSStreams: [VideoStream] = []
    // Whether the quality sheet's row 0 was the direct muxed "360p" entry — absent when the
    // player response has no muxed format, in which case the rows map 1:1 onto pendingHLSStreams.
    private var qualitySheetMuxedRow = false
    // Row indices in the top-level sheet. Each row opens a submenu; quality and captions are
    // dropped when the video has none, so the indices have to be captured as the sheet is
    // built rather than assumed. -1 = row absent.
    private var qualitySheetIndex = -1
    private var captionsSheetIndex = -1
    private var speedSheetIndex = -1
    // What the top-level sheet reports next to "Quality:". Tracks the user's pick (or the
    // automatic one) rather than being derived, because the playing stream is owned by the
    // singleton and a downloaded copy has no itag at all. Reset per video.
    private var activeQualityLabel = "Auto"
    // The itag behind that label (StreamTiers.muxed360 for the direct 360p row). Once a tier is
    // in effect for this video, it wins over Settings > Default Video Quality — retrying after a
    // dropped stream, or picking 360p by hand with a default of 720p, must not bounce back to
    // the default. Mirrored onto the singleton so its reconnect watchdog re-resolves the same
    // tier. nil = nothing has played yet. Reset per video.
    private var activeItag: Int?

    // Captions. The track list arrives with the streams (same player response); cues are
    // fetched only when the user picks a track. Rendered into captionPlate/captionLabel by
    // captionTick() — AVPlayer cannot render external subtitles on iOS 6.
    private var captionTracks: [CaptionTrack] = []
    private var captionCues: [CaptionCue] = []
    private var activeCaptionIndex = -1   // index into captionTracks, -1 = off
    private var captionCueIndex = -1
    private var captionPlate: UIView?
    private var captionLabel: UILabel?

    // Progress of one asynchronously-loaded section. `unavailable` is deliberately distinct
    // from `ready`-with-nothing and from `failed`: it means the server answered that there is
    // nothing to show, so the UI must say so instead of offering a retry.
    private enum LoadState {
        case idle, loading, ready, failed, unavailable
    }

    // Everything below the meta line is laid out by relayout() from contentBelowMetaY:
    // description (below meta) → download button → share row → Related/Comments tabs. The
    // description and related arrive asynchronously (in either order) and the description
    // can expand/collapse, so relayout() repositions the action buttons each time.
    private var contentBelowMetaY: CGFloat = 0
    private var descriptionText = "" { didSet { descContentDirty = true } }
    private var descExpanded = false { didSet { descContentDirty = true } }
    private var relatedVideos: [Video] = []
    private var relatedState = LoadState.idle
    // Further pages of related videos, 20 at a time, on a tap of "Load more videos" (as on a
    // channel page — nothing loads by itself while a video plays). relatedMoreState is the
    // state of the next page: idle, loading, or failed (the button then retries).
    private var relatedToken = ""        // next page ("" = none left)
    private var relatedMoreState = LoadState.idle
    // Related rows are never recycled: each one keeps its thumbnail and its text bitmaps for
    // as long as it is on the page, about 0.4 MB a row. Past this many, no more pages are
    // offered.
    private static let relatedLimit = 100
    // Related rows already built, by position. Loading a page rebuilds the tab's content;
    // without this every earlier row (and its thumbnail) would be made again each time.
    // Freed with the comments' cache rules: on a width change, on a video swap, and when the
    // Comments tab takes over.
    private var relatedRowCache: [Int: (id: String, row: UIView)] = [:]

    // Chapters, shown as tappable rows above the description. The watch-page list and the
    // description arrive from two different calls in either order, so the authored list is
    // kept apart from what is actually displayed and refreshChapters() re-picks a winner
    // each time one of them lands.
    private var apiChapters: [Chapter] = []
    // Compared, not just marked: refreshChapters re-picks the list each time the description
    // or related videos land, usually ending with the list already on screen.
    private var chapters: [Chapter] = [] { didSet { if chapters != oldValue { descContentDirty = true } } }
    private var chaptersExpanded = false { didSet { descContentDirty = true } }

    // Chapters + description live in a container of their own, for the same reason as the tab
    // section below: relayout() runs on every comment page, reply thread and tab switch, and
    // rebuilding them each time measured the whole description twice and remade every chapter
    // row (70+ on a long tutorial) for a section that had not changed. The observers above mark
    // it dirty; otherwise it is only moved. descHeights keeps the two measurements of the
    // current text, so expanding or collapsing it does not measure it again.
    private var descContainer: UIView?
    private var descContentDirty = true
    private var descContentWidth: CGFloat = 0
    private var descHeights: (text: String, width: CGFloat, collapsed: CGFloat, full: CGFloat)?

    // The tab section lives in its own container so that a description expand/collapse —
    // which only moves it down the page — costs one frame assignment instead of rebuilding
    // every comment row. Its contents are rebuilt only when the data behind them changed.
    private var tabContainer: UIView?
    private var tabContentDirty = true
    private var tabKeep = Set<ObjectIdentifier>()   // rows the current tab build placed (attachRow)
    private var tabLastRow: UIView?                 // the row attachRow placed last, during a build
    private var tabContentWidth: CGFloat = 0

    // Bumped whenever this VC swaps to a different video (playlist auto-advance). Every
    // async completion captures it and bails if it no longer matches, so a response for the
    // previous video can't append its comments onto the new one.
    private var contentGen = 0

    // Related / Comments tab strip at the bottom of the page. Comments are fetched lazily
    // (first time the tab is opened) in batches of 20, each batch handed back with the token
    // for the next one; the token for the FIRST batch rides in on the related-videos
    // response, which is the same watch-page call.
    private var detailTab = 0            // 0 = Related, 1 = Comments
    private var comments: [Comment] = []
    private var commentsToken = ""       // next batch ("" = none left / not known yet)
    private var commentsState = LoadState.idle
    // Replies are fetched on demand, one thread at a time, and kept keyed by parent id so
    // that a relayout() (description toggle, tab switch, next batch) does not lose them.
    // Replies arrive 10 on the first page then ~50 per page after that, so a thread
    // advertising "962 replies" needs its own continuation chain — kept per parent id
    // alongside the replies themselves.
    private var expandedReplies: [String: [Comment]] = [:]
    private var replyNextToken: [String: String] = [:]
    private var replyStates: [String: LoadState] = [:]
    // Wrapping a comment body is the expensive part of laying the list out, and relayout()
    // can fire for reasons unrelated to the comments. Measured once per comment per width.
    private var commentBodyHeights: [String: CGFloat] = [:]
    // Comment rows already built, by position ("3" = the fourth comment, "3.1" = its second
    // reply). The list is rebuilt for every page loaded and every reply thread opened, twice
    // each (once for the "Loading..." row, once for the result); making every row's views and
    // typesetting its text again each time cost O(rows) per tap, O(rows²) over a session. A
    // row is reused only for the same comment in the same replies-toggle state. Cleared with
    // the measured heights, and when the Related tab takes over (the rows' text bitmaps are
    // what the comments cost in memory, and leaving the tab is when they used to be freed).
    private var commentRowCache: [String: (id: String, expanded: Bool, row: UIView)] = [:]

    private var sp: VideoPlayer { return VideoPlayer.shared }

    // UI
    private var scrollView: UIScrollView?
    private var thumbView: AsyncImageView?
    private var playBtn: UIButton?
    // playBtn is showing the replay arrow (the video played to its end) — see handleEnded.
    private var showingReplay = false
    private var statusLabel: UILabel?
    private var spinner: UIActivityIndicatorView?
    private var titleLabel: CopyableLabel?
    private var channelLabel: UILabel?
    private var chanBtn: UIButton?
    private var subBtn: SubscribeButton?   // the channel line's Subscribe (layoutChannelLine)
    private var metaLabel: UILabel?
    private var videoContainer: UIView?
    private var tapCatcher: SeekTapView?
    private var seekIndicator: UIView?
    // Hold to speed up: the "2x" pill shown while a finger is held on the video, and whether
    // the boost running in the player is this page's (so letting go only ends our own).
    private var boostPill: UIView?
    private var boostOwned = false
    // Experiment: the hold is real but the 2x is not playing yet — it comes with the move to the
    // MP4 route — so the pill turns a spinner instead of the arrow until it is.
    private var boostPillPending = false

    // Mini player handover (see scrollViewDidScroll): false once the page is scrolled so far
    // that the video is mostly out of view. The mini bar then shows the video, live, and this
    // page's video area keeps only the thumbnail.
    private var videoOnScreen = true

    // Whether this page is showing its video itself — what decides, for the mini bar, that
    // this page does not need it. Fullscreen always does.
    var isShowingVideo: Bool { return fsOverlay != nil || videoOnScreen }
    private var downloadBtn: UIButton?
    private var shareBtn: UIButton?
    private var addPlaylistBtn: UIButton?
    // "Up next" row under the meta line, shown while this video has a next one in the playlist
    // queue; a tap skips to it. nextBtn is the same action in the control bar.
    private var upNextRow: UIButton?
    private var upNextTitle: UILabel?
    private var upNextLabel: UILabel?   // "Up next", with how many are queued by hand
    private var nextBtn: UIButton?
    // The spinner is up for a start the player is making by itself (Next, a playlist
    // advance) until that start settles — see handleStartSettled.
    private var advancePending = false
    private var fsOverlay: UIView?

    // Playback controls (play/pause + scrubber)
    private var controlsView: UIView?
    private var playPauseBtn: UIButton?
    private var scrubber: UISlider?
    private var currentTimeLabel: UILabel?
    private var durationLabel: UILabel?
    // A stream on air has no timeline. The bar shows this red tag
    // where the slider and times go, and layoutControls notes which of the two it laid out.
    private var liveTag: UILabel?
    private var controlsLaidOutLive = false
    // Whether this video's times have an hours part (duration >= 1h) — picks the time layout
    // in layoutControls — and the bar width it last laid out at, to redo it when that flips.
    private var timesShowHours = false
    private var controlsLayoutWidth: CGFloat = 0
    private var fsButton: UIButton?
    private var isScrubbing = false
    private var fsAngle: CGFloat = CGFloat(Double.pi / 2)
    private var fsActive = false
    #if IOS7_TARGET || IOS8_TARGET
    // iPhone, iOS 7+ builds: landscape fullscreen turns the interface itself (rotateInterface).
    // True exactly while that fullscreen is up — AppDelegate's nav delegate reads it, and it is
    // the only thing that lets any page of the app face landscape on iPhone.
    private(set) var landscapeLocked = false
    // Set while rotateInterface forces the device orientation: that posts a device-orientation
    // change of its own, which must not come back into orientationChanged.
    private var forcingRotation = false
    #endif

    // iOS 7+ view-controller-based status bar control (ignored on iOS 6).
    override var prefersStatusBarHidden: Bool { return fsActive }

    // MARK: - Init

    init(video: Video) {
        self.video = video
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Video"
        view.backgroundColor = UIColor(red: 0.05, green: 0.05, blue: 0.05, alpha: 1)
        navigationItem.rightBarButtonItems = QuickExits.items()
    }

    // The cast glyph: outlined, or filled while the app is casting. Stops the search spinner.
    // Set only on a change — castDidChange runs about once a second while a video plays.
    private func updateCastButton() {
        castBtnSpinner?.stopAnimating()
        let on = cast.isActive
        guard castBtnShowsOn != on else { return }
        castBtnShowsOn = on
        castBtn?.setImage(UIImage(named: on ? "cast-on" : "cast"), for: .normal)
    }

    // Swap the cast glyph for a spinning indicator while the first device search runs.
    private func showCastSpinner() {
        castBtnShowsOn = nil
        castBtn?.setImage(nil, for: .normal)
        castBtnSpinner?.startAnimating()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        NotificationCenter.default.addObserver(
            self, selector: #selector(orientationChanged),
            name: UIDevice.orientationDidChangeNotification, object: nil)
        // Re-sync UI + audio session when returning from background / lock screen.
        NotificationCenter.default.addObserver(
            self, selector: #selector(appDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(castDidChange),
            name: CastController.didChange, object: nil)

        if scrollView == nil { setupUI() }

        // Look for TVs while the page is up, so the cast picker can open straight away.
        cast.startDiscovery()
        // The TV moving on to the next queued video swaps this page, as a local advance does.
        cast.onAdvance = { [weak self] from, to in
            guard let self = self, self.video.id == from else { return }
            self.handleAutoAdvance(to)
        }
        updateCastButton()

        // The cast this page was showing ended while another page was in front.
        if !cast.isCasting(video.id), !(castPanel?.isHidden ?? true) { hideCastPanel() }

        // This video is on the TV (cast from here earlier, or reopened from the mini bar): show
        // the cast panel. Otherwise, if the phone's player has it, reattach onto that. Else load.
        if cast.isCasting(video.id) {
            showCastPanel()
            loadRelatedIfIdle()
            if !didRequestStreams { loadStreams(updateStatus: false, reuse: true) }
        } else if sp.isActive(video.id) {
            showActivePlayback()
            // The video just left the mini bar for this page (or stays there, scrolled away):
            // the bar settles now rather than on its next tick.
            notifyMiniBar()
            // Already playing, so nothing waits on the lane: related goes ahead of the
            // description refetch below rather than behind its two player requests.
            loadRelatedIfIdle()
            // Reopened onto live playback (e.g. from the mini bar) — still fetch the
            // description in the background without disturbing the playing UI. The player is
            // playing from a recent answer for this video, so that one is read back if it is
            // still held (YoutubeAPI.recentAnswers) rather than asked for twice more.
            if !didRequestStreams { loadStreams(updateStatus: false, reuse: true) }
            // Experiment: the watch for the MP4 route stopped with the page; take it up again.
            prepareMP4IfNeeded()
        } else if !didRequestStreams {
            loadStreams()
        }

        // A download started here may still be running in the manager after we navigated
        // away and back — reattach its progress UI.
        if DownloadManager.isDownloading(video.id) {
            downloadBtn?.setTitle(downloadingTitle(), for: .normal)
            observeDownload()
        } else if PhotoExporter.shared.isBusy(video.id) {
            // Same for a Save to Photos, which reports on the same button.
            observePhotoExport()
        } else if FileExporter.shared.isBusy(video.id) {
            // And for a Save as File.
            observeFileExport()
        } else {
            // Either may have finished while we were away: no stale "Photos • Saving 90%".
            updateDownloadButton()
        }

        // Related videos — not ahead of anything playback is waiting for (see loadRelatedIfIdle).
        loadRelatedIfIdle()

        // Own the singleton's callbacks while we're the frontmost page. This page may not be
        // the one playing, though: a related video opened mid-play sits over playback that
        // belongs to another page, and the mini bar shows it. Such a page must not react to
        // that playback's events, so each callback below checks it is about this video.

        // A playlist auto-advance swaps this VC's content in place — when it left this video.
        sp.onAdvance = { [weak self] from, to in
            guard let self = self, self.video.id == from else { return }
            self.handleAutoAdvance(to)
        }

        // Same ownership deal for the mid-playback recovery callback: report what the
        // watchdog is doing rather than leaving a frozen frame with no explanation.
        sp.onRecovery = { [weak self] id, state in
            guard let self = self, self.video.id == id else { return }
            self.handleRecovery(state)
        }

        // A speed that the stream turns out not to hold is refused after the fact, so the
        // singleton has to be able to reach us to say so.
        sp.onRateReverted = { [weak self] in
            guard let self = self, self.sp.currentVideo?.id == self.video.id else { return }
            self.handleRateReverted()
        }
        // The player ended a hold by itself (refused, stalled, paused, ended): the pill goes,
        // silently — the finger may still be down, and lifting it then does nothing.
        sp.onBoostEnded = { [weak self] in
            guard let self = self, self.boostOwned else { return }
            self.boostOwned = false
            self.hideBoostPill()
        }
        // Experiment: a speed on its way through a handover to the MP4 route.
        sp.onHandover = { [weak self] id, ok, rate, boost in
            guard let self = self, self.video.id == id else { return }
            self.handleHandover(ok: ok, rate: rate, boost: boost)
        }

        // And for the end of a start the player made by itself, which related waits behind.
        // Not checked: related waits behind ANY such start (playbackPending reads
        // sp.isStarting), so a page over someone else's playback needs this to load its own.
        sp.onStartSettled = { [weak self] in self?.handleStartSettled() }
        // The queue is back on the entry it failed to leave — this page's video, or not ours.
        sp.onAdvanceFailed = { [weak self] in
            guard let self = self, self.sp.nextInQueue(after: self.video.id) != nil else { return }
            self.handleAdvanceFailed()
        }
        // The video played to its end with nothing queued after it: offer a replay.
        sp.onEnded = { [weak self] id in
            guard let self = self, self.video.id == id else { return }
            self.handleEnded()
        }

        // The queue may have moved while this page was covered (Shorts replaced it, or a
        // lock-screen Next), and a start that settled meanwhile was not reported here.
        refreshUpNext()
        if advancePending, !sp.isStarting { handleStartSettled() }

        // Captions survive a push/pop of another VC (cues stay parsed) — restart the ticker
        // that viewWillDisappear stopped.
        if activeCaptionIndex >= 0, !captionCues.isEmpty {
            captionCueIndex = -1
            ensureCaptionPlate()
            startCaptionTimer()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // Release the advance callback — the next frontmost VC (or none) takes over. When
        // no VC is on screen, autoplay still advances; only the mini bar reflects it.
        sp.onAdvance = nil
        sp.onRecovery = nil
        sp.onRateReverted = nil
        sp.onBoostEnded = nil
        sp.onHandover = nil
        // A hold does not outlive the page: the finger's release would land nowhere.
        holdEnded()
        // Nor does a menu or the Download picker (autoplay can move on to the next video
        // under one).
        AppMenu.dismiss(ownedBy: self)
        DownloadOptionsView.dismiss(ownedBy: self)
        stopMP4Watch()
        sp.onStartSettled = nil
        sp.onAdvanceFailed = nil
        sp.onEnded = nil
        cast.onAdvance = nil
        cast.stopDiscovery()
        // A held > tap goes with the page: playback must not start behind the screen pushed
        // over it. The response still lands and leaves "Tap to play" for the way back.
        if playWhenStreamsLoad {
            playWhenStreamsLoad = false
            hideSpinner()
            playBtn?.isHidden = false
        }
        NotificationCenter.default.removeObserver(self)
        UIDevice.current.endGeneratingDeviceOrientationNotifications()
        readyPoll?.cancel(); readyPoll = nil
        playAttemptPending = false   // that poll will never report back
        if let t = objc_getAssociatedObject(self, &progressTimerKey) as? Timer { t.invalidate() }
        if let t = objc_getAssociatedObject(self, &downloadPollKey) as? Timer { t.invalidate() }
        if let t = objc_getAssociatedObject(self, &photoPollKey) as? Timer { t.invalidate() }
        if let t = objc_getAssociatedObject(self, &fileExportPollKey) as? Timer { t.invalidate() }
        if let t = objc_getAssociatedObject(self, &controlsHideKey) as? Timer { t.invalidate() }
        stopCaptionTimer()
        if fsOverlay != nil { exitFullscreen() }
        // Detach the shared layer — do NOT stop. Playback (audio) continues; the mini bar
        // takes over the UI, the video with it, at once rather than on its next tick. The layer
        // is reattached on the next appear.
        detachLayer()
        notifyMiniBar()
    }

    @objc private func appDidBecomeActive() {
        // The audio session can be deactivated by the system in the background; re-arm it
        // and resync the scrubber to the player's real position.
        sp.reactivateSession()
        updateProgress()
    }

    // MARK: - Shared layer attach / detach

    private func attachLayer() {
        // Scrolled away from the video: the mini bar shows it. Left free rather than put in
        // the container, so the bar can take it (it only ever takes a free layer).
        if fsOverlay == nil && !videoOnScreen {
            detachLayer()
            notifyMiniBar()
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sp.layer.videoGravity = AVLayerVideoGravity.resizeAspect
        if let overlay = fsOverlay {
            // Switching quality while fullscreen rebuilds the player layer; it must go
            // back onto the overlay, not the (hidden) inline container, or the video
            // disappears while audio keeps playing. At index 0 so the tap-catcher,
            // controls bar and caption plate stay in front of it.
            sp.layer.frame = overlay.bounds
            overlay.layer.insertSublayer(sp.layer, at: 0)
        } else if let container = videoContainer {
            sp.layer.frame = container.bounds
            if let thumbLayer = thumbView?.layer {
                container.layer.insertSublayer(sp.layer, below: thumbLayer)
            } else {
                container.layer.addSublayer(sp.layer)
            }
        }
        CATransaction.commit()
    }

    // The status label and spinner follow the player between the inline container and the
    // fullscreen overlay. Left in the container they render behind the overlay, so a quality
    // switch (or a reconnect) made in fullscreen showed no "Loading stream..." feedback at all.
    // Fullscreen parks the label above the controls bar instead of under it.
    // The centre button follows too — it is the replay arrow when a video ends in fullscreen,
    // and the retry after a failure there. Brought to the front when it stays put: exiting
    // fullscreen re-adds the tap-catcher on top of the container, which would swallow its taps.
    private func layoutStatusViews(in host: UIView, fullscreen: Bool) {
        let w = host.bounds.width
        let h = host.bounds.height
        if let pb = playBtn {
            pb.frame = CGRect(x: (w - 64) / 2, y: (h - 64) / 2, width: 64, height: 64)
            if pb.superview !== host { host.addSubview(pb) } else { host.bringSubviewToFront(pb) }
        }
        if let sl = statusLabel {
            sl.frame = CGRect(x: 0, y: fullscreen ? h - 74 : h - 34, width: w, height: 34)
            if sl.superview !== host { host.addSubview(sl) }
        }
        if let spin = spinner {
            spin.center = CGPoint(x: w / 2, y: h / 2)
            if spin.superview !== host { host.addSubview(spin) }
        }
    }

    // Takes the shared layer off THIS page only. It may be in the mini bar (this page scrolled
    // away, or another page in front), and leaving the page must not empty the bar.
    private func detachLayer() {
        guard let host = sp.layer.superlayer else { return }
        if host === videoContainer?.layer || host === fsOverlay?.layer {
            sp.layer.removeFromSuperlayer()
        }
    }

    // An audio-only download has no video track, so hiding the thumbnail would leave a black
    // rectangle for the whole track. Keep the artwork up instead — it doubles as the "this is
    // audio" cue. Every site that reveals live playback goes through this. Scrolled away, the
    // video is in the mini bar, and the strip of video area still in view keeps the thumbnail.
    private func hideThumbForPlayback() {
        thumbView?.isHidden = videoOnScreen && !DownloadManager.isAudioOnly(video.id)
    }

    // MARK: - Mini player handover

    // The video goes to the mini bar once two thirds of it have scrolled out of view, and comes
    // back once half of it is in view again: two different points, so a page held near one of
    // them does not flick the bar on and off. Runs on every scroll frame, so it is only a
    // comparison until a point is crossed.
    func scrollViewDidScroll(_ s: UIScrollView) {
        guard s === scrollView, let h = videoContainer?.bounds.height, h > 0 else { return }
        let y = s.contentOffset.y + s.contentInset.top
        if videoOnScreen {
            if y >= h * 2 / 3 { setVideoOnScreen(false) }
        } else if y <= h / 2 {
            setVideoOnScreen(true)
        }
    }

    private func setVideoOnScreen(_ on: Bool) {
        guard on != videoOnScreen else { return }
        videoOnScreen = on
        // Fullscreen keeps the video whatever the page underneath is scrolled to; exiting it
        // settles where the video goes.
        if fsOverlay == nil, sp.isActive(video.id), !cast.isCasting(video.id) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if on {
                attachLayer()
            } else {
                detachLayer()
            }
            hideThumbForPlayback()
            CATransaction.commit()
        }
        notifyMiniBar()
    }

    // The bar decides on a timer; this makes it decide now, so the video changes place in the
    // same frame as the scroll that moved it.
    private func notifyMiniBar() {
        NotificationCenter.default.post(name: MiniPlayerBar.refreshNotification, object: nil)
    }

    // The mini bar tapped while it shows this page's own video: back up to it.
    func scrollToVideo() {
        guard let sv = scrollView else { return }
        sv.setContentOffset(CGPoint(x: 0, y: -sv.contentInset.top), animated: true)
    }

    // The mini bar's close while this page was scrolled away from its video. Playback is gone,
    // so the video area goes back to how the page opened: the thumbnail and the play button.
    func playbackClosedFromBar(_ videoId: String) {
        guard videoId == video.id, !cast.isCasting(video.id) else { return }
        detachLayer()
        hideSpinner()
        clearReplayButton()
        thumbView?.isHidden = false
        playBtn?.isHidden = false
        statusLabel?.isHidden = true
        captionPlate?.isHidden = true
        hideControls()
    }

    // Reattach onto already-running playback (from mini bar / returning to the VC).
    private func showActivePlayback() {
        // Back onto a video that already played to its end (reopened from the mini bar, say):
        // the replay arrow, as when it ends on this page.
        clearReplayButton()
        if sp.isFinished { showReplayButton() } else { playBtn?.isHidden = true }
        statusLabel?.isHidden = true
        hideThumbForPlayback()
        attachLayer()
        sp.setArtwork(thumbView?.image)
        showControls()
        updateProgress()
    }

    // MARK: - Autoplay advance

    // The singleton auto-advanced the playlist queue to a new video (playback is already
    // loading in the singleton). Swap this VC's content in place: reflow the title/channel/
    // meta block (title height depends on the new text), reset the async description/related
    // state, and re-fetch them for the new video without flashing "Loading..." over the
    // live layer.
    // The singleton's watchdog found the stream dead mid-playback and is re-resolving it.
    // Nothing to drive here — the singleton reloads and replays on its own — so this only
    // narrates what is happening, and puts the play button back if it ran out of attempts.
    private func handleRecovery(_ state: VideoPlayer.RecoveryState) {
        switch state {
        case .reconnecting(let attempt):
            showSpinner()
            statusLabel?.text = "Connection lost \u{2022} reconnecting (\(attempt)/3)..."
            statusLabel?.isHidden = false
            showControls()
        case .recovered:
            hideSpinner()
            statusLabel?.isHidden = true
        case .failed:
            hideSpinner()
            // The resolved URLs are the prime suspect after repeated drops on the same stream,
            // so make the next tap re-fetch them instead of reusing what just failed.
            streamsStale = true
            detachLayer()
            statusLabel?.text = "Connection lost \u{2022} tap to retry"
            statusLabel?.isHidden = false
            playBtn?.isHidden = false
        }
    }

    // MARK: - End of video (replay)

    // The video played to its end and nothing is queued after it. The centre button comes back
    // as a replay arrow over the last frame, and the bar stays up with the same arrow on its
    // play button; either starts the video over in place (VideoPlayer.replay).
    private func handleEnded() {
        guard sp.isActive(video.id), !cast.isCasting(video.id) else { return }
        showReplayButton()
        showControls()
    }

    private func showReplayButton() {
        showingReplay = true
        playBtn?.setImage(UIImage(named: "replay"), for: .normal)
        playBtn?.isHidden = false
    }

    // The centre button back to a plain play button. Only the image: whether it shows is the
    // caller's business.
    private func clearReplayButton() {
        guard showingReplay else { return }
        showingReplay = false
        playBtn?.setImage(UIImage(named: "play"), for: .normal)
    }

    // Run with every progress refresh: once the video no longer sits at its end — scrubbed
    // back, or restarted from the bar, the lock screen or the headphones — the arrow goes.
    private func syncReplayButton() {
        guard showingReplay, !(sp.isActive(video.id) && sp.isFinished) else { return }
        clearReplayButton()
        playBtn?.isHidden = true
    }

    private func handleAutoAdvance(_ newVideo: Video) {
        // A Next can land while this page was still starting its own video: that attempt's
        // poll would otherwise read the new item and play — or abandon — it.
        cancelPlayAttempt()
        // The download and Photos polls read `video.id` on every tick, so left running they
        // would report on the new video (a "Download failed" for one never downloaded). The
        // transfers themselves carry on in their managers.
        if let t = objc_getAssociatedObject(self, &downloadPollKey) as? Timer { t.invalidate() }
        if let t = objc_getAssociatedObject(self, &photoPollKey) as? Timer { t.invalidate() }
        if let t = objc_getAssociatedObject(self, &fileExportPollKey) as? Timer { t.invalidate() }
        video = newVideo
        contentGen += 1   // invalidates every in-flight response for the previous video
        streams = []
        // The previous video's player request, if one is still out, now drops its answer
        // (loadStreams checks contentGen), so it can no longer be the one to clear this.
        streamsLoading = false
        didRequestStreams = false
        streamsFailure = ""
        playWhenStreamsLoad = false
        streamsStale = false
        relatedState = .idle
        descriptionText = ""
        descExpanded = false
        apiChapters = []
        chapters = []
        chaptersExpanded = false
        relatedVideos = []
        relatedToken = ""
        relatedMoreState = .idle
        relatedRowCache.removeAll()
        detailTab = 0
        comments = []
        commentsToken = ""
        commentsState = .idle
        expandedReplies.removeAll()
        replyNextToken.removeAll()
        replyStates.removeAll()
        commentBodyHeights.removeAll()
        commentRowCache.removeAll()
        tabContentDirty = true
        activeQualityLabel = "Auto"   // the next video picks its own tier
        activeItag = nil
        resetCaptions()   // the new video has its own track list (refetched by loadStreams)

        #if IOS7_TARGET || IOS8_TARGET
        // The page's own width: an autoplay advance can land during landscape fullscreen, when
        // iOS 8 reports a landscape screen. (iOS 8 build: put right on the way back upright.)
        let w = scrollView?.bounds.width ?? UIScreen.main.bounds.width
        #else
        let w = UIScreen.main.bounds.width
        #endif
        let padding: CGFloat = 12

        var y = (videoContainer?.frame.maxY ?? floor(w * 9.0 / 16.0)) + 12
        titleLabel?.text = newVideo.title
        // The label is reused across videos, so the copy payload has to follow the text.
        titleLabel?.copyText = newVideo.title
        let titleH = titleLabel?.sizeThatFits(CGSize(width: w - padding * 2, height: 200)).height ?? 20
        titleLabel?.frame = CGRect(x: padding, y: y, width: w - padding * 2, height: titleH)
        y += titleH + 8

        channelLabel?.text = newVideo.channelName
        channelLabel?.textColor = newVideo.channelId.isEmpty
            ? UIColor(white: 0.6, alpha: 1)
            : Theme.accent
        chanBtn?.isHidden = newVideo.channelId.isEmpty
        subBtn?.channel = Channel(id: newVideo.channelId, name: newVideo.channelName, thumbnailURL: "")
        y = layoutChannelLine(at: y, width: w, padding: padding)

        let meta = newVideo.metaLine
        metaLabel?.text = meta
        if !meta.isEmpty {
            metaLabel?.frame = CGRect(x: padding, y: y, width: w - padding * 2, height: 18)
            metaLabel?.isHidden = false
            y += 26
        } else {
            metaLabel?.isHidden = true
        }
        contentBelowMetaY = y

        // Thumbnail (hidden behind the live layer, but used for lock-screen artwork).
        if !newVideo.thumbnailURL.isEmpty { thumbView?.load(url: newVideo.thumbnailURL) }

        updateDownloadButton()
        if DownloadManager.isDownloading(newVideo.id) {
            observeDownload()
        } else if PhotoExporter.shared.isBusy(newVideo.id) {
            observePhotoExport()
        }
        if cast.isCasting(newVideo.id) {
            // The TV moved on (CastController.onAdvance): the panel follows it.
            showCastPanel()
        } else {
            showActivePlayback()   // re-attach layer + show controls + resync progress
            // Still loading in the player: the thumbnail and a spinner until it settles, rather
            // than a black frame.
            if sp.isStarting {
                advancePending = true
                thumbView?.isHidden = false
                showSpinner()
            }
        }
        refreshUpNext()

        // The new video's description + related, quietly (no status label changes). The
        // player's own answer for it is a moment old, so it is read back, not fetched again;
        // related waits until the new stream has started (sp.isStarting, onStartSettled).
        loadStreams(updateStatus: false, reuse: true)
        loadRelatedIfIdle()
    }

    // A start the player made by itself (Next, a playlist advance, a recovery reload) has
    // stopped waiting: it plays, or it gave up. Related waits behind any of them.
    private func handleStartSettled() {
        if advancePending {
            advancePending = false
            hideSpinner()
            if sp.isActive(video.id) && sp.isReady {
                hideThumbForPlayback()
            } else {
                // Gave up. Leave what a failed play tap leaves (tryStream), so the play button
                // retries through startPlay — or Next skips past this video too.
                if sp.isActive(video.id) {
                    if sp.isFailed { streamsStale = true }
                    sp.abandonLoad()
                }
                detachLayer()
                thumbView?.isHidden = false
                statusLabel?.text = "Playback failed \u{2022} tap to retry"
                statusLabel?.isHidden = false
                playBtn?.isHidden = false
            }
        }
        loadRelatedIfIdle()
    }

    // The next video could not be resolved. Nothing was loaded, the queue is back on this
    // page's video, and whatever Next paused stays paused.
    private func handleAdvanceFailed() {
        advancePending = false
        hideSpinner()
        statusLabel?.text = "Couldn't load the next video"
        statusLabel?.isHidden = false
        if sp.isActive(video.id) { showControls() } else { playBtn?.isHidden = false }
        // A Next off a finished video hid the replay arrow; that video is still finished.
        if sp.isActive(video.id), sp.isFinished { showReplayButton() }
        refreshUpNext()
    }

    @objc private func nextTapped() {
        // Cast mode: the next video plays on the TV, and onAdvance swaps this page to it.
        if cast.isActive {
            cast.skipToNext(from: video.id)
            return
        }
        // A play tap mid-fade would start this page's video on top of the skip (startPlay runs
        // when the fade ends). The rest is what skipToNext would refuse.
        guard !startPending, sp.nextInQueue(after: video.id) != nil, !sp.isStarting else { return }
        // Set up BEFORE the call: a downloaded next video resolves synchronously, so the swap
        // (handleAutoAdvance) or the failure report can run inside it.
        cancelPlayAttempt()
        playWhenStreamsLoad = false   // nor may this video start when its streams land
        advancePending = true
        playBtn?.isHidden = true
        statusLabel?.isHidden = true
        showSpinner()
        sp.skipToNext(from: video.id)
        refreshUpNext()   // the queue has moved on: no Up next until the new video is in
    }

    // Stops this page's own play attempt (tryStream / startPlayback) from reporting back.
    private func cancelPlayAttempt() {
        readyPoll?.cancel(); readyPoll = nil
        playAttemptPending = false
    }

    // The Up next row and the bar's Next button both read the queue each time they are laid
    // out, since it can move without this page being told.
    private func refreshUpNext() {
        relayout()
        if let bar = controlsView { layoutControls(width: bar.bounds.width) }
    }

    // After this page starts its own video: a video played by hand takes the videos queued
    // by hand along (VideoPlayer.carryQueue), so Up next may appear only now. Laid out again
    // only when the row has to show or go, not on every start.
    private func refreshUpNextIfChanged() {
        let hasNext = sp.nextInQueue(after: video.id) != nil
        if hasNext == (upNextRow?.isHidden ?? true) { refreshUpNext() }
    }

    // MARK: - Orientation → fullscreen

    // The app window stays portrait (iOS 6-safe); rotating the device drives the
    // fullscreen overlay's rotation so the video fills the screen in landscape.
    @objc private func orientationChanged() {
        #if IOS8_TARGET
        // iPad rotates its window natively: rotating to landscape already gives a landscape
        // view, so the in-page layout just reflows (see viewWillTransition). Driving the
        // manual rotated fullscreen overlay on top of an already-rotated window would
        // double-transform it, so the rotate-to-fullscreen behavior is suppressed on iPad.
        if UIDevice.current.userInterfaceIdiom == .pad { return }
        #endif
        #if IOS7_TARGET || IOS8_TARGET
        if forcingRotation { return }
        #endif
        guard sp.isActive(video.id) else { return }   // only while a video is loaded
        // Short (portrait) videos stay portrait — device rotation doesn't drive a
        // landscape fullscreen for them (fullscreen is entered only via the button).
        if sp.isPortraitVideo { return }
        switch UIDevice.current.orientation {
        case .landscapeLeft:
            setFullscreen(true, angle: CGFloat(Double.pi / 2))
        case .landscapeRight:
            setFullscreen(true, angle: CGFloat(-Double.pi / 2))
        case .portrait:
            setFullscreen(false, angle: 0)
        default:
            break
        }
    }

    private func setFullscreen(_ on: Bool, angle: CGFloat) {
        if on {
            fsAngle = angle
            if fsOverlay == nil {
                enterFullscreen()
            } else {
                #if IOS7_TARGET || IOS8_TARGET
                // Both landscape sides are allowed while locked, so the interface turns over by
                // itself; on iOS 8 the window turns with it, carrying the upright overlay.
                if landscapeLocked && windowRotates { return }
                #endif
                // Already fullscreen — just re-orient to the new landscape side.
                fsOverlay?.transform = CGAffineTransform(rotationAngle: angle)
            }
        } else if fsOverlay != nil {
            exitFullscreen()
        }
    }

    #if IOS7_TARGET || IOS8_TARGET
    // The iPad's window has always rotated by itself; this is for iPhone, which is portrait-locked
    // everywhere else.
    private var rotatesForFullscreen: Bool {
        return UIDevice.current.userInterfaceIdiom == .phone
    }

    // iOS 8 turns the window itself: its bounds, and UIScreen.main.bounds, go landscape, so the
    // overlay sits upright in it. iOS 7 keeps window coordinates portrait whatever the interface
    // does, so there the overlay keeps its rotation transform, exactly as before. A runtime
    // check, not the build flag: the iOS 7 IPA also installs on iOS 8-10.
    private var windowRotates: Bool {
        return (UIDevice.current.systemVersion as NSString).floatValue >= 8.0
    }

    // Turns the interface, not just the overlay, so the system's own UI faces the same way as
    // the video. When the phone was turned, the device orientation already says so and UIKit only
    // has to catch up. The buttons (fullscreen with the phone upright, exit with it sideways) have
    // to set the device orientation first, through UIDevice's private setter. No animation: the
    // overlay covers the turn, so it looks as it did before.
    private func rotateInterface(landscape: Bool) {
        landscapeLocked = landscape
        let target: UIDeviceOrientation = !landscape ? .portrait
            : (fsAngle < 0 ? .landscapeRight : .landscapeLeft)   // the side the overlay was set for
        forcingRotation = true
        UIView.setAnimationsEnabled(false)
        if UIDevice.current.orientation != target {
            UIDevice.current.setValue(target.rawValue, forKey: "orientation")
        }
        UIViewController.attemptRotationToDeviceOrientation()
        UIView.setAnimationsEnabled(true)
        forcingRotation = false
    }

    // The iOS 8 overlay follows the window's size, which can change after it is built (the turn
    // landing late) or while it is up: put what it carries back in place.
    private func layoutFullscreenContents() {
        guard let overlay = fsOverlay else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if sp.layer.superlayer === overlay.layer { sp.layer.frame = overlay.bounds }
        CATransaction.commit()
        if let tap = tapCatcher, tap.superview === overlay { tap.frame = overlay.bounds }
        if let bar = controlsView, bar.superview === overlay {
            let barH: CGFloat = 40
            bar.frame = CGRect(x: 0, y: overlay.bounds.height - barH, width: overlay.bounds.width, height: barH)
            layoutControls(width: overlay.bounds.width)
        }
        layoutStatusViews(in: overlay, fullscreen: true)
        layoutCaptionPlate()
        if boostPill != nil { showBoostPill() }
        // An open menu refits itself (AppMenu.layoutSubviews).
    }
    #endif

    #if IOS8_TARGET
    // iPad rotates its window natively; reflow the whole page to the new width. This whole
    // path is compiled ONLY into the iOS 8 build (-D IOS8_TARGET) — the iOS 6/7 build never
    // sees it, so iOS 6 behavior is provably untouched.
    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        guard scrollView != nil else { return }
        if UIDevice.current.userInterfaceIdiom != .pad {
            // iPhone turns only for landscape fullscreen, where the overlay is all that shows.
            // Back upright, re-lay the whole page: anything laid out while it was landscape (a
            // related list landing, an autoplay advance) took the landscape width.
            guard size.width < size.height else { return }
        }
        // Reflow using the target `size` from the coordinator, NOT UIScreen.main.bounds —
        // the latter can still report the OLD (portrait) dimensions when read from inside
        // the transition/completion, leaving the page stuck at portrait width. Do it in
        // alongsideTransition so it tracks the rotation animation, and again on completion
        // as a snap-to-final safety net.
        coordinator.animate(alongsideTransition: { [weak self] _ in
            self?.relayoutForRotation(size: size)
        }, completion: { [weak self] _ in
            self?.relayoutForRotation(size: size)
        })
    }

    // Recompute every width-dependent frame from the new screen size and re-run relayout()
    // (which already reflows the description → buttons → related block from scrollView width).
    private func relayoutForRotation(size: CGSize) {
        guard let sv = scrollView, let container = videoContainer else { return }
        // Derive frames from the POST-rotation bounds, not the coordinator `size`: with
        // edgesForExtendedLayout = [] the VC view is inset below the bars, so `size` (the
        // container size) would over-count by the bar height. UIKit sets the final bounds
        // before running the transition-coordinator blocks, so view.bounds is the true
        // below-bar content area, and window.bounds is the full screen (for the fullscreen
        // overlay, which must cover the bars too).
        let w = view.bounds.width
        let h = view.bounds.height
        let padding: CGFloat = 12

        // If the button-driven fullscreen overlay is up, resize IT to the new (already-
        // rotated) FULL screen and re-anchor the layer / bar / tap-catcher inside it; the
        // page underneath is hidden behind the overlay, but reflow it too so it's correct
        // on exit.
        if let overlay = fsOverlay {
            let full = view.window?.bounds ?? CGRect(x: 0, y: 0, width: w, height: h)
            overlay.frame = CGRect(x: 0, y: 0, width: full.width, height: full.height)
            overlay.transform = .identity
            sp.layer.frame = overlay.bounds
            tapCatcher?.frame = overlay.bounds
            let barH: CGFloat = 40
            controlsView?.frame = CGRect(x: 0, y: overlay.bounds.height - barH, width: overlay.bounds.width, height: barH)
            layoutControls(width: overlay.bounds.width)
            layoutStatusViews(in: overlay, fullscreen: true)
            // An open menu refits itself (AppMenu.layoutSubviews).
        }

        // The VC view is already below the bars (edges = []), so the scroll view fills it.
        sv.frame = CGRect(x: 0, y: 0, width: w, height: h)

        let videoH = floor(w * 9.0 / 16.0)
        container.frame = CGRect(x: 0, y: 0, width: w, height: videoH)
        thumbView?.frame = CGRect(x: 0, y: 0, width: w, height: videoH)
        // playBtn is placed by layoutStatusViews, on whichever host it lives on.

        if fsOverlay == nil {
            layoutStatusViews(in: container, fullscreen: false)
            tapCatcher?.frame = CGRect(x: 0, y: 0, width: w, height: videoH)
            // Only while it is here: in the mini bar it is sized to the bar's slot.
            if sp.layer.superlayer === container.layer { sp.layer.frame = container.bounds }
            controlsView?.frame = CGRect(x: 0, y: videoH - 40, width: w, height: 40)
            layoutControls(width: w)
        }

        // Title / channel / meta block (title height depends on width).
        var y = videoH + 12
        if let titleL = titleLabel {
            let titleH = titleL.sizeThatFits(CGSize(width: w - padding * 2, height: 200)).height
            titleL.frame = CGRect(x: padding, y: y, width: w - padding * 2, height: titleH)
            y += titleH + 8
        }
        y = layoutChannelLine(at: y, width: w, padding: padding)
        if let mL = metaLabel, !(mL.isHidden) {
            mL.frame = CGRect(x: padding, y: y, width: w - padding * 2, height: 18)
            y += 26
        }
        contentBelowMetaY = y

        layoutCaptionPlate()
        layoutCastPanel()
        relayout()
    }
    #endif

    // MARK: - UI Setup

    private func setupUI() {
        let w = UIScreen.main.bounds.width
        let h = UIScreen.main.bounds.height

        let sv = UIScrollView(frame: CGRect(x: 0, y: 0, width: w, height: h - 64))
        sv.backgroundColor = UIColor(red: 0.05, green: 0.05, blue: 0.05, alpha: 1)
        // iPad rotates natively; resize with the view during the rotation animation. The
        // internal content (video, labels, controls) is snapped into place by
        // relayoutForRotation() on completion. iOS 6/7 build: [] (portrait-locked, no-op).
        sv.autoresizingMask = iPadFlexWidthHeight
        sv.delegate = self   // scrollViewDidScroll: the mini player handover
        view.addSubview(sv)
        scrollView = sv

        var y: CGFloat = 0

        // Video container (16:9 ratio)
        let videoH = floor(w * 9.0 / 16.0)
        let container = UIView(frame: CGRect(x: 0, y: y, width: w, height: videoH))
        container.backgroundColor = .black
        sv.addSubview(container)
        videoContainer = container
        y += videoH

        // Thumbnail (shown before playback)
        let thumb = AsyncImageView(frame: CGRect(x: 0, y: 0, width: w, height: videoH))
        thumb.contentMode = .scaleAspectFit
        thumb.backgroundColor = .black
        thumb.load(url: video.thumbnailURL)
        container.addSubview(thumb)
        thumbView = thumb

        // Transparent tap-catcher over the video: single tap toggles the control bar, a
        // double tap on the left/right third seeks back / forward by the Double-Tap Seek
        // setting (AppSettings.seekStepSeconds, 15s by default), and holding plays at 2x until
        // the finger lifts. A custom UIView reading UITouch.tapCount (NOT a
        // UITapGestureRecognizer, which conflicts with button taps on iOS 6). Added here so
        // it sits BELOW the play button / controls / cast button — those keep their own taps;
        // taps anywhere else on the video hit this.
        let tap = SeekTapView(frame: CGRect(x: 0, y: 0, width: w, height: videoH))
        tap.backgroundColor = .clear
        tap.onSingleTap = { [weak self] in self?.videoAreaTapped() }
        tap.onSeekBackward = { [weak self] in self?.seekBackwardTapped() }
        tap.onSeekForward = { [weak self] in self?.seekForwardTapped() }
        tap.canHold = { [weak self] in self?.canHoldToBoost() ?? false }
        tap.onHoldBegan = { [weak self] in self?.holdBegan() ?? false }
        tap.onHoldEnded = { [weak self] in self?.holdEnded() }
        container.addSubview(tap)
        tapCatcher = tap

        // Play button overlay
        let btn = UIButton(type: .custom)
        btn.frame = CGRect(x: (w - 64) / 2, y: (videoH - 64) / 2, width: 64, height: 64)
        btn.backgroundColor = Theme.accent.withAlphaComponent(0.9)
        btn.layer.cornerRadius = 32
        btn.setImage(UIImage(named: "play"), for: .normal)
        btn.addTarget(self, action: #selector(playTapped), for: .touchUpInside)
        container.addSubview(btn)
        playBtn = btn

        // Status label (loading/error messages)
        let sl = UILabel()
        // Translucent black plate so the text stays readable over any thumbnail behind it.
        sl.backgroundColor = UIColor(white: 0, alpha: 0.55)
        sl.textColor = .white
        sl.textAlignment = .center
        sl.font = UIFont.systemFont(ofSize: 13)
        sl.numberOfLines = 2
        sl.isHidden = true
        sl.frame = CGRect(x: 0, y: videoH - 34, width: w, height: 34)
        container.addSubview(sl)
        statusLabel = sl

        // Spinner shown while a stream is being prepared — sits where the play button was,
        // so the wait reads as "working" rather than "stuck". whiteLarge = iOS 2+ safe.
        let spin = UIActivityIndicatorView(style: .whiteLarge)
        spin.hidesWhenStopped = true
        // Sits over the tap-catcher in fullscreen — must not swallow the tap that shows the bar.
        spin.isUserInteractionEnabled = false
        spin.center = CGPoint(x: w / 2, y: videoH / 2)
        container.addSubview(spin)
        spinner = spin

        buildControls(width: w, videoHeight: videoH, in: container)

        // Title
        let padding: CGFloat = 12
        y += 12
        let titleL = CopyableLabel()
        titleL.backgroundColor = .clear
        titleL.textColor = UIColor(white: 0.95, alpha: 1)
        titleL.font = UIFont.boldSystemFont(ofSize: 16)
        titleL.numberOfLines = 3
        titleL.text = video.title
        // UILabel does not take touches by default — without this the long press never fires.
        titleL.isUserInteractionEnabled = true
        titleL.copyText = video.title
        titleL.copyMenuTitle = "Copy title"
        titleL.addGestureRecognizer(UILongPressGestureRecognizer(
            target: self, action: #selector(copyableLongPressed(_:))))
        let titleH = titleL.sizeThatFits(CGSize(width: w - padding * 2, height: 200)).height
        titleL.frame = CGRect(x: padding, y: y, width: w - padding * 2, height: titleH)
        sv.addSubview(titleL)
        titleLabel = titleL
        y += titleH + 8

        // Channel (tappable → channel page, when we know the channel id)
        let channelL = UILabel()
        channelL.backgroundColor = .clear
        channelL.textColor = video.channelId.isEmpty
            ? UIColor(white: 0.6, alpha: 1)
            : Theme.accent
        channelL.font = UIFont.systemFont(ofSize: 14)
        channelL.text = video.channelName
        sv.addSubview(channelL)
        channelLabel = channelL
        // Always create the tap target (stored so auto-advance can retarget/toggle it);
        // it's only enabled when we know the channel id.
        let cb = UIButton(type: .custom)
        cb.backgroundColor = .clear
        cb.addTarget(self, action: #selector(channelTapped), for: .touchUpInside)
        cb.isHidden = video.channelId.isEmpty
        sv.addSubview(cb)
        chanBtn = cb
        // Subscribe without a detour through the channel page (issue #37). No avatar here:
        // the feed fills a subscription's avatar in on its next load.
        let sb = SubscribeButton(frame: CGRect(origin: .zero, size: SubscribeButton.size))
        sb.channel = Channel(id: video.channelId, name: video.channelName, thumbnailURL: "")
        sv.addSubview(sb)
        subBtn = sb
        y = layoutChannelLine(at: y, width: w, padding: padding)

        // Meta (duration + published + views, or LIVE + viewers)
        let meta = video.metaLine
        if !meta.isEmpty {
            let metaL = UILabel()
            metaL.backgroundColor = .clear
            metaL.textColor = UIColor(white: 0.5, alpha: 1)
            metaL.font = UIFont.systemFont(ofSize: 13)
            metaL.text = meta
            metaL.frame = CGRect(x: padding, y: y, width: w - padding * 2, height: 18)
            sv.addSubview(metaL)
            metaLabel = metaL
            y += 26
        }

        // Everything from here down is positioned by relayout() (description sits directly
        // below the meta line and pushes the buttons + related down when it loads).
        contentBelowMetaY = y

        // Download button, to oldpipe or to Photos (frame set in relayout).
        let dl = UIButton(type: .custom)
        dl.layer.cornerRadius = 6
        dl.setTitleColor(.white, for: .normal)
        dl.titleLabel?.font = UIFont.boldSystemFont(ofSize: 15)
        dl.setImage(UIImage(named: "download"), for: .normal)
        dl.titleEdgeInsets = UIEdgeInsets(top: 0, left: 6, bottom: 0, right: 0)
        dl.addTarget(self, action: #selector(downloadTapped), for: .touchUpInside)
        sv.addSubview(dl)
        downloadBtn = dl
        updateDownloadButton()

        // Share + Add-to-playlist row (two equal buttons; frames set in relayout).
        let secondaryBg = UIColor(red: 0.20, green: 0.20, blue: 0.20, alpha: 1)

        // Cast: a square beside Download, here rather than in the video's control bar so it
        // is one tap away before anything has played (frame set in relayout).
        let castB = UIButton(type: .custom)
        castB.layer.cornerRadius = 6
        castB.backgroundColor = secondaryBg
        castB.setImage(UIImage(named: "cast"), for: .normal)
        castB.addTarget(self, action: #selector(castTapped), for: .touchUpInside)
        sv.addSubview(castB)
        castBtn = castB
        let castSpin = UIActivityIndicatorView(style: .white)
        castSpin.hidesWhenStopped = true
        castSpin.isUserInteractionEnabled = false
        castSpin.center = CGPoint(x: 22, y: 22)
        castB.addSubview(castSpin)
        castBtnSpinner = castSpin

        let share = UIButton(type: .custom)
        share.layer.cornerRadius = 6
        share.backgroundColor = secondaryBg
        share.setTitle("Share", for: .normal)
        share.setTitleColor(.white, for: .normal)
        share.titleLabel?.font = UIFont.boldSystemFont(ofSize: 15)
        share.setImage(UIImage(named: "share"), for: .normal)
        share.titleEdgeInsets = UIEdgeInsets(top: 0, left: 6, bottom: 0, right: 0)
        share.addTarget(self, action: #selector(shareTapped), for: .touchUpInside)
        sv.addSubview(share)
        shareBtn = share

        let addPl = UIButton(type: .custom)
        addPl.layer.cornerRadius = 6
        addPl.backgroundColor = secondaryBg
        addPl.setTitle("Playlist", for: .normal)
        addPl.setTitleColor(.white, for: .normal)
        addPl.titleLabel?.font = UIFont.boldSystemFont(ofSize: 15)
        addPl.setImage(UIImage(named: "playlist"), for: .normal)
        addPl.titleEdgeInsets = UIEdgeInsets(top: 0, left: 6, bottom: 0, right: 0)
        addPl.addTarget(self, action: #selector(addToPlaylistTapped), for: .touchUpInside)
        sv.addSubview(addPl)
        addPlaylistBtn = addPl

        // Up next (playlist only; position and visibility set in relayout). Styled and
        // highlighted like a chapter row; the labels and icon take no touches, so the whole
        // plate is the button.
        let rowW = w - padding * 2
        let rowH: CGFloat = 52
        let un = UIButton(type: .custom)
        un.frame = CGRect(x: padding, y: 0, width: rowW, height: rowH)
        un.backgroundColor = VideoPlayerVC.chapterRowColor
        un.layer.cornerRadius = 6
        un.isHidden = true
        un.addTarget(self, action: #selector(nextTapped), for: .touchUpInside)
        un.addTarget(self, action: #selector(chapterRowDown(_:)), for: [.touchDown, .touchDragEnter])
        un.addTarget(self, action: #selector(chapterRowUp(_:)),
                     for: [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit])
        let unLabel = UILabel(frame: CGRect(x: 10, y: 8, width: rowW - 54, height: 14))
        unLabel.backgroundColor = .clear
        unLabel.textColor = UIColor(white: 0.55, alpha: 1)
        unLabel.font = UIFont.boldSystemFont(ofSize: 11)
        unLabel.text = "Up next"
        unLabel.autoresizingMask = [.flexibleWidth]
        un.addSubview(unLabel)
        let unTitle = UILabel(frame: CGRect(x: 10, y: 24, width: rowW - 54, height: 20))
        unTitle.backgroundColor = .clear
        unTitle.textColor = UIColor(white: 0.9, alpha: 1)
        unTitle.font = UIFont.systemFont(ofSize: 14)
        unTitle.lineBreakMode = .byTruncatingTail
        unTitle.autoresizingMask = [.flexibleWidth]
        un.addSubview(unTitle)
        let unIcon = UIImageView(image: UIImage(named: "next"))
        unIcon.frame = CGRect(x: rowW - 34, y: (rowH - 24) / 2, width: 24, height: 24)
        unIcon.autoresizingMask = [.flexibleLeftMargin]
        un.addSubview(unIcon)
        sv.addSubview(un)
        upNextRow = un
        upNextTitle = unTitle
        upNextLabel = unLabel

        relayout()
    }

    // The channel line: the channel's name (red, opens its page) and, when the channel is
    // known, its Subscribe button at the right end, the name centred on it. Returns the y
    // below the line. For the first layout, an autoplay advance in place and the iOS 7/8
    // width relayout alike.
    private func layoutChannelLine(at y: CGFloat, width w: CGFloat, padding: CGFloat) -> CGFloat {
        guard let chL = channelLabel else { return y }
        let known = !video.channelId.isEmpty
        subBtn?.isHidden = !known
        guard known, let sb = subBtn else {
            chL.frame = CGRect(x: padding, y: y, width: w - padding * 2, height: 20)
            chanBtn?.frame = chL.frame
            return y + 24
        }
        let bs = SubscribeButton.size
        sb.frame = CGRect(x: w - padding - bs.width, y: y, width: bs.width, height: bs.height)
        let nameW = max(0, sb.frame.minX - 10 - padding)
        chL.frame = CGRect(x: padding, y: y + floor((bs.height - 20) / 2), width: nameW, height: 20)
        chanBtn?.frame = CGRect(x: padding, y: y, width: nameW, height: bs.height)
        return y + bs.height + 6
    }

    @objc private func channelTapped() {
        guard !video.channelId.isEmpty else { return }
        navigationController?.openChannel(id: video.channelId, name: video.channelName)
    }

    private func updateDownloadButton() {
        if DownloadManager.isDownloaded(video.id) {
            // Name the quality it was saved at, so a 360p copy is visibly not the 1080p one.
            let q = DownloadManager.qualityLabel(for: video.id)
            downloadBtn?.setTitle(q.isEmpty ? "Downloaded \u{2713}" : "Downloaded \(q) \u{2713}",
                                  for: .normal)
            // Still tappable: it is where Save to Photos (a video) and Save as File (either
            // kind — an audio-only copy becomes an .m4a) live.
            downloadBtn?.isEnabled = true
            downloadBtn?.backgroundColor = UIColor(red: 0.15, green: 0.4, blue: 0.15, alpha: 1)
        } else {
            downloadBtn?.setTitle("Download", for: .normal)
            downloadBtn?.isEnabled = true
            downloadBtn?.backgroundColor = UIColor(red: 0.20, green: 0.20, blue: 0.20, alpha: 1)
        }
    }

    // MARK: - Related videos

    // `next` (related videos, the comments token, authored chapters) shares the serial
    // high-priority lane and its feed turnstile with everything playback needs first: the
    // player requests, then — after a play tap — the stream's own first fetches, since the
    // iOS 6 proxy and every HLS tier wait on the same turnstile. Queued any earlier it would
    // run first and hold the video back. So it waits until playback is not waiting on the
    // network, and is asked for again whenever that changes: when loadStreams completes, when
    // a play tap's button fade ends, when a play attempt becomes ready or fails
    // (pollUntilReady), and when a start the player made on its own — a playlist advance, a
    // recovery — settles (onStartSettled).
    private func loadRelatedIfIdle() {
        guard relatedState == .idle, !playbackPending else { return }
        loadRelated()
    }

    // True while playback is waiting on the network: a play tap is on its way (the button
    // fading out, or the stream loading into the player), the player is starting a video by
    // itself (a playlist advance swapped this page in while its stream was still loading), or
    // this video's player requests are in flight — unless it is already in the player
    // (reopened from the mini bar), where they only refetch the description, which nothing
    // waits on.
    private var playbackPending: Bool {
        return startPending || playAttemptPending || sp.isStarting
            || (streamsLoading && !sp.isActive(video.id))
    }

    private func loadRelated() {
        relatedState = .loading
        let gen = contentGen
        YoutubeAPI.getRelated(videoId: video.id, priority: true) { [weak self] next in
            guard let self = self, gen == self.contentGen else { return }
            self.relatedState = .ready
            // The whole first page (20), as every later page is: the list grows by 20 a tap.
            self.relatedVideos = Array(next.related.prefix(VideoPlayerVC.relatedLimit))
            self.relatedToken = next.relatedToken
            self.relatedMoreState = .idle
            self.relatedRowCache.removeAll()
            self.apiChapters = next.chapters
            self.refreshChapters()
            if let cToken = next.commentsToken {
                self.commentsToken = cToken
                // No comment section on this watch page (comments off, or an age/region gate):
                // mark it resolved so the tab stops saying "Loading".
                if cToken.isEmpty { self.commentsState = .unavailable }
            } else {
                // The watch-page call itself failed, so whether this video has comments is
                // unknown — offer a retry rather than claiming they are unavailable.
                self.commentsState = .failed
            }
            self.tabContentDirty = true
            self.relayout()
            // The user may have opened the Comments tab before the token arrived.
            if self.detailTab == 1 && self.comments.isEmpty && self.commentsState != .loading {
                self.loadMoreComments()
            }
        }
    }

    @objc private func descToggleTapped() {
        descExpanded = !descExpanded
        relayout()
    }

    // Lay out everything below the meta line: up next → description → download button → share
    // row → related videos. Called from setupUI and whenever async content (description,
    // related) arrives or the description is expanded/collapsed. Repositions the
    // (already-created) action buttons and re-lays the async sections, then sizes the scroll
    // content once.
    private func relayout() {
        guard let sv = scrollView else { return }
        let w = sv.bounds.width
        let padding: CGFloat = 12
        var y = contentBelowMetaY

        // Up next, while this video has a next one in the playlist queue.
        if let row = upNextRow, let next = sp.nextInQueue(after: video.id) {
            upNextTitle?.text = next.title
            // Videos added with Add to Queue: how many are lined up, when more than this one.
            let queued = sp.queuedCount
            upNextLabel?.text = queued > 1 ? "Up next \u{2022} \(queued) in queue" : "Up next"
            row.frame = CGRect(x: padding, y: y, width: w - padding * 2, height: row.bounds.height)
            row.isHidden = false
            y += row.bounds.height + 12
        } else {
            upNextRow?.isHidden = true
        }

        // Chapters, then the description (directly under the meta line).
        y = layoutDescSection(startY: y, width: w)

        // Download button, with the square cast button on its right.
        let gap: CGFloat = 10
        let castW: CGFloat = 44
        downloadBtn?.frame = CGRect(x: padding, y: y, width: w - padding * 2 - castW - gap, height: 44)
        castBtn?.frame = CGRect(x: w - padding - castW, y: y, width: castW, height: 44)
        y += 44 + 12

        // Share + add-to-playlist row.
        let halfW = (w - padding * 2 - gap) / 2
        shareBtn?.frame = CGRect(x: padding, y: y, width: halfW, height: 44)
        addPlaylistBtn?.frame = CGRect(x: padding + halfW + gap, y: y, width: halfW, height: 44)
        y += 44 + 12

        // Related / Comments tabs.
        y = layoutTabSection(startY: y, width: w)

        sv.contentSize = CGSize(width: w, height: y + 80)   // +80 clears the mini player bar
    }

    // The watch page's own chapter list when it has one, else the timestamps written into
    // the description. Both are offered on plenty of videos and they usually agree; the
    // authored list wins because its titles are already clean.
    private func refreshChapters() {
        chapters = apiChapters.isEmpty ? Chapter.parse(description: descriptionText) : apiChapters
    }

    @objc private func chaptersToggleTapped() {
        chaptersExpanded = !chaptersExpanded
        relayout()
    }

    private static let chapterRowColor = UIColor(white: 0.13, alpha: 1)
    private static let chapterRowHighlight = UIColor(white: 0.28, alpha: 1)

    @objc private func chapterRowDown(_ sender: UIButton) {
        sender.backgroundColor = VideoPlayerVC.chapterRowHighlight
    }

    @objc private func chapterRowUp(_ sender: UIButton) {
        sender.backgroundColor = VideoPlayerVC.chapterRowColor
    }

    @objc private func chapterTapped(_ sender: UIButton) {
        let i = sender.tag
        guard i >= 0, i < chapters.count else { return }
        let target = chapters[i].startSeconds
        if cast.isCasting(video.id) {
            cast.seek(to: target)
            return
        }
        guard sp.isActive(video.id) else { return }
        sp.seek(toSeconds: target)
        showControls()
    }

    // Positions the chapters + description container, rebuilding its contents only when they
    // changed (see descContainer) — the same scheme as layoutTabSection.
    private func layoutDescSection(startY: CGFloat, width w: CGFloat) -> CGFloat {
        guard let sv = scrollView else { return startY }
        let container: UIView
        if let c = descContainer {
            container = c
        } else {
            container = UIView()
            sv.addSubview(container)
            descContainer = container
        }
        if w != descContentWidth {
            descContentWidth = w
            descContentDirty = true
        }
        if descContentDirty {
            // The description label is a copy target; a visible menu would be left pointing at
            // a view that is about to be removed (same reason layoutTabSection hides it).
            UIMenuController.shared.setMenuVisible(false, animated: false)
            for v in container.subviews { v.removeFromSuperview() }
            var h = buildChaptersSection(startY: 0, width: w, into: container)
            h = buildDescriptionSection(startY: h, width: w, into: container)
            container.frame = CGRect(x: 0, y: startY, width: w, height: h)
            descContentDirty = false
        } else {
            container.frame = CGRect(x: 0, y: startY, width: w, height: container.frame.height)
        }
        return startY + container.frame.height
    }

    // Chapter rows above the description: [time][title], the whole row tappable. Collapsed
    // to the first few — a long tutorial can carry 70+ chapters, and one row is two labels
    // inside a button, so showing them all by default would be the heaviest thing on the
    // page on a 4S.
    private func buildChaptersSection(startY: CGFloat, width w: CGFloat, into sv: UIView) -> CGFloat {
        guard !chapters.isEmpty else { return startY }
        let padding: CGFloat = 12
        let bodyW = w - padding * 2
        var y = startY

        let sep = UIView(frame: CGRect(x: 0, y: y, width: w, height: 0.5))
        sep.backgroundColor = UIColor(white: 0.2, alpha: 1)
        sv.addSubview(sep)
        y += 12

        let header = UILabel()
        header.backgroundColor = .clear
        header.textColor = UIColor(white: 0.95, alpha: 1)
        header.font = UIFont.boldSystemFont(ofSize: 16)
        header.text = "Chapters"
        header.frame = CGRect(x: padding, y: y, width: bodyW, height: 22)
        sv.addSubview(header)
        y += 30

        let collapsedCount = 5
        let shown = chaptersExpanded ? chapters.count : min(collapsedCount, chapters.count)
        let rowH: CGFloat = 34
        let inset: CGFloat = 10
        let timeW: CGFloat = 58
        for i in 0..<shown {
            let chapter = chapters[i]
            let row = UIButton(type: .custom)
            row.frame = CGRect(x: padding, y: y, width: bodyW, height: rowH)
            row.tag = i
            // A plate so the row reads as a control rather than two runs of coloured text.
            // cornerRadius alone rounds the layer's own background — no clipsToBounds, so no
            // off-screen render pass per row.
            row.backgroundColor = VideoPlayerVC.chapterRowColor
            row.layer.cornerRadius = 6
            row.addTarget(self, action: #selector(chapterTapped(_:)), for: .touchUpInside)
            // A .custom button has no highlight state of its own, so a tap produced no
            // feedback at all until the video moved. Driven by colour rather than a
            // highlighted background image: an image is drawn by a square subview and would
            // need clipsToBounds to respect the rounded corners.
            row.addTarget(self, action: #selector(chapterRowDown(_:)), for: [.touchDown, .touchDragEnter])
            row.addTarget(self, action: #selector(chapterRowUp(_:)),
                          for: [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit])

            let time = UILabel(frame: CGRect(x: inset, y: 0, width: timeW, height: rowH))
            time.backgroundColor = .clear
            time.textColor = Theme.accent
            time.font = UIFont.boldSystemFont(ofSize: 13)
            time.text = chapter.timeLabel
            row.addSubview(time)

            let titleX = inset + timeW
            let title = UILabel(frame: CGRect(x: titleX, y: 0, width: bodyW - titleX - inset, height: rowH))
            title.backgroundColor = .clear
            title.textColor = UIColor(white: 0.8, alpha: 1)
            title.font = UIFont.systemFont(ofSize: 13)
            title.lineBreakMode = .byTruncatingTail
            title.text = chapter.title
            row.addSubview(title)

            sv.addSubview(row)
            y += rowH + 4
        }

        if chapters.count > collapsedCount {
            let toggle = UIButton(type: .custom)
            toggle.setTitle(chaptersExpanded ? "Show less" : "Show all \(chapters.count) chapters", for: .normal)
            toggle.setTitleColor(Theme.accent, for: .normal)
            toggle.titleLabel?.font = UIFont.boldSystemFont(ofSize: 13)
            toggle.contentHorizontalAlignment = .left
            toggle.frame = CGRect(x: padding, y: y + 4, width: bodyW, height: 24)
            toggle.addTarget(self, action: #selector(chaptersToggleTapped), for: .touchUpInside)
            sv.addSubview(toggle)
            y += 32
        }
        y += 6
        return y
    }

    // Collapsible description block. Collapsed to 4 lines; a "Show more"/"Show less"
    // toggle appears only when the text is actually longer than the collapsed cap.
    private func buildDescriptionSection(startY: CGFloat, width w: CGFloat, into sv: UIView) -> CGFloat {
        guard !descriptionText.isEmpty else { return startY }
        let padding: CGFloat = 12
        let bodyW = w - padding * 2
        var y = startY

        let sep = UIView(frame: CGRect(x: 0, y: y, width: w, height: 0.5))
        sep.backgroundColor = UIColor(white: 0.2, alpha: 1)
        sv.addSubview(sep)
        y += 12

        let header = UILabel()
        header.backgroundColor = .clear
        header.textColor = UIColor(white: 0.95, alpha: 1)
        header.font = UIFont.boldSystemFont(ofSize: 16)
        header.text = "Description"
        header.frame = CGRect(x: padding, y: y, width: bodyW, height: 22)
        sv.addSubview(header)
        y += 30

        let bodyFont = UIFont.systemFont(ofSize: 13)
        // Measure collapsed (4-line) vs full height to decide whether a toggle is needed —
        // once per text and width (see descHeights).
        let collapsedH: CGFloat, fullH: CGFloat
        if let m = descHeights, m.width == bodyW, m.text == descriptionText {
            collapsedH = m.collapsed; fullH = m.full
        } else {
            collapsedH = heightForText(descriptionText, font: bodyFont, width: bodyW, maxLines: 4)
            fullH = heightForText(descriptionText, font: bodyFont, width: bodyW, maxLines: 0)
            descHeights = (descriptionText, bodyW, collapsedH, fullH)
        }
        let truncated = fullH > collapsedH + 1

        let body = CopyableLabel()
        body.backgroundColor = .clear
        body.textColor = UIColor(white: 0.8, alpha: 1)
        body.font = bodyFont
        body.numberOfLines = descExpanded ? 0 : 4
        body.text = descriptionText
        body.isUserInteractionEnabled = true
        // The whole description, not the 4 lines on screen — copying works while collapsed.
        body.copyText = descriptionText
        body.copyMenuTitle = "Copy description"
        body.addGestureRecognizer(UILongPressGestureRecognizer(
            target: self, action: #selector(copyableLongPressed(_:))))
        let bodyH = descExpanded ? fullH : collapsedH
        body.frame = CGRect(x: padding, y: y, width: bodyW, height: bodyH)
        sv.addSubview(body)
        y += bodyH + 4

        if truncated {
            let toggle = UIButton(type: .custom)
            toggle.setTitle(descExpanded ? "Show less" : "Show more", for: .normal)
            toggle.setTitleColor(Theme.accent, for: .normal)
            toggle.titleLabel?.font = UIFont.boldSystemFont(ofSize: 13)
            toggle.contentHorizontalAlignment = .left
            toggle.frame = CGRect(x: padding, y: y, width: bodyW, height: 24)
            toggle.addTarget(self, action: #selector(descToggleTapped), for: .touchUpInside)
            sv.addSubview(toggle)
            y += 28
        }
        y += 6
        return y
    }

    private func heightForText(_ text: String, font: UIFont, width: CGFloat, maxLines: Int) -> CGFloat {
        let l = UILabel()
        l.font = font
        l.numberOfLines = maxLines
        l.text = text
        return ceil(l.sizeThatFits(CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)).height)
    }

    // Positions the tab section. Most relayout() calls — description toggle, action button
    // reflow — only change where the section starts, so the container is simply moved unless
    // the data behind it actually changed; a rebuild then reuses the comment rows already
    // built (commentRowCache).
    private func layoutTabSection(startY: CGFloat, width w: CGFloat) -> CGFloat {
        guard let sv = scrollView else { return startY }
        let container: UIView
        if let c = tabContainer {
            container = c
        } else {
            container = UIView()
            sv.addSubview(container)
            tabContainer = container
        }
        // A width change (rotation) invalidates every measured body height, and every row.
        if w != tabContentWidth {
            tabContentWidth = w
            commentBodyHeights.removeAll()
            commentRowCache.removeAll()
            relatedRowCache.removeAll()
            tabContentDirty = true
        }
        if tabContentDirty {
            UIMenuController.shared.setMenuVisible(false, animated: false)
            // Rows reused from the two caches stay on the page and are only moved (attachRow);
            // whatever this build does not place again — the old tab strip, placeholders and
            // buttons, rows a cache let go — comes off afterwards. Taking every row off and
            // adding it back cost a window move per view, twice per Load more tap, and grew
            // with the list.
            let before = container.subviews
            tabKeep.removeAll(keepingCapacity: true)
            tabLastRow = nil
            let h = buildTabContent(width: w, into: container)
            for v in before where !tabKeep.contains(ObjectIdentifier(v)) { v.removeFromSuperview() }
            tabKeep.removeAll()
            tabLastRow = nil
            container.frame = CGRect(x: 0, y: startY, width: w, height: h)
            tabContentDirty = false
        } else {
            container.frame = CGRect(x: 0, y: startY, width: w, height: container.frame.height)
        }
        return startY + container.frame.height
    }

    // Tab strip ("Related" / "Comments") plus whichever list is selected. Returns the height
    // of the built content. The strip is drawn as soon as the page exists so the user can
    // open Comments while related videos are still in flight. All coordinates are relative
    // to the container.
    private func buildTabContent(width w: CGFloat, into sv: UIView) -> CGFloat {
        let padding: CGFloat = 12
        var y: CGFloat = 0

        let sep = UIView(frame: CGRect(x: 0, y: y, width: w, height: 0.5))
        sep.backgroundColor = UIColor(white: 0.2, alpha: 1)
        sv.addSubview(sep)
        y += 8

        let tabH: CGFloat = 38
        let tabW = (w - padding * 2) / 2
        for (i, title) in ["Related", "Comments"].enumerated() {
            let selected = (detailTab == i)
            let b = UIButton(type: .custom)
            b.frame = CGRect(x: padding + CGFloat(i) * tabW, y: y, width: tabW, height: tabH)
            b.setTitle(title, for: .normal)
            b.setTitleColor(selected ? Theme.tabSelected : Theme.tabIdle, for: .normal)
            b.titleLabel?.font = UIFont.boldSystemFont(ofSize: 14)
            b.tag = i
            b.addTarget(self, action: #selector(detailTabTapped(_:)), for: .touchUpInside)
            sv.addSubview(b)

            let underline = UIView(frame: CGRect(x: b.frame.minX, y: y + tabH - 2, width: tabW, height: 2))
            underline.backgroundColor = selected
                ? Theme.accent
                : UIColor(white: 0.2, alpha: 1)
            sv.addSubview(underline)
        }
        y += tabH + 10

        return detailTab == 0
            ? buildRelatedRows(startY: y, width: w, into: sv)
            : buildCommentRows(startY: y, width: w, into: sv)
    }

    @objc private func detailTabTapped(_ sender: UIButton) {
        guard sender.tag != detailTab else { return }
        detailTab = sender.tag
        // Each list's rows are freed when the other tab takes over (see the two caches).
        if detailTab == 0 { commentRowCache.removeAll() } else { relatedRowCache.removeAll() }
        tabContentDirty = true
        if detailTab == 1 && commentsState == .idle { loadMoreComments() }
        relayout()
    }

    // Related-videos list, then the next page's button or status. Returns the y after it.
    private func buildRelatedRows(startY: CGFloat, width w: CGFloat, into sv: UIView) -> CGFloat {
        guard !relatedVideos.isEmpty else {
            if relatedState == .ready {
                return addPlaceholder("No related videos.", startY: startY, width: w, into: sv)
            }
            return addPlaceholder("Loading related videos\u{2026}", startY: startY, width: w,
                                  into: sv, busy: true)
        }
        var y = startY
        for (i, v) in relatedVideos.enumerated() {
            let row: UIView
            if let hit = relatedRowCache[i], hit.id == v.id {
                row = hit.row
            } else {
                row = makeRelatedRow(v, index: i, width: w)
                relatedRowCache[i] = (id: v.id, row: row)
            }
            row.frame = CGRect(x: 0, y: y, width: w, height: 80)
            attachRow(row, to: sv)
            y += 80
        }

        switch relatedMoreState {
        case .loading:
            y = addPlaceholder("Loading more\u{2026}", startY: y, width: w, into: sv, busy: true)
        case .failed:
            y = addPlaceholder("Couldn't load more videos.", startY: y, width: w, into: sv)
            y = addWideButton("Retry", startY: y, width: w, into: sv,
                              action: #selector(loadMoreRelatedTapped))
        default:
            if !relatedToken.isEmpty {
                y = addWideButton("Load more videos", startY: y, width: w, into: sv,
                                  action: #selector(loadMoreRelatedTapped))
            }
        }
        return y
    }

    @objc private func loadMoreRelatedTapped() {
        loadMoreRelated()
    }

    // The next 20 related videos, appended under the ones shown. A failed request keeps the
    // token, so the Retry that replaces the button asks for the same page again.
    private func loadMoreRelated() {
        guard relatedMoreState != .loading, !relatedToken.isEmpty else { return }
        relatedMoreState = .loading
        let token = relatedToken
        let gen = contentGen
        tabContentDirty = true
        relayout()
        YoutubeAPI.getRelatedContinuation(token: token, excludeId: video.id) { [weak self] vids, next in
            guard let self = self, gen == self.contentGen else { return }
            if let next = next {
                var seen = Set(self.relatedVideos.map { $0.id })
                for v in vids where !seen.contains(v.id) {
                    seen.insert(v.id)
                    self.relatedVideos.append(v)
                }
                if self.relatedVideos.count >= VideoPlayerVC.relatedLimit {
                    self.relatedVideos = Array(self.relatedVideos.prefix(VideoPlayerVC.relatedLimit))
                    self.relatedToken = ""
                } else {
                    self.relatedToken = next
                }
                self.relatedMoreState = .idle
            } else {
                self.relatedMoreState = .failed
            }
            self.tabContentDirty = true
            self.relayout()
        }
    }

    // MARK: - Comments

    private func loadMoreComments() {
        guard commentsState != .loading else { return }
        // The token for the first batch arrives with the related-videos response; if it is
        // not here yet, loadRelated()'s completion retries this.
        guard !commentsToken.isEmpty else { return }
        commentsState = .loading
        let token = commentsToken
        let gen = contentGen
        tabContentDirty = true
        relayout()
        YoutubeAPI.getComments(token: token, priority: true) { [weak self] batch, next in
            guard let self = self, gen == self.contentGen else { return }
            if let next = next {
                self.comments.append(contentsOf: batch)
                self.commentsToken = next
                self.commentsState = .ready
            } else {
                // Request failed. commentsToken is deliberately left alone — overwriting it
                // would strand the list with no way to ask for this batch again.
                self.commentsState = .failed
            }
            self.tabContentDirty = true
            self.relayout()
        }
    }

    @objc private func loadMoreCommentsTapped() {
        loadMoreComments()
    }

    // Retry after a failure. If the first token never arrived the watch-page call is what
    // failed, so that is what has to be redone.
    @objc private func retryCommentsTapped() {
        commentsState = .idle
        if commentsToken.isEmpty {
            relatedState = .idle
            tabContentDirty = true
            relayout()
            loadRelated()
        } else {
            loadMoreComments()
        }
    }

    // Tapping "View N replies" pulls that one thread's replies and keeps them expanded;
    // tapping it again collapses and discards them.
    @objc private func repliesTapped(_ sender: UIButton) {
        let idx = sender.tag
        guard idx >= 0, idx < comments.count else { return }
        let c = comments[idx]
        if expandedReplies[c.id] != nil {
            expandedReplies.removeValue(forKey: c.id)
            replyNextToken.removeValue(forKey: c.id)
            replyStates.removeValue(forKey: c.id)
            commentRowCache = commentRowCache.filter { !$0.key.hasPrefix("\(idx).") }
            tabContentDirty = true
            relayout()
            return
        }
        fetchReplies(parent: c, token: c.repliesToken)
    }

    @objc private func moreRepliesTapped(_ sender: UIButton) {
        let idx = sender.tag
        guard idx >= 0, idx < comments.count else { return }
        let c = comments[idx]
        // After a failure the stored token is still the one that has not been consumed yet,
        // so the same button doubles as the retry.
        fetchReplies(parent: c, token: replyNextToken[c.id] ?? c.repliesToken)
    }

    private func fetchReplies(parent c: Comment, token: String) {
        guard !token.isEmpty, replyStates[c.id] != .loading else { return }
        replyStates[c.id] = .loading
        let gen = contentGen
        tabContentDirty = true
        relayout()
        YoutubeAPI.getComments(token: token, priority: true) { [weak self] batch, next in
            guard let self = self, gen == self.contentGen else { return }
            if let next = next {
                self.expandedReplies[c.id] = (self.expandedReplies[c.id] ?? []) + batch
                self.replyNextToken[c.id] = next
                self.replyStates[c.id] = .ready
            } else {
                // Same as above: keep the token so "More replies" can ask again.
                self.replyStates[c.id] = .failed
            }
            self.tabContentDirty = true
            self.relayout()
        }
    }

    // Comment list: text-only rows, replies indented under their parent, and an explicit
    // "Load more comments" button rather than scroll-triggered paging.
    private func buildCommentRows(startY: CGFloat, width w: CGFloat, into sv: UIView) -> CGFloat {
        var y = startY

        if comments.isEmpty {
            switch commentsState {
            case .failed:
                y = addPlaceholder("Couldn't load comments.", startY: y, width: w, into: sv)
                return addWideButton("Retry", startY: y, width: w, into: sv,
                                     action: #selector(retryCommentsTapped))
            case .ready, .unavailable:
                return addPlaceholder("Comments are unavailable for this video.",
                                      startY: y, width: w, into: sv)
            case .idle, .loading:
                return addPlaceholder("Loading comments\u{2026}", startY: y, width: w,
                                      into: sv, busy: true)
            }
        }

        for (i, c) in comments.enumerated() {
            let row = commentRow(c, key: "\(i)", width: w, topLevelIndex: i)
            row.frame = CGRect(x: 0, y: y, width: w, height: row.frame.height)
            attachRow(row, to: sv)
            y += row.frame.height

            for (j, r) in (expandedReplies[c.id] ?? []).enumerated() {
                let rr = commentRow(r, key: "\(i).\(j)", width: w, topLevelIndex: nil)
                rr.frame = CGRect(x: 0, y: y, width: w, height: rr.frame.height)
                attachRow(rr, to: sv)
                y += rr.frame.height
            }
            switch replyStates[c.id] {
            case .some(.loading):
                y = addPlaceholder("Loading replies\u{2026}", startY: y, width: w,
                                   into: sv, indent: 36, busy: true)
            case .some(.failed):
                y = addReplyButton("Couldn't load replies \u{2022} Retry", startY: y, width: w,
                                   into: sv, index: i)
            default:
                if !(replyNextToken[c.id] ?? "").isEmpty {
                    y = addReplyButton("More replies", startY: y, width: w, into: sv, index: i)
                }
            }
        }

        if commentsState == .loading {
            y = addPlaceholder("Loading more\u{2026}", startY: y, width: w, into: sv, busy: true)
        } else if commentsState == .failed {
            y = addPlaceholder("Couldn't load more comments.", startY: y, width: w, into: sv)
            y = addWideButton("Retry", startY: y, width: w, into: sv,
                              action: #selector(retryCommentsTapped))
        } else if !commentsToken.isEmpty {
            y = addWideButton("Load more comments", startY: y, width: w, into: sv,
                              action: #selector(loadMoreCommentsTapped))
        }
        return y
    }

    // A cached row, kept on the page if it is already there (see layoutTabSection). A new one
    // goes in right after the row above it, so the rows keep their screen order among the
    // container's subviews — what anything walking them in order sees (VoiceOver, the iOS 5
    // test hooks' "n-th button"). Appended, an expanded thread's rebuilt row would come last.
    private func attachRow(_ row: UIView, to sv: UIView) {
        tabKeep.insert(ObjectIdentifier(row))
        if row.superview !== sv {
            if let prev = tabLastRow { sv.insertSubview(row, aboveSubview: prev) } else { sv.insertSubview(row, at: 0) }
        }
        tabLastRow = row
    }

    private func addWideButton(_ title: String, startY: CGFloat, width w: CGFloat,
                               into sv: UIView, action: Selector) -> CGFloat {
        let padding: CGFloat = 12
        let b = UIButton(type: .custom)
        b.frame = CGRect(x: padding, y: startY + 8, width: w - padding * 2, height: 44)
        b.setTitle(title, for: .normal)
        b.setTitleColor(.white, for: .normal)
        b.titleLabel?.font = UIFont.boldSystemFont(ofSize: 14)
        b.backgroundColor = UIColor(red: 0.20, green: 0.20, blue: 0.20, alpha: 1)
        b.layer.cornerRadius = 6
        b.addTarget(self, action: action, for: .touchUpInside)
        sv.addSubview(b)
        return startY + 60
    }

    private func addReplyButton(_ title: String, startY: CGFloat, width w: CGFloat,
                                into sv: UIView, index: Int) -> CGFloat {
        let b = UIButton(type: .custom)
        b.frame = CGRect(x: 48, y: startY, width: w - 60, height: 28)
        b.setTitle(title, for: .normal)
        b.setTitleColor(Theme.accent, for: .normal)
        b.titleLabel?.font = UIFont.boldSystemFont(ofSize: 11)
        b.contentHorizontalAlignment = .left
        b.tag = index
        b.addTarget(self, action: #selector(moreRepliesTapped(_:)), for: .touchUpInside)
        sv.addSubview(b)
        return startY + 30
    }

    // A UILabel cannot select text, and one UITextView per comment would mean dozens of
    // UIWebDocumentViews on iOS 6, so a long press copies the whole comment body instead.
    @objc private func commentLongPressed(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began, let row = g.view as? CommentRowView,
              !row.copyText.isEmpty, row.becomeFirstResponder() else { return }
        let menu = UIMenuController.shared
        menu.menuItems = [UIMenuItem(title: "Copy comment",
                                     action: #selector(CommentRowView.copyComment(_:)))]
        menu.setTargetRect(row.bounds, in: row)
        menu.setMenuVisible(true, animated: true)
    }

    // Same deal for the title and the description body, which are labels rather than row
    // containers — a UILabel is a UIResponder, so it can host the menu itself.
    @objc private func copyableLongPressed(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began, let lbl = g.view as? CopyableLabel,
              !lbl.copyText.isEmpty, lbl.becomeFirstResponder() else { return }
        let menu = UIMenuController.shared
        menu.menuItems = [UIMenuItem(title: lbl.copyMenuTitle,
                                     action: #selector(CopyableLabel.copyValue(_:)))]
        menu.setTargetRect(lbl.bounds, in: lbl)
        menu.setMenuVisible(true, animated: true)
    }

    private static let commentBodyFont = UIFont.systemFont(ofSize: 13)

    // Wrapping a long comment is the single most expensive thing in the list, so each body
    // is measured once per width. Replies are narrower than top-level rows, hence the flag
    // in the key. Cleared on rotation and when the VC swaps video.
    private func commentBodyHeight(_ c: Comment, indented: Bool,
                                   width: CGFloat, font: UIFont) -> CGFloat {
        let key = indented ? c.id + "|r" : c.id
        if let h = commentBodyHeights[key] { return h }
        let h = heightForText(c.text, font: font, width: width, maxLines: 0)
        commentBodyHeights[key] = h
        return h
    }

    // The row for this comment at this position: from commentRowCache when it is still the
    // same comment with its replies toggle in the same state, built (and cached) otherwise.
    private func commentRow(_ c: Comment, key: String, width w: CGFloat, topLevelIndex: Int?) -> UIView {
        let expanded = topLevelIndex != nil && expandedReplies[c.id] != nil
        if let hit = commentRowCache[key], hit.id == c.id, hit.expanded == expanded { return hit.row }
        let row = makeCommentRow(c, width: w, topLevelIndex: topLevelIndex)
        commentRowCache[key] = (id: c.id, expanded: expanded, row: row)
        return row
    }

    // Self-sizing comment row: header line, body (full text), then likes + a replies toggle.
    // topLevelIndex is the row's index in `comments` — nil marks a reply, which is indented
    // and never gets a replies toggle of its own (replies do not nest further).
    private func makeCommentRow(_ c: Comment, width w: CGFloat, topLevelIndex: Int?) -> UIView {
        let indented = topLevelIndex == nil
        let padding: CGFloat = 12
        let x = padding + (indented ? 24 : 0)
        let bodyW = w - x - padding
        let row = CommentRowView()
        row.copyText = c.text
        row.addGestureRecognizer(UILongPressGestureRecognizer(
            target: self, action: #selector(commentLongPressed(_:))))
        var y: CGFloat = 8

        if c.isPinned {
            let pin = UILabel()
            pin.backgroundColor = .clear
            pin.textColor = Theme.accent
            pin.font = UIFont.boldSystemFont(ofSize: 10)
            pin.text = "PINNED"
            pin.frame = CGRect(x: x, y: y, width: bodyW, height: 13)
            row.addSubview(pin)
            y += 15
        }

        let head = UILabel()
        head.backgroundColor = .clear
        head.textColor = UIColor(white: 0.55, alpha: 1)
        head.font = UIFont.boldSystemFont(ofSize: 12)
        head.text = c.headerText
        head.frame = CGRect(x: x, y: y, width: bodyW, height: 16)
        row.addSubview(head)
        y += 19

        let bodyFont = VideoPlayerVC.commentBodyFont
        let bodyH = commentBodyHeight(c, indented: indented, width: bodyW, font: bodyFont)
        let body = UILabel()
        body.backgroundColor = .clear
        body.textColor = UIColor(white: 0.92, alpha: 1)
        body.font = bodyFont
        body.numberOfLines = 0
        body.text = c.text
        body.frame = CGRect(x: x, y: y, width: bodyW, height: bodyH)
        row.addSubview(body)
        y += bodyH + 6

        let likes = c.likeText
        if !likes.isEmpty {
            let l = UILabel()
            l.backgroundColor = .clear
            l.textColor = UIColor(white: 0.45, alpha: 1)
            l.font = UIFont.systemFont(ofSize: 11)
            l.text = likes
            l.frame = CGRect(x: x, y: y, width: 120, height: 16)
            row.addSubview(l)
        }

        // Replies toggle (top-level rows only — replies never nest further).
        let repliesLabel = c.repliesText
        let showsReplyToggle = topLevelIndex != nil && !repliesLabel.isEmpty
        if let index = topLevelIndex, showsReplyToggle {
            let expanded = expandedReplies[c.id] != nil
            let btnX = likes.isEmpty ? x : x + 130
            let b = UIButton(type: .custom)
            b.frame = CGRect(x: btnX, y: y - 4, width: w - btnX - padding, height: 24)
            b.setTitle(expanded ? "Hide replies" : repliesLabel, for: .normal)
            b.setTitleColor(Theme.accent, for: .normal)
            b.titleLabel?.font = UIFont.boldSystemFont(ofSize: 11)
            b.contentHorizontalAlignment = .left
            b.tag = index
            b.addTarget(self, action: #selector(repliesTapped(_:)), for: .touchUpInside)
            row.addSubview(b)
        }
        if !likes.isEmpty || showsReplyToggle { y += 20 }

        y += 6
        row.frame = CGRect(x: 0, y: 0, width: w, height: y)
        return row
    }

    // One-line status used by both tabs while loading / when empty, with a spinner in front
    // of the text when something is actually in flight.
    private func addPlaceholder(_ text: String, startY: CGFloat, width w: CGFloat,
                                into sv: UIView, indent: CGFloat = 0,
                                busy: Bool = false) -> CGFloat {
        let padding: CGFloat = 12
        var x = padding + indent

        if busy {
            let spin = UIActivityIndicatorView(style: .white)
            spin.frame = CGRect(x: x, y: startY + 6, width: 20, height: 20)
            spin.startAnimating()
            sv.addSubview(spin)
            x += 26
        }

        let l = UILabel()
        l.backgroundColor = .clear
        l.textColor = UIColor(white: 0.45, alpha: 1)
        l.font = UIFont.systemFont(ofSize: 13)
        l.text = text
        l.frame = CGRect(x: x, y: startY + 6, width: w - x - padding, height: 20)
        sv.addSubview(l)
        return startY + 32
    }

    // One Related row, drawn as every other video list draws its rows: VideoRowCell's
    // measures, fonts and "channel • date • views" line. Plain views rather than a cell, as
    // the list lives in the page's scroll view.
    private func makeRelatedRow(_ v: Video, index: Int, width w: CGFloat) -> UIView {
        let pad = VideoRowCell.pad
        let thumbW = VideoRowCell.thumbSize.width, thumbH = VideoRowCell.thumbSize.height
        let row = UIView()

        let thumb = AsyncImageView(frame: CGRect(x: pad, y: pad, width: thumbW, height: thumbH))
        thumb.backgroundColor = VideoRowCell.thumbBG
        thumb.contentMode = .scaleAspectFill
        thumb.clipsToBounds = true
        thumb.layer.cornerRadius = 4
        // Rounded and clipped: rasterized (as in VideoRowCell) so the page's scroll doesn't
        // render these corners off-screen every frame. Same for the duration badge below.
        thumb.layer.shouldRasterize = true
        thumb.layer.rasterizationScale = UIScreen.main.scale
        if !v.thumbnailURL.isEmpty { thumb.load(url: v.thumbnailURL) }
        row.addSubview(thumb)

        if let badge = VideoRowCell.badge(for: v) {
            let dur = UILabel()
            dur.backgroundColor = badge.color
            dur.textColor = .white
            dur.font = VideoRowCell.durationFont
            dur.textAlignment = .center
            dur.text = "  \(badge.text)  "
            dur.sizeToFit()
            let dW = dur.bounds.width, dH = VideoRowCell.durationH
            dur.frame = CGRect(x: thumb.frame.maxX - dW - 4, y: thumb.frame.maxY - dH - 4, width: dW, height: dH)
            dur.layer.cornerRadius = 3
            dur.clipsToBounds = true
            dur.layer.shouldRasterize = true
            dur.layer.rasterizationScale = UIScreen.main.scale
            row.addSubview(dur)
        }

        let textX = pad + thumbW + VideoRowCell.textGap
        let textW = max(0, w - textX - pad)

        let titleL = UILabel()
        titleL.backgroundColor = .clear
        titleL.textColor = VideoRowCell.titleColor
        titleL.font = VideoRowCell.titleFont
        titleL.numberOfLines = 2
        titleL.text = v.title
        titleL.frame = CGRect(x: textX, y: pad, width: textW, height: 36)
        row.addSubview(titleL)

        let subL = UILabel()
        subL.backgroundColor = .clear
        subL.textColor = VideoRowCell.subtitleColor
        subL.font = VideoRowCell.subtitleFont
        subL.numberOfLines = 2
        subL.text = VideoRowCell.subtitle(for: v)
        subL.frame = CGRect(x: textX, y: pad + 38, width: textW, height: 32)
        row.addSubview(subL)

        let tapBtn = UIButton(type: .custom)
        tapBtn.frame = CGRect(x: 0, y: 0, width: w, height: 80)
        tapBtn.backgroundColor = .clear
        tapBtn.tag = index
        tapBtn.addTarget(self, action: #selector(relatedRowTapped(_:)), for: .touchUpInside)
        row.addSubview(tapBtn)
        // A long press queues it behind the video playing (QueueMenu); on that video's own
        // page the Up next row shows it at once.
        HoldToQueue.attach(to: row, in: self, video: v, onChange: { [weak self] in self?.refreshUpNext() })

        return row
    }

    @objc private func relatedRowTapped(_ sender: UIButton) {
        let idx = sender.tag
        guard idx >= 0, idx < relatedVideos.count else { return }
        // Stacks on this page, so Back comes back here (Navigator.swift). Whatever is playing
        // carries on in the mini bar until the new page's own play is tapped.
        navigationController?.openVideo(relatedVideos[idx])
    }

    // MARK: - Share

    private func shareURL() -> String {
        return "https://www.youtube.com/watch?v=\(video.id)"
    }

    @objc private func shareTapped() {
        // UIActionSheet (NOT UIActivityViewController) — iOS-6-reliable; matches our pattern.
        // Build buttons explicitly (the variadic otherButtonTitles: convenience init crashes
        // on the 5.1.5 runtime — same reason addToPlaylistTapped builds buttons one by one).
        let sheet = UIActionSheet()
        sheet.delegate = self
        sheet.title = shareURL()
        sheet.addButton(withTitle: "Copy Link")
        // Copy Title and Copy Description used to sit here; both still copy with a long press.
        // Save to Photos is on the Download button.
        sheet.addButton(withTitle: "Open in Safari")
        let cancelIdx = sheet.addButton(withTitle: "Cancel")
        sheet.cancelButtonIndex = cancelIdx
        sheet.tag = 1
        showMenu(sheet)
    }

    // MARK: - Save to Photos (the work is PhotoExporter's; this is the asking and the progress)

    private static let photosSheetTag = 8   // UIActionSheet: the Download button once it is busy or done
    private static let fileSheetTag = 9     // UIActionSheet: the Download button during a Save as File

    // The Download button when there is no picker to show: the video is downloading, downloaded,
    // or on its way to Photos. The sheet is the confirmation — for a download it names the
    // quality and size, which is what a separate alert used to say. A finished download also
    // offers Save as File: an .mp4 from a video download, an .m4a from an audio-only one.
    private func showPhotosSheet() {
        let id = video.id
        let sheet = UIActionSheet()
        sheet.delegate = self
        sheet.tag = VideoPlayerVC.photosSheetTag
        if PhotoExporter.shared.isBusy(id) {
            // A file already handed to Photos is Photos' own import: nothing left to stop.
            guard PhotoExporter.shared.canStop(id) else { return }
            sheet.destructiveButtonIndex = sheet.addButton(withTitle: "Stop Saving to Photos")
        } else if DownloadManager.isDownloading(id) {
            guard !DownloadManager.isAudioOnly(id) else { return }   // no video for Photos
            if PhotoExporter.shared.isPending(id) {
                sheet.title = "It goes to Photos once it has downloaded."
                sheet.destructiveButtonIndex = sheet.addButton(withTitle: "Don't Save to Photos")
            } else {
                sheet.addButton(withTitle: "Save to Photos When Done")
            }
        } else if FileExporter.canExport(id) {
            let forPhotos = PhotoExporter.canExport(id)   // false for an audio-only download
            var lines = [[DownloadManager.qualityLabel(for: id), DownloadManager.fileSizeText(for: id)]
                .filter { !$0.isEmpty }.joined(separator: " \u{2022} ")]
            if forPhotos && PhotoExporter.shared.wasSaved(id) {
                lines.append("Already saved to Photos once, so saving there again adds a second copy.")
            }
            let title = lines.filter { !$0.isEmpty }.joined(separator: "\n")
            if !title.isEmpty { sheet.title = title }   // "" would still draw an empty header
            if forPhotos {
                sheet.addButton(withTitle: "Save to Photos")
                sheet.addButton(withTitle: "Save as MP4 File")
            } else {
                sheet.addButton(withTitle: "Save as M4A File")
            }
        } else {
            return
        }
        sheet.cancelButtonIndex = sheet.addButton(withTitle: "Cancel")
        showMenu(sheet)
    }

    // The Download button while a Save as File is running: the only place to stop one, since an
    // export-only download never becomes a Downloads row.
    private func showFileSheet() {
        guard FileExporter.shared.canStop(video.id) else { return }
        let sheet = UIActionSheet()
        sheet.delegate = self
        sheet.tag = VideoPlayerVC.fileSheetTag
        sheet.title = "Saving a file for iTunes"
        sheet.destructiveButtonIndex = sheet.addButton(withTitle: "Stop Saving File")
        sheet.cancelButtonIndex = sheet.addButton(withTitle: "Cancel")
        showMenu(sheet)
    }

    // The picker's Photos destination: the chosen tier is fetched into a temporary folder,
    // saved and deleted, so it never shows up in Downloads.
    private func beginPhotosDownload(_ c: DownloadChoice) {
        let audio = c.isProgressive ? nil : audioStreamForHLS()
        guard c.isProgressive || audio != nil else { return }
        PhotoExporter.shared.downloadAndSave(video, quality: c.label, videoStream: c.stream,
                                             audioStream: audio, estimatedBytes: c.estimatedBytes)
        observePhotoExport()
    }

    // The picker's File destination: the chosen video tier or the audio is fetched into a
    // temporary folder, made into an .mp4 or .m4a in Documents for iTunes, and deleted. (The
    // picker only opens on a video with no download; Save as File from one is the sheet's.)
    private func beginFileExport(_ c: DownloadChoice) {
        if c.isAudioOnly {
            FileExporter.shared.downloadAndExportAudio(video, audioStream: c.stream,
                                                       estimatedBytes: c.estimatedBytes)
        } else {
            let audio = c.isProgressive ? nil : audioStreamForHLS()
            guard c.isProgressive || audio != nil else { return }
            FileExporter.shared.downloadAndExportVideo(video, quality: c.label, videoStream: c.stream,
                                                       audioStream: audio, estimatedBytes: c.estimatedBytes)
        }
        observeFileExport()
    }

    // Mirrors a Save to Photos onto the Download button ("Photos • Saving 34%"), the way
    // observeDownload does for a download. Torn down on disappear; the export itself carries on.
    private func observePhotoExport() {
        if let t = objc_getAssociatedObject(self, &photoPollKey) as? Timer { t.invalidate() }
        // Only an export seen running here earns a "Saved" flash — not one that never started
        // (no room), and not an earlier save of the same video.
        var sawBusy = false
        let tick = { [weak self] in
            guard let self = self else { return }
            let id = self.video.id
            if PhotoExporter.shared.isBusy(id), let s = PhotoExporter.shared.statusText(id) {
                sawBusy = true
                self.downloadBtn?.setTitle("Photos \u{2022} \(s)", for: .normal)
                return
            }
            if let t = objc_getAssociatedObject(self, &photoPollKey) as? Timer { t.invalidate() }
            self.updateDownloadButton()
            if sawBusy && PhotoExporter.shared.wasSaved(id) {
                self.flash(self.downloadBtn, "Saved to Photos \u{2713}",
                           revertTo: self.downloadBtn?.title(for: .normal) ?? "Download")
            }
        }
        let t = Timer(timeInterval: 0.5, target: BlockTarget(tick),
                      selector: #selector(BlockTarget.fire), userInfo: nil, repeats: true)
        RunLoop.main.add(t, forMode: .common)
        objc_setAssociatedObject(self, &photoPollKey, t, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        tick()   // "Waiting..." at once, not half a second later
    }

    // The same mirroring for a Save as File ("File • Exporting 34%"). FileExporter puts up its
    // own alert naming the file at the end, so there is no flash to match Photos'.
    private func observeFileExport() {
        if let t = objc_getAssociatedObject(self, &fileExportPollKey) as? Timer { t.invalidate() }
        let tick = { [weak self] in
            guard let self = self else { return }
            let id = self.video.id
            if FileExporter.shared.isBusy(id), let s = FileExporter.shared.statusText(id) {
                self.downloadBtn?.setTitle("File \u{2022} \(s)", for: .normal)
                return
            }
            if let t = objc_getAssociatedObject(self, &fileExportPollKey) as? Timer { t.invalidate() }
            self.updateDownloadButton()
        }
        let t = Timer(timeInterval: 0.5, target: BlockTarget(tick),
                      selector: #selector(BlockTarget.fire), userInfo: nil, repeats: true)
        RunLoop.main.add(t, forMode: .common)
        objc_setAssociatedObject(self, &fileExportPollKey, t, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        tick()
    }

    // MARK: - Add to playlist

    @objc private func addToPlaylistTapped() {
        pendingPlaylists = PlaylistManager.all()
        // The queue is the session's own playlist: while another video plays, this one can go
        // after it from here too (the lists do it with a long press — QueueMenu).
        pendingQueueRow = nil
        if let anchor = sp.queueAnchor, anchor.id != video.id {
            pendingQueueRow = sp.isQueued(video.id) ? QueueMenu.removeTitle : "Queue"
        }
        // Build buttons explicitly: [Queue] then [playlist…] then "New Playlist…" then "Cancel".
        let sheet = UIActionSheet()
        sheet.delegate = self
        sheet.title = "Add to playlist"
        if let q = pendingQueueRow {
            let i = sheet.addButton(withTitle: q)
            if q == QueueMenu.removeTitle { sheet.destructiveButtonIndex = i }
        }
        for pl in pendingPlaylists { sheet.addButton(withTitle: pl.name) }
        sheet.addButton(withTitle: "New Playlist\u{2026}")
        let cancelIdx = sheet.addButton(withTitle: "Cancel")
        sheet.cancelButtonIndex = cancelIdx
        sheet.tag = 2
        showMenu(sheet)
    }

    private func promptNewPlaylist() {
        let alert = UIAlertView()
        alert.delegate = self
        alert.title = "New Playlist"
        alert.message = "Enter a name"
        alert.alertViewStyle = .plainTextInput
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Create")
        alert.cancelButtonIndex = 0
        alert.show()
    }

    // Briefly flash a button's title to confirm an action, then revert.
    private func flash(_ btn: UIButton?, _ text: String, revertTo: String) {
        btn?.setTitle(text, for: .normal)
        let t = Timer(timeInterval: 1.5, target: BlockTarget { [weak btn] in
            btn?.setTitle(revertTo, for: .normal)
        }, selector: #selector(BlockTarget.fire), userInfo: nil, repeats: false)
        RunLoop.main.add(t, forMode: .common)
    }

    // MARK: - UIActionSheetDelegate

    func actionSheet(_ actionSheet: UIActionSheet, clickedButtonAt buttonIndex: Int) {
        if actionSheet.tag == 1 {
            // Compare titles (robust to button-index ordering across iOS versions).
            switch actionSheet.buttonTitle(at: buttonIndex) {
            case "Copy Link":
                UIPasteboard.general.string = shareURL()
                flash(shareBtn, "Copied \u{2713}", revertTo: "Share")
            case "Open in Safari":
                if let u = URL(string: shareURL()) { UIApplication.shared.openURL(u) }
            default:
                break
            }
        } else if actionSheet.tag == VideoPlayerVC.photosSheetTag {
            switch actionSheet.buttonTitle(at: buttonIndex) {
            case "Save to Photos":
                // It may answer with an alert (no room, a quality Photos refuses), which waits
                // for this sheet to finish dismissing — same reason as the Playback menu below.
                let t = Timer(timeInterval: 0.35, target: BlockTarget { [weak self] in
                    guard let self = self else { return }
                    PhotoExporter.shared.export(self.video)
                    self.observePhotoExport()
                }, selector: #selector(BlockTarget.fire), userInfo: nil, repeats: false)
                RunLoop.main.add(t, forMode: .common)
            case "Save to Photos When Done":
                PhotoExporter.shared.saveWhenDownloaded(video.id)
                downloadBtn?.setTitle(downloadingTitle(), for: .normal)
            case "Don't Save to Photos":
                PhotoExporter.shared.cancel(video.id)
                downloadBtn?.setTitle(downloadingTitle(), for: .normal)
            case "Stop Saving to Photos":
                PhotoExporter.shared.cancel(video.id)
                observePhotoExport()   // "Photos • Stopping...", then the usual label
            case "Save as MP4 File", "Save as M4A File":
                // Same wait as Save to Photos: it may answer with an alert (no room).
                let t = Timer(timeInterval: 0.35, target: BlockTarget { [weak self] in
                    guard let self = self else { return }
                    FileExporter.shared.export(self.video)
                    self.observeFileExport()
                }, selector: #selector(BlockTarget.fire), userInfo: nil, repeats: false)
                RunLoop.main.add(t, forMode: .common)
            default:
                break
            }
        } else if actionSheet.tag == VideoPlayerVC.fileSheetTag {
            if actionSheet.buttonTitle(at: buttonIndex) == "Stop Saving File" {
                FileExporter.shared.cancel(video.id)
                observeFileExport()   // "File • Stopping...", then the usual label
            }
        } else if actionSheet.tag == 2 {
            let queueRows = pendingQueueRow == nil ? 0 : 1
            let plIndex = buttonIndex - queueRows
            if queueRows == 1 && buttonIndex == 0 {
                if pendingQueueRow == QueueMenu.removeTitle {
                    QueueMenu.remove(video)
                    flash(addPlaylistBtn, "Removed", revertTo: "Playlist")
                } else if QueueMenu.add(video) {
                    flash(addPlaylistBtn, "Queued \u{2713}", revertTo: "Playlist")
                }
            } else if plIndex >= 0 && plIndex < pendingPlaylists.count {
                let pl = pendingPlaylists[plIndex]
                PlaylistManager.add(video: video, to: pl.id)
                flash(addPlaylistBtn, "Added \u{2713}", revertTo: "Playlist")
            } else if actionSheet.buttonTitle(at: buttonIndex) == "New Playlist\u{2026}" {
                promptNewPlaylist()
            }
        } else if actionSheet.tag == 3 {
            if buttonIndex >= 0, buttonIndex < castDevices.count {
                startCasting(to: castDevices[buttonIndex])
            }
        } else if actionSheet.tag == VideoPlayerVC.castSessionSheetTag {
            switch actionSheet.buttonTitle(at: buttonIndex) {
            case "Stop Casting":
                cast.stop()
            case "Play This Video on TV":
                playTapped()
            default:
                break
            }
        } else if actionSheet.tag == 4 {
            // Playback menu: each row opens a submenu. Present it only after this sheet has
            // finished dismissing — showing one from inside the delegate fights the dismissal
            // animation on iOS 6.
            guard buttonIndex != actionSheet.cancelButtonIndex else { return }
            let next: () -> Void
            if buttonIndex == qualitySheetIndex { next = { [weak self] in self?.showQualitySheet() } }
            else if buttonIndex == captionsSheetIndex { next = { [weak self] in self?.showCaptionSheet() } }
            else if buttonIndex == speedSheetIndex { next = { [weak self] in self?.showSpeedSheet() } }
            else { return }
            let t = Timer(timeInterval: 0.35, target: BlockTarget(next),
                          selector: #selector(BlockTarget.fire), userInfo: nil, repeats: false)
            RunLoop.main.add(t, forMode: .common)
        } else if actionSheet.tag == 5 {
            // Captions sheet: button 0 = Off, then captionTracks in order, then Cancel.
            guard buttonIndex != actionSheet.cancelButtonIndex else { return }
            selectCaption(buttonIndex - 1)
        } else if actionSheet.tag == 6 {
            // Speed sheet: speedOptions in order, then Cancel.
            guard buttonIndex != actionSheet.cancelButtonIndex else { return }
            guard buttonIndex >= 0, buttonIndex < VideoPlayerVC.speedOptions.count else { return }
            let rate = VideoPlayerVC.speedOptions[buttonIndex].rate
            stopMP4Wait()   // a new pick replaces one still waiting for the MP4 route
            // Experiment: an HD stream on iOS 5/6 gets there through the MP4 route.
            if rate != 1.0, mp4Candidate != nil {
                speedViaMP4(rate: rate)
                return
            }
            // Only the slow options can still be refused outright (the item is asked about
            // those, and it answers honestly). A fast one that the stream cannot really hold
            // comes back through handleRateReverted a few seconds later instead.
            if !sp.setPlaybackRate(rate) {
                showSpeedAlert("This stream only plays at normal speed or faster.")
            }
        } else if actionSheet.tag == 7 {
            // Quality sheet: [360p?, pendingHLSStreams...], then Cancel.
            guard buttonIndex != actionSheet.cancelButtonIndex else { return }
            if qualitySheetMuxedRow, buttonIndex == 0 {
                activeQualityLabel = "360p"
                // Set before playTapped(), which otherwise sees the tier being switched AWAY
                // from and replays that instead.
                activeItag = StreamTiers.muxed360
                playTapped()   // the default 360p path (offline copy / direct / proxied)
            } else {
                let idx = qualitySheetMuxedRow ? buttonIndex - 1 : buttonIndex
                if idx >= 0, idx < pendingHLSStreams.count { playHLS(pendingHLSStreams[idx]) }
            }
        }
    }

    // MARK: - UIAlertViewDelegate (new-playlist name entry)

    func alertView(_ alertView: UIAlertView, clickedButtonAt buttonIndex: Int) {
        guard buttonIndex == 1 else { return }   // 0 = Cancel, 1 = Create
        let name = (alertView.textField(at: 0)?.text ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        PlaylistManager.create(name: name, videos: [video])   // one write, not create + add
        flash(addPlaylistBtn, "Added \u{2713}", revertTo: "Playlist")
    }

    // MARK: - Chromecast
    // Cast mode and the connection live in CastController.shared. This page offers the cast
    // button, shows the cast panel while its own video is on the TV, and routes a play tap to
    // the TV while cast mode is on (startPlay).

    private static let castSessionSheetTag = 10   // UIActionSheet: the cast button while casting

    @objc private func castTapped() {
        if cast.isActive {
            showCastSessionSheet()
            return
        }
        // Browsing started with the page, so the TVs are usually known already.
        if !cast.devices.isEmpty {
            showCastPicker()
            return
        }
        guard !castPickerPending else { return }
        castPickerPending = true
        showCastSpinner()
        // Give mDNS a couple of seconds to resolve, then present whatever we found.
        let t = Timer(timeInterval: 2.5, target: BlockTarget { [weak self] in
            guard let self = self else { return }
            self.castPickerPending = false
            self.updateCastButton()
            self.showCastPicker()
        }, selector: #selector(BlockTarget.fire), userInfo: nil, repeats: false)
        RunLoop.main.add(t, forMode: .common)
    }

    private func showCastPicker() {
        castDevices = cast.devices
        guard !castDevices.isEmpty else {
            let alert = UIAlertView()
            alert.title = "No Chromecast found"
            alert.message = "Make sure a Chromecast is on the same Wi-Fi network."
            alert.addButton(withTitle: "OK")
            alert.cancelButtonIndex = 0
            alert.show()
            return
        }
        let sheet = UIActionSheet()
        sheet.delegate = self
        sheet.title = "Cast to\u{2026}"
        for dev in castDevices { sheet.addButton(withTitle: dev.name) }
        let cancelIdx = sheet.addButton(withTitle: "Cancel")
        sheet.cancelButtonIndex = cancelIdx
        sheet.tag = 3
        showMenu(sheet)
    }

    // The cast button while casting: which TV, and the way out.
    private func showCastSessionSheet() {
        let sheet = UIActionSheet()
        sheet.delegate = self
        sheet.title = "Casting to \(cast.device?.name ?? "TV")"
        // Cast mode plays every video on the TV, so a page showing another one can send it
        // there from here as well as with its own play button.
        if !cast.isCasting(video.id) { sheet.addButton(withTitle: "Play This Video on TV") }
        sheet.destructiveButtonIndex = sheet.addButton(withTitle: "Stop Casting")
        sheet.cancelButtonIndex = sheet.addButton(withTitle: "Cancel")
        sheet.tag = VideoPlayerVC.castSessionSheetTag
        showMenu(sheet)
    }

    // Picked a TV: this page's video starts there, and cast mode is on.
    private func startCasting(to device: CastDevice) {
        cast.cast(video, on: device, streams: streams.isEmpty ? nil : streams)
    }

    @objc private func stopCastTapped() { cast.stop() }

    // Everything CastController reports lands here: connection state, progress about once a
    // second, the end of cast mode.
    @objc private func castDidChange() {
        if !castPickerPending { updateCastButton() }
        if cast.isCasting(video.id) {
            // Cast from here by hand, it took the waiting queue along (VideoPlayer.carryQueue).
            refreshUpNextIfChanged()
            if castPanel?.isHidden ?? true { showCastPanel() } else { refreshCastPanel() }
        } else if !(castPanel?.isHidden ?? true) {
            hideCastPanel()
            // Why it ended, when that is news ("Lost connection to …").
            if !cast.endMessage.isEmpty {
                statusLabel?.text = cast.endMessage
                statusLabel?.isHidden = false
            }
        }
    }

    // MARK: Cast control panel (overlaid on the video area while this video is on the TV)

    private func showCastPanel() {
        guard let container = videoContainer else { return }
        // A start this page made on the phone must not report back over the panel.
        cancelPlayAttempt()
        controlsView?.isHidden = true
        playBtn?.isHidden = true
        clearReplayButton()   // back from the TV, it is a plain play button again
        hideSpinner()
        statusLabel?.isHidden = true
        thumbView?.isHidden = false   // the artwork shows through the panel's tint

        if castPanel == nil { buildCastPanel(in: container) }
        castPanel?.isHidden = false
        container.bringSubviewToFront(castPanel!)
        layoutCaptionPlate()   // captions are not cast: the plate hides
        refreshCastPanel()
    }

    // Back to the phone: the big play button over the thumbnail, local controls hidden. A play
    // tap resumes where the TV was (CastController saves the position).
    private func hideCastPanel() {
        castPanel?.isHidden = true
        castPanelSpinner?.stopAnimating()
        controlsView?.isHidden = true
        thumbView?.isHidden = false
        playBtn?.isHidden = false
        hideSpinner()
        statusLabel?.isHidden = true
        layoutCaptionPlate()
    }

    private func buildCastPanel(in container: UIView) {
        let panel = UIView(frame: container.bounds)
        panel.backgroundColor = UIColor(white: 0, alpha: 0.85)
        container.addSubview(panel)
        castPanel = panel

        let icon = UIImageView(image: UIImage(named: "cast-on"))
        icon.contentMode = .scaleAspectFit
        panel.addSubview(icon)
        castIcon = icon

        // "Playing on Living Room TV" — CastController.statusText.
        let title = UILabel()
        title.backgroundColor = .clear
        title.textColor = .white
        title.font = UIFont.systemFont(ofSize: 13)
        title.numberOfLines = 2
        panel.addSubview(title)
        castTitleLabel = title

        // Stop casting, top-right.
        let stop = UIButton(type: .custom)
        stop.setImage(UIImage(named: "close"), for: .normal)
        stop.addTarget(self, action: #selector(stopCastTapped), for: .touchUpInside)
        panel.addSubview(stop)
        castStopBtn = stop

        // [back]  ( play/pause )  [forward] across the middle — the TV's transport, large
        // enough to hit without looking. Back/forward skip by the Double-Tap Seek setting.
        let rew = UIButton(type: .custom)
        rew.setImage(UIImage(named: "rewind"), for: .normal)
        rew.addTarget(self, action: #selector(castRewindTapped), for: .touchUpInside)
        panel.addSubview(rew)
        castRewindBtn = rew

        let pp = UIButton(type: .custom)
        pp.backgroundColor = Theme.accent.withAlphaComponent(0.9)
        pp.setImage(UIImage(named: "pause"), for: .normal)
        pp.addTarget(self, action: #selector(castTogglePlayPause), for: .touchUpInside)
        panel.addSubview(pp)
        castPlayPauseBtn = pp

        let fwd = UIButton(type: .custom)
        fwd.setImage(UIImage(named: "forward"), for: .normal)
        fwd.addTarget(self, action: #selector(castForwardTapped), for: .touchUpInside)
        panel.addSubview(fwd)
        castForwardBtn = fwd

        // Stands in for the play button while the TV is connecting or loading.
        let spin = UIActivityIndicatorView(style: .whiteLarge)
        spin.hidesWhenStopped = true
        spin.isUserInteractionEnabled = false
        panel.addSubview(spin)
        castPanelSpinner = spin

        // TV volume.
        let volIcon = UIImageView(image: UIImage(named: "volume"))
        volIcon.contentMode = .scaleAspectFit
        panel.addSubview(volIcon)
        castVolumeIcon = volIcon

        let vol = UISlider()
        vol.minimumValue = 0
        vol.maximumValue = 1
        vol.minimumTrackTintColor = UIColor(white: 0.85, alpha: 1)
        vol.addTarget(self, action: #selector(castVolumeTouchDown), for: .touchDown)
        vol.addTarget(self, action: #selector(castVolumeTouchUp), for: [.touchUpInside, .touchUpOutside])
        panel.addSubview(vol)
        castVolume = vol

        // Bottom bar: [cur] ==slider== [dur]
        let bar = UIView()
        bar.backgroundColor = UIColor(white: 0, alpha: 0.4)
        panel.addSubview(bar)
        castBar = bar

        let cur = UILabel()
        cur.backgroundColor = .clear
        cur.textColor = .white
        cur.font = UIFont.systemFont(ofSize: 11)
        cur.textAlignment = .left
        cur.text = "0:00"
        bar.addSubview(cur)
        castCurLabel = cur

        let dur = UILabel()
        dur.backgroundColor = .clear
        dur.textColor = .white
        dur.font = UIFont.systemFont(ofSize: 11)
        dur.textAlignment = .right
        dur.text = "0:00"
        bar.addSubview(dur)
        castDurLabel = dur

        let sl = UISlider()
        sl.minimumValue = 0
        sl.maximumValue = 1
        sl.value = 0
        sl.minimumTrackTintColor = Theme.accent
        sl.addTarget(self, action: #selector(castScrubChanged), for: .valueChanged)
        sl.addTarget(self, action: #selector(castScrubTouchDown), for: .touchDown)
        sl.addTarget(self, action: #selector(castScrubTouchUp), for: [.touchUpInside, .touchUpOutside])
        bar.addSubview(sl)
        castScrubber = sl

        layoutCastPanel()
    }

    // Frames from the container's current size (the iPad build reflows on rotation). On a
    // 320pt iPhone the panel is 180pt tall: header 0-44, transport 48-104, volume 108-138,
    // bar 140-180.
    private func layoutCastPanel() {
        guard let panel = castPanel, let container = videoContainer else { return }
        panel.frame = container.bounds
        let w = panel.bounds.width
        let h = panel.bounds.height
        let barH: CGFloat = 40
        // As wide as the player bar's: "10:15:32" is 42.8pt at 11pt, and a 10-hour video
        // on the TV would otherwise read "10:15:…".
        let timeW: CGFloat = 46
        let inset: CGFloat = 12

        castIcon?.frame = CGRect(x: 12, y: 10, width: 24, height: 24)
        castTitleLabel?.frame = CGRect(x: 44, y: 4, width: w - 44 - 48, height: 36)
        castStopBtn?.frame = CGRect(x: w - 44, y: 0, width: 44, height: 44)

        let cy = floor((44 + (h - barH - 36)) / 2)
        let ppSize: CGFloat = 56
        castPlayPauseBtn?.frame = CGRect(x: (w - ppSize) / 2, y: cy - ppSize / 2, width: ppSize, height: ppSize)
        castPlayPauseBtn?.layer.cornerRadius = ppSize / 2
        castPanelSpinner?.center = CGPoint(x: w / 2, y: cy)
        castRewindBtn?.frame = CGRect(x: w / 2 - ppSize / 2 - 24 - 44, y: cy - 22, width: 44, height: 44)
        castForwardBtn?.frame = CGRect(x: w / 2 + ppSize / 2 + 24, y: cy - 22, width: 44, height: 44)

        let volY = h - barH - 32
        castVolumeIcon?.frame = CGRect(x: 12, y: volY + 4, width: 20, height: 20)
        castVolume?.frame = CGRect(x: 44, y: volY, width: w - 44 - 16, height: 28)

        // Times hug the panel's edges (same 12pt margin as the icon and volume row); the slider
        // is bled outward by its thumb inset, as in layoutControls, so the track stops just
        // short of each label instead of running into "10:00".
        castBar?.frame = CGRect(x: 0, y: h - barH, width: w, height: barH)
        castCurLabel?.frame = CGRect(x: inset, y: 0, width: timeW, height: barH)
        castDurLabel?.frame = CGRect(x: w - inset - timeW, y: 0, width: timeW, height: barH)
        let thumbInset: CGFloat = 12
        let edge = inset + timeW + 6
        castScrubber?.frame = CGRect(x: edge - thumbInset, y: 0,
                                     width: w - edge * 2 + thumbInset * 2, height: barH)
    }

    private func refreshCastPanel() {
        guard castPanel != nil else { return }
        castTitleLabel?.text = cast.statusText
        let busy = cast.state == .connecting || cast.state == .reconnecting || cast.phase == .loading
        if busy {
            castPanelSpinner?.startAnimating()
            castPlayPauseBtn?.isHidden = true
        } else {
            castPanelSpinner?.stopAnimating()
            castPlayPauseBtn?.isHidden = false
            castPlayPauseBtn?.setImage(UIImage(named: cast.isPlaying ? "pause" : "play"), for: .normal)
        }
        let canSeek = !busy && cast.phase != .finished && cast.phase != .failed
        castRewindBtn?.isEnabled = canSeek
        castForwardBtn?.isEnabled = canSeek
        castScrubber?.isEnabled = canSeek && cast.duration > 0

        let dur = cast.duration
        castDurLabel?.text = clockText(dur)
        if !castIsScrubbing {
            castCurLabel?.text = clockText(cast.position)
            castScrubber?.value = dur > 0 ? Float(cast.position / dur) : 0
        }
        if !castVolumeDragging {
            castVolume?.isEnabled = cast.volume >= 0
            castVolume?.value = Float(max(0, cast.volume))
        }
    }

    @objc private func castTogglePlayPause() {
        cast.togglePlayPause()
    }

    @objc private func castRewindTapped() { cast.seek(by: -Double(AppSettings.seekStepSeconds)) }
    @objc private func castForwardTapped() { cast.seek(by: Double(AppSettings.seekStepSeconds)) }

    @objc private func castScrubTouchDown() { castIsScrubbing = true }

    @objc private func castScrubChanged() {
        guard cast.duration > 0, let v = castScrubber?.value else { return }
        castCurLabel?.text = clockText(Double(v) * cast.duration)
    }

    @objc private func castScrubTouchUp() {
        castIsScrubbing = false
        guard cast.duration > 0, let v = castScrubber?.value else { return }
        cast.seek(to: Double(v) * cast.duration)
    }

    @objc private func castVolumeTouchDown() { castVolumeDragging = true }

    // Sent on release only: each change is a round trip to the TV.
    @objc private func castVolumeTouchUp() {
        castVolumeDragging = false
        if let v = castVolume?.value { cast.setVolume(Double(v)) }
    }

    // MARK: - Playback controls UI

    // A 40px control bar pinned to the bottom of the video area: play/pause, elapsed
    // time, scrubber, total time. Hidden until playback begins.
    private func buildControls(width w: CGFloat, videoHeight videoH: CGFloat, in container: UIView) {
        let barH: CGFloat = 40
        let bar = UIView(frame: CGRect(x: 0, y: videoH - barH, width: w, height: barH))
        bar.backgroundColor = UIColor(white: 0, alpha: 0.45)
        bar.isHidden = true
        container.addSubview(bar)
        controlsView = bar

        let pp = UIButton(type: .custom)
        pp.frame = CGRect(x: 0, y: 0, width: 40, height: barH)
        pp.setImage(UIImage(named: "pause"), for: .normal)
        pp.addTarget(self, action: #selector(togglePlayPause), for: .touchUpInside)
        bar.addSubview(pp)
        playPauseBtn = pp

        // Next — shown by layoutControls only in a playlist, and only on a bar wide enough.
        let nx = UIButton(type: .custom)
        nx.setImage(UIImage(named: "next"), for: .normal)
        nx.addTarget(self, action: #selector(nextTapped), for: .touchUpInside)
        nx.isHidden = true
        bar.addSubview(nx)
        nextBtn = nx

        // Elapsed time. Frame and alignment come from layoutControls (centered under an hour,
        // left-aligned against the play button from an hour).
        // 10pt, not 11: "1:19:28" at 11pt filled its 46pt column and ran into the slider.
        let cur = UILabel()
        cur.backgroundColor = .clear
        cur.textColor = .white
        cur.font = UIFont.systemFont(ofSize: 10)
        cur.textAlignment = .left
        cur.text = "0:00"
        bar.addSubview(cur)
        currentTimeLabel = cur

        // Total time — mirrors the left (right-aligned against the settings button from an hour).
        let dur = UILabel()
        dur.backgroundColor = .clear
        dur.textColor = .white
        dur.font = UIFont.systemFont(ofSize: 10)
        dur.textAlignment = .right
        dur.text = "0:00"
        bar.addSubview(dur)
        durationLabel = dur

        let tag = UILabel()
        tag.backgroundColor = Theme.accent
        tag.textColor = .white
        tag.font = VideoRowCell.durationFont
        tag.textAlignment = .center
        tag.text = "  LIVE  "
        tag.layer.cornerRadius = 3
        tag.clipsToBounds = true   // rounded and clipped, so rasterized as the list badges are
        tag.layer.shouldRasterize = true
        tag.layer.rasterizationScale = UIScreen.main.scale
        tag.isHidden = true
        bar.addSubview(tag)
        liveTag = tag

        let sl = UISlider()
        sl.minimumValue = 0
        sl.maximumValue = 1
        sl.value = 0
        sl.minimumTrackTintColor = Theme.accent
        sl.addTarget(self, action: #selector(scrubChanged), for: .valueChanged)
        sl.addTarget(self, action: #selector(scrubTouchDown), for: .touchDown)
        sl.addTarget(self, action: #selector(scrubTouchUp), for: [.touchUpInside, .touchUpOutside])
        bar.addSubview(sl)
        scrubber = sl

        let fs = UIButton(type: .custom)
        fs.setImage(UIImage(named: "fullscreen"), for: .normal)
        fs.addTarget(self, action: #selector(fullscreenTapped), for: .touchUpInside)
        bar.addSubview(fs)
        fsButton = fs

        // Settings button — opens the quality + captions sheet. Left of the fullscreen button.
        // A gear, not an "hd" glyph: the sheet now hosts captions as well as quality.
        let hd = UIButton(type: .custom)
        hd.setImage(UIImage(named: "gear"), for: .normal)
        hd.addTarget(self, action: #selector(hdTapped), for: .touchUpInside)
        bar.addSubview(hd)
        hdBtn = hd

        layoutControls(width: w)
    }

    // Position the control bar's children for a given bar width (bar frame set by caller).
    // Layout: [play 36]([next 36])[cur 46] ===slider=== [dur 46][hd 36][fullscreen 36]
    // (Cast is not here: it sits beside Download, reachable before anything has played.)
    // Times: under an hour ("12:34") they are centered between the button's icon and the
    // slider; from an hour ("1:19:28", which nearly fills the column) they are left/right-
    // aligned against the buttons instead. Decided per video by its duration (timesShowHours),
    // so a long video's "0:35" doesn't jump sideways when playback crosses 1:00:00.
    // Next appears only from minBarWidthForNext up — landscape fullscreen, or iPad — because
    // the inline bar on a 320pt iPhone leaves the slider 120pt, and one more button cuts it to
    // 84. There the Up next row under the video does the job.
    private static let minBarWidthForNext: CGFloat = 400

    private func layoutControls(width w: CGFloat) {
        controlsLayoutWidth = w
        let barH: CGFloat = 40
        let btnW: CGFloat = 36
        let timeW: CGFloat = 46
        let showNext = w >= VideoPlayerVC.minBarWidthForNext && sp.nextInQueue(after: video.id) != nil
        let nextW: CGFloat = showNext ? btnW : 0
        // The times sit timeNudge pt into the empty padding of the button beside them (24pt
        // icons in 36pt buttons leave 6pt each side). On the iOS 5 emulator the slider's
        // track/thumb run ~11pt into the time columns (see thumbInset below), so "1:19:28"
        // was ~1pt from the track while ~10pt from the play icon; this evens the two gaps
        // out without shortening the slider. Labels take no touches, so the overlap leaves
        // the buttons' tap areas unchanged.
        let timeNudge: CGFloat = 4
        playPauseBtn?.frame = CGRect(x: 0, y: 0, width: btnW, height: barH)
        nextBtn?.frame = CGRect(x: btnW, y: 0, width: btnW, height: barH)
        nextBtn?.isHidden = !showNext
        fsButton?.frame = CGRect(x: w - btnW, y: 0, width: btnW, height: barH)
        hdBtn?.frame = CGRect(x: w - btnW * 2, y: 0, width: btnW, height: barH)
        let leftEdge = btnW + nextW + timeW
        let rightEdge = btnW * 2 + timeW
        // A UISlider reserves ~half its thumb width of empty space at each end of its frame
        // before the visible track begins, so the track looks like it has more padding than
        // the tight play/time gaps. Bleed the slider frame outward by that inset so the
        // visible track lines up with the time-label edges (matching the rest of the bar).
        let thumbInset: CGFloat = 12
        scrubber?.frame = CGRect(x: leftEdge - thumbInset, y: 0,
                                 width: (w - leftEdge - rightEdge) + thumbInset * 2, height: barH)
        if timesShowHours {
            currentTimeLabel?.textAlignment = .left
            currentTimeLabel?.frame = CGRect(x: btnW + nextW - timeNudge, y: 0, width: timeW, height: barH)
            durationLabel?.textAlignment = .right
            durationLabel?.frame = CGRect(x: w - btnW * 2 - timeW + timeNudge, y: 0, width: timeW, height: barH)
        } else {
            // The column runs from the button's icon edge (24pt icons in 36pt buttons: 6pt in)
            // to the slider frame's edge, which on the iOS 5 emulator is where the track
            // starts — so centering in it centers the time between icon and track. 40pt wide,
            // room for "59:59" with space to spare.
            let iconPad: CGFloat = 6
            let colW = timeW - thumbInset + iconPad
            currentTimeLabel?.textAlignment = .center
            currentTimeLabel?.frame = CGRect(x: btnW + nextW - iconPad, y: 0, width: colW, height: barH)
            durationLabel?.textAlignment = .center
            durationLabel?.frame = CGRect(x: w - rightEdge + thumbInset, y: 0, width: colW, height: barH)
        }

        // A stream on air: no slider and no times, the LIVE tag after the play (or next) button.
        let live = isLiveVideo
        controlsLaidOutLive = live
        scrubber?.isHidden = live
        currentTimeLabel?.isHidden = live
        durationLabel?.isHidden = live
        liveTag?.isHidden = !live
        if live, let tag = liveTag {
            tag.sizeToFit()
            let tagH: CGFloat = 16
            tag.frame = CGRect(x: btnW + nextW + 4, y: floor((barH - tagH) / 2),
                               width: tag.bounds.width, height: tagH)
        }
    }

    // This page's video is a stream on air — its answer carries the
    // live playlist, or it is the live stream the player is on (a page reopened from the mini
    // bar, before its answer is back).
    private var isLiveVideo: Bool {
        return streams.contains(where: { $0.itag == StreamTiers.liveHLS })
            || (sp.isActive(video.id) && sp.isLiveStream)
    }

    private func showSpinner() { spinner?.startAnimating() }
    private func hideSpinner() { spinner?.stopAnimating() }

    private func showControls() {
        // The bar may have been laid out before the page knew the video was live.
        if isLiveVideo != controlsLaidOutLive, controlsLayoutWidth > 0 { layoutControls(width: controlsLayoutWidth) }
        controlsView?.isHidden = false
        syncPlayPauseIcon()
        updateProgress()
        startProgressTimer()
        armControlsHideTimer()
    }

    // Hide the control bar (and stop the 0.5s progress ticker while hidden — a net perf win,
    // no need to update a bar nobody can see). Called by the auto-hide timer / tap toggle.
    private func hideControls() {
        controlsView?.isHidden = true
        stopProgressTimer()
    }

    // Toggle the bar on a tap anywhere on the video (only while a video is loaded and not
    // casting — the cast panel has its own controls). Not hidden at the end of the video: it
    // carries the replay, and its progress ticker is what takes the replay arrow away again
    // (syncReplayButton) when the video is restarted from elsewhere.
    @objc private func videoAreaTapped() {
        guard sp.isActive(video.id), !cast.isCasting(video.id) else { return }
        if controlsView?.isHidden ?? true {
            showControls()
        } else if !sp.isFinished {
            hideControls()
        }
    }

    // Double-tap left/right → skip back/forward by the Double-Tap Seek setting, with a fading
    // on-screen indicator. Read at tap time, so a change made in Settings applies to a page
    // that is already open underneath it.
    @objc private func seekBackwardTapped() {
        // No seeking in a stream on air: there is no timeline to land on.
        guard sp.isActive(video.id), !cast.isCasting(video.id), !isLiveVideo else { return }
        let step = AppSettings.seekStepSeconds
        sp.seek(bySeconds: -Double(step))
        showSeekIndicator(forward: false, seconds: step)
        showControls()
    }

    @objc private func seekForwardTapped() {
        // No seeking in a stream on air: there is no timeline to land on.
        guard sp.isActive(video.id), !cast.isCasting(video.id), !isLiveVideo else { return }
        let step = AppSettings.seekStepSeconds
        sp.seek(bySeconds: Double(step))
        showSeekIndicator(forward: true, seconds: step)
        showControls()
    }

    // Hold on the video → 2x until the finger lifts, back to the chosen speed after. Offered
    // only while this page's video is playing here, not on the TV; VideoPlayer.canBoost has
    // the rest (on iOS 5/6 an HD stream or download refuses any speed, so there it is not
    // even tried). Asked once per touch, at touch-down: when it says no, the touch is handled
    // exactly as before the hold existed.
    private func canHoldToBoost() -> Bool {
        guard sp.isActive(video.id), !cast.isCasting(video.id) else { return false }
        return sp.canBoost || (mp4Candidate != nil && mp4Readiness().isReady && sp.isPlaying)
    }

    // Called half a second into the hold; false leaves the touch an ordinary (slow) tap.
    // Experiment: on an HD stream that has to move to the MP4 route first, the hold starts that
    // move — the pill shows straight away, the 2x once the MP4 plays.
    private func holdBegan() -> Bool {
        guard canHoldToBoost() else { return false }
        var pending = false
        if !sp.canBoost {
            guard switchToMP4(rate: nil, boost: true) else { return false }
            pending = true
        } else if !sp.beginBoost() {
            return false
        }
        boostOwned = true
        showBoostPill(pending: pending)
        return true
    }

    // Finger lifted, touch cancelled, or the page going away. Safe to call twice.
    private func holdEnded() {
        if boostOwned {
            boostOwned = false
            sp.endBoost()
        }
        hideBoostPill()
    }

    // "2x" + the forward arrow on a small dark plate, top centre of the video. Hosted like the
    // seek plate (fullscreen overlay when active), and re-hosted when fullscreen toggles.
    // `pending`: a spinner in the arrow's place (see boostPillPending); nil keeps what it was.
    private func showBoostPill(pending: Bool? = nil) {
        if let p = pending { boostPillPending = p }
        boostPill?.removeFromSuperview()
        boostPill = nil
        guard let host = fsOverlay ?? videoContainer else { return }
        let pw: CGFloat = 64, ph: CGFloat = 28
        let pill = UIView(frame: CGRect(x: floor((host.bounds.width - pw) / 2), y: 10, width: pw, height: ph))
        pill.backgroundColor = UIColor(white: 0, alpha: 0.6)
        pill.layer.cornerRadius = ph / 2
        pill.isUserInteractionEnabled = false

        let lbl = UILabel(frame: CGRect(x: 8, y: 0, width: 26, height: ph))
        lbl.backgroundColor = .clear
        lbl.textColor = .white
        lbl.font = UIFont.boldSystemFont(ofSize: 13)
        lbl.textAlignment = .right
        lbl.text = "2x"
        pill.addSubview(lbl)

        if boostPillPending {
            let spin = UIActivityIndicatorView(style: .white)
            spin.isUserInteractionEnabled = false
            spin.center = CGPoint(x: 46, y: ph / 2)
            spin.transform = CGAffineTransform(scaleX: 0.75, y: 0.75)
            spin.startAnimating()
            pill.addSubview(spin)
        } else {
            let iv = UIImageView(image: UIImage(named: "forward"))
            iv.contentMode = .scaleAspectFit
            iv.frame = CGRect(x: 38, y: (ph - 16) / 2, width: 16, height: 16)
            pill.addSubview(iv)
        }

        host.addSubview(pill)
        boostPill = pill
    }

    private func hideBoostPill() {
        boostPill?.removeFromSuperview()
        boostPill = nil
        boostPillPending = false
    }

    // A ~96pt rounded plate on the left/right of the video showing the rewind/forward
    // glyph + the step ("15s"), fading in then out. Hosted in the fullscreen overlay when
    // active so it follows rotation, else in the video container.
    private func showSeekIndicator(forward: Bool, seconds: Int) {
        guard let host = fsOverlay ?? videoContainer else { return }
        seekIndicator?.removeFromSuperview()

        let size: CGFloat = 96
        let cont = UIView()
        cont.backgroundColor = UIColor(white: 0, alpha: 0.6)
        cont.layer.cornerRadius = size / 2
        let cx = forward ? host.bounds.width * 0.75 : host.bounds.width * 0.25
        let cy = host.bounds.height / 2
        cont.frame = CGRect(x: cx - size / 2, y: cy - size / 2, width: size, height: size)

        let iv = UIImageView(image: UIImage(named: forward ? "forward" : "rewind"))
        iv.contentMode = .scaleAspectFit
        iv.frame = CGRect(x: (size - 32) / 2, y: 20, width: 32, height: 32)
        cont.addSubview(iv)

        let lbl = UILabel(frame: CGRect(x: 0, y: 54, width: size, height: 20))
        lbl.backgroundColor = .clear
        lbl.textColor = .white
        lbl.font = UIFont.boldSystemFont(ofSize: 13)
        lbl.textAlignment = .center
        lbl.text = "\(seconds)s"
        cont.addSubview(lbl)

        host.addSubview(cont)
        seekIndicator = cont

        cont.alpha = 0
        UIView.animate(withDuration: 0.15, animations: { cont.alpha = 1 }, completion: { _ in
            UIView.animate(withDuration: 0.35, delay: 0.3, options: [], animations: {
                cont.alpha = 0
            }, completion: { [weak self] _ in
                cont.removeFromSuperview()
                if self?.seekIndicator === cont { self?.seekIndicator = nil }
            })
        })
    }

    // Arm a one-shot 5s timer to auto-hide the controls. Stays visible while PAUSED
    // (re-arming does nothing when paused) so a paused user isn't left with a bare frame.
    private func armControlsHideTimer() {
        cancelControlsHideTimer()
        guard sp.isPlaying else { return }
        let t = Timer(timeInterval: 5.0, target: BlockTarget { [weak self] in
            self?.hideControls()
        }, selector: #selector(BlockTarget.fire), userInfo: nil, repeats: false)
        RunLoop.main.add(t, forMode: .common)
        objc_setAssociatedObject(self, &controlsHideKey, t, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    private func cancelControlsHideTimer() {
        if let t = objc_getAssociatedObject(self, &controlsHideKey) as? Timer { t.invalidate() }
        objc_setAssociatedObject(self, &controlsHideKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    private func startProgressTimer() {
        if let t = objc_getAssociatedObject(self, &progressTimerKey) as? Timer { t.invalidate() }
        let t = Timer(timeInterval: 0.5, target: BlockTarget { [weak self] in
            self?.updateProgress()
        }, selector: #selector(BlockTarget.fire), userInfo: nil, repeats: true)
        RunLoop.main.add(t, forMode: .common)
        objc_setAssociatedObject(self, &progressTimerKey, t, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    private func stopProgressTimer() {
        if let t = objc_getAssociatedObject(self, &progressTimerKey) as? Timer { t.invalidate() }
        objc_setAssociatedObject(self, &progressTimerKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    private func updateProgress() {
        syncReplayButton()
        guard sp.isReady else { return }
        let dur = sp.durationSeconds
        let cur = sp.currentSeconds
        guard dur > 0 else { return }
        durationLabel?.text = clockText(dur)
        // Same threshold as clockText's hours form (Int truncation: dur >= 3600 <=> Int(dur) >= 3600).
        let hours = dur >= 3600
        if hours != timesShowHours {
            timesShowHours = hours
            if controlsLayoutWidth > 0 { layoutControls(width: controlsLayoutWidth) }
        }
        if !isScrubbing {
            scrubber?.value = Float(cur / dur)
            currentTimeLabel?.text = clockText(cur)
        }
        // Keep button glyph in sync with actual rate.
        syncPlayPauseIcon()
    }

    // Pause while playing. At the end of the video a replay arrow, since play starts it over
    // (VideoPlayer.play); otherwise play.
    private func syncPlayPauseIcon() {
        let name = sp.isPlaying ? "pause" : (sp.isFinished ? "replay" : "play")
        playPauseBtn?.setImage(UIImage(named: name), for: .normal)
    }

    @objc private func togglePlayPause() {
        sp.togglePlayPause()   // at the end of the video, this is the replay
        syncPlayPauseIcon()
        syncReplayButton()
        // Re-arm the auto-hide (arms only if now playing; stays visible if now paused).
        armControlsHideTimer()
    }

    @objc private func scrubTouchDown() {
        isScrubbing = true
        cancelControlsHideTimer()   // don't hide the bar mid-scrub
    }

    @objc private func scrubChanged() {
        let dur = sp.durationSeconds
        guard dur > 0, let v = scrubber?.value else { return }
        currentTimeLabel?.text = clockText(Double(v) * dur)
    }

    @objc private func scrubTouchUp() {
        if let v = scrubber?.value { sp.seek(toFraction: Double(v)) }
        isScrubbing = false
        armControlsHideTimer()
    }

    // MARK: - Stream loading

    // updateStatus == false when called purely to fetch the description while playback
    // is already live (reopened from the mini bar) — leaves the status label untouched.
    // reuse == true accepts the player's recent answer for this video (YoutubeAPI.getStreams);
    // only for a video already playing from it, never for a retry after a failure.
    private func loadStreams(updateStatus: Bool = true, reuse: Bool = false,
                             completion: (() -> Void)? = nil) {
        didRequestStreams = true
        // Already downloaded — no network needed, play offline.
        if DownloadManager.isDownloaded(video.id) {
            if updateStatus {
                statusLabel?.text = "Downloaded \u{2022} tap to play"
                statusLabel?.isHidden = false
            }
            // Captions saved with the download: the only way a downloaded video has any,
            // since this path never reaches getStreams. Empty for one downloaded before
            // captions were saved, which simply shows no CC row — as it always did.
            captionTracks = Captions.offlineTracks(for: video.id)
            restoreCaptionSelection()
            completion?()
            return
        }

        if updateStatus {
            statusLabel?.text = "Loading..."
            statusLabel?.isHidden = false
        }

        streamsLoading = true
        DebugLog.log("Player", "loadStreams start id=\(video.id) updateStatus=\(updateStatus)")
        let gen = contentGen
        YoutubeAPI.getStreams(videoId: video.id, reuse: reuse) { [weak self] streams, _, desc, failure, captions in
            // An answer for the video before a playlist advance must not land on this one — a
            // reused answer for the new video can arrive first.
            guard let self = self, gen == self.contentGen else { return }
            self.streamsLoading = false
            self.streams = streams
            self.streamsFailure = streams.isEmpty ? failure : ""
            self.captionTracks = captions
            DebugLog.log("Player", "getStreams result id=\(self.video.id) formats=\(streams.count) itags=\(streams.map { $0.itag }) failure=\"\(failure)\"")
            if updateStatus {
                self.statusLabel?.text = streams.isEmpty ? self.noStreamsMessage : self.playHint
            }
            if !desc.isEmpty {
                self.descriptionText = desc
                self.refreshChapters()
                self.relayout()
            }
            self.restoreCaptionSelection()
            self.prefetchMP4Index()
            completion?()
            // A > tap held while this request was in flight. startPlay also reports an empty
            // response, so the held tap ends in either playback or YouTube's reason.
            if self.playWhenStreamsLoad {
                self.playWhenStreamsLoad = false
                DebugLog.log("Player", "id=\(self.video.id) starting held play tap")
                self.startPlay()
            }
            self.loadRelatedIfIdle()
        }
    }

    // Where a play tap will go.
    private var playHint: String {
        guard let d = cast.device, cast.isActive else { return "Tap to play" }
        return "Tap to play on \(d.name)"
    }

    // Shown when the player response has nothing to play. YouTube's own explanation (bot
    // check, purchase required, live not started, region/age gate...) rather than a catch-all.
    private var noStreamsMessage: String {
        return streamsFailure.isEmpty ? "No streams available" : streamsFailure
    }

    // MARK: - Stream selection

    // The muxed stream to play/download/cast directly, or nil when the player response carries
    // none (the IOS fallback client is adaptive-only). Fallbacks are restricted to progressive
    // formats: an adaptive match would be video-only and play silently.
    private func preferredStream() -> VideoStream? {
        // Prefer muxed 360p MP4 (itag 18) — plays on AVPlayer, small, castable.
        return streams.first { $0.itag == StreamTiers.muxed360 }
            ?? streams.first { $0.isProgressive && $0.mimeType.contains("mp4") && !$0.mimeType.contains("av01") }
            ?? streams.first { $0.isProgressive && $0.mimeType.contains("video") }
            ?? streams.first { $0.isProgressive }
    }

    // MARK: - HLS quality selection (>360p via local transmux)

    // The DASH audio track backing every HLS quality. indexEnd > 0 = fMP4 with a sidx head.
    private func audioStreamForHLS() -> VideoStream? {
        return streams.first { $0.itag == StreamTiers.audio && $0.indexEnd > 0 }
    }

    // Video-only H.264 streams the transmux pipeline can serve, ascending quality
    // (480p, 720p, 1080p). Empty when the audio track is missing (no way to mux).
    // 360p (itag 134) joins the list only when the response has no muxed format to play
    // directly — otherwise it would duplicate the sheet's hardcoded "360p" row.
    private func hlsQualityOptions() -> [VideoStream] {
        guard audioStreamForHLS() != nil else { return [] }
        var tags = StreamTiers.h264
        if preferredStream() == nil { tags.insert(StreamTiers.base360, at: 0) }
        return tags.compactMap { tag in
            streams.first { $0.itag == tag && $0.indexEnd > 0 && $0.mimeType.contains("avc1") }
        }
    }

    // Settings > Default Video Quality. Steps DOWN from the user's preferred tier through
    // 720p/480p if the exact match isn't available for this video, so playback still starts
    // at the closest quality instead of falling all the way back to 360p. Returns nil for
    // "auto" (no preference — caller falls through to the normal 360p path unchanged) or when
    // streams haven't loaded yet / no HLS tier at all exists for this video.
    private func defaultQualityStream() -> VideoStream? {
        let pref = AppSettings.defaultQuality
        guard pref != "auto" else { return nil }
        let opts = hlsQualityOptions()
        guard !opts.isEmpty else { return nil }
        let order = StreamTiers.qualityOrder
        guard let startIdx = order.firstIndex(of: pref) else { return nil }
        for key in order[startIdx...] {
            for itag in StreamTiers.itags(forQuality: key) {
                if let s = opts.first(where: { $0.itag == itag }) { return s }
            }
        }
        return nil
    }

    // The "hd" button opens the playback menu: one row per setting, each opening its own
    // submenu (the control bar has no room for separate CC/speed buttons at 320pt, and
    // listing every quality, caption track and speed in one sheet was far too long).
    // Each row shows its current value, so the menu doubles as a status readout.
    @objc private func hdTapped() {
        // Nothing resolved yet means the quality and captions rows can't be populated at all,
        // and the menu would be a lone speed row with no explanation of what's missing.
        guard !streams.isEmpty || !captionTracks.isEmpty else {
            let alert = UIAlertView()
            alert.title = "Playback"
            alert.message = "Still loading streams..."
            alert.addButton(withTitle: "OK")
            alert.cancelButtonIndex = 0
            alert.show()
            return
        }
        // A stream on air has nothing to pick. It plays the Default
        // Quality from Settings (StreamProxy.rewriteLiveMaster), and the speed stays normal
        // (VideoPlayer.isLiveStream says why).
        if streams.contains(where: { $0.itag == StreamTiers.liveHLS }) {
            let note = UIActionSheet()
            note.title = "Live stream: it plays at your Default Quality, \(AppSettings.defaultQualityLabel()), and at normal speed."
            note.cancelButtonIndex = note.addButton(withTitle: "OK")
            showMenu(note)
            return
        }
        qualitySheetIndex = -1
        captionsSheetIndex = -1
        speedSheetIndex = -1
        let sheet = UIActionSheet()
        sheet.delegate = self
        sheet.title = "Playback"
        if !hlsQualityOptions().isEmpty || preferredStream() != nil {
            qualitySheetIndex = sheet.addButton(withTitle: "Quality: \(activeQualityLabel)")
        }
        if !captionTracks.isEmpty {
            captionsSheetIndex = sheet.addButton(withTitle: "Captions: \(currentCaptionLabel())")
        }
        speedSheetIndex = sheet.addButton(withTitle: "Speed: \(currentSpeedLabel())")
        let cancelIdx = sheet.addButton(withTitle: "Cancel")
        sheet.cancelButtonIndex = cancelIdx
        sheet.tag = 4
        showMenu(sheet)
    }

    // Every menu on this page shows through here, as an AppMenu: over the page, or inside the
    // overlay while the video is fullscreen (only the Playback menu and its three submenus can
    // be opened from there). The sheet is never shown; AppMenu explains why, and why the
    // system sheet could not open over fullscreen. Until 2026-11 iOS 8 needed a window of its
    // own above the app for that, kept in step with the overlay through every rotation.
    private func showMenu(_ sheet: UIActionSheet) {
        AppMenu.show(sheet, from: self, in: fsOverlay)
    }

    // MARK: - Quality

    // Second-level sheet: the direct muxed 360p (when the response has one) followed by the
    // transmuxable tiers, current pick check-marked.
    private func showQualitySheet() {
        let opts = hlsQualityOptions()
        pendingHLSStreams = opts
        // Row 0 is the direct muxed 360p only when such a format exists; otherwise every row
        // maps straight onto pendingHLSStreams (whose first entry is then the 360p tier).
        qualitySheetMuxedRow = preferredStream() != nil
        guard !opts.isEmpty || qualitySheetMuxedRow else { return }
        let sheet = UIActionSheet()
        sheet.delegate = self
        sheet.title = "Quality"
        if qualitySheetMuxedRow { sheet.addButton(withTitle: mark("360p")) }
        for s in opts { sheet.addButton(withTitle: mark(qualityLabel(s))) }
        let cancelIdx = sheet.addButton(withTitle: "Cancel")
        sheet.cancelButtonIndex = cancelIdx
        sheet.tag = 7
        showMenu(sheet)
    }

    // YouTube's own qualityLabel already distinguishes the frame rate — the 60fps tiers come
    // back as "720p60"/"1080p60", the 30fps ones as plain "720p" — so the rows need no extra
    // marker of their own, even for a video whose ladder switches frame rate partway up.
    private func qualityLabel(_ s: VideoStream) -> String {
        return s.quality.isEmpty ? "itag \(s.itag)" : s.quality
    }

    // Check-mark prefix for the row matching the current selection.
    private func mark(_ label: String) -> String {
        return (label == activeQualityLabel ? "\u{2713} " : "") + label
    }

    // MARK: - Playback speed

    // The rate lives on the player singleton, so it survives this VC being popped, keeps
    // applying from the mini bar, and carries over to the next video in a playlist. The
    // sheet only reports it. Labels are fixed strings rather than formatted numbers: the
    // 5.1.5 runtime renders Double->Int conversions inside string interpolation as "?".
    private static let speedOptions: [(label: String, rate: Float)] = [
        ("0.5x", 0.5), ("0.75x", 0.75), ("Normal", 1.0), ("1.25x", 1.25), ("1.5x", 1.5), ("2x", 2.0)
    ]

    private func currentSpeedLabel() -> String {
        let r = sp.playbackRate
        return VideoPlayerVC.speedOptions.first(where: { $0.rate == r })?.label ?? "Normal"
    }

    private func showSpeedAlert(_ message: String) {
        let alert = UIAlertView()
        alert.title = "Speed"
        alert.message = message
        alert.addButton(withTitle: "OK")
        alert.cancelButtonIndex = 0
        alert.show()
    }

    // The singleton already put the speed back to Normal by the time this runs — say so, or
    // the menu silently disagreeing with the pick looks like the tap was simply ignored.
    private func handleRateReverted() {
        showSpeedAlert("This stream could not keep up at that speed \u{2022} back to Normal.")
    }

    // MARK: - Experiment: speed on iOS 5/6 HD streams, through the MP4 route

    // An HD stream plays as HLS, which iOS 5/6 will only play at 1.0. With "Play HD as MP4" on,
    // its moofs — the MP4's index — are read in the background from the moment the page knows
    // its streams (prefetchMP4Index), and from its playlist's first request if not by then. A
    // stream whose index is in when it starts (read on the page's opening, from an earlier play,
    // or kept on disk) starts on one progressive MP4 outright (playHLS); one that starts first
    // moves to it by itself once the index is in (switchToMP4), at the same position. The MP4
    // plays at any speed and costs no transmux. Reading the moofs is not optional and not quick
    // — a cold hour of video takes about a minute — so a speed pick that comes earlier waits,
    // saying how far along it is, and a hold is not offered yet.

    // The HD stream playing here when it is that case; nil for everything else (360p, a
    // download, the TV, iOS 7+, the experiment off, or already on the MP4 route).
    private var mp4Candidate: VideoStream? {
        guard AppSettings.mp4SpeedTestEnabled, sp.speedNeedsMP4, sp.isActive(video.id),
              !cast.isCasting(video.id), let itag = activeItag, itag != StreamTiers.muxed360 else { return nil }
        return hlsQualityOptions().first(where: { $0.itag == itag })
    }

    private func mp4Readiness() -> StreamProxy.MP4Readiness {
        guard let v = mp4Candidate, let a = audioStreamForHLS() else { return .unavailable }
        return StreamProxy.shared.mp4Readiness(videoURL: v.url, audioURL: a.url,
                                               videoIndexEnd: v.indexEnd, audioIndexEnd: a.indexEnd)
    }

    // The page's streams are in: read the index of the HD stream a tap would play now, so that by
    // the tap it is often ready. Not for a video already playing here (its own reading is under
    // way), downloaded, or bound for the TV; and StreamProxy never lets it stop the reading for
    // another video being played.
    private func prefetchMP4Index() {
        guard VideoPlayer.mp4RouteWanted, !cast.isActive, !sp.isActive(video.id),
              !DownloadManager.isDownloaded(video.id), let v = hdStreamForTap(),
              let a = audioStreamForHLS() else { return }
        DebugLog.log("Player", "id=\(video.id) itag=\(v.itag) reads the MP4 index on page open")
        StreamProxy.shared.prepareMP4(videoURL: v.url, audioURL: a.url, videoIndexEnd: v.indexEnd,
                                      audioIndexEnd: a.indexEnd, forPlayback: false)
    }

    // The HD stream startPlay would pick right now; nil when it would play 360p.
    private func hdStreamForTap() -> VideoStream? {
        if let itag = activeItag {
            return itag == StreamTiers.muxed360 ? nil : hlsQualityOptions().first(where: { $0.itag == itag })
        }
        return defaultQualityStream()
    }

    // Start (or resume) reading the playing HD stream's moofs, and watch for them to be in. Run
    // whenever a stream turns ready, and when the page comes back over one.
    private func prepareMP4IfNeeded() {
        guard let v = mp4Candidate, let a = audioStreamForHLS() else { return }
        StreamProxy.shared.prepareMP4(videoURL: v.url, audioURL: a.url,
                                      videoIndexEnd: v.indexEnd, audioIndexEnd: a.indexEnd)
        watchMP4()
    }

    // A speed picked while the HD stream is still HLS.
    private func speedViaMP4(rate: Float) {
        switch mp4Readiness() {
        case .ready:
            switchToMP4(rate: rate, boost: false)
        case .preparing(let pct):
            mp4PendingRate = rate
            showMP4Wait(rate, preparing: pct)
            prepareMP4IfNeeded()   // resumes the reading if a stream change stopped it
        case .unavailable:
            showSpeedAlert("This stream only plays at normal speed here.")
        }
    }

    // Move the HD stream to the MP4 route at its current position, taking the speed pick or the
    // hold along. The MP4 loads in a second player behind the playing one and takes over without
    // a gap (VideoPlayer.handOver); only when that cannot start does it reload as before. false
    // when there is nothing to move.
    @discardableResult
    private func switchToMP4(rate: Float?, boost: Bool) -> Bool {
        guard let v = mp4Candidate, let a = audioStreamForHLS() else { return false }
        stopMP4Watch()
        let handing = sp.handOver(rate: rate, boost: boost) {
            StreamProxy.shared.mp4URL(videoURL: v.url, audioURL: a.url, videoIndexEnd: v.indexEnd,
                                      audioIndexEnd: a.indexEnd, supersede: false)
        }
        let why = boost ? "for a hold" : rate.map { "for speed \($0)" } ?? "by itself, prepared"
        DebugLog.log("Player", "id=\(video.id) itag=\(v.itag) moves to the MP4 route at \(Int(sp.currentSeconds))s "
            + why + String(format: " (HLS %.0fs ahead)", sp.bufferedAhead) + (handing ? ", handed over" : ", by a reload"))
        if !handing {
            reloadIntoMP4(v, rate: rate, boost: boost)
        } else if let r = rate {
            showMP4Wait(r)
        }
        return true
    }

    // The way before handovers: a reload at the same position. Also what a handover that gave
    // up falls back to.
    private func reloadIntoMP4(_ v: VideoStream, rate: Float?, boost: Bool) {
        sp.carrySpeedIntoReload(rate: rate, boost: boost)
        playHLS(v, asMP4: true)
    }

    // The MP4 route took over, and the speed with it; or the handover gave up, and the speed it
    // carried goes the old way (a hold's pill keeps its spinner until that reload plays).
    private func handleHandover(ok: Bool, rate: Float?, boost: Bool) {
        stopMP4Wait()
        if ok {
            if boost, boostOwned { showBoostPill(pending: false) }
            return
        }
        guard rate != nil || boost, let v = mp4Candidate else { return }
        reloadIntoMP4(v, rate: rate, boost: boost)
    }

    private var mp4PendingRate: Float?
    private var mp4WatchTimer: Timer?

    // The move by itself waits for this much loaded past the playing position: the HLS stream
    // then plays on through the handover (seek lead plus a long fragment) without fetching.
    private static let mp4SwitchBuffer: Double = 10

    private func watchMP4() {
        guard mp4WatchTimer == nil else { return }
        let t = Timer(timeInterval: 1, target: BlockTarget { [weak self] in self?.mp4WatchTick() },
                      selector: #selector(BlockTarget.fire), userInfo: nil, repeats: true)
        RunLoop.main.add(t, forMode: .common)
        mp4WatchTimer = t
    }

    // Once a second while the stream is still HLS. A speed pick waiting goes as soon as the file
    // is laid out; otherwise the move waits for plain playback with some buffer, then happens.
    private func mp4WatchTick() {
        guard mp4Candidate != nil else { stopMP4Watch(); return }
        switch mp4Readiness() {
        case .ready:
            if let rate = mp4PendingRate {
                switchToMP4(rate: rate, boost: false)
            } else if sp.isPlaying, !sp.isHandingOver, sp.bufferedAhead >= VideoPlayerVC.mp4SwitchBuffer {
                switchToMP4(rate: nil, boost: false)
            }
        case .preparing(let pct):
            if let rate = mp4PendingRate { showMP4Wait(rate, preparing: pct) }
        case .unavailable:
            let waiting = mp4PendingRate != nil
            stopMP4Watch()
            if waiting { showSpeedAlert("This stream only plays at normal speed here.") }
        }
    }

    // While the moofs are read (`preparing`), or the handover runs.
    private func showMP4Wait(_ rate: Float, preparing pct: Int? = nil) {
        let label = VideoPlayerVC.speedOptions.first(where: { $0.rate == rate })?.label ?? "Speed"
        statusLabel?.text = "\(label) in a moment" + (pct.map { " \u{2022} preparing \($0)%" } ?? "")
        statusLabel?.isHidden = false
    }

    // Drop a pick still waiting, and the message of that or of a handover. Safe to call when
    // nothing waits.
    private func stopMP4Wait() {
        mp4PendingRate = nil
        if statusLabel?.text?.contains("in a moment") == true { statusLabel?.isHidden = true }
    }

    // Stop watching altogether: the stream is moving, has moved, or the page goes.
    private func stopMP4Watch() {
        mp4WatchTimer?.invalidate()
        mp4WatchTimer = nil
        stopMP4Wait()
    }

    // Second-level sheet, same shape as the captions one: current pick check-marked.
    private func showSpeedSheet() {
        let current = sp.playbackRate
        let sheet = UIActionSheet()
        sheet.delegate = self
        sheet.title = "Speed"
        for o in VideoPlayerVC.speedOptions {
            sheet.addButton(withTitle: (o.rate == current ? "\u{2713} " : "") + o.label)
        }
        let cancelIdx = sheet.addButton(withTitle: "Cancel")
        sheet.cancelButtonIndex = cancelIdx
        sheet.tag = 6
        showMenu(sheet)
    }

    // MARK: - Captions

    private func currentCaptionLabel() -> String {
        guard activeCaptionIndex >= 0, activeCaptionIndex < captionTracks.count else { return "Off" }
        return captionTracks[activeCaptionIndex].name
    }

    // Second-level sheet listing Off + every available track, current pick check-marked.
    private func showCaptionSheet() {
        guard !captionTracks.isEmpty else { return }
        let sheet = UIActionSheet()
        sheet.delegate = self
        sheet.title = "Captions"
        sheet.addButton(withTitle: (activeCaptionIndex < 0 ? "\u{2713} " : "") + "Off")
        for (i, t) in captionTracks.enumerated() {
            sheet.addButton(withTitle: (i == activeCaptionIndex ? "\u{2713} " : "") + t.name)
        }
        let cancelIdx = sheet.addButton(withTitle: "Cancel")
        sheet.cancelButtonIndex = cancelIdx
        sheet.tag = 5
        showMenu(sheet)
    }

    // Re-apply the track held by the singleton. This VC is built from scratch every time the
    // player is reopened (mini bar, history, a second tap on the same video), so without this
    // the captions the viewer turned on come back off. Runs once the refetched track list is
    // in; the cached cues are reused when they are still the right ones. With nothing chosen
    // for this video yet, the Settings caption language gets its turn.
    private func restoreCaptionSelection() {
        guard activeCaptionIndex < 0, !captionTracks.isEmpty else { return }
        if sp.isActive(video.id), let key = sp.activeCaptionKey {
            // "" = turned off by hand for this video, which the Settings language must not undo.
            guard let index = captionTracks.firstIndex(where: { $0.key == key }) else { return }
            guard !sp.activeCaptionCues.isEmpty else {
                selectCaption(index)   // picked, but the transcript never finished loading
                return
            }
            activeCaptionIndex = index
            captionCues = sp.activeCaptionCues
            captionCueIndex = -1
            ensureCaptionPlate()
            startCaptionTimer()
            return
        }
        // Captions are not cast, so on the TV this would fetch a transcript nobody sees.
        guard !cast.isCasting(video.id), let index = preferredCaptionIndex() else { return }
        selectCaption(index, quiet: true)
    }

    // The track the Settings caption language turns on by itself: that language's human-made
    // track, else its auto-generated one, else none — the video simply plays without captions.
    private func preferredCaptionIndex() -> Int? {
        let lang = AppSettings.captionLanguage
        guard lang != "off" else { return nil }
        let hits = captionTracks.indices.filter { Captions.primaryLanguage(captionTracks[$0].languageCode) == lang }
        let pick = hits.first { !captionTracks[$0].isASR } ?? hits.first
        DebugLog.log("Captions", "default lang=\(lang) tracks=\(captionTracks.map { $0.key }) "
            + "pick=\(pick.map { captionTracks[$0].key } ?? "none")")
        return pick
    }

    // index < 0 turns captions off; otherwise fetch + parse the track, then start ticking.
    // quiet == true when the Settings caption language picked the track: a failure then just
    // leaves captions off instead of raising an alert nobody asked for.
    //
    // The singleton only hears about the video it is playing. The Settings language picks
    // before the play tap, while the mini bar may still be playing another video — writing the
    // pick there would turn captions on for THAT one. captionTick hands it over once this
    // video plays.
    private func selectCaption(_ index: Int, quiet: Bool = false) {
        captionCueIndex = -1
        captionLabel?.text = ""
        captionPlate?.isHidden = true
        let owns = sp.isActive(video.id)
        guard index >= 0, index < captionTracks.count else {
            activeCaptionIndex = -1
            captionCues = []
            if owns {
                sp.activeCaptionKey = ""   // off on purpose — see restoreCaptionSelection
                sp.activeCaptionCues = []
            }
            stopCaptionTimer()
            return
        }
        activeCaptionIndex = index
        captionCues = []
        let track = captionTracks[index]
        if owns {
            sp.activeCaptionKey = track.key
            sp.activeCaptionCues = []
        }
        Captions.load(track, videoId: video.id) { [weak self] cues in
            guard let self = self else { return }
            // A newer pick (or an auto-advance) may have landed while this was in flight.
            // Compare the KEY, not baseUrl: offline tracks all carry an empty baseUrl, which
            // would make every row look like the selected one.
            guard self.activeCaptionIndex >= 0, self.activeCaptionIndex < self.captionTracks.count,
                  self.captionTracks[self.activeCaptionIndex].key == track.key else { return }
            let held = self.sp.isActive(self.video.id) && self.sp.activeCaptionKey == track.key
            self.captionCues = cues
            if held { self.sp.activeCaptionCues = cues }
            if cues.isEmpty {
                self.activeCaptionIndex = -1
                if held { self.sp.activeCaptionKey = nil }
                self.stopCaptionTimer()
                guard !quiet else { return }
                let alert = UIAlertView()
                alert.title = "Captions"
                alert.message = "Could not load \(track.name)."
                alert.addButton(withTitle: "OK")
                alert.cancelButtonIndex = 0
                alert.show()
                return
            }
            self.ensureCaptionPlate()
            self.startCaptionTimer()
        }
    }

    // Translucent plate + label, hosted in whichever view currently shows the video so it
    // rides into fullscreen (same host rule as the seek indicator). Non-interactive so it
    // never steals taps from the tap-catcher underneath.
    private func ensureCaptionPlate() {
        guard let host = fsOverlay ?? videoContainer else { return }
        if captionPlate == nil {
            let plate = UIView()
            plate.backgroundColor = UIColor(white: 0, alpha: 0.6)
            plate.layer.cornerRadius = 4
            plate.isUserInteractionEnabled = false
            plate.isHidden = true
            captionPlate = plate

            let lbl = UILabel()
            lbl.backgroundColor = .clear     // iOS 6 defaults UILabel backgrounds to WHITE
            lbl.textColor = .white
            lbl.font = UIFont.boldSystemFont(ofSize: AppSettings.captionFontSize(hostWidth: host.bounds.width))
            lbl.textAlignment = .center
            lbl.numberOfLines = 3
            plate.addSubview(lbl)
            captionLabel = lbl
        }
        if captionPlate?.superview !== host {
            captionPlate.map { host.addSubview($0) }
        }
        host.bringSubviewToFront(captionPlate!)
        layoutCaptionPlate()
    }

    // Bottom-centered, above the 40pt control bar, sized to the current line.
    private func layoutCaptionPlate() {
        guard let plate = captionPlate, let lbl = captionLabel,
              let host = fsOverlay ?? videoContainer else { return }
        let text = lbl.text ?? ""
        guard !text.isEmpty, !cast.isCasting(video.id) else { plate.isHidden = true; return }
        // Re-read the setting here rather than only at creation: the plate outlives a trip to
        // Settings, and under "auto" the size also has to follow the host (entering fullscreen
        // triples the width). Assigning a font forces a label relayout, hence the comparison.
        let fontSize = AppSettings.captionFontSize(hostWidth: host.bounds.width)
        if lbl.font.pointSize != fontSize { lbl.font = UIFont.boldSystemFont(ofSize: fontSize) }
        let maxW = max(host.bounds.width - 24, 40)
        let size = lbl.sizeThatFits(CGSize(width: maxW, height: 200))
        let w = min(maxW, ceil(size.width)) + 12
        let h = ceil(size.height) + 8
        plate.frame = CGRect(x: floor((host.bounds.width - w) / 2),
                             y: max(0, host.bounds.height - 46 - h), width: w, height: h)
        lbl.frame = CGRect(x: 6, y: 4, width: w - 12, height: h - 8)
        plate.isHidden = false
    }

    private func startCaptionTimer() {
        stopCaptionTimer()
        let t = Timer(timeInterval: 0.25, target: BlockTarget { [weak self] in
            self?.captionTick()
        }, selector: #selector(BlockTarget.fire), userInfo: nil, repeats: true)
        RunLoop.main.add(t, forMode: .common)
        objc_setAssociatedObject(self, &captionTimerKey, t, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    private func stopCaptionTimer() {
        if let t = objc_getAssociatedObject(self, &captionTimerKey) as? Timer { t.invalidate() }
        objc_setAssociatedObject(self, &captionTimerKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        captionPlate?.isHidden = true
    }

    // Runs on its own timer, NOT the control-bar progress timer — that one is stopped
    // whenever the controls auto-hide, which is exactly when captions matter most.
    private func captionTick() {
        guard !captionCues.isEmpty, sp.isActive(video.id) else { return }
        // A track the Settings language picked before the play tap was kept off the singleton
        // (selectCaption), and the play cleared it for the new video anyway. Hand it over now,
        // so a Back + reopen from the mini bar keeps it without a refetch.
        if sp.activeCaptionKey == nil, activeCaptionIndex >= 0, activeCaptionIndex < captionTracks.count {
            sp.activeCaptionKey = captionTracks[activeCaptionIndex].key
            sp.activeCaptionCues = captionCues
        }
        let i = Captions.cueIndex(at: sp.currentSeconds, in: captionCues, hint: captionCueIndex)
        guard i != captionCueIndex else { return }
        captionCueIndex = i
        captionLabel?.text = (i >= 0) ? captionCues[i].text : ""
        layoutCaptionPlate()
    }

    // Drop all caption state (new video loaded into this VC via playlist auto-advance).
    private func resetCaptions() {
        stopCaptionTimer()
        sp.activeCaptionKey = nil
        sp.activeCaptionCues = []
        captionTracks = []
        captionCues = []
        activeCaptionIndex = -1
        captionCueIndex = -1
        captionLabel?.text = ""
    }

    // Play a >360p quality through the local HLS transmux pipeline. Goes through StreamProxy
    // on ALL iOS versions (the transmux runs locally — a direct googlevideo URL can't help),
    // with the proxy-length readiness window: the first playlist request triggers two ranged
    // head fetches + parse before AVPlayer even sees the segment list. A stream that never
    // becomes ready stops with a retry message, same as the proxied 360p path.
    //
    // Experiment: the same pair goes out as one progressive MP4 instead (StreamProxy.mp4URL),
    // which iOS 5/6 will play at other speeds than 1.0, whenever its file is laid out already
    // (StreamProxy.hdURL), and always for `asMP4` — reloadIntoMP4, once the layout is ready.
    private func playHLS(_ vStream: VideoStream, asMP4: Bool = false) {
        guard let aStream = audioStreamForHLS(),
              let local = asMP4
                ? StreamProxy.shared.mp4URL(videoURL: vStream.url, audioURL: aStream.url,
                                            videoIndexEnd: vStream.indexEnd, audioIndexEnd: aStream.indexEnd)
                : StreamProxy.shared.hdURL(videoURL: vStream.url, audioURL: aStream.url,
                                           videoIndexEnd: vStream.indexEnd,
                                           audioIndexEnd: aStream.indexEnd,
                                           mp4: VideoPlayer.mp4RouteWanted) else {
            statusLabel?.text = "Quality unavailable"
            statusLabel?.isHidden = false
            return
        }
        if local.path.hasPrefix("/mp4/") {
            DebugLog.log("Player", "id=\(video.id) itag=\(vStream.itag) as one MP4 (speed experiment"
                + (asMP4 ? ")" : ", laid out already)"))
        }
        activeQualityLabel = qualityLabel(vStream)
        activeItag = vStream.itag
        playBtn?.isHidden = true
        statusLabel?.text = "Loading stream..."
        statusLabel?.isHidden = false
        showSpinner()
        // 120 ticks = 30s: first-play needs 2 head fetches + 2 ranged GETs + transmux per
        // segment before AVPlayer reports ready — generous headroom on an iPhone 4S.
        tryStream(urlStr: local.absoluteString, maxTicks: 120)
    }

    // MARK: - Playback

    // True from a tap until the start it triggered actually begins — see playTapped.
    private var startPending = false

    // Show that the tap registered BEFORE doing anything expensive. Starting playback holds the
    // main thread for 1-10s on iOS 6 (VideoPlayer.load — audio session + replaceCurrentItem),
    // and UIKit only draws once the run loop turns, so hiding > and starting the spinner in the
    // same pass never reached the screen: the viewer saw nothing and tapped again. So > fades
    // out first and the start runs in the fade's completion, by which time the spinner is on
    // screen — and keeps turning through the stall, since Core Animation renders out of
    // process. The fade also takes > out of play: an animating view ignores touches.
    @objc private func playTapped() {
        // At the end of the video this button is the replay arrow: start over in place. The
        // stream is still loaded, so none of the start-up below (fade, spinner, resolve) applies.
        if showingReplay {
            clearReplayButton()
            if sp.isActive(video.id), sp.isReady {
                playBtn?.isHidden = true
                sp.replay()
                showControls()
                return
            }
        }
        guard !startPending else { return }
        startPending = true
        statusLabel?.text = "Loading..."
        statusLabel?.isHidden = false
        showSpinner()
        let btn = playBtn
        UIView.animate(withDuration: 0.15, animations: { btn?.alpha = 0 }, completion: { [weak self] _ in
            btn?.isHidden = true
            btn?.alpha = 1
            guard let self = self else { return }
            self.startPending = false
            self.startPlay()
            self.loadRelatedIfIdle()
        })
    }

    private func startPlay() {
        // Cast mode: every play goes to the TV — a downloaded video too, since the TV cannot
        // read the phone's files (CastController fetches its streams when the page has none).
        // A tap that beat the player response waits for it, as below, rather than asking twice.
        if cast.isActive {
            if streamsLoading {
                playWhenStreamsLoad = true
                return
            }
            let stale = streamsStale
            streamsStale = false
            cast.cast(video, streams: (stale || streams.isEmpty) ? nil : streams, fresh: stale)
            return
        }

        // Experiment: an HD download played as one flat .mp4 instead of its bundle.
        if MP4SpeedTest.applies(to: video.id) {
            playAsFlatMP4()
            return
        }

        // Offline copy takes priority. A progressive download plays off disk; an HLS bundle
        // is served back through StreamProxy (AVPlayer won't open a file:// playlist) — still
        // local either way, so isLocal: true and no reconnect watchdog.
        if DownloadManager.isDownloaded(video.id) {
            if let offline = DownloadManager.playbackURL(for: video.id) {
                playBtn?.isHidden = true
                startPlayback(url: offline, isLocal: true)
                return
            }
            DebugLog.log("Player", "id=\(video.id) offline copy unplayable — falling back to stream")
        }

        // The tap beat the player response. Hold it — spinner and "Loading..." stay up from
        // playTapped — and let loadStreams start playback when the response lands.
        if streamsLoading {
            playWhenStreamsLoad = true
            DebugLog.log("Player", "id=\(video.id) play tap held until streams load")
            return
        }

        // Retry after a hard failure: fetch a fresh player response first, then come back
        // through here with new URLs. streamsStale is cleared up front so this can't loop.
        if streamsStale {
            streamsStale = false
            playBtn?.isHidden = true
            statusLabel?.text = "Reloading stream..."
            statusLabel?.isHidden = false
            showSpinner()
            loadStreams(updateStatus: false) { [weak self] in self?.startPlay() }
            return
        }

        // A stream on air plays its live HLS playlist through the proxy, on every iOS: one
        // path (iOS 7+ could likely open it directly, but it is untested there).
        if let live = streams.first(where: { $0.itag == StreamTiers.liveHLS }) {
            guard let local = StreamProxy.shared.liveURL(masterURL: live.url) else {
                statusLabel?.text = "Stream unavailable \u{2022} tap to retry"
                statusLabel?.isHidden = false
                playBtn?.isHidden = false
                return
            }
            activeQualityLabel = "Live"
            activeItag = nil
            playBtn?.isHidden = true
            statusLabel?.text = "Loading live stream..."
            statusLabel?.isHidden = false
            showSpinner()
            DebugLog.log("Player", "id=\(video.id) LIVE via \(local.absoluteString)")
            tryStream(urlStr: local.absoluteString, maxTicks: 80, live: true)
            return
        }

        // A tier already in effect for this video wins over the Settings default: this is also
        // the path a retry takes after the watchdog gave up, and coming back at a different
        // quality than the one being watched is exactly what the viewer notices. The muxed 360p
        // itag falls through to the direct path below — not back into the default.
        if let itag = activeItag {
            if itag != StreamTiers.muxed360,
               let s = hlsQualityOptions().first(where: { $0.itag == itag }) {
                playHLS(s)
                return
            }
        } else if let preset = defaultQualityStream() {
            // Apply the user's default quality preference (Settings), if set and available.
            playHLS(preset)
            return
        }

        guard let preferred = preferredStream() else {
            // No muxed format in the response (the IOS fallback client is adaptive-only), so
            // the default tier is 360p through the transmux pipeline instead of a direct URL.
            if let hls = hlsQualityOptions().first {
                DebugLog.log("Player", "id=\(video.id) no muxed format — defaulting to HLS itag=\(hls.itag)")
                playHLS(hls)
                return
            }
            hideSpinner()
            statusLabel?.text = streams.isEmpty ? noStreamsMessage
                                                : "This video can't be played (no usable stream)"
            statusLabel?.isHidden = false
            playBtn?.isHidden = false
            // Ask YouTube again on the next tap rather than re-reading this same answer —
            // an empty response is often just a dropped connection.
            streamsStale = true
            return
        }

        activeQualityLabel = "360p"
        activeItag = StreamTiers.muxed360
        playBtn?.isHidden = true
        statusLabel?.isHidden = false
        showSpinner()

        // iOS 6 Secure Transport cannot negotiate GCM/CHACHA20 ciphers with googlevideo.com,
        // so AVPlayer cannot connect to it directly. Route AVPlayer through the local
        // HTTP->HTTPS proxy (StreamProxy): AVPlayer talks plain HTTP to 127.0.0.1, the proxy
        // forwards to googlevideo over libcurl+OpenSSL (which speaks the required ciphers).
        // iOS 7+ supports the ciphers natively, so it streams the googlevideo URL directly.
        // A stream that won't start just stops with a status message — the play button comes
        // back and tapping it retries (downloading is left to the explicit Download button).
        // maxTicks are in 0.25s poll units: 40 = 10s (direct), 80 = 20s (proxy).
        let iosVersion = (UIDevice.current.systemVersion as NSString).floatValue
        statusLabel?.text = "Loading stream..."
        DebugLog.log("Player", "playTapped id=\(video.id) itag=\(preferred.itag) mime=\(preferred.mimeType) iOS=\(iosVersion)")
        if iosVersion >= 7.0 {
            tryStream(urlStr: preferred.url, maxTicks: 40)
        } else if let local = StreamProxy.shared.localURL(for: preferred.url) {
            // Give the proxy path more time — the first read primes a TLS handshake to
            // googlevideo through libcurl before AVPlayer sees any bytes.
            DebugLog.log("Player", "id=\(video.id) routing via StreamProxy \(local.absoluteString)")
            tryStream(urlStr: local.absoluteString, maxTicks: 80)
        } else {
            DebugLog.log("Player", "id=\(video.id) StreamProxy.localURL failed — cannot stream")
            hideSpinner()
            statusLabel?.text = "Stream unavailable \u{2022} tap to retry"
            statusLabel?.isHidden = false
            playBtn?.isHidden = false
        }
    }

    // MARK: - Download

    // One downloadable tier: either the muxed progressive stream (copied byte-for-byte) or a
    // video-only H.264 tier that OfflineDownloader transmuxes against the DASH audio track.
    private struct DownloadChoice {
        let label: String           // "720p", "Audio only"
        let stream: VideoStream
        let isProgressive: Bool
        let isAudioOnly: Bool
        let estimatedBytes: Int64
    }

    // Everything this video can be saved as, ascending. The progressive stream comes first
    // because it is the cheapest and the only one that lands as a plain .mp4; the HLS tiers
    // follow in StreamTiers order. Empty = nothing downloadable (streams not loaded yet, or an
    // adaptive-only response with no audio track to mux against).
    private func downloadChoices() -> [DownloadChoice] {
        var out: [DownloadChoice] = []
        if let p = preferredStream() {
            out.append(DownloadChoice(label: qualityLabel(p), stream: p, isProgressive: true,
                                      isAudioOnly: false, estimatedBytes: p.contentLength))
        }
        if let audio = audioStreamForHLS() {
            for s in hlsQualityOptions() {
                // A transmuxed TS carries the video + audio payload plus MPEG-TS framing
                // (188-byte packets, PES headers, PAT/PMT) — about 5% over the DASH pair.
                let raw = s.contentLength + audio.contentLength
                let est = raw > 0 ? Int64(Double(raw) * 1.05) : 0
                out.append(DownloadChoice(label: qualityLabel(s), stream: s, isProgressive: false,
                                          isAudioOnly: false, estimatedBytes: est))
            }
        }
        return out
    }

    // The audio-only choice, when this video publishes a transmuxable audio track. Listed in
    // its own Format section rather than among the qualities: it is a different KIND of
    // download, and mixing it into a resolution ladder reads as "audio is a quality below 360p".
    private func audioDownloadChoice() -> DownloadChoice? {
        guard let audio = audioStreamForHLS() else { return nil }
        let est = audio.contentLength > 0 ? Int64(Double(audio.contentLength) * 1.05) : 0
        return DownloadChoice(label: "Audio only", stream: audio, isProgressive: false,
                              isAudioOnly: true, estimatedBytes: est)
    }

    // Which row opens selected: whatever was confirmed last time. An exact label match first,
    // so "Audio only" and "720p60" both come back as themselves; otherwise the closest tier at
    // or BELOW that resolution, so a 1080p habit lands on 720p for a video that has no 1080p
    // instead of dropping all the way to 360p. Nothing remembered yet = the first (smallest,
    // muxed) row, which is also the cheapest thing to download by accident.
    private func preselection(_ choices: [DownloadChoice],
                              audio: DownloadChoice?) -> (section: Int, row: Int) {
        let last = AppSettings.lastDownloadChoice
        guard !last.isEmpty else { return (0, 0) }
        if let a = audio, a.label == last { return (1, 0) }
        if let i = choices.firstIndex(where: { $0.label == last }) { return (0, i) }

        let wanted = VideoPlayerVC.resolutionHeight(last)
        guard wanted > 0 else { return (0, 0) }
        var bestRow = 0
        var bestHeight = -1
        for (i, c) in choices.enumerated() {
            let h = VideoPlayerVC.resolutionHeight(c.label)
            if h <= wanted, h > bestHeight { bestHeight = h; bestRow = i }
        }
        return (0, bestRow)
    }

    // Leading digits of a quality label ("720p60" -> 720). 0 when it has none ("Audio only").
    private static func resolutionHeight(_ label: String) -> Int {
        var digits = ""
        for ch in label {
            guard ch >= "0", ch <= "9" else { break }
            digits.append(ch)
        }
        return Int(digits) ?? 0
    }

    @objc private func downloadTapped() {
        // A Save as File is checked first: it is the live operation, and for a video that is
        // not otherwise downloaded this sheet is the only way to stop one.
        if FileExporter.shared.isBusy(video.id) {
            showFileSheet()
            return
        }
        // Busy or done: the button is where Save to Photos lives from here on.
        if DownloadManager.isDownloaded(video.id) || DownloadManager.isDownloading(video.id)
            || PhotoExporter.shared.isBusy(video.id) {
            showPhotosSheet()
            return
        }
        let choices = downloadChoices()
        guard !choices.isEmpty else {
            statusLabel?.text = streamsLoading ? "Still loading streams..."
                              : streams.isEmpty ? noStreamsMessage
                              : "This video can't be downloaded (no usable stream)"
            statusLabel?.isHidden = false
            return
        }

        let already = DownloadManager.qualityLabel(for: video.id)

        // Two groups, ONE choice: video tiers, then audio-only. Audio is a different kind of
        // download, not a rung below 360p, so it gets its own heading.
        let audioChoice = audioDownloadChoice()
        let alreadyAudio = DownloadManager.isAudioOnly(video.id)

        // Where it goes comes first. Always opens on oldpipe, never on a remembered Photos:
        // one save to Photos must not send the next download to the photo library unnoticed.
        let destSection = 0, videoSection = 1
        let audioSection = audioChoice == nil ? -1 : 2
        let pick = preselection(choices, audio: audioChoice)
        var sections = [
            DownloadOptionSection(
                title: "Save to",
                rows: [DownloadOptionRow(title: "oldpipe", detail: "plays offline",
                                         mark: "", enabled: true, tag: 0),
                       DownloadOptionRow(title: "Photos", detail: "photo library",
                                         mark: "", enabled: true, tag: 0),
                       // A file for iTunes File Sharing: a video tier becomes an .mp4, the
                       // audio an .m4a. Deliberately NOT called "Music": no iOS version lets
                       // an app put a file into the Music app (see FileExporter), so the row
                       // promises the file it really produces, not a place it cannot reach.
                       DownloadOptionRow(title: "File", detail: "via iTunes",
                                         mark: "", enabled: true, tag: 0)],
                mode: .single,
                initialSelection: [0]),
            DownloadOptionSection(
                title: "Video",
                rows: choices.map { downloadRow($0, downloaded: !alreadyAudio && $0.label == already) },
                mode: .exclusive,
                initialSelection: pick.section == 0 ? [pick.row] : [])]
        if let a = audioChoice {
            sections.append(DownloadOptionSection(
                title: "Audio",
                rows: [downloadRow(a, downloaded: alreadyAudio)],
                mode: .exclusive,
                initialSelection: pick.section == 1 ? [0] : []))
        }

        // Captions: independent ticks, not part of the one-of above. Each track is 0.4-5 KB,
        // so the choice is about how long the offline CC menu gets, not about bytes.
        let capSection = captionTracks.isEmpty ? -1 : sections.count
        if !captionTracks.isEmpty {
            let ticked = captionPreselection()
            sections.append(DownloadOptionSection(
                title: "Captions (tick any)",
                rows: captionTracks.map {
                    DownloadOptionRow(title: $0.name, detail: $0.languageCode,
                                      mark: "", enabled: true, tag: 0)
                },
                mode: .multi,
                initialSelection: ticked))
        }

        // Photos and File take no captions, so those grey out. Photos also takes only a video
        // file: its audio section greys out, and an audio pick moves to a video tier. File
        // takes either (a video tier becomes an .mp4, the audio an .m4a), so the pick is left
        // as it was. The Video and Audio sections are modal-wide exclusive, so selecting into
        // one of them clears the other by itself.
        let photosRow = preselection(choices, audio: nil).row
        let onChange: (DownloadOptionsView, [[Int]]) -> Void = { modal, picked in
            let toPhotos = picked[destSection] == [1]
            let toFile = picked[destSection] == [2]
            if audioSection >= 0 {
                if toPhotos, !picked[audioSection].isEmpty {
                    modal.select(section: videoSection, row: photosRow)
                }
                modal.setSectionEnabled(audioSection, !toPhotos)
            }
            if capSection >= 0 { modal.setSectionEnabled(capSection, !toPhotos && !toFile) }
            modal.setConfirmTitle(toPhotos || toFile ? "Download & Save" : "Download")
        }

        DownloadOptionsView.present(from: self, title: "Download", sections: sections,
                                    confirmTitle: "Download", onChange: onChange) { [weak self] picked in
            guard let self = self, picked.count == sections.count else { return }

            if picked[destSection] == [1] {
                guard let idx = picked[videoSection].first, idx >= 0, idx < choices.count else { return }
                self.beginPhotosDownload(choices[idx])
                return
            }
            if picked[destSection] == [2] {
                // Exclusive: exactly one of Video and Audio carries a row.
                if audioSection >= 0, let a = audioChoice, !picked[audioSection].isEmpty {
                    self.beginFileExport(a)
                } else if let idx = picked[videoSection].first, idx >= 0, idx < choices.count {
                    self.beginFileExport(choices[idx])
                }
                return
            }

            // Map the caption ticks back to tracks and remember the languages for next time.
            var tracks: [CaptionTrack] = []
            if capSection >= 0 {
                tracks = picked[capSection].compactMap { $0 >= 0 && $0 < self.captionTracks.count
                    ? self.captionTracks[$0] : nil }
                AppSettings.lastCaptionLanguages = tracks.map { $0.key }
            }

            // Exclusive: exactly one of Video and Audio carries a row.
            if audioSection >= 0, let a = audioChoice, !picked[audioSection].isEmpty {
                self.beginDownload(a, captions: tracks)
                return
            }
            guard let idx = picked[videoSection].first, idx >= 0, idx < choices.count else { return }
            self.beginDownload(choices[idx], captions: tracks)
        }
    }

    // One picker row: the tier, its size estimate, and a tick when it is the one already on disk.
    private func downloadRow(_ c: DownloadChoice, downloaded: Bool) -> DownloadOptionRow {
        let detail = c.estimatedBytes > 0
            ? String(format: "~%.0f MB", Double(c.estimatedBytes) / (1024.0 * 1024.0))
            : (c.isProgressive ? "muxed" : "transmuxed")
        return DownloadOptionRow(title: c.label, detail: detail,
                                 mark: downloaded ? "\u{2713}" : "",
                                 enabled: true, tag: 0)
    }

    // Which caption rows open ticked: the languages ticked last time that this video also
    // offers. Nothing remembered yet falls back to the device's own language, then to the
    // first non-auto-generated track — the one a viewer is most likely to want.
    private func captionPreselection() -> [Int] {
        let remembered = AppSettings.lastCaptionLanguages
        if !remembered.isEmpty {
            let hits = captionTracks.enumerated()
                .filter { remembered.contains($0.element.key) }
                .map { $0.offset }
            if !hits.isEmpty { return hits }
        }
        let deviceLang = String((Locale.preferredLanguages.first ?? "en").prefix(2))
        if let i = captionTracks.firstIndex(where: { $0.languageCode.hasPrefix(deviceLang) && !$0.isASR }) {
            return [i]
        }
        if let i = captionTracks.firstIndex(where: { $0.languageCode.hasPrefix(deviceLang) }) {
            return [i]
        }
        if let i = captionTracks.firstIndex(where: { !$0.isASR }) { return [i] }
        return captionTracks.isEmpty ? [] : [0]
    }

    // Start the chosen download, warning first if the estimate doesn't fit on the device.
    private func beginDownload(_ choice: DownloadChoice, captions: [CaptionTrack] = []) {
        // Remembered BEFORE the space check: the user expressed the preference by confirming,
        // whether or not this particular download then fits.
        AppSettings.lastDownloadChoice = choice.label
        let free = DownloadManager.freeDiskBytes()
        // 50MB headroom so a download can't fill the volume to zero. free == 0 means the
        // figure was unavailable — don't block on a number we couldn't read.
        if free > 0, choice.estimatedBytes > 0, choice.estimatedBytes + 50 * 1024 * 1024 > free {
            let alert = UIAlertView()
            alert.title = "Not Enough Space"
            alert.message = String(format: "%@ needs about %.0f MB but only %.0f MB is free.",
                                   choice.label,
                                   Double(choice.estimatedBytes) / (1024.0 * 1024.0),
                                   Double(free) / (1024.0 * 1024.0))
            alert.addButton(withTitle: "OK")
            alert.cancelButtonIndex = 0
            alert.show()
            return
        }

        downloadBtn?.setTitle("Downloading...", for: .normal)
        statusLabel?.text = "Downloading \(choice.label)..."
        statusLabel?.isHidden = false

        if choice.isAudioOnly {
            DownloadManager.startAudioDownload(video, audioStream: choice.stream,
                                               quality: choice.label, captions: captions)
        } else if choice.isProgressive {
            DownloadManager.startDownload(video, url: choice.stream.url,
                                          quality: choice.label, captions: captions)
        } else if let audio = audioStreamForHLS() {
            DownloadManager.startHLSDownload(video, videoStream: choice.stream,
                                             audioStream: audio, quality: choice.label,
                                             captions: captions)
        } else {
            statusLabel?.text = "Download failed \u{2022} no audio track"
            updateDownloadButton()
            return
        }
        observeDownload()
    }

    // MP4SpeedTest: converted on first play, then the file plays off disk like a 360p download.
    // A failed conversion falls back to the bundle, so the switch can never make a download
    // unplayable.
    private func playAsFlatMP4() {
        let id = video.id
        playBtn?.isHidden = true
        statusLabel?.text = "Converting to MP4..."
        statusLabel?.isHidden = false
        showSpinner()
        MP4SpeedTest.prepare(id, progress: { [weak self] pct in
            guard let self = self, self.video.id == id else { return }
            self.statusLabel?.text = "Converting to MP4 \(pct)%"
        }, done: { [weak self] url in
            guard let self = self, self.video.id == id else { return }
            if let url = url ?? DownloadManager.playbackURL(for: id) {
                self.statusLabel?.text = "Loading..."
                self.startPlayback(url: url, isLocal: true)
            } else {
                self.hideSpinner()
                self.statusLabel?.text = "Playback failed \u{2022} tap to retry"
                self.playBtn?.isHidden = false
            }
        })
    }

    // Load a URL into the singleton, attach the shared layer, and play once ready.
    private func startPlayback(url: URL, isLocal: Bool) {
        let resume = DownloadManager.position(for: video.id)
        sp.load(video: video, url: url, isLocal: isLocal, resume: resume, artwork: thumbView?.image)
        refreshUpNextIfChanged()
        attachLayer()
        DebugLog.log("Player", "startPlayback id=\(video.id) isLocal=\(isLocal) url=\(url.absoluteString)")
        pollUntilReady(maxTicks: 40, interval: 0.25, onReady: { [weak self] in
            guard let self = self else { return }
            DebugLog.log("Player", "startPlayback ready id=\(self.video.id)")
            self.hideSpinner()
            self.hideThumbForPlayback()
            self.statusLabel?.isHidden = true
            self.sp.applyResumeAndPlay()
            self.showControls()
        }, onFail: { [weak self] timedOut in
            guard let self = self else { return }
            let itemError = self.sp.currentItemError?.localizedDescription ?? "none"
            DebugLog.log("Player", "startPlayback FAILED id=\(self.video.id) timedOut=\(timedOut) itemError=\(itemError) \(self.sp.failureDiagnostics)")
            self.hideSpinner()
            self.statusLabel?.text = "Playback failed \u{2022} tap to retry"
            self.statusLabel?.isHidden = false
            self.playBtn?.isHidden = false
        })
    }

    // Direct/proxied streaming. On failure it stops and re-shows the play button rather than
    // silently downloading the video behind the user's back — tapping > retries.
    private func tryStream(urlStr: String, maxTicks: Int = 40, live: Bool = false) {
        guard let nsurl = URL(string: urlStr) else {
            statusLabel?.text = "Invalid stream URL"
            statusLabel?.isHidden = false
            playBtn?.isHidden = false
            return
        }
        // A stream on air starts at the live edge: no saved position means anything there.
        sp.load(video: video, url: nsurl, isLocal: false,
                resume: live ? 0 : DownloadManager.position(for: video.id), artwork: thumbView?.image)
        // After load(), which clears the field when the video changed — the singleton's
        // reconnect watchdog re-resolves the stream and needs to know the tier it is on.
        sp.activeItag = activeItag
        refreshUpNextIfChanged()
        attachLayer()
        DebugLog.log("Player", "tryStream id=\(video.id) url=\(urlStr) maxTicks=\(maxTicks)")
        pollUntilReady(maxTicks: maxTicks, interval: 0.25, onReady: { [weak self] in
            guard let self = self else { return }
            DebugLog.log("Player", "tryStream ready id=\(self.video.id)")
            self.hideSpinner()
            self.hideThumbForPlayback()
            self.statusLabel?.isHidden = true
            self.sp.applyResumeAndPlay()
            self.showControls()
            self.prepareMP4IfNeeded()
            // Experiment: a hold carried into a reload to the MP4 route is playing at 2x now.
            if self.boostOwned, self.boostPillPending, self.sp.isBoosting { self.showBoostPill(pending: false) }
        }, onFail: { [weak self] timedOut in
            guard let self = self else { return }
            // The AVPlayerItem error, when present, is the single most useful clue for
            // "video won't play" since AVPlayer failures otherwise surface nowhere in the UI.
            let itemError = self.sp.currentItemError?.localizedDescription ?? "none"
            DebugLog.log("Player", "tryStream FAILED id=\(self.video.id) url=\(urlStr) timedOut=\(timedOut) itemError=\(itemError) \(self.sp.failureDiagnostics)")
            // Tear the never-ready item down: a timed-out (not failed) item keeps AVPlayer
            // fetching in the background, and its non-nil item makes isActive() true.
            self.sp.abandonLoad()
            self.detachLayer()
            self.hideSpinner()
            // A timeout may just be a slow connection, so the resolved URLs are kept and a
            // retry reuses them. A hard failure points at the URL itself — force a re-resolve.
            if !timedOut { self.streamsStale = true }
            self.statusLabel?.text = timedOut ? "Stream timed out \u{2022} tap to retry"
                                              : "Stream failed \u{2022} tap to retry"
            self.statusLabel?.isHidden = false
            self.playBtn?.isHidden = false
        })
    }

    // Poll the singleton's item status; fire onReady when ready, onFail on failure/timeout.
    // onFail's flag separates the two: true = ran out of ticks while still loading (the item
    // may simply be slow), false = AVPlayerItem reported .failed (the URL itself is bad).
    // ReadyPoll (VideoPlayer.swift) checks at 20 Hz for the first two seconds, so a ready item
    // starts at once instead of waiting out a 0.25 s tick.
    private func pollUntilReady(maxTicks: Int, interval: TimeInterval,
                                onReady: @escaping () -> Void, onFail: @escaping (Bool) -> Void) {
        readyPoll?.cancel()
        readyPoll = ReadyPoll(maxTicks: maxTicks, interval: interval) { [weak self] outcome in
            guard let self = self else { return }
            self.readyPoll = nil
            self.playAttemptPending = false
            if outcome == .ready { onReady() } else { onFail(outcome == .timedOut) }
            self.loadRelatedIfIdle()
        }
        playAttemptPending = true
    }

    // "Downloading 45%...", or "Downloading 45%, then Photos" once a Save When Done is queued.
    private func downloadingTitle() -> String {
        let pct = Int(DownloadManager.progress(for: video.id) * 100)
        return PhotoExporter.shared.isPending(video.id) ? "Downloading \(pct)%, then Photos"
                                                        : "Downloading \(pct)%..."
    }

    // VC-owned poll timer that mirrors the manager-owned download's state into the UI.
    // Safe to lose (it's torn down on disappear) — the transfer itself lives in the manager.
    private func observeDownload() {
        if let t = objc_getAssociatedObject(self, &downloadPollKey) as? Timer { t.invalidate() }
        let t = Timer(timeInterval: 0.5, target: BlockTarget { [weak self] in
            guard let self = self else { return }
            if DownloadManager.isDownloading(self.video.id) {
                let pct = Int(DownloadManager.progress(for: self.video.id) * 100)
                self.statusLabel?.text = "Downloading \(pct)%..."
                self.statusLabel?.isHidden = false
                self.downloadBtn?.setTitle(self.downloadingTitle(), for: .normal)
                return
            }
            // Transfer finished (success or failure) — stop polling and resolve the UI.
            if let t = objc_getAssociatedObject(self, &downloadPollKey) as? Timer { t.invalidate() }
            if DownloadManager.isDownloaded(self.video.id) {
                self.updateDownloadButton()
                self.hideSpinner()
                self.statusLabel?.text = "Saved for offline"
                self.statusLabel?.isHidden = false
                // A "Save When Done" has just started its export (DownloadManager's completion
                // ran before this tick): put its progress on the Share button.
                if PhotoExporter.shared.isBusy(self.video.id) { self.observePhotoExport() }
            } else {
                self.hideSpinner()
                self.statusLabel?.text = "Download failed"
                self.statusLabel?.isHidden = false
                self.playBtn?.isHidden = false
                self.updateDownloadButton()
            }
        }, selector: #selector(BlockTarget.fire), userInfo: nil, repeats: true)
        RunLoop.main.add(t, forMode: .common)
        objc_setAssociatedObject(self, &downloadPollKey, t, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    // MARK: - Fullscreen

    @objc private func fullscreenTapped() {
        guard sp.isActive(video.id) else {
            statusLabel?.text = "Start playback first"
            statusLabel?.isHidden = false
            return
        }
        if fsOverlay == nil {
            #if IOS8_TARGET
            if UIDevice.current.userInterfaceIdiom == .pad {
                // iPad's window rotates natively — UIScreen.main.bounds already reflects the
                // current orientation, so the overlay just fills it at angle 0 (no manual
                // rotate transform). Works for both landscape and portrait device states.
                setFullscreen(true, angle: 0)
                return
            }
            #endif
            if sp.isPortraitVideo {
                // Short video → portrait fullscreen, no rotation.
                setFullscreen(true, angle: 0)
            } else {
                // Match the current device orientation if it's already landscape.
                let o = UIDevice.current.orientation
                let angle: CGFloat = (o == .landscapeRight) ? CGFloat(-Double.pi / 2) : CGFloat(Double.pi / 2)
                setFullscreen(true, angle: angle)
            }
        } else {
            setFullscreen(false, angle: 0)
        }
    }

    private func enterFullscreen() {
        guard sp.isActive(video.id), let window = view.window else { return }
        // A menu or the Download picker open on the page would end up under the overlay
        // (turning the phone sideways enters fullscreen with one up). It goes, unanswered.
        AppMenu.dismiss(ownedBy: self)
        DownloadOptionsView.dismiss(ownedBy: self)
        let pLayer = sp.layer

        #if IOS7_TARGET || IOS8_TARGET
        // iPhone, landscape video: turn the interface itself (rotateInterface). First, so that on
        // iOS 8 the window is already landscape when the overlay is sized to it below.
        let realLandscape = rotatesForFullscreen && !sp.isPortraitVideo
        if realLandscape { rotateInterface(landscape: true) }
        #endif

        // The app is portrait-locked, so UIScreen.main.bounds is always the portrait
        // (320x568) frame. The overlay is sized to landscape (dims swapped) and rotated
        // to fill the screen — this is what makes the controls span the full width.
        let screen = UIScreen.main.bounds
        #if IOS7_TARGET || IOS8_TARGET
        let overlay = FullscreenOverlay()
        #else
        let overlay = UIView()
        #endif
        overlay.backgroundColor = .black
        #if IOS8_TARGET
        if UIDevice.current.userInterfaceIdiom == .pad {
            // iPad: window already rotated by the OS → overlay fills the (already correctly
            // oriented) screen bounds upright, no rotation transform. viewWillTransition /
            // relayoutForRotation resizes this overlay on subsequent rotations.
            overlay.frame = CGRect(x: 0, y: 0, width: screen.width, height: screen.height)
            overlay.transform = CGAffineTransform.identity
        } else if sp.isPortraitVideo {
            overlay.bounds = CGRect(x: 0, y: 0, width: screen.width, height: screen.height)
            overlay.center = CGPoint(x: screen.midX, y: screen.midY)
            overlay.transform = CGAffineTransform.identity
        } else {
            overlay.bounds = CGRect(x: 0, y: 0, width: screen.height, height: screen.width)
            overlay.center = CGPoint(x: screen.midX, y: screen.midY)
            overlay.transform = CGAffineTransform(rotationAngle: fsAngle)
        }
        #else
        if sp.isPortraitVideo {
            // Short video: a full portrait overlay, no rotation — fills the upright screen.
            overlay.bounds = CGRect(x: 0, y: 0, width: screen.width, height: screen.height)
            overlay.center = CGPoint(x: screen.midX, y: screen.midY)
            overlay.transform = CGAffineTransform.identity
        } else {
            overlay.bounds = CGRect(x: 0, y: 0, width: screen.height, height: screen.width)
            overlay.center = CGPoint(x: screen.midX, y: screen.midY)
            overlay.transform = CGAffineTransform(rotationAngle: fsAngle)
        }
        #endif
        #if IOS7_TARGET || IOS8_TARGET
        if realLandscape && windowRotates {
            // iOS 8: the window itself is landscape now, so the overlay just fills it, upright,
            // and follows it should its size change while up (see layoutFullscreenContents).
            overlay.transform = .identity
            overlay.frame = window.bounds
            overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            overlay.onResize = { [weak self] in self?.layoutFullscreenContents() }
        }
        #endif
        window.addSubview(overlay)
        fsOverlay = overlay

        // Hide the system status bar (the portrait clock at the top would otherwise
        // float over the rotated video — it can't rotate while the app is portrait-locked).
        setFSStatusBar(hidden: true)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pLayer.frame = overlay.bounds
        pLayer.videoGravity = AVLayerVideoGravity.resizeAspect
        overlay.layer.addSublayer(pLayer)
        CATransaction.commit()

        // Transparent tap-catcher fills the overlay so tapping in fullscreen toggles the
        // bar too. Added FIRST so it sits behind the controls bar + cast button.
        if let tap = tapCatcher {
            tap.frame = overlay.bounds
            overlay.addSubview(tap)
        }

        // Move the controls bar into the (rotated) overlay so it's usable in fullscreen.
        // Reparent UNCONDITIONALLY even when hidden — otherwise a tap in fullscreen would
        // reveal the bar back in the (portrait) container behind the overlay. The cast +
        // fullscreen buttons are children of the bar, so they ride along automatically.
        if let bar = controlsView {
            let barH: CGFloat = 40
            bar.frame = CGRect(x: 0, y: overlay.bounds.height - barH, width: overlay.bounds.width, height: barH)
            overlay.addSubview(bar)
            layoutControls(width: overlay.bounds.width)
        }

        // Loading / error feedback rides along too — added after the bar so it stays in front
        // of the tap-catcher.
        layoutStatusViews(in: overlay, fullscreen: true)

        // Captions ride into the overlay too (host rule = fsOverlay ?? videoContainer).
        if captionPlate != nil { ensureCaptionPlate() }
        // So does a "2x" pill, should fullscreen toggle mid-hold (rotation on iOS 8).
        if boostPill != nil { showBoostPill() }

        // Entered from a page scrolled away (the full-screen button sits at the bottom of the
        // video area, still in view): the video just left the mini bar, which now hides.
        notifyMiniBar()
    }

    private func setFSStatusBar(hidden: Bool) {
        fsActive = hidden
        let v = (UIDevice.current.systemVersion as NSString).floatValue
        if v >= 7.0 { setNeedsStatusBarAppearanceUpdate() }   // iOS 7+ only — crashes on iOS 6
        UIApplication.shared.setStatusBarHidden(hidden, with: .fade)
    }

    private func exitFullscreen() {
        guard let overlay = fsOverlay else { return }
        #if IOS7_TARGET || IOS8_TARGET
        // Back to portrait first, while the overlay still covers the turn: the status bar then
        // comes back upright, and the page is portrait again before the video returns to it.
        if landscapeLocked { rotateInterface(landscape: false) }
        #endif
        setFSStatusBar(hidden: false)
        let pLayer = sp.layer
        if let container = videoContainer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if videoOnScreen {
                pLayer.frame = container.bounds
                if let thumbLayer = thumbView?.layer {
                    container.layer.insertSublayer(pLayer, below: thumbLayer)
                } else {
                    container.layer.addSublayer(pLayer)
                }
            } else if pLayer.superlayer === overlay.layer {
                // The page under the overlay is scrolled away from its video: the video goes to
                // the mini bar instead (left free here, the bar takes it).
                pLayer.removeFromSuperlayer()
            }
            CATransaction.commit()
        }
        // Restore the tap-catcher into the container (below the play button / controls / cast).
        if let tap = tapCatcher, let container = videoContainer {
            tap.frame = container.bounds
            container.addSubview(tap)
        }
        // Restore the controls bar back into the video container.
        if let bar = controlsView, let container = videoContainer {
            let w = container.bounds.width
            let barH: CGFloat = 40
            bar.frame = CGRect(x: 0, y: container.bounds.height - barH, width: w, height: barH)
            container.addSubview(bar)
            layoutControls(width: w)
        }
        if let container = videoContainer { layoutStatusViews(in: container, fullscreen: false) }
        // An open menu leaves with the overlay, unanswered — as a sheet shown in it would.
        AppMenu.dismiss(ownedBy: self)
        overlay.removeFromSuperview()
        fsOverlay = nil
        // fsOverlay is now nil, so the host resolves back to videoContainer.
        if captionPlate != nil { ensureCaptionPlate() }
        if boostPill != nil { showBoostPill() }
        if !videoOnScreen, sp.isActive(video.id), !cast.isCasting(video.id) { hideThumbForPlayback() }
        notifyMiniBar()
    }
}

// MARK: - Timer helper (avoids retain cycles with closures on iOS 6)

private var progressTimerKey = "progressTimerKey"
private var downloadPollKey = "downloadPollKey"
private var photoPollKey = "photoPollKey"
private var fileExportPollKey = "fileExportPollKey"
private var controlsHideKey = "controlsHideKey"
private var captionTimerKey = "captionTimerKey"

private class BlockTarget: NSObject {
    let block: () -> Void
    init(_ block: @escaping () -> Void) { self.block = block }
    @objc func fire() { block() }
}

#if IOS7_TARGET || IOS8_TARGET
// The fullscreen overlay. Behaves as a plain view unless onResize is set — only on iOS 8+ iPhone,
// where it sits upright in a window that turns, and has to re-place what it carries whenever
// its size changes.
private class FullscreenOverlay: UIView {
    var onResize: (() -> Void)?
    private var laidOutSize = CGSize.zero

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != laidOutSize else { return }
        laidOutSize = bounds.size
        onResize?()
    }
}
#endif

// MARK: - Double-tap seek view

// Transparent overlay over the video that distinguishes single vs double taps WITHOUT a
// UITapGestureRecognizer (which conflicts with button taps on iOS 6). A double tap on the
// left third seeks back, on the right third seeks forward; single taps and center double
// taps fall through to onSingleTap (toggle controls). A single tap is deferred ~0.28s so a
// following second tap can cancel it (via UITouch.tapCount, iOS 2+).
// UIMenuController needs a first responder to hang its item on, so the comment row is one.
// The action is deliberately not `copy:` — a custom selector keeps the item from showing up
// on unrelated responders and sidesteps overriding UIResponder's own edit actions.
private class CommentRowView: UIView {
    var copyText = ""

    override var canBecomeFirstResponder: Bool { return true }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        return action == #selector(CommentRowView.copyComment(_:))
    }

    @objc func copyComment(_ sender: Any?) {
        UIPasteboard.general.string = copyText
    }
}

// Label that can host its own "Copy …" menu — used for the video title and the description
// body. Same contract as CommentRowView: a custom selector rather than copy:, so the item
// never shows up on unrelated responders. copyText is the full text, which for the
// description is not what the (collapsed) label is displaying.
private class CopyableLabel: UILabel {
    var copyText = ""
    var copyMenuTitle = "Copy"

    override var canBecomeFirstResponder: Bool { return true }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        return action == #selector(CopyableLabel.copyValue(_:))
    }

    @objc func copyValue(_ sender: Any?) {
        UIPasteboard.general.string = copyText
    }
}

// Holding still for half a second is a hold (2x while the finger stays down). canHold is
// asked once at touch-down; when it says no, the touch takes exactly the path it took before
// the hold existed, timers included. When it says yes, a single tap whose delay runs out with
// the finger still down waits for the release instead, and is dropped if the hold begins.
// Nothing here runs between touches: both timers exist only while a touch is in progress.
private class SeekTapView: UIView {
    var onSingleTap: (() -> Void)?
    var onSeekBackward: (() -> Void)?
    var onSeekForward: (() -> Void)?
    var canHold: (() -> Bool)?
    var onHoldBegan: (() -> Bool)?   // false: refused, the touch stays an ordinary slow tap
    var onHoldEnded: (() -> Void)?
    private var pendingSingle: Timer?
    private var pendingHold: Timer?
    private var fingerDown = false
    private var singleDue = false    // the tap's delay ran out with the finger still down
    private var holding = false
    private var touchStart = CGPoint.zero
    private static let holdDelay: TimeInterval = 0.5
    private static let holdSlop: CGFloat = 10

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first else { return }
        fingerDown = true
        singleDue = false
        if touch.tapCount >= 2 {
            pendingSingle?.invalidate(); pendingSingle = nil
            let x = touch.location(in: self).x
            let w = bounds.width
            if x < w * 0.35 { onSeekBackward?() }
            else if x > w * 0.65 { onSeekForward?() }
            else { onSingleTap?() }
        } else {
            pendingSingle?.invalidate()
            let mayHold = canHold?() ?? false
            let t = Timer(timeInterval: 0.28, target: BlockTarget { [weak self] in
                guard let self = self else { return }
                self.pendingSingle = nil
                if mayHold && self.fingerDown && self.pendingHold != nil {
                    self.singleDue = true
                } else {
                    self.onSingleTap?()
                }
            }, selector: #selector(BlockTarget.fire), userInfo: nil, repeats: false)
            RunLoop.main.add(t, forMode: .common)
            pendingSingle = t
            if mayHold { armHold(at: touch.location(in: self)) }
        }
    }

    private func armHold(at point: CGPoint) {
        pendingHold?.invalidate()
        touchStart = point
        let h = Timer(timeInterval: SeekTapView.holdDelay, target: BlockTarget { [weak self] in
            guard let self = self else { return }
            self.pendingHold = nil
            guard self.fingerDown, self.onHoldBegan?() ?? false else { return }
            self.holding = true
            self.pendingSingle?.invalidate(); self.pendingSingle = nil
            self.singleDue = false
        }, selector: #selector(BlockTarget.fire), userInfo: nil, repeats: false)
        RunLoop.main.add(h, forMode: .common)
        pendingHold = h
    }

    // A finger that wanders before the hold begins is not holding: the tap goes ahead as it
    // always did. Once the hold is on, moving does not end it.
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard pendingHold != nil, let touch = touches.first else { return }
        let p = touch.location(in: self)
        guard abs(p.x - touchStart.x) > SeekTapView.holdSlop
           || abs(p.y - touchStart.y) > SeekTapView.holdSlop else { return }
        pendingHold?.invalidate(); pendingHold = nil
        if singleDue { singleDue = false; onSingleTap?() }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        finishTouch(cancelled: false)
    }

    // The page scrolled, the app left the foreground, an alert came up: a hold ends, and a
    // tap still waiting for its release is dropped.
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        finishTouch(cancelled: true)
    }

    private func finishTouch(cancelled: Bool) {
        fingerDown = false
        pendingHold?.invalidate(); pendingHold = nil
        if holding {
            holding = false
            onHoldEnded?()
        } else if singleDue {
            singleDue = false
            if !cancelled { onSingleTap?() }
        }
    }
}
