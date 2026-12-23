import UIKit

// MARK: - DownloadManager
// Persists downloaded videos to Documents/downloads/<id>.mp4 and tracks metadata
// in UserDefaults so they can be replayed offline and managed in DownloadsVC.

class DownloadManager {

    private static let defaultsKey = "downloaded_videos"
    private static let positionsKey = "playback_positions"
    private static let watchedKey = "watched_videos"

    // Documents/downloads — Documents is NOT auto-purged (unlike Caches), so offline
    // content survives. NSSearchPathForDirectoriesInDomains resolved once (static let).
    private static let dirPath: String = {
        let docs = NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true)[0]
        let dir = (docs as NSString).appendingPathComponent("downloads")
        if !FileManager.default.fileExists(atPath: dir) {
            try? FileManager.default.createDirectory(atPath: dir,
                                                     withIntermediateDirectories: true, attributes: nil)
        }
        return dir
    }()

    // MARK: - Storage layout
    //
    // Two shapes live side by side, because the two download paths produce different things:
    //
    //   .progressive  downloads/<id>.mp4      one muxed file, copied byte-for-byte (itag 18).
    //   .hls          downloads/<id>/         index.m3u8 + seg<i>.ts, transmuxed at download
    //                                         time by OfflineDownloader. The only way to store
    //                                         >360p, which innertube serves as separate
    //                                         video-only + audio-only DASH streams.
    //
    // Every entry predating the HLS path is .progressive and keeps working untouched.
    enum Kind { case none, progressive, hls }

    static func filePath(for videoId: String) -> String {
        return (dirPath as NSString).appendingPathComponent("\(videoId).mp4")
    }

    // Directory holding an HLS download's playlist + segments.
    static func bundleDir(for videoId: String) -> String {
        return (dirPath as NSString).appendingPathComponent(videoId)
    }

    private static func playlistPath(for videoId: String) -> String {
        return (bundleDir(for: videoId) as NSString).appendingPathComponent("index.m3u8")
    }

    // Which shape is on disk for this video, if any. A progressive file wins when both exist
    // (it can only happen mid-switch, and the .mp4 is the one that plays without the proxy).
    static func kind(for videoId: String) -> Kind {
        if FileManager.default.fileExists(atPath: filePath(for: videoId)) { return .progressive }
        if FileManager.default.fileExists(atPath: playlistPath(for: videoId)) { return .hls }
        return .none
    }

    // Something is present on disk (may be a complete OR partial download).
    static func fileExists(_ videoId: String) -> Bool {
        return kind(for: videoId) != .none
    }

    // "Downloaded" = fully finished AND present. Partial downloads are NOT playable
    // offline, so they don't count here (VideoPlayerVC will re-stream / re-download).
    static func isDownloaded(_ videoId: String) -> Bool {
        return fileExists(videoId) && isComplete(videoId)
    }

    // Whether the registered download finished. Legacy entries (no flag) = complete.
    static func isComplete(_ videoId: String) -> Bool {
        guard let entry = rawList().first(where: { ($0["id"] as? String) == videoId }) else { return false }
        if let n = entry["complete"] as? NSNumber { return n.boolValue }
        return true
    }

    // The quality an entry was downloaded at ("360p", "720p"...), "" for entries written before
    // quality was selectable. Shown in DownloadsVC and used by the download modal to mark the
    // tier already on disk.
    static func qualityLabel(for videoId: String) -> String {
        guard let entry = rawList().first(where: { ($0["id"] as? String) == videoId }) else { return "" }
        return (entry["dl_quality"] as? String) ?? ""
    }

    // True when this download holds AUDIO ONLY. Stored rather than inferred, because an
    // audio-only bundle is byte-shaped exactly like a video one. The player uses it to keep the
    // thumbnail on screen instead of showing an empty black video area.
    // NSNumber-boxed: a direct `as? Bool` returns nil on the 5.1.5 runtime.
    static func isAudioOnly(_ videoId: String) -> Bool {
        guard let entry = rawList().first(where: { ($0["id"] as? String) == videoId }) else { return false }
        return ((entry["dl_audio"] as? NSNumber)?.boolValue) ?? false
    }

    // The audio track a download holds (VideoStream.audioKey): "" = the original, which is also
    // what every download made before tracks were offered reads as. Compared before a download
    // resumes on top of what is on disk, since its segments are in that language.
    static func audioKey(for videoId: String) -> String {
        guard let entry = rawList().first(where: { ($0["id"] as? String) == videoId }) else { return "" }
        return (entry["dl_track"] as? String) ?? ""
    }

    // The track's name for the video page ("French", "Spanish (auto)"), "" for the original.
    static func audioLabel(for videoId: String) -> String {
        guard let entry = rawList().first(where: { ($0["id"] as? String) == videoId }) else { return "" }
        return (entry["dl_track_name"] as? String) ?? ""
    }

    // `quality` nil = keep whatever the existing entry recorded. That is what lets register()
    // flip the complete flag at the end of a download without wiping the quality that
    // startHLSDownload stored when it began. The audio track rides with the quality: it is
    // written when the quality is, and kept when it is not.
    private static func store(_ video: Video, complete: Bool, quality: String? = nil,
                              audioOnly: Bool? = nil, audio: VideoStream? = nil) {
        var list = rawList()
        let existing = list.first { ($0["id"] as? String) == video.id }
        list.removeAll { ($0["id"] as? String) == video.id }
        var dict = video.toDict()
        dict["complete"] = complete
        if let q = quality {
            dict["dl_quality"] = q
        } else if let q = existing?["dl_quality"] as? String {
            dict["dl_quality"] = q
        }
        if let a = audioOnly {
            dict["dl_audio"] = a
        } else if let a = existing?["dl_audio"] {
            dict["dl_audio"] = a
        }
        if quality != nil {
            let original = audio?.audioKey.isEmpty ?? true
            dict["dl_track"] = audio?.audioKey ?? ""
            dict["dl_track_name"] = original ? "" : (audio?.audioLabel ?? "")
        } else {
            if let t = existing?["dl_track"] { dict["dl_track"] = t }
            if let n = existing?["dl_track_name"] { dict["dl_track_name"] = n }
        }
        list.insert(dict, at: 0)
        UserDefaults.standard.set(list, forKey: defaultsKey)
        forgetSize(video.id)   // starting, finishing or failing changes what is on disk
        UserDefaults.standard.synchronize()
    }

    // Delete whichever shape is on disk. Both are attempted: a quality switch can briefly leave
    // a stale .mp4 next to a new bundle, and leaving either behind would strand the bytes.
    private static func removeFiles(_ videoId: String) {
        try? FileManager.default.removeItem(atPath: filePath(for: videoId))
        try? FileManager.default.removeItem(atPath: bundleDir(for: videoId))
    }

    static func remove(_ videoId: String) {
        // Stop an in-flight transfer FIRST. Without this, deleting a downloading row leaves it
        // writing into the file or directory we just deleted — and its completion would then
        // re-register the entry the user asked us to remove.
        cancelDownload(videoId)
        PhotoExporter.shared.downloadRemoved(videoId)   // same reason: it reads the files deleted below
        FileExporter.shared.downloadRemoved(videoId)    // and so does a Save as File of it
        removeFiles(videoId)
        var list = rawList()
        list.removeAll { ($0["id"] as? String) == videoId }
        UserDefaults.standard.set(list, forKey: defaultsKey)
        forgetSize(videoId)
        clearPosition(for: videoId)
        clearWatched(videoId)
        UserDefaults.standard.synchronize()
    }

    // How to play a completed download. A progressive file plays straight off disk; an HLS
    // bundle has to go back through StreamProxy, because AVPlayer on iOS 6/7 will not open a
    // playlist from a file:// URL. Either way there is no network involved — callers treat
    // both as local (no reconnect watchdog). nil = nothing playable for this id.
    //
    // Centralised here so the player VC and StreamResolver can't drift on which shape is which.
    static func playbackURL(for videoId: String) -> URL? {
        switch kind(for: videoId) {
        case .none:        return nil
        case .progressive: return URL(fileURLWithPath: filePath(for: videoId))
        case .hls:         return StreamProxy.shared.offlineHLSURL(dir: bundleDir(for: videoId))
        }
    }

    // Free space on the Documents volume, in bytes. 0 when it can't be determined (in which
    // case callers skip the "not enough room" warning rather than blocking a download).
    static func freeDiskBytes() -> Int64 {
        guard let attrs = try? FileManager.default.attributesOfFileSystem(forPath: dirPath),
              let n = (attrs[.systemFreeSize] as? NSNumber)?.int64Value else { return 0 }
        return n
    }

    // MARK: - Download queue (manager-owned, so a transfer survives navigation)
    //
    // Every download is a job, and the jobs run ONE AT A TIME, in the order they were asked for.
    // HLS downloads always took turns (OfflineDownloader has one serial queue) while each waiting
    // one claimed "Downloading 0%"; a 360p one ran beside them. Now every kind waits its turn in
    // the open — "Queued • 2nd" — which on an iPhone 4S is also the only sane way to run them.
    //
    // A job is kept in UserDefaults (`download_jobs`) until it completes or is deleted, so the
    // queue outlives the app: a download cut off by a quit, a crash or iOS ending the background
    // time is back in line at the next launch and carries on from what is on disk.
    //
    // A job stores the QUALITY it was asked for, not urls: googlevideo urls expire and can be
    // refused. Its first run uses the streams the video page handed over; any later run — a
    // retry, a resume after a relaunch — asks innertube again and finds the same tier in the
    // fresh answer (DownloadChoice.find), so a retry never reuses what just failed.
    //
    // Main thread only, like everything else here: OfflineDownloader and CurlFetcher report
    // progress and completion on main.

    enum JobState: String { case queued, running, paused, failed }
    enum JobKind: String { case progressive, hls, audio }

    // How the transfer being stopped should end: paused by the user, put back in line because
    // iOS took the background time away, or dropped because the download was deleted.
    private enum Stop { case none, pause, requeue, drop }

    private final class Job {
        let video: Video
        let quality: String          // "720p", "360p", "Audio only"
        let kind: JobKind
        let audioKey: String         // VideoStream.audioKey: found again in a fresh answer
        var captionKeys: [String]    // CaptionTrack.key: tracks are found again in a fresh answer
        var state: JobState
        var note = ""                // why it failed, for the row and the video page
        var progress: Float = 0
        var stopping = Stop.none
        // Memory only: the streams the video page had when the download was asked for. Used by
        // the first run; dropped on a failure so a retry asks for fresh ones.
        var handover: (stream: VideoStream, audio: VideoStream?, captions: [CaptionTrack])?

        init(video: Video, quality: String, kind: JobKind, audioKey: String, captionKeys: [String],
             state: JobState) {
            self.video = video; self.quality = quality; self.kind = kind; self.audioKey = audioKey
            self.captionKeys = captionKeys; self.state = state
        }
    }

    private static let jobsKey = "download_jobs"
    private static var jobs: [Job] = loadJobs()
    private static var runningId: String?
    // id → the transfer behind a running 360p download, so it can be stopped mid-file.
    private static var progressiveTransfers: [String: CurlFetcher] = [:]
    // iOS ended the background time: nothing starts again until the app is in front.
    private static var heldUntilActive = false
    private static var backgroundTask = UIBackgroundTaskIdentifier.invalid

    private static func job(_ videoId: String) -> Job? {
        return jobs.first { $0.video.id == videoId }
    }

    // MARK: Asking about a download

    // Queued or running — "on its way". A paused or failed one is not: the video page offers it
    // again (the same quality resumes it), as it did a partial download before the queue.
    static func isDownloading(_ videoId: String) -> Bool {
        guard let j = job(videoId) else { return false }
        return j.state == .queued || j.state == .running
    }

    static func isQueued(_ videoId: String) -> Bool { return job(videoId)?.state == .queued }
    static func jobState(for videoId: String) -> JobState? { return job(videoId)?.state }

    // Queued with nothing queued ahead of it: it starts as soon as the running one ends.
    static func isNextInLine(_ videoId: String) -> Bool {
        return jobs.first(where: { $0.state == .queued })?.video.id == videoId
    }
    static func hasRunningDownload() -> Bool { return runningId != nil }
    static func downloadingIds() -> [String] { return jobs.filter { isDownloading($0.video.id) }.map { $0.video.id } }
    static func progress(for videoId: String) -> Float { return job(videoId)?.progress ?? 0 }

    // The state of every job, for a list that rebuilds its rows when one changes.
    static func jobStates() -> [String: String] {
        var out: [String: String] = [:]
        for j in jobs { out[j.video.id] = j.state.rawValue }
        return out
    }

    // "Queued • 2nd" while waiting its turn (the running download is 1st), nil otherwise.
    static func queueText(for videoId: String) -> String? {
        guard let j = job(videoId), j.state == .queued else { return nil }
        var ahead = runningId == nil ? 0 : 1
        for other in jobs {
            if other === j { break }
            if other.state == .queued { ahead += 1 }
        }
        return ahead == 0 ? "Queued \u{2022} next" : "Queued \u{2022} \(ordinal(ahead + 1))"
    }

    // Why a download that is not on its way stopped: "Paused • 40%", or the failure reason.
    static func stoppedText(for videoId: String) -> String? {
        guard let j = job(videoId) else { return nil }
        switch j.state {
        case .paused: return j.progress > 0 ? "Paused \u{2022} \(Int(j.progress * 100))%" : "Paused"
        case .failed: return j.note.isEmpty ? "Download failed" : j.note
        default:      return nil
        }
    }

    // The status line of a download that is not finished: "Downloading 34%", "Queued • 2nd",
    // "Paused • 40%", "Refused by YouTube". nil = no job (finished, or a partial download from
    // before the queue existed).
    static func statusText(for videoId: String) -> String? {
        guard let j = job(videoId) else { return nil }
        if j.state == .running { return "Downloading \(Int(j.progress * 100))%" }
        return queueText(for: videoId) ?? stoppedText(for: videoId)
    }

    private static func ordinal(_ n: Int) -> String {
        let tens = n % 100
        if tens >= 11 && tens <= 13 { return "\(n)th" }
        switch n % 10 {
        case 1:  return "\(n)st"
        case 2:  return "\(n)nd"
        case 3:  return "\(n)rd"
        default: return "\(n)th"
        }
    }

    // MARK: Asking for a download

    // Put a download in the queue: `choice` from the video page's picker, `audio` the track an
    // HLS tier muxes against (nil otherwise), `captions` the ticked tracks.
    //
    // The same download asked for again carries on from what is on disk (a partial HLS bundle
    // keeps its segments, a partial 360p file its bytes); another quality or kind replaces it,
    // and its files go first — the resume check would otherwise silently reuse segments of the
    // wrong itag.
    static func enqueue(_ video: Video, choice: DownloadChoice, audio: VideoStream?,
                        captions: [CaptionTrack]) {
        let id = video.id
        // A transfer of this video is still unwinding from a delete; starting now would write
        // into the files it may yet touch.
        if runningId == id && job(id) == nil { return }
        let kind: JobKind = choice.isAudioOnly ? .audio : (choice.isProgressive ? .progressive : .hls)
        // The track it is in: the audio-only stream itself, or the one an HLS tier muxes; the
        // muxed 360p is always the original.
        let track = choice.isAudioOnly ? choice.stream : audio
        let trackKey = track?.audioKey ?? ""
        if let j = job(id) {
            if j.state == .queued || j.state == .running { return }
            if j.quality == choice.label && j.kind == kind && j.audioKey == trackKey {
                j.handover = (choice.stream, audio, captions)
                j.captionKeys = captions.map { $0.key }
                resume(id)
                return
            }
            jobs.removeAll { $0 === j }
        }

        let onDisk = self.kind(for: id)
        let same = qualityLabel(for: id) == choice.label && isAudioOnly(id) == (kind == .audio)
            && audioKey(for: id) == trackKey
            && !(kind == .progressive && onDisk == .hls) && !(kind != .progressive && onDisk == .progressive)
        if !same {
            removeFiles(id)
        }
        store(video, complete: false, quality: choice.label, audioOnly: kind == .audio, audio: track)

        let j = Job(video: video, quality: choice.label, kind: kind, audioKey: trackKey,
                    captionKeys: captions.map { $0.key }, state: .queued)
        j.handover = (choice.stream, audio, captions)
        jobs.append(j)
        saveJobs()
        askNotificationPermissionOnce()
        DebugLog.log("Downloads", "queued id=\(id) \(choice.label) \(kind.rawValue)"
            + (trackKey.isEmpty ? "" : " audio=\(trackKey)")
            + (same && onDisk != .none ? " (resuming what is on disk)" : "")
            + (runningId == nil ? "" : " — waits for \(runningId ?? "")"))
        pump()
    }

    // Stop a download without losing it: a running one stops at its next progress tick (~1 s)
    // and keeps what it wrote; a queued one just steps out of line.
    static func pause(_ videoId: String) {
        guard let j = job(videoId) else { return }
        switch j.state {
        case .queued:
            j.state = .paused
            saveJobs()
            DebugLog.log("Downloads", "paused id=\(videoId) (was queued)")
        case .running:
            j.stopping = .pause
            stopTransfer(videoId)
        default:
            break
        }
    }

    // Back in line — Resume for a paused download, Retry for a failed one. It keeps its place
    // in the order it was first asked for.
    //
    // Also Retry for a partial download left from before the queue existed, which has files and
    // an entry but no job: one is made from what the entry recorded (the quality, audio or not)
    // and what is on disk (a .mp4 = the muxed stream, a bundle = an HLS tier). It goes to the
    // back of the line and asks YouTube for fresh links when its turn comes.
    static func resume(_ videoId: String) {
        if let j = job(videoId) {
            guard j.state == .paused || j.state == .failed else { return }
            j.state = .queued
            j.note = ""
            saveJobs()
            DebugLog.log("Downloads", "resumed id=\(videoId) \(j.quality)")
            pump()
            return
        }
        let quality = qualityLabel(for: videoId)
        guard !isComplete(videoId), fileExists(videoId), !quality.isEmpty,
              let video = rawList().first(where: { ($0["id"] as? String) == videoId })
                  .flatMap({ Video.from(dict: $0) }) else { return }
        let kind: JobKind = isAudioOnly(videoId) ? .audio
                          : (self.kind(for: videoId) == .progressive ? .progressive : .hls)
        jobs.append(Job(video: video, quality: quality, kind: kind, audioKey: audioKey(for: videoId),
                        captionKeys: [], state: .queued))
        saveJobs()
        DebugLog.log("Downloads", "retrying partial id=\(videoId) \(quality) \(kind.rawValue) (no job before)")
        pump()
    }

    // "Download Next": a queued download moves ahead of every other queued one. The running
    // download is not interrupted.
    static func moveToNext(_ videoId: String) {
        guard let j = job(videoId), j.state == .queued,
              let first = jobs.firstIndex(where: { $0.state == .queued }) else { return }
        jobs.removeAll { $0 === j }
        jobs.insert(j, at: first)
        saveJobs()
        DebugLog.log("Downloads", "id=\(videoId) moved to next in line")
    }

    // Take a download out of the queue altogether (DownloadManager.remove, Reset All). A running
    // one is stopped; its completion still comes back, and until it has, nothing else starts —
    // so no other transfer runs while the files below are being deleted.
    static func cancelDownload(_ videoId: String) {
        guard let j = job(videoId) else { return }
        jobs.removeAll { $0 === j }
        saveJobs()
        if runningId == videoId {
            j.stopping = .drop
            stopTransfer(videoId)
        }
        DebugLog.log("Downloads", "removed id=\(videoId) from the queue")
    }

    // Both kinds are told: for a 360p download OfflineDownloader is the one fetching captions.
    private static func stopTransfer(_ videoId: String) {
        progressiveTransfers[videoId]?.cancel()
        OfflineDownloader.cancel(videoId)
    }

    // MARK: App lifecycle

    // At launch: downloads left queued (or cut off mid-transfer) by the last run carry on. A few
    // seconds late, so the first one does not compete with Home's feed for the network.
    static func restoreQueue() {
        let waiting = jobs.filter { $0.state == .queued }.count
        guard waiting > 0 else { return }
        DebugLog.log("Downloads", "\(waiting) download(s) left from last time — continuing shortly")
        let t = Timer(timeInterval: 4, target: QueueTimerTarget { pump() },
                      selector: #selector(QueueTimerTarget.fire), userInfo: nil, repeats: false)
        RunLoop.main.add(t, forMode: .common)
    }

    // Back in front after iOS ended the background time: the queue starts again.
    static func appBecameActive() {
        guard heldUntilActive else { return }
        heldUntilActive = false
        pump()
    }

    // MARK: Running the queue

    // Start the next queued download if none is running.
    private static func pump() {
        guard runningId == nil, !heldUntilActive else { return }
        guard let next = jobs.first(where: { $0.state == .queued }) else {
            endBackgroundTask()
            return
        }
        run(next)
    }

    private static func run(_ j: Job) {
        let id = j.video.id
        runningId = id
        j.state = .running
        j.note = ""
        j.stopping = .none
        saveJobs()
        beginBackgroundTask()
        DebugLog.log("Downloads", "start id=\(id) \(j.quality)"
            + (j.handover == nil ? " — asking YouTube for fresh links" : ""))

        if let h = j.handover {
            transfer(j, stream: h.stream, audio: h.audio, captions: h.captions)
            return
        }
        YoutubeAPI.getStreams(videoId: id) { streams, _, _, failure, captions in
            // Paused or deleted while the links were being asked for.
            guard j.stopping == .none else { finish(j, ok: false); return }
            guard let pick = DownloadChoice.find(j.quality, kind: j.kind, audioKey: j.audioKey,
                                                 in: streams) else {
                let why = !streams.isEmpty ? "\(j.quality) is no longer offered"
                        : (failure.isEmpty ? OfflineDownloader.connectionText : failure)
                finish(j, ok: false, note: why)
                return
            }
            transfer(j, stream: pick.stream, audio: pick.audio,
                     captions: captions.filter { j.captionKeys.contains($0.key) })
        }
    }

    private static func transfer(_ j: Job, stream: VideoStream, audio: VideoStream?,
                                 captions: [CaptionTrack]) {
        let id = j.video.id
        let progress: (Float) -> Void = { p in j.progress = p }
        switch j.kind {
        case .progressive:
            // Captions ride on OfflineDownloader's queue; the media on CurlFetcher's.
            OfflineDownloader.saveCaptionsOnly(captions, for: id)
            progressiveTransfers[id] = CurlFetcher.downloadToFile(url: stream.url,
                                                                  outputPath: filePath(for: id),
                                                                  resume: true,
                                                                  progress: progress) { ok in
                progressiveTransfers[id] = nil
                finish(j, ok: ok, note: OfflineDownloader.connectionText)
            }
        case .hls:
            guard let a = audio else {
                finish(j, ok: false, note: OfflineDownloader.unreadableText)
                return
            }
            OfflineDownloader.start(video: j.video, videoStream: stream, audioStream: a,
                                    captions: captions, progress: progress) { ok in
                finish(j, ok: ok, note: OfflineDownloader.failureNote(id) ?? OfflineDownloader.connectionText)
            }
        case .audio:
            OfflineDownloader.startAudio(video: j.video, audioStream: stream, captions: captions,
                                         progress: progress) { ok in
                finish(j, ok: ok, note: OfflineDownloader.failureNote(id) ?? OfflineDownloader.connectionText)
            }
        }
    }

    // Every run ends here, whatever happened, and the next queued download starts.
    private static func finish(_ j: Job, ok: Bool, note: String = "") {
        let id = j.video.id
        if runningId == id { runningId = nil }
        let stop = j.stopping
        j.stopping = .none
        switch stop {
        case .drop:
            break   // cancelDownload already took the job out; remove() deletes the files
        case .pause:
            j.state = .paused
            DebugLog.log("Downloads", "paused id=\(id) at \(Int(j.progress * 100))%")
        case .requeue:
            j.state = .queued
            DebugLog.log("Downloads", "id=\(id) back in line at \(Int(j.progress * 100))% (background time ended)")
        case .none:
            if ok {
                store(j.video, complete: true)   // keeps the quality and audio flags
                jobs.removeAll { $0 === j }
                DebugLog.log("Downloads", "complete id=\(id) \(j.quality)")
                notifyIfInBackground("Downloaded: \(j.video.title)")
            } else {
                j.state = .failed
                j.note = note.isEmpty ? OfflineDownloader.connectionText : note
                j.handover = nil   // a retry asks for fresh links
                DebugLog.log("Downloads", "failed id=\(id) at \(Int(j.progress * 100))%: \(j.note)")
                notifyIfInBackground("Download stopped: \(j.video.title) \u{2014} \(j.note)")
            }
            // "Save to Photos When Done" waits on exactly this. Not for a pause or a requeue:
            // the download is not over. Audio is never a Photos candidate.
            if j.kind != .audio { PhotoExporter.shared.downloadFinished(j.video, success: ok) }
        }
        saveJobs()
        pump()
    }

    // MARK: Notifications
    //
    // While the app is in the background, a download that finishes or fails — or a queue that
    // has to wait because iOS ended the background time — says so with a local notification
    // (UILocalNotification, iOS 4+). Nothing is posted while the app is in front: the row and
    // the video page already show it.
    //
    // iOS 8 and later only show one with the user's permission, asked once, at the first
    // download. Only the iOS 8 build asks: it is the one that runs there, and the call does not
    // exist before iOS 8.
    private static let notifyAskedKey = "download_notify_asked"

    private static func askNotificationPermissionOnce() {
        #if IOS8_TARGET
        guard !UserDefaults.standard.bool(forKey: notifyAskedKey) else { return }
        UserDefaults.standard.set(true, forKey: notifyAskedKey)
        UIApplication.shared.registerUserNotificationSettings(
            UIUserNotificationSettings(types: [.alert, .sound], categories: nil))
        #endif
    }

    private static func notifyIfInBackground(_ text: String) {
        guard UIApplication.shared.applicationState != .active else { return }
        let n = UILocalNotification()
        n.alertBody = text
        n.soundName = UILocalNotificationDefaultSoundName
        UIApplication.shared.presentLocalNotificationNow(n)
        DebugLog.log("Downloads", "notified: \(text)")
    }

    // MARK: Background time

    // While anything runs, the app asks iOS for background time (about 10 minutes on iOS 5/6,
    // 3 on iOS 7+), like a Save to Photos does. When it runs out the running download goes back
    // in line and the queue waits for the app to come back to the front.
    private static func beginBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(expirationHandler: {
            DebugLog.log("Downloads", "background time is up — the queue waits for the app")
            heldUntilActive = true
            if let id = runningId, let j = job(id) {
                j.stopping = .requeue
                stopTransfer(id)
                notifyIfInBackground("Downloads paused \u{2014} open oldpipe to carry on")
            }
            endBackgroundTask()
        })
    }

    private static func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    // MARK: Persistence

    // Strings and NSNumbers only: `as? Int` / `as? Float` on a boxed number returns nil on the
    // 5.1.5 runtime shipped for iOS 6.
    private static func loadJobs() -> [Job] {
        let raw = (UserDefaults.standard.array(forKey: jobsKey) as? [[String: Any]]) ?? []
        return raw.compactMap { d in
            guard let vd = d["video"] as? [String: Any], let video = Video.from(dict: vd),
                  let quality = d["quality"] as? String,
                  let kind = (d["kind"] as? String).flatMap({ JobKind(rawValue: $0) }) else { return nil }
            var state = (d["state"] as? String).flatMap({ JobState(rawValue: $0) }) ?? .queued
            if state == .running { state = .queued }   // the app ended mid-download: back in line
            let j = Job(video: video, quality: quality, kind: kind,
                        audioKey: (d["audio"] as? String) ?? "",
                        captionKeys: (d["captions"] as? [String]) ?? [], state: state)
            j.note = (d["note"] as? String) ?? ""
            j.progress = (d["progress"] as? NSNumber)?.floatValue ?? 0
            return j
        }
    }

    private static func saveJobs() {
        let raw: [[String: Any]] = jobs.map { j in
            ["video": j.video.toDict(), "quality": j.quality, "kind": j.kind.rawValue,
             "audio": j.audioKey, "captions": j.captionKeys, "state": j.state.rawValue, "note": j.note,
             "progress": NSNumber(value: j.progress)]
        }
        UserDefaults.standard.set(raw, forKey: jobsKey)
        // Written through now, not whenever UserDefaults gets round to it: iOS 5/6 have no
        // cfprefsd, so a job queued seconds before the app is killed was otherwise never on disk
        // and could not come back at the next launch. It only runs on a state change.
        UserDefaults.standard.synchronize()
    }

    // MARK: - Resume playback position (seconds)

    private static func positionsDict() -> [String: Any] {
        return UserDefaults.standard.dictionary(forKey: positionsKey) ?? [:]
    }

    // Stored as NSNumber — read via .doubleValue (the iOS 6 / Swift 5.1.5 runtime
    // returns nil for a direct `as? Double` cast).
    static func position(for videoId: String) -> Double {
        return (positionsDict()[videoId] as? NSNumber)?.doubleValue ?? 0
    }

    static func savePosition(_ seconds: Double, for videoId: String) {
        var d = positionsDict()
        d[videoId] = seconds
        UserDefaults.standard.set(d, forKey: positionsKey)
        clearWatched(videoId)   // a mid-video position means it's in progress again
    }

    static func clearPosition(for videoId: String) {
        var d = positionsDict()
        guard d[videoId] != nil else { return }   // nothing to remove: skip rewriting the store
        d[videoId] = nil
        UserDefaults.standard.set(d, forKey: positionsKey)
    }

    // MARK: - Watched (fully played to the end)

    // Marked when playback reaches the end (see VideoPlayer). The resume position is
    // cleared so it replays from the start, but the "watched" flag persists so DownloadsVC
    // can show a full progress bar. Cleared again as soon as a new mid-video position saves.
    static func markWatched(_ videoId: String) {
        clearPosition(for: videoId)
        var ids = (UserDefaults.standard.array(forKey: watchedKey) as? [String]) ?? []
        if !ids.contains(videoId) { ids.append(videoId) }
        UserDefaults.standard.set(ids, forKey: watchedKey)
    }

    // Called by every savePosition — every 5 s of playback — so it only rewrites the store when
    // the video was actually marked.
    static func clearWatched(_ videoId: String) {
        var ids = (UserDefaults.standard.array(forKey: watchedKey) as? [String]) ?? []
        guard ids.contains(videoId) else { return }
        ids.removeAll { $0 == videoId }
        UserDefaults.standard.set(ids, forKey: watchedKey)
    }

    // Delete every downloaded file and clear all download-related state, including
    // playback positions and watched flags for streamed-only videos (Settings → Reset All).
    static func clearAll() {
        // Each entry the way remove() takes it down. A cancelled download keeps the queue's
        // running slot until its transfer unwinds and reports back, which also keeps a new
        // download of the same video from starting into the files being deleted here.
        for entry in rawList() {
            guard let id = entry["id"] as? String else { continue }
            cancelDownload(id)
            PhotoExporter.shared.downloadRemoved(id)
            FileExporter.shared.downloadRemoved(id)
            removeFiles(id)
        }
        jobs.removeAll()
        UserDefaults.standard.removeObject(forKey: jobsKey)
        UserDefaults.standard.removeObject(forKey: defaultsKey)
        UserDefaults.standard.removeObject(forKey: positionsKey)
        UserDefaults.standard.removeObject(forKey: watchedKey)
        UserDefaults.standard.removeObject(forKey: sizesKey)
        sizeCache = [:]
        sizeEpoch += 1
        UserDefaults.standard.synchronize()
    }

    // All videos whose files still exist on disk (complete OR partial), and queued ones.
    static func all() -> [Video] {
        return rawList().compactMap { Video.from(dict: $0) }
            .filter { fileExists($0.id) || job($0.id) != nil }
    }

    // What DownloadsVC shows for each row, from one read of each store. The per-video helpers
    // (isComplete, qualityLabel, position) each read and convert a whole store, so calling
    // them row by row multiplied that by the length of the list.
    struct Snapshot {
        let videos: [Video]                 // as all()
        let incomplete: Set<String>
        let quality: [String: String]
        let watched: Set<String>
        let positions: [String: Double]     // resume points, for the listed videos only
    }

    static func snapshot() -> Snapshot {
        let list = rawList()
        var incomplete = Set<String>()
        var quality: [String: String] = [:]
        for entry in list {
            guard let id = entry["id"] as? String else { continue }
            // Same rules as isComplete and qualityLabel: no flag = a legacy, complete entry.
            if let n = entry["complete"] as? NSNumber, !n.boolValue { incomplete.insert(id) }
            quality[id] = (entry["dl_quality"] as? String) ?? ""
        }
        // A queued download is listed before it has written anything.
        let videos = list.compactMap { Video.from(dict: $0) }.filter { fileExists($0.id) || job($0.id) != nil }
        let play = playState(for: videos.map { $0.id })
        return Snapshot(videos: videos, incomplete: incomplete, quality: quality,
                        watched: play.watched, positions: play.positions)
    }

    // Watched marks and resume points for these videos, from one read of each store — for a
    // list that shows a progress bar per row (DownloadsVC, HistoryVC), where a lookup per row
    // would read and convert the whole store again each time.
    static func playState(for videoIds: [String]) -> (watched: Set<String>, positions: [String: Double]) {
        let watchedIds = Set((UserDefaults.standard.array(forKey: watchedKey) as? [String]) ?? [])
        let allPositions = positionsDict()
        var watched = Set<String>()
        var positions: [String: Double] = [:]
        for id in videoIds {
            if watchedIds.contains(id) { watched.insert(id) }
            if let p = (allPositions[id] as? NSNumber)?.doubleValue { positions[id] = p }
        }
        return (watched, positions)
    }

    // Human-readable size on disk, e.g. "11.4 MB". For an HLS bundle this sums every segment,
    // so it stays meaningful while a download is still filling the directory. Served from the
    // size cache when it can be (see below); measured on the spot otherwise. Main thread.
    static func fileSizeText(for videoId: String) -> String {
        if let b = cachedSize(for: videoId) { return sizeText(bytes: b) }
        let b = diskBytes(for: videoId)
        if !isDownloading(videoId) { remember(b, for: videoId) }
        return sizeText(bytes: b)
    }

    static func sizeText(bytes: Int64) -> String {
        guard bytes > 0 else { return "" }
        return String(format: "%.1f MB", Double(bytes) / (1024.0 * 1024.0))
    }

    // MARK: - Size cache
    //
    // Sizing an HLS download stats every one of its segment files — about 240 for 20 minutes
    // at 720p — and DownloadsVC did it for every row, on the main thread, on every appear: with
    // a few long downloads, a freeze of a second or more on an iPhone 4S. Nothing writes into a
    // download that is not in flight, so its size is measured once and kept, across launches
    // (`download_sizes`). store() — a download starting, finishing or failing — and remove()
    // forget an entry; an in-flight download is never cached. Main thread only.
    private static let sizesKey = "download_sizes"
    private static var sizeCache: [String: Int64] = {
        var out: [String: Int64] = [:]
        // NSNumber-boxed: a direct `as? Int64` returns nil on the 5.1.5 runtime (iOS 6).
        for (id, v) in UserDefaults.standard.dictionary(forKey: sizesKey) ?? [:] {
            if let n = (v as? NSNumber)?.int64Value { out[id] = n }
        }
        return out
    }()
    // Bumped by every forget, so a measurement that started before one is not cached after it.
    private static var sizeEpoch = 0
    private static let sizeQueue = AppQueue(label: "com.oldpipe.dlsize")

    static func cachedSize(for videoId: String) -> Int64? {
        return isDownloading(videoId) ? nil : sizeCache[videoId]
    }

    private static func remember(_ bytes: Int64, for videoId: String) {
        sizeCache[videoId] = bytes
        saveSizes()
    }

    private static func forgetSize(_ videoId: String) {
        sizeEpoch += 1
        guard sizeCache.removeValue(forKey: videoId) != nil else { return }
        saveSizes()
    }

    private static func saveSizes() {
        var d: [String: NSNumber] = [:]
        for (id, b) in sizeCache { d[id] = NSNumber(value: b) }
        UserDefaults.standard.set(d, forKey: sizesKey)
    }

    // Measures these downloads off the main thread; the completion gets every size, on main.
    static func measureSizes(_ videoIds: [String], completion: @escaping ([String: Int64]) -> Void) {
        let epoch = sizeEpoch
        sizeQueue.async {
            var sizes: [String: Int64] = [:]
            for id in videoIds { sizes[id] = diskBytes(for: id) }
            AppQueue.main.async {
                if epoch == sizeEpoch {
                    for (id, b) in sizes where !isDownloading(id) { sizeCache[id] = b }
                    saveSizes()
                }
                completion(sizes)
            }
        }
    }

    // Bytes on disk for whichever shape this download is (0 = nothing there).
    static func diskBytes(for videoId: String) -> Int64 {
        switch kind(for: videoId) {
        case .none:        return 0
        case .progressive: return byteSize(filePath(for: videoId))
        case .hls:         return bundleByteSize(for: videoId)
        }
    }

    // Total bytes of an HLS bundle (playlist + every segment written so far).
    static func bundleByteSize(for videoId: String) -> Int64 {
        let dir = bundleDir(for: videoId)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return 0 }
        var total: Int64 = 0
        for name in names {
            total += byteSize((dir as NSString).appendingPathComponent(name))
        }
        return total
    }

    // NSNumber-boxed read: a direct `as? Int64` returns nil on the 5.1.5 runtime (iOS 6).
    private static func byteSize(_ path: String) -> Int64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let n = (attrs[.size] as? NSNumber)?.int64Value else { return 0 }
        return n
    }

    private static func rawList() -> [[String: Any]] {
        return (UserDefaults.standard.array(forKey: defaultsKey) as? [[String: Any]]) ?? []
    }
}

