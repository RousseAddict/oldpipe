import UIKit

// MARK: - StreamResolver
// UI-independent resolution of a Video into a playable URL for the VideoPlayer singleton.
// This exists because the autoplay-next queue lives in VideoPlayer.shared and must advance
// even after VideoPlayerVC (which owns the interactive stream-loading + download fallback)
// has been popped — the mini bar keeps playback going. StreamResolver mirrors the VC's
// stream selection and iOS-version streaming path (direct googlevideo on iOS 7+, local
// StreamProxy on iOS 6) but deliberately has NO download fallback: if a stream can't be
// resolved, the queue simply stops rather than duplicating the VC's fragile fallback logic.

// MARK: - StreamTiers
// The itags the app knows how to play, in ONE place. This list used to exist twice — here and
// in VideoPlayerVC — so every change had to be made in both files or the two silently
// disagreed. Anything itag-shaped that both the VC and the resolver need belongs here.
enum StreamTiers {
    // Muxed 360p MP4 — the only format that can be played directly, downloaded or cast,
    // since all three need one self-contained file.
    static let muxed360 = 18
    // The DASH audio track backing every transmuxed quality.
    static let audio = 140
    // Not an itag but a stream on air. Its "url" is the live HLS master playlist from the
    // player answer (streamingData.hlsManifestUrl), played through StreamProxy's live route.
    static let liveHLS = -1

    // The height a stream on air plays at: Settings > Default Quality, with Auto meaning 360p
    // as it does for every other video.
    static func liveHeight() -> Int { return Int(AppSettings.defaultQuality) ?? 360 }
    // 360p adaptive tier, offered only when a response carries no muxed format at all.
    static let base360 = 134
    // Video-only H.264 tiers the transmuxer can serve, ascending: 480p30, 720p30, 720p60,
    // 1080p30, 1080p60. A 60fps upload ships its high tiers as itag 298/299 INSTEAD of 136/137
    // (YouTube drops the 30fps duplicate above 480p), so leaving those two out collapsed every
    // 60fps video to 360p/480p in the quality sheet.
    static let h264: [Int] = [135, 136, 298, 137, 299]
    // Settings > Default Video Quality: the preference order, highest first — selection steps
    // DOWN it looking for a tier this video actually has.
    static let qualityOrder = ["1080", "720", "480"]
    // The itags that can serve each quality level: the 30fps one first, then its 60fps
    // counterpart. Read through itags(forQuality:), never directly.
    private static let itagsForQuality: [String: [Int]] = ["1080": [137, 299], "720": [136, 298], "480": [135]]

    // Both variants of a quality level, best first for the Settings > Frame Rate preference.
    // The preference only REORDERS this list, it never filters it: a 60fps upload usually
    // publishes no 30fps tier above 480p, so dropping the 60fps itags for a "30 fps" reader
    // would cap those videos at 480p instead of giving them the resolution they asked for.
    static func itags(forQuality quality: String) -> [Int] {
        guard let tags = itagsForQuality[quality] else { return [] }
        return AppSettings.defaultFps == "60" ? Array(tags.reversed()) : tags
    }
}

// MARK: - StreamPick
// Which of a player answer's streams serves which purpose — for the same reason as StreamTiers:
// the video page and the download queue both pick from a streams list, and the queue re-picks
// from a FRESH list whenever a download is retried or resumed after a relaunch. Two copies of
// these rules would sooner or later pick different streams for the same "720p".
//
// The audio track is part of every pick. `audioKey` is a track picked by hand for this video
// (VideoStream.audioKey; "" = the original), nil when nothing was picked, in which case
// Settings > Language decides (audioForHLS). The muxed 360p carries the ORIGINAL audio only, so
// with any other track 360p comes from the adaptive tier instead (preferred returns nil, and
// hlsOptions then lists itag 134), the way it already does for an answer with no muxed format.
enum StreamPick {
    // The muxed stream to play/download directly, or nil when the answer carries none or the
    // audio to play is not the original. Fallbacks are restricted to progressive formats: an
    // adaptive match would be video-only and play silently.
    static func preferred(_ streams: [VideoStream], audioKey: String? = nil) -> VideoStream? {
        return playsOriginal(streams, audioKey: audioKey) ? muxed(streams) : nil
    }

