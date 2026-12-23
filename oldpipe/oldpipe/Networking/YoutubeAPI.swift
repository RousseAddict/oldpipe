import Foundation

// MARK: - YoutubeAPI
// Accesses YouTube via the internal innertube API.
// YouTube gates most innertube clients behind attestation (poToken/integrity). The ones that
// still work without it:
//   - WEB     : for search — returns twoColumnSearchResultsRenderer
//   - ANDROID : player, first leg — sent with player params "2AMB", it returns every adaptive
//               tier AND the muxed itag 18, all with plain urls that serve their full length.
//               Without the params its formats are SABR-only (no `url` at all).
//   - VISIONOS: player, second leg, now only the fallback for a video ANDROID gives no adaptive
//               tiers — its urls get refused past ~60 s of media on some videos, some days.
// When ANDROID carries adaptive tiers it is used alone; otherwise the two lists are merged
// (see resolveStreams).
// For both mobile clients only a CURRENT clientVersion is accepted — a stale version comes back
// FAILED_PRECONDITION, which is what made ANDROID look permanently dead in earlier notes.
// ANDROID_VR was dropped in 2026-08: bot-gated (LOGIN_REQUIRED) on effectively every video.
// All network calls go through CurlFetcher (libcurl + OpenSSL) for GCM cipher support on iOS 6.

class YoutubeAPI {

    // Visitor identity token. The player gates behind LOGIN_REQUIRED without it.
    // Captured from any innertube responseContext; bootstrapped on demand if absent.
    private static var cachedVisitorData = ""

    private static let baseURL = "https://www.youtube.com/youtubei/v1"

    // WEB client — search, channel pages, playlists, a video's suggestions and comments. Direct
    // browser-style request, in Settings > Language: asked in French, YouTube gives the titles a
    // creator (or YouTube itself) translated, and writes every count and date in French — which
    // the parsers read by position and through YTLanguage, never by English words. The player
    // requests stay in English (PlayerClient.context): asked in French, ANDROID marks the French
    // dub as the default audio track.
    private static var webClient: [String: Any] {
        return [
            "clientName": "WEB",
            "clientVersion": "2.20240304.00.00",
            "hl": YTLanguage.current,
            "gl": "US"
        ]
    }
    private static let webUserAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36"

    // One innertube player-client identity. `version` is the single field that decides whether
    // a request passes the bot check, and it also appears inside the User-Agent, so both are
    // built from the same string — bumping a client is one edit that cannot go half-done.
    // `deviceFields` carries whatever else that particular client needs to look plausible.
    private struct PlayerClient {
        let name: String
        let version: String
        let userAgent: String
        let deviceFields: [String: Any]
        // The player request's opaque `params`, sent when not empty.
        var params = ""

        // The `context.client` block for the request body.
        func context(visitorData: String) -> [String: Any] {
            var c: [String: Any] = [
                "clientName": name,
                "clientVersion": version,
                "hl": "en",
                "gl": "US"
            ]
            for (k, v) in deviceFields { c[k] = v }
            // visitorData is a WEB-issued identity (bootstrapVisitorData mints it off a WEB
            // search; a WEB-minted token is accepted here). ANDROID does not need it — but
            // VISIONOS absolutely does: without one every video comes back LOGIN_REQUIRED /
            // "Sign in to confirm you're not a bot", the adaptive leg yields nothing, and the
            // quality sheet ends up empty with playback silently limited to muxed 360p. Sent
            // for both clients rather than per-client: harmless to ANDROID, one less thing
            // to get wrong.
            if !visitorData.isEmpty { c["visitorData"] = visitorData }
            return c
        }
    }

    // First player leg. Supplies the muxed itag 18 (plain url, no cipher, no poToken) that
    // direct play, downloads and Chromecast depend on. Nothing else about the request matters
    // for passing the bot check: the gate keys off clientVersion ALONE — the endpoint host,
    // visitorData, cpn and even a mismatched User-Agent are all irrelevant. So androidVersion
    // is the one line to change when the player starts failing.
    // 21.26.364 verified live 2026-08-27 over 9 videos: identical results to the previous
    // 21.03.36 (same playability, same format lists, itag 18 present on 8 of 9). Bumped as
    // insurance against the version ageing out, not as a fix for anything observed.
    //
    // params "2AMB" (protobuf field 59 = 1), what the Kodi YouTube add-on sends: without it, by
    // 2026-12 ANDROID answered SABR-only on every video tried (no url at all, not even itag 18);
    // with it, 11 of 11 fresh videos came back with 134/135/136/137 (or 298/299) + 140 + 18, all
    // readable at 90% of their length, and the video "Refused by YouTube" on 2026-12-22 then
    // downloaded whole as 140, 135 and 18, segment by segment at full speed.
    private static let androidVersion = "21.26.364"
    private static let androidPlayer = PlayerClient(
        name: "ANDROID",
        version: androidVersion,
        userAgent: "com.google.android.youtube/\(androidVersion) (Linux; U; Android 15; US) gzip",
        deviceFields: [
            "platform": "MOBILE",
            "osName": "Android",
            "osVersion": "16",
            "androidSdkVersion": 36
        ],
        params: "2AMB")

    // Second player leg, the fallback source of adaptive tiers (134/135/136/137/140...) for a
    // video ANDROID gives none. On some videos, some days, its urls are refused (HTTP 403) past
    // ~60 s of media whatever identity is sent — NewPipe#13824, Kodi add-on #1699. `formats[]` is
    // always empty here, so it can never supply a muxed stream. Same version rule as ANDROID:
    // a stale clientVersion returns FAILED_PRECONDITION, so bump visionOSVersion when HD breaks.
    //
    // NOT the IOS client, which looks equivalent but hands out BYTE-CAPPED urls: on some videos
    // every IOS adaptive url answers 403 to any Range starting past ~50-57% of contentLength
    // (measured: itag 137 cap 57%, itag 140 cap 52% — i.e. only the first ~70s of a 134s video is
    // fetchable). The cap is fixed per url: a freshly minted url 403s on the tail immediately and
    // fetching sequentially from byte 0 does not move it. Since the transmuxer fetches a byte range
    // per HLS segment, that made playback die around the 1-minute mark with AVPlayer revising the
    // asset duration DOWN to whatever it managed to read. VISIONOS urls for the very same
    // videos/itags serve their full length. It also omits the AV1/39x tiers, which we never use.
    // (2026-12-22: that cap was the same ~60 s refusal; sent "2AMB" like ANDROID, IOS urls read
    // through to the end too.)
    private static let visionOSVersion = "1.02"
    private static let visionOSPlayer = PlayerClient(
        name: "VISIONOS",
        version: visionOSVersion,
        userAgent: "com.google.visionos.youtube/\(visionOSVersion)(RealityDevice14,1; U; CPU visionOS 25_6_0 like Mac OS X; US)",
        deviceFields: [
            "platform": "MOBILE",
            "deviceMake": "Apple",
            "deviceModel": "RealityDevice14,1",
            "osName": "visionOS",
            "osVersion": "25.6.0.23O471"
        ])

    private static let jsonHeaders = [
        "Content-Type: application/json",
        "Accept-Language: en-US,en;q=0.9"
    ]

    // Static parse queue (one reused thread) — never create DispatchQueue per call.
    private static let parseQueue = AppQueue(label: "com.oldpipe.ytparse")
    // Dedicated parse lane for the player path. The feed parses many large channel-browse
    // responses on parseQueue (serial); routing the player's parse through its own queue
    // means stream resolution never waits behind a backed-up feed-parse queue — the real
    // cause of "tap a video while the feed loads → stuck on loading for 30-40s".
    private static let playerParseQueue = AppQueue(label: "com.oldpipe.ytparse.player")
    // Dedicated parse lane for USER-INITIATED browse/search/related requests (priority:true).
    // Same reasoning as playerParseQueue: getting the bytes fast via the high-priority network
    // lane isn't enough — the parse must also skip the serial parseQueue that the background
    // feed jams with many large channel-browse parses. Without this, tapping a channel (or
    // searching) mid-feed-load returns bytes quickly but the PARSE waits 30-40s behind the feed.
    private static let interactiveParseQueue = AppQueue(label: "com.oldpipe.ytparse.interactive")

    private static func body(client: [String: Any], extra: [String: Any]) -> [String: Any] {
        var b: [String: Any] = ["context": ["client": client]]
        for (k, v) in extra { b[k] = v }
        return b
    }

    // MARK: - Search