// MARK: - DownloadChoice
// One thing a video can be saved as: a row of the video page's Download picker, and what a
// queued download looks for again in a fresh player answer when it is retried or resumed.
struct DownloadChoice {
    let label: String           // "720p", "Audio only"
    let stream: VideoStream
    let isProgressive: Bool
    let isAudioOnly: Bool
    let estimatedBytes: Int64

    // Every video tier, ascending. The progressive stream comes first because it is the
    // cheapest and the only one that lands as a plain .mp4; the HLS tiers follow in StreamTiers
    // order. Empty = nothing downloadable (an adaptive-only answer with no audio to mux against).
    // `audioKey` as in StreamPick: with audio other than the original, 360p is the adaptive
    // tier muxed with it, since the progressive file only has the original.
    static func videoChoices(_ streams: [VideoStream], audioKey: String? = nil) -> [DownloadChoice] {
        var out: [DownloadChoice] = []
        if let p = StreamPick.preferred(streams, audioKey: audioKey) {
            out.append(DownloadChoice(label: StreamPick.label(p), stream: p, isProgressive: true,
                                      isAudioOnly: false, estimatedBytes: p.contentLength))
        }
        if let audio = StreamPick.audioForHLS(streams, audioKey: audioKey) {
            for s in StreamPick.hlsOptions(streams, audioKey: audioKey) {
                // A transmuxed TS carries the video + audio payload plus MPEG-TS framing
                // (188-byte packets, PES headers, PAT/PMT) — about 5% over the DASH pair.
                let raw = s.contentLength + audio.contentLength
                let est = raw > 0 ? Int64(Double(raw) * 1.05) : 0
                out.append(DownloadChoice(label: StreamPick.label(s), stream: s, isProgressive: false,
                                          isAudioOnly: false, estimatedBytes: est))
            }
        }
        return out
    }