    // Whether the audio to play is the one the muxed file carries. Compared by track, not by
    // its label: a video whose only track is labelled a dub still has that track in its muxed
    // file.
    static func playsOriginal(_ streams: [VideoStream], audioKey: String? = nil) -> Bool {
        let tracks = audioTracks(streams)
        guard tracks.count > 1, let a = audioForHLS(streams, audioKey: audioKey) else { return true }
        return a.audioKey == original(tracks)?.audioKey
    }

    // The muxed stream whatever audio was picked: what a Chromecast plays, since it can only
    // play one self-contained file.
    static func muxed(_ streams: [VideoStream]) -> VideoStream? {
        return streams.first { $0.itag == StreamTiers.muxed360 }
            ?? streams.first { $0.isProgressive && $0.mimeType.contains("mp4") && !$0.mimeType.contains("av01") }
            ?? streams.first { $0.isProgressive && $0.mimeType.contains("video") }
            ?? streams.first { $0.isProgressive }
    }

    // Every audio track the transmuxer can mux (itag 140 with a sidx head: indexEnd > 0), in
    // YouTube's order. One for most videos; one per language for a dubbed one.
    static func audioTracks(_ streams: [VideoStream]) -> [VideoStream] {
        var seen = Set<String>()
        return streams.filter {
            $0.itag == StreamTiers.audio && $0.indexEnd > 0 && seen.insert($0.audioKey).inserted
        }
    }

    // The track a key names ("" = the original), or nil when this answer does not have it. A
    // queued download resumes through here: segments already on disk are in that language, so
    // it must not quietly continue in another one.
    static func audioTrack(_ streams: [VideoStream], key: String) -> VideoStream? {
        let tracks = audioTracks(streams)
        return key.isEmpty ? original(tracks) : tracks.first { $0.audioKey == key }
    }

    // The audio track to play or save. A track picked by hand wins while the answer has it;
    // otherwise, with Settings > Dubbed Audio on, the video's track in Settings > Language when
    // it has one — a human dub before a machine one — and in every other case the original.
    // An audio description is never picked by itself.
    static func audioForHLS(_ streams: [VideoStream], audioKey: String? = nil) -> VideoStream? {
        let tracks = audioTracks(streams)
        guard !tracks.isEmpty else { return nil }
        if let key = audioKey, let picked = audioTrack(streams, key: key) { return picked }
        let orig = original(tracks)
        guard AppSettings.dubbedAudio, tracks.count > 1 else { return orig }
        let lang = AppSettings.language
        if let o = orig, Captions.primaryLanguage(o.audioLang) == lang { return o }
        let mine = tracks.filter { Captions.primaryLanguage($0.audioLang) == lang }
        return mine.first { $0.audioKind == .dubbed } ?? mine.first { $0.audioKind == .dubbedAuto } ?? orig
    }

    // The original track, or failing a track marked so, the first one meant to be listened to.
    private static func original(_ tracks: [VideoStream]) -> VideoStream? {
        return tracks.first { $0.audioKind == .original }
            ?? tracks.first { $0.audioKind == .dubbed || $0.audioKind == .dubbedAuto }
            ?? tracks.first
    }

    // Video-only H.264 streams the transmux pipeline can serve, ascending quality (480p, 720p,
    // 1080p). Empty when there is no audio track (no way to mux). 360p (itag 134) joins only
    // when the muxed 360p cannot serve — no muxed format, or audio other than the original —
    // otherwise it would duplicate the muxed 360p.
    static func hlsOptions(_ streams: [VideoStream], audioKey: String? = nil) -> [VideoStream] {
        guard audioForHLS(streams, audioKey: audioKey) != nil else { return [] }
        var tags = StreamTiers.h264
        if preferred(streams, audioKey: audioKey) == nil { tags.insert(StreamTiers.base360, at: 0) }
        return tags.compactMap { tag in
            streams.first { $0.itag == tag && $0.indexEnd > 0 && $0.mimeType.contains("avc1") }
        }
    }