    // completion: (videos, channels, token for the next page — "" when there is none, nil when
    // the request failed; the caller must keep the token it used on nil, or the list can never
    // ask for that page again).
    // A plain search lists videos, led by a channel when the words name one ("veritasium").
    // `channelsOnly` asks for channels alone: Search's Channels tab ("cooking" → 20 channels).
    static func search(query: String, channelsOnly: Bool = false,
                       completion: @escaping ([Video], [Channel], String?) -> Void) {
        var extra: [String: Any] = ["query": query]
        // The "Type: Channel" filter, a base64 protobuf like every params value. The next-page
        // token carries it, so searchContinuation needs no flag.
        if channelsOnly { extra["params"] = "EgIQAg%3D%3D" }
        let payload = body(client: webClient, extra: extra)
        guard let jsonStr = toJSON(payload) else { completion([], [], nil); return }
        let url = "\(baseURL)/search?prettyPrint=false"
        // Search is always user-initiated — use the high-priority lane so it preempts
        // any in-flight background feed load (see CurlFetcher feedTurnstile).
        CurlFetcher.postJSON(url: url, body: jsonStr, headers: jsonHeaders,
                             userAgent: webUserAgent, timeout: 30, priority: true) { data in
            guard let data = data else { completion([], [], nil); return }
            // Parse off main thread, on the interactive lane (search is always user-initiated).
            interactiveParseQueue.async {
                let result = parseSearchResults(data)
                AppQueue.main.async { completion(result.0, result.1, result.2) }
            }
        }
    }

    // The next page of a search, from the token the previous page ended with. The token
    // carries the query, so none is sent. Same completion contract as search().
    static func searchContinuation(token: String, completion: @escaping ([Video], [Channel], String?) -> Void) {
        let payload = body(client: webClient, extra: ["continuation": token])
        guard let jsonStr = toJSON(payload) else { completion([], [], nil); return }
        let url = "\(baseURL)/search?prettyPrint=false"
        CurlFetcher.postJSON(url: url, body: jsonStr, headers: jsonHeaders,
                             userAgent: webUserAgent, timeout: 30, priority: true) { data in
            guard let data = data else { completion([], [], nil); return }
            interactiveParseQueue.async {
                let result = parseSearchContinuation(data)
                AppQueue.main.async { completion(result.0, result.1, result.2) }
            }
        }
    }

    // MARK: - Player (stream URLs + video details)

    // completion: (streams, video details, full description text, failure reason, caption tracks)
    // failure reason is empty when streams came back; otherwise it is a user-facing
    // explanation of why there is nothing to play (bot check, paid, live, network...).
    //
    // reuse: true accepts a recent answer for the same video (see recentAnswers) instead of
    // asking again; completion still runs on a later turn of the main queue, as when it fetches.
    static func getStreams(videoId: String, reuse: Bool = false,
                           completion: @escaping ([VideoStream], Video?, String, String, [CaptionTrack]) -> Void) {
        if reuse, let a = recentAnswer(for: videoId) {
            DebugLog.log("YoutubeAPI", "player answer reused id=\(videoId)")
            AppQueue.main.async { completion(a.streams, a.video, a.desc, a.failure, a.captions) }
            return
        }
        let remembering: ([VideoStream], Video?, String, String, [CaptionTrack]) -> Void = { s, v, d, f, c in
            remember((s, v, d, f, c), for: videoId)
            completion(s, v, d, f, c)
        }
        if cachedVisitorData.isEmpty {
            bootstrapVisitorData { resolveStreams(videoId: videoId, completion: remembering) }
        } else {
            resolveStreams(videoId: videoId, completion: remembering)
        }
    }

    // The last few player answers, by video id. A page that shows a video the app has only just
    // resolved asked for it all over again: on a playlist advance StreamResolver has fetched the
    // streams a moment before the page wants the description and captions, and a page reopened
    // from the mini bar is showing the video the player is still playing from its own answer.
    // Each refetch was two requests on the high-priority lane, each holding the feed turnstile —
    // which the stream proxy and every HLS segment fetch wait on — for its whole transfer, right
    // as the new video was starting. Only callers passing reuse: true read this: a retry after a
    // failed stream, a recovery and a download's URL refresh always ask again, since a failure
    // may mean the URLs themselves stopped working (they are tied to the IP they were issued to).
    // Only complete answers are kept — a muxed format AND the adaptive tiers — so a second leg
    // that failed once is asked again rather than leaving a reopened page without its qualities.
    // Main thread only, like every getStreams caller.
    private static var recentAnswers: [(videoId: String, at: TimeInterval, answer: PlayerLeg)] = []
    private static let recentAnswerLimit = 3
    private static let recentAnswerMaxAge: TimeInterval = 600

    private static func recentAnswer(for videoId: String) -> PlayerLeg? {
        let now = ProcessInfo.processInfo.systemUptime
        guard let e = recentAnswers.first(where: { $0.videoId == videoId }),
              now - e.at < recentAnswerMaxAge else { return nil }
        return e.answer
    }

    // The format with this itag in the video's remembered answer, whatever its age: the player
    // stats only read its mime type, label and fps. nil once the answer has been dropped.
    static func recentStream(videoId: String, itag: Int) -> VideoStream? {
        return recentAnswers.first(where: { $0.videoId == videoId })?
            .answer.streams.first(where: { $0.itag == itag })
    }

    // Drop a video's answer — its stream failed, so its URLs may no longer work.
    static func forgetAnswer(for videoId: String) {
        recentAnswers.removeAll { $0.videoId == videoId }
    }

    private static func remember(_ answer: PlayerLeg, for videoId: String) {
        guard answer.streams.contains(where: { $0.isProgressive }),
              answer.streams.contains(where: { !$0.isProgressive }) else { return }
        recentAnswers.removeAll { $0.videoId == videoId }
        recentAnswers.insert((videoId, ProcessInfo.processInfo.systemUptime, answer), at: 0)
        if recentAnswers.count > recentAnswerLimit { recentAnswers.removeLast() }
    }

    // One player leg's answer: (streams, video details, description, failure reason, captions).
    private typealias PlayerLeg = (streams: [VideoStream], video: Video?, desc: String,
                                   failure: String, captions: [CaptionTrack])

    // Two-leg resolution. ANDROID (with its "2AMB" params) normally carries everything: the muxed
    // itag 18 (direct play / download / cast) and the fMP4 tiers (HLS transmux). It is then
    // delivered on its own as soon as it lands; the VISIONOS request still runs, and its answer
    // is dropped. When ANDROID has no adaptive tiers (SABR-only again, a gated video, a live
    // stream), VISIONOS supplies them and the two lists are MERGED.
    // Both legs are queued at once, back to back on the serial high-priority lane. Queuing
    // VISIONOS only after ANDROID had answered left a gap in which the video page's `next`
    // request took the lane, so every video waited for its related list before it could play.
    // Refreshing visitorData is NOT a fix for a gated response and is never attempted — the gate
    // is per-video and server-side, and fires with a freshly minted token and with none at all.
    private static func resolveStreams(videoId: String,
                                       completion: @escaping ([VideoStream], Video?, String, String, [CaptionTrack]) -> Void) {
        // Both legs complete on main (performPlayer hops there, and getStreams is only ever
        // called there), so they meet without a lock.
        var android: PlayerLeg?
        var visionOS: PlayerLeg?
        var delivered = false
        func deliverWhenReady() {
            guard !delivered, let a = android else { return }
            // !isProgressive == carries initRange/indexRange == usable by the HLS transmuxer.
            if a.streams.contains(where: { !$0.isProgressive }) {
                delivered = true
                DebugLog.log("YoutubeAPI", "\(androidPlayer.name) carried adaptive tiers id=\(videoId) — \(visionOSPlayer.name) answer not needed")
                completion(a.streams, a.video, a.desc, a.failure, a.captions)
                return
            }
            guard let v = visionOS else { return }
            delivered = true
            // Prefer the first leg's metadata; fall back to the second's when the first came
            // back empty-handed (gated video, livestream, or a failed request).
            let merged = a.streams + v.streams
            completion(merged,
                       a.video ?? v.video,
                       a.desc.isEmpty ? v.desc : a.desc,
                       merged.isEmpty ? (a.failure.isEmpty ? v.failure : a.failure) : "",
                       a.captions.isEmpty ? v.captions : a.captions)
        }
        performPlayer(videoId: videoId, client: androidPlayer) { s, v, d, f, c in
            android = (s, v, d, f, c)
            deliverWhenReady()
        }
        performPlayer(videoId: videoId, client: visionOSPlayer) { s, v, d, f, c in
            visionOS = (s, v, d, f, c)
            deliverWhenReady()
        }
    }