    // The audio-only choice, when the video publishes a transmuxable audio track: the track
    // that would play (StreamPick.audioForHLS).
    static func audioChoice(_ streams: [VideoStream], audioKey: String? = nil) -> DownloadChoice? {
        guard let audio = StreamPick.audioForHLS(streams, audioKey: audioKey) else { return nil }
        let est = audio.contentLength > 0 ? Int64(Double(audio.contentLength) * 1.05) : 0
        return DownloadChoice(label: "Audio only", stream: audio, isProgressive: false,
                              isAudioOnly: true, estimatedBytes: est)
    }

    // The tier a queued download was asked for, in a fresh answer: its stream, and for an HLS
    // tier the audio track it muxes against. nil = this answer no longer offers it. The track
    // must be the very one asked for ("" = the original): segments already on disk are in that
    // language, and neither Settings nor a missing dub may switch it halfway.
    static func find(_ label: String, kind: DownloadManager.JobKind, audioKey: String,
                     in streams: [VideoStream]) -> (stream: VideoStream, audio: VideoStream?)? {
        switch kind {
        case .audio:
            guard let a = StreamPick.audioTrack(streams, key: audioKey) else { return nil }
            return (a, nil)
        case .progressive:
            guard audioKey.isEmpty,
                  let c = videoChoices(streams, audioKey: "").first(where: { $0.isProgressive && $0.label == label })
            else { return nil }
            return (c.stream, nil)
        case .hls:
            guard let audio = StreamPick.audioTrack(streams, key: audioKey),
                  let c = videoChoices(streams, audioKey: audioKey)
                      .first(where: { !$0.isProgressive && $0.label == label })
            else { return nil }
            return (c.stream, audio)
        }
    }
}

// Timer target for the queue's delayed start (a Timer retains its target, so the block lives
// exactly as long as the timer).
private final class QueueTimerTarget: NSObject {
    let block: () -> Void
    init(_ block: @escaping () -> Void) { self.block = block }
    @objc func fire() { block() }
}