    // What a stream is called in the quality and download menus ("720p", "720p60").
    static func label(_ s: VideoStream) -> String {
        return s.quality.isEmpty ? "itag \(s.itag)" : s.quality
    }
}

struct ResolvedStream {
    let url: URL
    let isLocal: Bool
}

// A stream whose network resolution is done but whose final playable URL is not yet built.
// `finalize` turns it into a ResolvedStream at the moment of playback. Splitting the two
// steps lets callers prefetch the (slow) network part ahead of time WITHOUT registering a
// StreamProxy route early — doing so bumps the proxy generation and would abort a
// currently-playing iOS-6 stream. `.local` = a completed download; `.remote` = a raw
// googlevideo URL not yet proxy-wrapped.
enum PreparedStream {
    // A completed download, carried as the VIDEO ID rather than a URL: an HLS bundle's URL is a
    // StreamProxy route, and registering one bumps the proxy generation — which would abort the
    // currently-playing stream at prepare time, the exact thing this split exists to avoid.
    // finalize() builds it at the moment of the switch.
    case localDownload(String)
    // Carries the FULL streams list (not just the picked URL) so finalize can apply the
    // Settings > Default Video Quality preference at the moment of playback — deciding at
    // prepare time would be equally valid, but keeping the raw list defers the HLS-vs-360p
    // choice next to where the StreamProxy route is actually registered.
    case remote([VideoStream])
}

final class StreamResolver {

    // The muxed 360p stream (itag 18), falling back to any other PROGRESSIVE MP4/video stream,
    // whatever audio track is picked: what the Chromecast plays (CastController), as it can
    // only take one self-contained file. Adaptive formats are excluded on purpose: they are
    // video-only and would play silently. Returns nil for an adaptive-only response.
    static func pickPreferred(_ streams: [VideoStream]) -> VideoStream? {
        return StreamPick.muxed(streams)
    }

    // The 360p adaptive tier (itag 134): the 360p when the muxed format cannot serve — none in
    // the answer, or audio other than the original — in which case playback can only happen
    // through the transmux pipeline.
    private static func fallbackHLSStream(_ streams: [VideoStream], audioKey: String?) -> VideoStream? {
        guard StreamPick.audioForHLS(streams, audioKey: audioKey) != nil else { return nil }
        return streams.first { $0.itag == StreamTiers.base360 && $0.indexEnd > 0 && $0.mimeType.contains("avc1") }
    }