    // One player request against one client. Returns whatever that client gave, with no retry —
    // chaining the clients is resolveStreams' job.
    private static func performPlayer(videoId: String, client: PlayerClient,
                                      completion: @escaping ([VideoStream], Video?, String, String, [CaptionTrack]) -> Void) {
        var extra: [String: Any] = ["videoId": videoId]
        if !client.params.isEmpty { extra["params"] = client.params }
        let payload = body(client: client.context(visitorData: cachedVisitorData), extra: extra)
        guard let jsonStr = toJSON(payload) else { completion([], nil, "", "Could not build request", []); return }
        let url = "\(baseURL)/player?prettyPrint=false"
        CurlFetcher.postJSON(url: url, body: jsonStr, headers: jsonHeaders,
                             userAgent: client.userAgent,
                             timeout: 30, priority: true) { data in
            guard let data = data else {
                DebugLog.log("YoutubeAPI", "player request id=\(videoId) — no response (network/TLS)")
                completion([], nil, "", "Network error — no response from YouTube", [])
                return
            }
            playerParseQueue.async {
                let (streams, video, desc, status, failure, captions) = parsePlayerResponse(data, videoId: videoId)
                AppQueue.main.async {
                    DebugLog.log("YoutubeAPI", "\(client.name) player id=\(videoId) status=\(status) streams=\(streams.count)")
                    completion(streams, video, desc, failure, captions)
                }
            }
        }
    }

    // MARK: - Channel (videos + metadata)

    // completion: (videos, channel metadata, continuation token for next page or nil)
    // priority: true routes through the high-priority lane (preempts the background feed).
    // The HomeVC feed loop leaves it false; user-initiated channel navigation passes true.
    static func getChannelVideos(channelId: String, priority: Bool = false, completion: @escaping ([Video], Channel?, String?) -> Void) {
        // params "EgZ2aWRlb3PyBgQKAjoA" = the channel's "Videos" tab.
        let payload = body(client: webClient, extra: ["browseId": channelId, "params": "EgZ2aWRlb3PyBgQKAjoA"])
        guard let jsonStr = toJSON(payload) else { completion([], nil, nil); return }
        let url = "\(baseURL)/browse?prettyPrint=false"
        CurlFetcher.postJSON(url: url, body: jsonStr, headers: jsonHeaders,
                             userAgent: webUserAgent, timeout: 30, priority: priority) { data in
            guard let data = data else { completion([], nil, nil); return }
            (priority ? interactiveParseQueue : parseQueue).async {
                let result = parseChannelResponse(data, channelId: channelId)
                AppQueue.main.async { completion(result.0, result.1, result.2) }
            }
        }
    }

    // completion: (shorts videos, channel metadata, continuation token for next page or nil)
    static func getChannelShorts(channelId: String, priority: Bool = false, completion: @escaping ([Video], Channel?, String?) -> Void) {
        // params "EgZzaG9ydHPyBgUKA5oBAA%3D%3D" = the channel's "Shorts" tab.
        let payload = body(client: webClient, extra: ["browseId": channelId, "params": "EgZzaG9ydHPyBgUKA5oBAA%3D%3D"])
        guard let jsonStr = toJSON(payload) else { completion([], nil, nil); return }
        let url = "\(baseURL)/browse?prettyPrint=false"
        CurlFetcher.postJSON(url: url, body: jsonStr, headers: jsonHeaders,
                             userAgent: webUserAgent, timeout: 30, priority: priority) { data in
            guard let data = data else { completion([], nil, nil); return }
            (priority ? interactiveParseQueue : parseQueue).async {
                let result = parseChannelResponse(data, channelId: channelId)
                AppQueue.main.async { completion(result.0, result.1, result.2) }
            }
        }
    }

    // MARK: - Playlists (channel tab + contents)

    // The playlists listed on a channel's "Playlists" tab. One page only (~30) — the tab's
    // continuation is not wired up.
    static func getChannelPlaylists(channelId: String, priority: Bool = false, completion: @escaping ([YTPlaylist]) -> Void) {
        // params "EglwbGF5bGlzdHPyBgQKAkIA" = the channel's "Playlists" tab.
        let payload = body(client: webClient, extra: ["browseId": channelId, "params": "EglwbGF5bGlzdHPyBgQKAkIA"])
        guard let jsonStr = toJSON(payload) else { completion([]); return }
        let url = "\(baseURL)/browse?prettyPrint=false"
        CurlFetcher.postJSON(url: url, body: jsonStr, headers: jsonHeaders,
                             userAgent: webUserAgent, timeout: 30, priority: priority) { data in
            guard let data = data else { completion([]); return }
            (priority ? interactiveParseQueue : parseQueue).async {
                let result = parsePlaylistsResponse(data)
                AppQueue.main.async { completion(result) }
            }
        }
    }

    // The videos in a playlist. browseId is "VL" + the playlist id; the response uses the
    // same lockupViewModel shape as a channel page, so collectVideoItems parses it as-is and
    // paging continues through getChannelContinuation.
    // completion: (videos, continuation token for the next page or nil)
    static func getPlaylistVideos(playlistId: String, priority: Bool = false, completion: @escaping ([Video], String?) -> Void) {
        let payload = body(client: webClient, extra: ["browseId": "VL\(playlistId)"])
        guard let jsonStr = toJSON(payload) else { completion([], nil); return }
        let url = "\(baseURL)/browse?prettyPrint=false"
        CurlFetcher.postJSON(url: url, body: jsonStr, headers: jsonHeaders,
                             userAgent: webUserAgent, timeout: 30, priority: priority) { data in
            guard let data = data else { completion([], nil); return }
            (priority ? interactiveParseQueue : parseQueue).async {
                let result = parsePlaylistVideos(data)
                AppQueue.main.async { completion(result.0, result.1) }
            }
        }
    }

    // Fetch the next page of a channel's videos using a continuation token.
    // completion: (more videos, next continuation token or nil)
    static func getChannelContinuation(token: String, channelName: String, priority: Bool = false, completion: @escaping ([Video], String?) -> Void) {
        let payload = body(client: webClient, extra: ["continuation": token])
        guard let jsonStr = toJSON(payload) else { completion([], nil); return }
        let url = "\(baseURL)/browse?prettyPrint=false"
        CurlFetcher.postJSON(url: url, body: jsonStr, headers: jsonHeaders,
                             userAgent: webUserAgent, timeout: 30, priority: priority) { data in
            guard let data = data else { completion([], nil); return }
            (priority ? interactiveParseQueue : parseQueue).async {
                let result = parseContinuation(data, channelName: channelName)
                AppQueue.main.async { completion(result.0, result.1) }
            }
        }
    }

    // MARK: - Related videos (Next endpoint)

    // What the watch-page call brings back besides the player: one request, four answers.
    struct WatchNext {
        var related: [Video] = []
        // Next page of related videos, for getRelatedContinuation — "" when there is none.
        var relatedToken = ""
        // First batch of comments — "" when the video genuinely has no comment section, nil
        // when the request failed and nothing is known either way; the caller must not treat
        // nil as "comments are off".
        var commentsToken: String? = nil
        var chapters: [Chapter] = []
    }

    // Related ("Up next") videos for a watch page. WEB client returns the related panel
    // under twoColumnWatchNextResults.secondaryResults as lockupViewModel items, 20 at a time,
    // ending in the token for the next 20.
    // The same watch-page response also carries the continuation token for the comment
    // section, so it is handed back here: opening a video gets the token for free and the
    // Comments tab then costs exactly one request per batch instead of two.
    static func getRelated(videoId: String, priority: Bool = false, completion: @escaping (WatchNext) -> Void) {
        let payload = body(client: webClient, extra: ["videoId": videoId])
        guard let jsonStr = toJSON(payload) else { completion(WatchNext()); return }
        let url = "\(baseURL)/next?prettyPrint=false"
        CurlFetcher.postJSON(url: url, body: jsonStr, headers: jsonHeaders,
                             userAgent: webUserAgent, timeout: 30, priority: priority) { data in
            guard let data = data else { completion(WatchNext()); return }
            (priority ? interactiveParseQueue : parseQueue).async {
                let result = parseRelated(data, excludeId: videoId)
                AppQueue.main.async { completion(result) }
            }
        }
    }

    private static func parseRelated(_ data: Data, excludeId: String) -> WatchNext {
        guard let root = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            return WatchNext()
        }
        captureVisitorData(root)
        // The related panel lives under the secondaryResults column; walking just that
        // subtree avoids picking up the primary (currently-playing) video's own renderer.
        let twoCol = dict(dict(root["contents"])?["twoColumnWatchNextResults"])
        let secondary = twoCol?["secondaryResults"]
        var seen = Set<String>()
        seen.insert(excludeId)   // never list the video we're already watching
        var out = WatchNext()
        collectVideoItems(secondary, fallbackChannelId: "", fallbackChannelName: "", seen: &seen, into: &out.related)
        out.relatedToken = listToken(arr(dict(dict(secondary)?["secondaryResults"])?["results"]))
        out.commentsToken = findCommentsToken(root)
        out.chapters = parseChapters(root)
        return out
    }

    // The next page of related videos. Asked of the same `next` endpoint as the comments,
    // with a token of its own; the page comes back as an append action of lockups ending in
    // the token for the page after it.
    // completion: (videos, next token — "" when there is none, nil when the request failed)
    static func getRelatedContinuation(token: String, excludeId: String, completion: @escaping ([Video], String?) -> Void) {
        let payload = body(client: webClient, extra: ["continuation": token])
        guard let jsonStr = toJSON(payload) else { completion([], nil); return }
        let url = "\(baseURL)/next?prettyPrint=false"
        CurlFetcher.postJSON(url: url, body: jsonStr, headers: jsonHeaders,
                             userAgent: webUserAgent, timeout: 30, priority: true) { data in
            guard let data = data else { completion([], nil); return }
            interactiveParseQueue.async {
                let result = parseRelatedContinuation(data, excludeId: excludeId)
                AppQueue.main.async { completion(result.0, result.1) }
            }
        }
    }

    private static func parseRelatedContinuation(_ data: Data, excludeId: String) -> ([Video], String?) {
        guard let root = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            return ([], nil)
        }
        captureVisitorData(root)
        let endpoints = root["onResponseReceivedEndpoints"]
        var seen = Set<String>()
        seen.insert(excludeId)
        var results: [Video] = []
        collectVideoItems(endpoints, fallbackChannelId: "", fallbackChannelName: "", seen: &seen, into: &results)
        return (results, listToken(appendedItems(endpoints)))
    }

    // The items of every appendContinuationItemsAction in an onResponseReceived... list —
    // the shape every continuation page (search, related, channel) arrives in.
    private static func appendedItems(_ list: Any?) -> [[String: Any]] {
        var items: [[String: Any]] = []
        for entry in arr(list) ?? [] {
            if let ci = arr(dict(entry["appendContinuationItemsAction"])?["continuationItems"]) {
                items += ci
            }
        }
        return items
    }

    // The paging token of a list: its own continuationItemRenderer, one of the list's entries
    // (always the last one, in every response probed). Read from the list itself rather than
    // by searching the tree, which could find a token belonging to something nested in an
    // item — and dictionary order, hence "first found", is not stable in Swift. "" when the
    // list has none, which is how the last page says so.
    private static func listToken(_ items: [[String: Any]]?) -> String {
        for item in items ?? [] {
            if let cir = dict(item["continuationItemRenderer"]),
               let cc = dict(dict(cir["continuationEndpoint"])?["continuationCommand"]),
               let t = str(cc["token"]), !t.isEmpty {
                return t
            }
        }
        return ""
    }

    // Chapters are published on the watch page as the markers drawn under the scrubber, so
    // they come back on the same call as the related videos and the comments token — no
    // extra request. Two kinds exist: DESCRIPTION_CHAPTERS (author-written) and AUTO_CHAPTERS
    // (generated); the authored one wins when both are offered. The same map also carries
    // ANIMATION_ANNOTATION_MARKERS, which has no `chapters` key at all — hence the filter.
    private static func parseChapters(_ root: [String: Any]) -> [Chapter] {
        guard let overlay = dict(dict(root["playerOverlays"])?["playerOverlayRenderer"]),
              let decorated = dict(dict(overlay["decoratedPlayerBarRenderer"])?["decoratedPlayerBarRenderer"]),
              let bar = dict(dict(decorated["playerBar"])?["multiMarkersPlayerBarRenderer"]),
              let markers = arr(bar["markersMap"]) else { return [] }

        var fallback: [Chapter] = []
        for marker in markers {
            guard let chapters = arr(dict(marker["value"])?["chapters"]), !chapters.isEmpty else { continue }
            var parsed: [Chapter] = []
            for entry in chapters {
                guard let renderer = dict(entry["chapterRenderer"]),
                      let title = str(dict(renderer["title"])?["simpleText"]), !title.isEmpty else { continue }
                // NSNumber, never `as? Int`: the 5.1.5 runtime returns nil for a numeric
                // bridge cast, which would silently flatten every chapter onto 0:00.
                let millis = (renderer["timeRangeStartMillis"] as? NSNumber)?.doubleValue ?? 0
                parsed.append(Chapter(title: title, startSeconds: millis / 1000))
            }
            if parsed.isEmpty { continue }
            if str(marker["key"]) == "DESCRIPTION_CHAPTERS" { return parsed }
            if fallback.isEmpty { fallback = parsed }
        }
        return fallback
    }

    // MARK: - Comments (Next endpoint)

    // One batch of comments (20 per page from YouTube). The same call serves both the
    // top-level list and a single thread's replies — a reply token is just another
    // continuation into the same endpoint and comes back in the same shape.
    // completion: (comments, token for the NEXT batch — "" when this was the last page, nil
    // when the request failed. On nil the caller must keep the token it already holds: the
    // batch was never delivered, so overwriting it would strand the list with no way to ask
    // for that page again.
    static func getComments(token: String, priority: Bool = false, completion: @escaping ([Comment], String?) -> Void) {
        let payload = body(client: webClient, extra: ["continuation": token])
        guard let jsonStr = toJSON(payload) else { completion([], nil); return }
        let url = "\(baseURL)/next?prettyPrint=false"
        CurlFetcher.postJSON(url: url, body: jsonStr, headers: jsonHeaders,
                             userAgent: webUserAgent, timeout: 30, priority: priority) { data in
            guard let data = data else { completion([], nil); return }
            (priority ? interactiveParseQueue : parseQueue).async {
                let result = parseComments(data)
                AppQueue.main.async { completion(result.0, result.1) }
            }
        }
    }

    // Comments come back split in two: the text/author/counts as flat keyed entities under
    // frameworkUpdates, and the display order (plus each thread's reply token) under
    // onResponseReceivedEndpoints. Mutation order is NOT display order, so the renderer
    // list drives the result and the entities are only looked up by key.
    private static func parseComments(_ data: Data) -> ([Comment], String?) {
        guard let root = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            return ([], nil)   // unreadable response — a failure, not an exhausted list
        }
        captureVisitorData(root)

        var payloads: [String: [String: Any]] = [:]
        if let muts = arr(dict(dict(root["frameworkUpdates"])?["entityBatchUpdate"])?["mutations"]) {
            for m in muts {
                guard let p = dict(dict(m["payload"])?["commentEntityPayload"]),
                      let k = str(p["key"]), !k.isEmpty else { continue }
                payloads[k] = p
            }
        }
        guard !payloads.isEmpty else { return ([], "") }

        var order: [(key: String, replies: String, pinned: Bool)] = []
        var nextToken = ""
        walkCommentItems(root["onResponseReceivedEndpoints"] ?? root, order: &order, nextToken: &nextToken)

        var out: [Comment] = []
        for o in order {
            guard let p = payloads[o.key] else { continue }
            out.append(makeComment(p, repliesToken: o.replies, pinned: o.pinned))
        }
        return (out, nextToken)
    }

    private static func makeComment(_ p: [String: Any], repliesToken: String, pinned: Bool) -> Comment {
        let props = dict(p["properties"])
        let author = dict(p["author"])
        let toolbar = dict(p["toolbar"])
        return Comment(
            id: str(props?["commentId"]) ?? (str(p["key"]) ?? ""),
            author: str(author?["displayName"]) ?? "",
            // Already plain text on the WEB entity shape — no runs to assemble.
            text: str(dict(props?["content"])?["content"]) ?? "",
            published: str(props?["publishedTime"]) ?? "",
            likeCount: countField(str(toolbar?["likeCountNotliked"])),
            replyCount: countField(str(toolbar?["replyCount"])),
            isCreator: (author?["isCreator"] as? NSNumber)?.boolValue ?? false,
            isPinned: pinned,
            repliesToken: repliesToken
        )
    }

    // Toolbar counts are display strings, and "none" is spelled as a single SPACE — not ""
    // and not "0" — so they have to be trimmed before any is-it-empty test.
    private static func countField(_ raw: String?) -> String {
        let t = (raw ?? "").trimmingCharacters(in: .whitespaces)
        return t == "0" ? "" : t
    }

    // Collect comment view-models in render order. A thread is consumed whole (and never
    // recursed into) so that its replies' own continuation token can't be mistaken for the
    // next-page token of the list we are reading.
    private static func walkCommentItems(_ node: Any?,
                                         order: inout [(key: String, replies: String, pinned: Bool)],
                                         nextToken: inout String) {
        if let a = node as? [Any] {
            for v in a { walkCommentItems(v, order: &order, nextToken: &nextToken) }
            return
        }
        guard let d = node as? [String: Any] else { return }

        if let thread = dict(d["commentThreadRenderer"]) {
            if let vm = commentViewModel(thread["commentViewModel"]), let k = str(vm["commentKey"]) {
                order.append((k, firstContinuationToken(thread["replies"]) ?? "", vm["pinnedText"] != nil))
            }
            return
        }
        if let vm = commentViewModel(d["commentViewModel"]), let k = str(vm["commentKey"]) {
            order.append((k, "", vm["pinnedText"] != nil))
            return
        }
        if let cir = dict(d["continuationItemRenderer"]) {
            if let t = firstContinuationToken(cir) { nextToken = t }
            return
        }
        for (_, v) in d { walkCommentItems(v, order: &order, nextToken: &nextToken) }
    }

    // The view-model is sometimes wrapped in a second `commentViewModel` level — return
    // whichever dict actually holds `commentKey`.
    private static func commentViewModel(_ node: Any?) -> [String: Any]? {
        guard let d = dict(node) else { return nil }
        if d["commentKey"] != nil { return d }
        return dict(d["commentViewModel"])
    }

    private static func firstContinuationToken(_ node: Any?) -> String? {
        if let a = node as? [Any] {
            for v in a { if let t = firstContinuationToken(v) { return t } }
            return nil
        }
        guard let d = node as? [String: Any] else { return nil }
        if let cmd = dict(d["continuationCommand"]), let t = str(cmd["token"]), !t.isEmpty { return t }
        for (_, v) in d { if let t = firstContinuationToken(v) { return t } }
        return nil
    }

    // The watch page ships the comment list collapsed behind a continuation token, held by
    // the item section tagged "comment-item-section".
    private static func findCommentsToken(_ root: [String: Any]) -> String {
        guard let section = findCommentSection(root) else { return "" }
        return firstContinuationToken(section) ?? ""
    }

    private static func findCommentSection(_ node: Any?) -> [String: Any]? {
        if let a = node as? [Any] {
            for v in a { if let r = findCommentSection(v) { return r } }
            return nil
        }
        guard let d = node as? [String: Any] else { return nil }
        if let s = dict(d["itemSectionRenderer"]), str(s["sectionIdentifier"]) == "comment-item-section" {
            return s
        }
        for (_, v) in d { if let r = findCommentSection(v) { return r } }
        return nil
    }

    // Fetch a visitor identity token via a lightweight WEB search call.
    private static func bootstrapVisitorData(_ done: @escaping () -> Void) {
        let payload = body(client: webClient, extra: ["query": "youtube"])
        guard let jsonStr = toJSON(payload) else { done(); return }
        let url = "\(baseURL)/search?prettyPrint=false"
        CurlFetcher.postJSON(url: url, body: jsonStr, headers: jsonHeaders,
                             userAgent: webUserAgent, timeout: 20, priority: true) { data in
            if let data = data,
               let root = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] {
                captureVisitorData(root)
            }
            done()
        }
    }

    private static func captureVisitorData(_ root: [String: Any]) {
        guard cachedVisitorData.isEmpty,
              let rc = dict(root["responseContext"]),
              let vd = str(rc["visitorData"]), !vd.isEmpty else { return }
        cachedVisitorData = vd
    }

    // MARK: - JSON helpers

    private static func toJSON(_ obj: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: []) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // "1234567" → "1.2M". The player returns a raw integer view count string.
    private static func formatViewCount(_ raw: String) -> String {
        guard let n = Double(raw) else { return raw }
        switch n {
        case 1_000_000_000...: return String(format: "%.1fB", n / 1_000_000_000)
        case 1_000_000...:     return String(format: "%.1fM", n / 1_000_000)
        case 1_000...:         return String(format: "%.1fK", n / 1_000)
        default:               return raw
        }
    }

    // Safe traversal helpers
    private static func dict(_ obj: Any?) -> [String: Any]? { return obj as? [String: Any] }
    private static func arr(_ obj: Any?) -> [[String: Any]]? { return obj as? [[String: Any]] }
    private static func str(_ obj: Any?) -> String? { return obj as? String }

    // MARK: - Search response parsing

    // Returns (videos, channels, next-page token — "" when there is none, nil when the
    // response did not parse).
    private static func parseSearchResults(_ data: Data) -> ([Video], [Channel], String?) {
        guard let root = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            return ([], [], nil)
        }

        captureVisitorData(root)

        // Path through the twoColumnSearchResultsRenderer (WEB client)
        let contents = dict(root["contents"])
        let twoCol = dict(contents?["twoColumnSearchResultsRenderer"])
        let primary = dict(twoCol?["primaryContents"])
        let sectionList = dict(primary?["sectionListRenderer"])
        return searchPage(arr(sectionList?["contents"]) ?? [])
    }

    // Pages after the first come back as an append action, not under `contents` — and under
    // onResponseReceivedCommands, where channel and playlist pages use ...Actions, so
    // parseContinuation cannot read them.
    private static func parseSearchContinuation(_ data: Data) -> ([Video], [Channel], String?) {
        guard let root = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            return ([], [], nil)
        }
        captureVisitorData(root)
        return searchPage(appendedItems(root["onResponseReceivedCommands"]))
    }

    // One page of search results, first or later: a list of item sections followed by the
    // token for the next page. Only the sections' own videoRenderers and channelRenderers are
    // listed — Shorts shelves, "people also search for" cards and the like sit beside them
    // and are left out.
    private static func searchPage(_ sections: [[String: Any]]) -> ([Video], [Channel], String?) {
        var results: [Video] = []
        var channels: [Channel] = []
        for section in sections {
            guard let items = arr(dict(section["itemSectionRenderer"])?["contents"]) else { continue }
            for item in items {
                if let vr = dict(item["videoRenderer"]) {
                    if let v = videoFromRenderer(vr, fallbackChannelId: "") { results.append(v) }
                } else if let cr = dict(item["channelRenderer"]), let c = channelFromRenderer(cr) {
                    channels.append(c)
                }
            }
        }
        return (results, channels, listToken(sections))
    }

    // A channel in the search results. Its two counts are muddled since handles arrived:
    // subscriberCountText holds the "@handle" and videoCountText the "21.5M subscribers"
    // (probed 2026-12, in all six languages of Settings > Language). So the subscriber count is
    // subscriberCountText unless that is the handle, in which case it is videoCountText — told
    // apart by the "@", since the word for subscribers is "abonnés" or "iscritti" by language.
    // The avatar URL comes protocol-relative ("//yt3.ggpht.com/...").
    private static func channelFromRenderer(_ cr: [String: Any]) -> Channel? {
        guard let id = str(cr["channelId"]), !id.isEmpty else { return nil }
        let name = str(dict(cr["title"])?["simpleText"])
            ?? (arr(dict(cr["title"])?["runs"])?.compactMap { str($0["text"]) }.joined() ?? "")
        var avatar = str(arr(dict(cr["thumbnail"])?["thumbnails"])?.last?["url"]) ?? ""
        if avatar.hasPrefix("//") { avatar = "https:" + avatar }
        var channel = Channel(id: id, name: name, thumbnailURL: avatar)
        func text(_ key: String) -> String {
            let field = dict(cr[key])
            return str(field?["simpleText"])
                ?? (arr(field?["runs"])?.compactMap { str($0["text"]) }.joined() ?? "")
        }
        let subscribers = text("subscriberCountText")
        channel.subscriberText = subscribers.hasPrefix("@") ? text("videoCountText") : subscribers
        return channel
    }

    // Build a Video from a videoRenderer / gridVideoRenderer dict.
    // Extracts the channel's UC... id from the byline navigationEndpoint when present.
    private static func videoFromRenderer(_ vr: [String: Any], fallbackChannelId: String) -> Video? {
        guard let videoId = str(vr["videoId"]), !videoId.isEmpty else { return nil }

        let title = str(arr(dict(vr["title"])?["runs"])?.first?["text"])
            ?? str(dict(vr["title"])?["simpleText"])
            ?? ""

        let byline = dict(vr["longBylineText"]) ?? dict(vr["shortBylineText"])
        let bylineRun = arr(byline?["runs"])?.first
        let channel = str(bylineRun?["text"]) ?? ""

        // channelId via navigationEndpoint.browseEndpoint.browseId
        var channelId = fallbackChannelId
        if let nav = dict(bylineRun?["navigationEndpoint"]),
           let browse = dict(nav["browseEndpoint"]),
           let bid = str(browse["browseId"]), !bid.isEmpty {
            channelId = bid
        }

        // Always use the canonical mqdefault.jpg. The renderer's own thumbnail URLs from
        // the WEB client are often .webp (which UIImage can't decode on iOS 6) or carry
        // expiring query params — both render blank, hence missing search thumbnails.
        let thumbURL = "https://i.ytimg.com/vi/\(videoId)/mqdefault.jpg"

        let duration = str(dict(vr["lengthText"])?["simpleText"]) ?? ""
        // Every run, not just the first: a stream on air writes ["9.8K", " watching"].
        let viewCount = dict(vr["shortViewCountText"])
        let views = str(viewCount?["simpleText"])
            ?? (arr(viewCount?["runs"])?.compactMap { str($0["text"]) }.joined() ?? "")
        let published = str(dict(vr["publishedTimeText"])?["simpleText"]) ?? ""
        // On air: a LIVE badge under the title (search), or a LIVE time overlay (some grids).
        let liveBadge = (arr(vr["badges"]) ?? []).contains {
            str(dict($0["metadataBadgeRenderer"])?["style"]) == "BADGE_STYLE_TYPE_LIVE_NOW"
        }
        let liveOverlay = (arr(vr["thumbnailOverlays"]) ?? []).contains {
            str(dict($0["thumbnailOverlayTimeStatusRenderer"])?["style"]) == "LIVE"
        }

        return Video(id: videoId, title: title, channelName: channel, channelId: channelId,
                     thumbnailURL: thumbURL, durationText: duration, viewCountText: views,
                     publishedText: published,
                     publishedTimestamp: Video.timestamp(fromRelative: published),
                     isLive: liveBadge || liveOverlay)
    }

    // Build a Video from a lockupViewModel (the format channel/browse pages now use
    // instead of videoRenderer). Only handles video lockups (skips playlist/channel).
    private static func videoFromLockup(_ lm: [String: Any], fallbackChannelId: String, fallbackChannelName: String) -> Video? {
        if let ct = str(lm["contentType"]), !ct.contains("VIDEO") { return nil }
        guard let videoId = str(lm["contentId"]), !videoId.isEmpty else { return nil }

        let meta = dict(dict(lm["metadata"])?["lockupMetadataViewModel"])
        let title = str(dict(meta?["title"])?["content"]) ?? ""

        // metadataRows, read by position because their words are in Settings > Language
        // ("67 M de vues", "il y a 6 jours"): the channel row, then the counts row — [views, date],
        // or [viewers] for a stream on air. A channel's own page leaves the channel row out
        // unless the video is a collaboration ("Veritasium and 2swap"); the suggestions list
        // ends with an empty row. Probed 2026-12-23 in all six languages.
        let rows: [[String]] = (arr(dict(dict(meta?["metadata"])?["contentMetadataViewModel"])?["metadataRows"]) ?? [])
            .map { row in (arr(row["metadataParts"]) ?? []).compactMap { str(dict($0["text"])?["content"]) }
                .filter { !$0.isEmpty } }
            .filter { !$0.isEmpty }
        var channel = ""
        var counts: [String] = []
        if rows.count >= 2 {
            channel = rows[0][0]
            counts = rows[1]
        } else if let only = rows.first {
            // Alone, it is the counts row on a channel's page, and the channel elsewhere unless
            // it carries a number.
            if fallbackChannelName.isEmpty && !only[0].contains(where: { $0.isNumber }) {
                channel = only[0]
            } else {
                counts = only
            }
        }

        var duration = ""
        findDurationBadge(lm["contentImage"], into: &duration)
        let live = hasLiveBadge(lm["contentImage"])

        // A counts row with only a date (a hidden view count) is told by the date reading as one
        // — and a bare count never is one, though "83 M" reads as 83 months in French.
        // The suggestions list writes its count bare ("209M", "83 M"); it gets the word the other
        // lists write after it.
        var views = ""
        var published = ""
        if let first = counts.first {
            if counts.count == 1, !live, !YTLanguage.isBareCount(first),
               Video.timestamp(fromRelative: first) > 0 {
                published = first
            } else {
                views = YTLanguage.viewsLabel(first, in: YTLanguage.current)
            }
        }
        if counts.count >= 2 { published = counts[1] }

        // Prefer the page fallback (e.g. on a channel page every video shares one channel);
        // otherwise use the channel parsed from the lockup (the related-videos case).
        let channelName = fallbackChannelName.isEmpty ? channel : fallbackChannelName
        var channelId = fallbackChannelId
        if channelId.isEmpty { channelId = findChannelBrowseId(lm) ?? "" }

        let thumbURL = "https://i.ytimg.com/vi/\(videoId)/mqdefault.jpg"
        return Video(id: videoId, title: title, channelName: channelName, channelId: channelId,
                     thumbnailURL: thumbURL, durationText: duration, viewCountText: views,
                     publishedText: published,
                     publishedTimestamp: Video.timestamp(fromRelative: published),
                     isLive: live)
    }

    // A stream on air carries a LIVE thumbnail badge where a video has its length.
    private static func hasLiveBadge(_ obj: Any?) -> Bool {
        if let d = obj as? [String: Any] {
            if let badge = dict(d["thumbnailBadgeViewModel"]),
               str(badge["badgeStyle"]) == "THUMBNAIL_OVERLAY_BADGE_STYLE_LIVE" { return true }
            for (_, v) in d where hasLiveBadge(v) { return true }
        } else if let a = obj as? [Any] {
            for v in a where hasLiveBadge(v) { return true }
        }
        return false
    }

    // Build a Video from a shortsLockupViewModel (the channel "Shorts" tab format).
    // Shorts have no duration badge; title/views come from overlayMetadata, and the
    // videoId lives under the reel-watch tap command.
    private static func videoFromShortsLockup(_ sm: [String: Any], fallbackChannelId: String, fallbackChannelName: String) -> Video? {
        // videoId: onTap.innertubeCommand.reelWatchEndpoint.videoId
        var videoId = ""
        if let cmd = dict(dict(sm["onTap"])?["innertubeCommand"]),
           let reel = dict(cmd["reelWatchEndpoint"]),
           let vid = str(reel["videoId"]), !vid.isEmpty {
            videoId = vid
        }
        if videoId.isEmpty {
            // Fallback: entityId is "shorts-shelf-item-<videoId>"
            if let eid = str(sm["entityId"]), let r = eid.range(of: "shorts-shelf-item-") {
                videoId = String(eid[r.upperBound...])
            }
        }
        guard !videoId.isEmpty else { return nil }

        let overlay = dict(sm["overlayMetadata"])
        let title = str(dict(overlay?["primaryText"])?["content"]) ?? ""
        // The views moved from secondaryText to a secondRow of parts (seen 2026-12-23).
        let views = str(dict(overlay?["secondaryText"])?["content"])
            ?? str(dict(arr(dict(overlay?["secondRow"])?["metadataParts"])?.first?["text"])?["content"])
            ?? ""

        let thumbURL = "https://i.ytimg.com/vi/\(videoId)/mqdefault.jpg"
        return Video(id: videoId, title: title, channelName: fallbackChannelName, channelId: fallbackChannelId,
                     thumbnailURL: thumbURL, durationText: "", viewCountText: views, publishedText: "")
    }

    // Find the first browseId that looks like a channel id (UC…) anywhere in a subtree.
    // In a lockupViewModel the only UC id is the channel's (under the avatar's onTap command).
    private static func findChannelBrowseId(_ obj: Any?) -> String? {
        if let d = obj as? [String: Any] {
            if let bid = str(d["browseId"]), bid.hasPrefix("UC") { return bid }
            for (_, v) in d { if let r = findChannelBrowseId(v) { return r } }
        } else if let a = obj as? [Any] {
            for v in a { if let r = findChannelBrowseId(v) { return r } }
        }
        return nil
    }

    // Find the first thumbnailBadgeViewModel.text that looks like a duration ("0:30").
    private static func findDurationBadge(_ obj: Any?, into out: inout String) {
        if !out.isEmpty { return }
        if let d = obj as? [String: Any] {
            if let badge = dict(d["thumbnailBadgeViewModel"]),
               let t = str(badge["text"]), t.contains(":") {
                out = t; return
            }
            for (_, v) in d { findDurationBadge(v, into: &out); if !out.isEmpty { return } }
        } else if let a = obj as? [Any] {
            for v in a { findDurationBadge(v, into: &out); if !out.isEmpty { return } }
        }
    }

    // Find the first thumbnailBadgeViewModel.text that looks like an item count ("8 videos",
    // "8 vidéos", "8 Videos"): a number that is not a duration — findDurationBadge's ":".
    private static func findCountBadge(_ obj: Any?, into out: inout String) {
        if !out.isEmpty { return }
        if let d = obj as? [String: Any] {
            if let badge = dict(d["thumbnailBadgeViewModel"]),
               let t = str(badge["text"]), t.contains(where: { $0.isNumber }), !t.contains(":") {
                out = t; return
            }
            for (_, v) in d { findCountBadge(v, into: &out); if !out.isEmpty { return } }
        } else if let a = obj as? [Any] {
            for v in a { findCountBadge(v, into: &out); if !out.isEmpty { return } }
        }
    }

    // Build a YTPlaylist from a playlist lockupViewModel (the channel "Playlists" tab format).
    private static func playlistFromLockup(_ lm: [String: Any]) -> YTPlaylist? {
        guard let ct = str(lm["contentType"]), ct.contains("PLAYLIST") else { return nil }
        guard let playlistId = str(lm["contentId"]), !playlistId.isEmpty else { return nil }

        let meta = dict(dict(lm["metadata"])?["lockupMetadataViewModel"])
        let title = str(dict(meta?["title"])?["content"]) ?? ""

        var countText = ""
        findCountBadge(lm["contentImage"], into: &countText)

        // Thumbnail: the lockup's own image urls are .webp / carry expiring params (blank on
        // iOS 6), so build the canonical mqdefault.jpg from the playlist's first video instead.
        var thumbURL = ""
        if let cmd = dict(dict(dict(lm["itemPlayback"])?["inlinePlayerData"])?["onSelect"]),
           let inner = dict(cmd["innertubeCommand"]),
           let watch = dict(inner["watchEndpoint"]),
           let vid = str(watch["videoId"]), !vid.isEmpty {
            thumbURL = "https://i.ytimg.com/vi/\(vid)/mqdefault.jpg"
        }

        return YTPlaylist(id: playlistId, title: title, thumbnailURL: thumbURL, countText: countText)
    }

    // Walk a subtree collecting playlist lockups in document order, de-duplicated.
    private static func collectPlaylistItems(_ obj: Any?, seen: inout Set<String>, into out: inout [YTPlaylist]) {
        if let d = obj as? [String: Any] {
            if let lm = dict(d["lockupViewModel"]),
               let p = playlistFromLockup(lm), !seen.contains(p.id) {
                seen.insert(p.id); out.append(p)
            }
            for (_, v) in d { collectPlaylistItems(v, seen: &seen, into: &out) }
        } else if let a = obj as? [Any] {
            for v in a { collectPlaylistItems(v, seen: &seen, into: &out) }
        }
    }

    private static func parsePlaylistsResponse(_ data: Data) -> [YTPlaylist] {
        guard let root = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            return []
        }
        captureVisitorData(root)
        var seen = Set<String>()
        var results: [YTPlaylist] = []
        collectPlaylistItems(root["contents"], seen: &seen, into: &results)
        return results
    }

    // Empty channel fallbacks are deliberate: a playlist mixes channels, so each lockup's own
    // byline (parsed by videoFromLockup) is the right source.
    private static func parsePlaylistVideos(_ data: Data) -> ([Video], String?) {
        guard let root = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            return ([], nil)
        }
        captureVisitorData(root)
        var seen = Set<String>()
        var results: [Video] = []
        collectVideoItems(root["contents"], fallbackChannelId: "", fallbackChannelName: "",
                          seen: &seen, into: &results)
        let token = findContinuationToken(root["contents"])
        return (results, token)
    }

    // Recursively walk a JSON subtree, building Videos from any videoRenderer /
    // gridVideoRenderer / lockupViewModel encountered, in document order, de-duplicated.
    private static func collectVideoItems(_ obj: Any?, fallbackChannelId: String, fallbackChannelName: String,
                                          seen: inout Set<String>, into out: inout [Video]) {
        if let d = obj as? [String: Any] {
            if let vr = dict(d["videoRenderer"]) ?? dict(d["gridVideoRenderer"]),
               let v = videoFromRenderer(vr, fallbackChannelId: fallbackChannelId), !seen.contains(v.id) {
                seen.insert(v.id); out.append(v)
            }
            if let lm = dict(d["lockupViewModel"]),
               let v = videoFromLockup(lm, fallbackChannelId: fallbackChannelId, fallbackChannelName: fallbackChannelName),
               !seen.contains(v.id) {
                seen.insert(v.id); out.append(v)
            }
            if let sm = dict(d["shortsLockupViewModel"]),
               let v = videoFromShortsLockup(sm, fallbackChannelId: fallbackChannelId, fallbackChannelName: fallbackChannelName),
               !seen.contains(v.id) {
                seen.insert(v.id); out.append(v)
            }
            for (_, v) in d {
                collectVideoItems(v, fallbackChannelId: fallbackChannelId, fallbackChannelName: fallbackChannelName, seen: &seen, into: &out)
            }
        } else if let a = obj as? [Any] {
            for v in a {
                collectVideoItems(v, fallbackChannelId: fallbackChannelId, fallbackChannelName: fallbackChannelName, seen: &seen, into: &out)
            }
        }
    }

    // MARK: - Channel response parsing

    private static func parseChannelResponse(_ data: Data, channelId: String) -> ([Video], Channel?, String?) {
        guard let root = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            return ([], nil, nil)
        }

        captureVisitorData(root)

        // Channel metadata
        var channel: Channel? = nil
        var channelName = ""
        if let meta = dict(dict(root["metadata"])?["channelMetadataRenderer"]) {
            channelName = str(meta["title"]) ?? ""
            let cid = str(meta["externalId"]) ?? channelId
            var avatar = ""
            if let thumbs = arr(dict(meta["avatar"])?["thumbnails"]),
               let best = thumbs.last, let tu = str(best["url"]) {
                avatar = tu
            }
            channel = Channel(id: cid, name: channelName, thumbnailURL: avatar)
            channel?.channelDescription = str(meta["description"]) ?? ""
        }

        var seen = Set<String>()
        var results: [Video] = []
        collectVideoItems(root["contents"], fallbackChannelId: channelId,
                          fallbackChannelName: channelName, seen: &seen, into: &results)
        let token = findContinuationToken(root["contents"])
        return (results, channel, token)
    }

    // Parse a browse-continuation response (next page of channel videos).
    private static func parseContinuation(_ data: Data, channelName: String) -> ([Video], String?) {
        guard let root = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            return ([], nil)
        }
        captureVisitorData(root)
        let actions = root["onResponseReceivedActions"]
        var seen = Set<String>()
        var results: [Video] = []
        collectVideoItems(actions, fallbackChannelId: "", fallbackChannelName: channelName, seen: &seen, into: &results)
        let token = findContinuationToken(actions)
        return (results, token)
    }

    // Find the first continuationItemRenderer token in a subtree (paging cursor).
    private static func findContinuationToken(_ obj: Any?) -> String? {
        if let d = obj as? [String: Any] {
            if let cir = dict(d["continuationItemRenderer"]),
               let ce = dict(cir["continuationEndpoint"]),
               let cc = dict(ce["continuationCommand"]),
               let token = str(cc["token"]), !token.isEmpty {
                return token
            }
            for (_, v) in d { if let t = findContinuationToken(v) { return t } }
        } else if let a = obj as? [Any] {
            for v in a { if let t = findContinuationToken(v) { return t } }
        }
        return nil
    }

    // MARK: - Player response parsing

    // Which audio track an audio format is (VideoStream.audioKind). The url's `xtags` says it
    // outright — `acont=dubbed:lang=fr`, `acont=original:lang=en` (percent-encoded in the url) —
    // and is preferred. Without it the `audioTrack` block is read instead: "fr.3" gives the
    // language, and the original is the default track. That default only means "original"
    // because every player request here says hl=en: asked in French, ANDROID marks the FRENCH
    // dub as the default (probed 2026-12-23), so this must never be read with another hl.
    private static func labelAudioTrack(_ s: inout VideoStream, _ trackValue: Any?) {
        if let track = dict(trackValue) {
            let id = str(track["id"]) ?? ""
            let name = str(track["displayName"]) ?? ""
            s.audioTrackId = id
            s.audioName = name
            s.audioLang = String(id.prefix { $0 != "." })
            let isDefault = (track["audioIsDefault"] as? NSNumber)?.boolValue ?? false
            s.audioKind = isDefault || name.lowercased().contains("original") ? .original : .dubbed
        }
        guard let tags = xtags(s.url) else { return }
        if let kind = tags["acont"] { s.audioKind = AudioKind(rawValue: kind) ?? .secondary }
        if let lang = tags["lang"], !lang.isEmpty { s.audioLang = lang }
    }

    // A googlevideo url's `xtags` as a dictionary: "acont%3Ddubbed%3Alang%3Dfr" → [acont: dubbed,
    // lang: fr]. nil when the url has none (one audio track, or a video format).
    private static func xtags(_ url: String) -> [String: String]? {
        guard let start = url.range(of: "xtags=") else { return nil }
        let raw = url[start.upperBound...].prefix { $0 != "&" }
        guard !raw.isEmpty else { return nil }
        var out: [String: String] = [:]
        for pair in percentDecoded(String(raw)).split(separator: ":") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.count == 2 { out[String(kv[0])] = String(kv[1]) }
        }
        return out.isEmpty ? nil : out
    }

    // %XX unescaping by hand: String.removingPercentEncoding is iOS 7+.
    private static func percentDecoded(_ s: String) -> String {
        var bytes: [UInt8] = []
        var it = Array(s.utf8)[...]
        while let b = it.popFirst() {
            if b == 37, it.count >= 2,                       // "%"
               let hex = UInt8(String(decoding: it.prefix(2), as: UTF8.self), radix: 16) {
                bytes.append(hex)
                it = it.dropFirst(2)
            } else {
                bytes.append(b)
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    // returns (streams, video details, description, playabilityStatus, user-facing failure
    // reason, caption tracks)
    private static func parsePlayerResponse(_ data: Data, videoId: String) -> ([VideoStream], Video?, String, String, String, [CaptionTrack]) {
        guard let root = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            DebugLog.log("YoutubeAPI", "player response id=\(videoId) — not valid JSON (\(data.count) bytes)")
            return ([], nil, "", "", "YouTube sent an unreadable response", [])
        }

        // playabilityStatus explains WHY a video has no usable streams even on a 200 response
        // (age-restricted, region-locked, LOGIN_REQUIRED, UNPLAYABLE, live, etc.) — this is the
        // #1 signal for the "video won't play" class of reports, since the player can return
        // zero formats/adaptiveFormats with no error surfaced anywhere else in the app.
        var status = ""
        var statusReason = ""
        if let ps = dict(root["playabilityStatus"]) {
            status = str(ps["status"]) ?? ""
            statusReason = str(ps["reason"]) ?? ""
            if status != "OK" {
                DebugLog.log("YoutubeAPI", "player response id=\(videoId) playabilityStatus=\(status) reason=\"\(statusReason)\"")
            }
        }

        // Video details
        var video: Video? = nil
        var description = ""
        if let details = dict(root["videoDetails"]) {
            description = str(details["shortDescription"]) ?? ""
            let title = str(details["title"]) ?? ""
            let channel = str(details["author"]) ?? ""
            let channelId = str(details["channelId"]) ?? ""
            let vid = str(details["videoId"]) ?? videoId
            let thumbURL = "https://i.ytimg.com/vi/\(vid)/mqdefault.jpg"
            let durSecs = str(details["lengthSeconds"]).flatMap({ Int($0) }) ?? 0
            // A stream on air has no length (lengthSeconds "0"), so no "0:00" either.
            let live = (details["isLive"] as? NSNumber)?.boolValue ?? false
            let durText = live ? "" : clockText(Double(durSecs))
            let viewsRaw = str(details["viewCount"]) ?? ""
            let views = viewsRaw.isEmpty ? "" : "\(formatViewCount(viewsRaw)) views"
            // publishDate from microformat: "2024-01-15" → keep the YYYY-MM-DD part
            var published = ""
            if let micro = dict(dict(root["microformat"])?["playerMicroformatRenderer"]),
               let pd = str(micro["publishDate"]) {
                published = String(pd.prefix(10))
            }
            video = Video(id: vid, title: title, channelName: channel, channelId: channelId,
                          thumbnailURL: thumbURL, durationText: durText, viewCountText: views,
                          publishedText: published, isLive: live)
        }

        // Stream URLs
        var streams: [VideoStream] = []
        // Formats that were listed but carry no direct `url` — YouTube's SABR delivery only
        // exposes `serverAbrStreamingUrl` (a protobuf/UMP stream we cannot consume), so the
        // response looks healthy while yielding nothing playable. Counted to tell that case
        // apart from "the video is genuinely gated".
        var formatsWithoutURL = 0
        // A stream on air plays from its live HLS playlist, not from its formats. Its adaptiveFormats carry urls but no index ranges, so they would pass
        // for plain files (isProgressive) and the 1080p video-only one would be tried first.
        let onAir = (dict(root["videoDetails"])?["isLive"] as? NSNumber)?.boolValue ?? false
        if onAir, let hls = str(dict(root["streamingData"])?["hlsManifestUrl"]), !hls.isEmpty {
            DebugLog.log("YoutubeAPI", "player response id=\(videoId) is LIVE — using hlsManifestUrl")
            streams.append(VideoStream(url: hls, itag: StreamTiers.liveHLS,
                                       mimeType: "application/x-mpegURL", quality: "live"))
        } else if let sd = dict(root["streamingData"]) {
            for key in ["formats", "adaptiveFormats"] {
                guard let formats = sd[key] as? [[String: Any]] else { continue }
                for fmt in formats {
                    // A dubbed video lists its audio formats once per language, and the
                    // original's once more as a DRC (compressed-loudness) duplicate. Every
                    // language is kept, labelled (VideoStream.audioKind), for the Audio menu and
                    // the Settings language to pick from — StreamPick decides which one plays,
                    // never "the first itag 140". The DRC duplicates are dropped.
                    if (fmt["isDrc"] as? NSNumber)?.boolValue ?? false { continue }
                    if str(fmt["url"])?.isEmpty ?? true { formatsWithoutURL += 1 }
                    guard let url = str(fmt["url"]), !url.isEmpty else { continue }
                    // NSNumber.intValue — `as? Int` bridging is unreliable on the iOS 6 / Swift 5.1.5 runtime
                    guard let itag = (fmt["itag"] as? NSNumber)?.intValue
                        ?? Int(str(fmt["itag"]) ?? "") else { continue }
                    let mime = str(fmt["mimeType"]) ?? ""
                    let quality = str(fmt["qualityLabel"]) ?? str(fmt["quality"]) ?? ""
                    // contentLength is a decimal STRING in the JSON (or occasionally an
                    // NSNumber); 0 when absent (some formats omit it). Used for size estimates.
                    let clen = Int64(str(fmt["contentLength"]) ?? "")
                        ?? (fmt["contentLength"] as? NSNumber)?.int64Value ?? 0
                    // initRange/indexRange (DASH fMP4 adaptiveFormats only) are dicts with
                    // STRING "start"/"end" values. -1 = absent (muxed format).
                    func rangeEnd(_ v: Any?) -> Int64 {
                        guard let r = v as? [String: Any] else { return -1 }
                        return Int64(str(r["end"]) ?? "")
                            ?? (r["end"] as? NSNumber)?.int64Value ?? -1
                    }
                    var stream = VideoStream(url: url, itag: itag, mimeType: mime,
                                             quality: quality, contentLength: clen,
                                             initEnd: rangeEnd(fmt["initRange"]),
                                             indexEnd: rangeEnd(fmt["indexRange"]),
                                             fps: (fmt["fps"] as? NSNumber)?.intValue ?? 0)
                    if mime.hasPrefix("audio/") { labelAudioTrack(&stream, fmt["audioTrack"]) }
                    streams.append(stream)
                }
            }
        }

        // Sort: prefer muxed MP4 (itag 18 = 360p, 22 = 720p) first
        streams.sort { a, b in
            let preferredItags = [18, 22, 137, 248]
            let ai = preferredItags.firstIndex(of: a.itag) ?? 99
            let bi = preferredItags.firstIndex(of: b.itag) ?? 99
            return ai < bi
        }

        // Why is there nothing to play? Reported verbatim to the user instead of the old
        // catch-all "No streams available", which hid gated/paid/bot-check cases alike.
        var failure = ""
        if streams.isEmpty {
            if !statusReason.isEmpty {
                failure = statusReason
            } else if formatsWithoutURL > 0 {
                failure = "YouTube served no direct stream for this video"
                DebugLog.log("YoutubeAPI", "id=\(videoId) SABR-only: \(formatsWithoutURL) formats, none with a url")
            } else if !status.isEmpty, status != "OK" {
                failure = "Unavailable (\(status))"
            } else {
                failure = "No streams available"
            }
        }

        // Caption tracks. Ships in the same player response as the streams, so subtitles
        // cost no extra API call — only the transcript GET once the user picks a track.
        // The ANDROID and VISIONOS clients both label tracks with `name.runs[]` (some others use
        // `simpleText`), hence both lookups.
        var captions: [CaptionTrack] = []
        if let tracklist = dict(dict(root["captions"])?["playerCaptionsTracklistRenderer"]),
           let tracks = arr(tracklist["captionTracks"]) {
            for t in tracks {
                guard let base = str(t["baseUrl"]), !base.isEmpty else { continue }
                let lang = str(t["languageCode"]) ?? ""
                let label = str(arr(dict(t["name"])?["runs"])?.first?["text"])
                    ?? str(dict(t["name"])?["simpleText"])
                    ?? lang
                captions.append(CaptionTrack(baseUrl: base, languageCode: lang,
                                             name: label.isEmpty ? lang : label,
                                             isASR: (str(t["kind"]) ?? "") == "asr"))
            }
        }

        return (streams, video, description, status, failure, captions)
    }
}