    // Settings > Default Video Quality, applied to non-interactive playback paths (playlist
    // autoplay-next, Shorts). Mirrors VideoPlayerVC.defaultQualityStream but works off a raw
    // streams array (no VC state). Steps DOWN from the preferred tier through 720p/480p if the
    // exact match isn't available. Returns nil for "auto" or when no HLS tier / audio track
    // exists for this video — callers then fall through to the normal 360p path.
    static func defaultQualityStream(_ streams: [VideoStream]) -> VideoStream? {
        let pref = AppSettings.defaultQuality
        guard pref != "auto", StreamPick.audioForHLS(streams) != nil else { return nil }
        let opts: [VideoStream] = StreamTiers.h264.compactMap { tag in
            streams.first { $0.itag == tag && $0.indexEnd > 0 && $0.mimeType.contains("avc1") }
        }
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

    // The transmuxable tier matching an itag that is already playing (see VideoPlayer.activeItag).
    // Returns nil for the muxed 360p itag — that one is not an HLS tier and is reached through
    // StreamPick.preferred instead — and when the tier is absent from this response.
    private static func tierStream(_ streams: [VideoStream], itag: Int) -> VideoStream? {
        guard itag != StreamTiers.muxed360, StreamPick.audioForHLS(streams) != nil else { return nil }
        return streams.first { $0.itag == itag && $0.indexEnd > 0 && $0.mimeType.contains("avc1") }
    }

    // Wraps a chosen HLS video stream + its audio track into a local StreamProxy transmux URL.
    // Returns nil if the audio track is missing or the proxy couldn't build a route.
    private static func hlsResolvedStream(_ vStream: VideoStream, _ streams: [VideoStream],
                                          audioKey: String?) -> ResolvedStream? {
        guard let aStream = StreamPick.audioForHLS(streams, audioKey: audioKey),
              let local = StreamProxy.shared.hlsURL(videoURL: vStream.url, audioURL: aStream.url,
                                                    videoIndexEnd: vStream.indexEnd,
                                                    audioIndexEnd: aStream.indexEnd) else { return nil }
        if StreamPick.audioTracks(streams).count > 1 {
            DebugLog.log("StreamResolver", "audio \(aStream.audioTrackId) \(aStream.audioKind.rawValue)"
                + (audioKey == nil ? " (Settings)" : " (picked)"))
        }
        return ResolvedStream(url: local, isLocal: false)
    }

    // Resolve a video to a playable URL. A completed offline download takes priority (no
    // network); otherwise streams are fetched via innertube. `preferredItag` is the tier
    // already playing (a mid-playback reconnect — it wins, so the quality doesn't change under
    // the viewer); with none, the Default Video Quality preference is applied (via the local
    // HLS transmux proxy); if that is unset/unavailable, the preferred 360p format is picked
    // and either the direct googlevideo URL (iOS 7+) or a local StreamProxy URL (iOS 6) is
    // returned. completion fires on the main thread (getStreams already hops to main); its
    // argument is nil when nothing playable could be resolved. `audioKey` is the audio track
    // already playing (VideoPlayer.activeAudioKey), for the same reason as preferredItag; nil
    // lets Settings > Language choose (StreamPick.audioForHLS).
    static func resolve(_ video: Video, preferredItag: Int? = nil, audioKey: String? = nil,
                        completion: @escaping (ResolvedStream?) -> Void) {
        // A progressive download is a plain file; an HLS bundle goes back through StreamProxy.
        // Both are local (no network, no reconnect watchdog) — see DownloadManager.playbackURL.
        if DownloadManager.isDownloaded(video.id), let url = DownloadManager.playbackURL(for: video.id) {
            DebugLog.log("StreamResolver", "resolve id=\(video.id) -> local download")
            completion(ResolvedStream(url: url, isLocal: true))
            return
        }
        YoutubeAPI.getStreams(videoId: video.id) { streams, _, _, _, _ in
            // A stream on air has one way to play, whatever quality was asked for.
            if let live = streams.first(where: { $0.itag == StreamTiers.liveHLS }) {
                let local = StreamProxy.shared.liveURL(masterURL: live.url)
                DebugLog.log("StreamResolver", "resolve id=\(video.id) -> live HLS \(local == nil ? "FAILED" : "via proxy")")
                completion(local.map { ResolvedStream(url: $0, isLocal: false) })
                return
            }
            if let itag = preferredItag {
                // An explicit tier replaces the Settings default outright — including when it
                // is the muxed 360p itag, where falling through must NOT re-apply a default
                // that would bump the viewer back up to 720p/1080p.
                if let v = tierStream(streams, itag: itag),
                   let r = hlsResolvedStream(v, streams, audioKey: audioKey) {
                    DebugLog.log("StreamResolver", "resolve id=\(video.id) -> HLS transmux itag=\(itag) (active quality)")
                    completion(r)
                    return
                }
            } else if let vStream = defaultQualityStream(streams),
                      let r = hlsResolvedStream(vStream, streams, audioKey: audioKey) {
                DebugLog.log("StreamResolver", "resolve id=\(video.id) -> HLS transmux itag=\(vStream.itag)")
                completion(r)
                return
            }
            guard let preferred = StreamPick.preferred(streams, audioKey: audioKey) else {
                if let v = fallbackHLSStream(streams, audioKey: audioKey),
                   let r = hlsResolvedStream(v, streams, audioKey: audioKey) {
                    DebugLog.log("StreamResolver", "resolve id=\(video.id) -> HLS 360p (no muxed format, or not its audio)")
                    completion(r)
                    return
                }
                DebugLog.log("StreamResolver", "resolve id=\(video.id) -> FAILED, no usable stream (formats=\(streams.count))")
                completion(nil)
                return
            }
            let iosVersion = (UIDevice.current.systemVersion as NSString).floatValue
            if iosVersion >= 7.0 {
                if let u = URL(string: preferred.url) {
                    DebugLog.log("StreamResolver", "resolve id=\(video.id) -> direct itag=\(preferred.itag)")
                    completion(ResolvedStream(url: u, isLocal: false))
                } else {
                    DebugLog.log("StreamResolver", "resolve id=\(video.id) -> FAILED, invalid URL")
                    completion(nil)
                }
            } else if let local = StreamProxy.shared.localURL(for: preferred.url) {
                DebugLog.log("StreamResolver", "resolve id=\(video.id) -> proxy itag=\(preferred.itag)")
                completion(ResolvedStream(url: local, isLocal: false))
            } else {
                DebugLog.log("StreamResolver", "resolve id=\(video.id) -> FAILED, StreamProxy.localURL nil")
                completion(nil)
            }
        }
    }

    // Network-only half of resolve(): a completed download resolves immediately; otherwise the
    // innertube getStreams call runs and the FULL streams list is handed back UN-wrapped (no
    // StreamProxy route yet, no quality decision made). Safe to call ahead of time (prefetch)
    // without disturbing the active stream. completion fires on the main thread; nil = nothing
    // playable.
    static func prepare(_ video: Video, completion: @escaping (PreparedStream?) -> Void) {
        if DownloadManager.isDownloaded(video.id) {
            completion(.localDownload(video.id))
            return
        }
        YoutubeAPI.getStreams(videoId: video.id) { streams, _, _, _, _ in
            guard pickPreferred(streams) != nil || fallbackHLSStream(streams, audioKey: nil) != nil else {
                completion(nil)
                return
            }
            completion(.remote(streams))
        }
    }

    // Playback-time half: turn a PreparedStream into a playable ResolvedStream. Applies the
    // Default Video Quality preference first (via the local HLS transmux proxy); on iOS 6 this
    // is also where the StreamProxy route is finally registered (bumping the proxy generation at
    // the correct moment — the actual switch). Returns nil if the URL can't be built.
    static func finalize(_ prepared: PreparedStream) -> ResolvedStream? {
        switch prepared {
        case .localDownload(let videoId):
            guard let url = DownloadManager.playbackURL(for: videoId) else { return nil }
            return ResolvedStream(url: url, isLocal: true)
        case .remote(let streams):
            if let live = streams.first(where: { $0.itag == StreamTiers.liveHLS }) {
                return StreamProxy.shared.liveURL(masterURL: live.url).map { ResolvedStream(url: $0, isLocal: false) }
            }
            if let vStream = defaultQualityStream(streams),
               let r = hlsResolvedStream(vStream, streams, audioKey: nil) {
                return r
            }
            guard let preferred = StreamPick.preferred(streams) else {
                guard let v = fallbackHLSStream(streams, audioKey: nil) else { return nil }
                return hlsResolvedStream(v, streams, audioKey: nil)
            }
            let iosVersion = (UIDevice.current.systemVersion as NSString).floatValue
            if iosVersion >= 7.0 {
                guard let u = URL(string: preferred.url) else { return nil }
                return ResolvedStream(url: u, isLocal: false)
            } else if let local = StreamProxy.shared.localURL(for: preferred.url) {
                return ResolvedStream(url: local, isLocal: false)
            }
            return nil
        }
    }
}
