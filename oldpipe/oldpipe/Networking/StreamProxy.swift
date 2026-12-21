import Foundation
import Darwin

// MARK: - StreamProxy
//
// Local HTTP -> HTTPS reverse proxy so AVPlayer can STREAM googlevideo.com on iOS 6.
//
// Why this exists: iOS 6's Secure Transport only negotiates CBC cipher suites, but
// googlevideo.com requires AEAD ciphers (GCM / CHACHA20-POLY1305, iOS 7+) and rejects
// the iOS 6 handshake outright. AVPlayer uses Secure Transport internally and cannot be
// pointed at libcurl, so it can never connect to googlevideo directly on iOS 6.
//
// The fix: AVPlayer connects to http://127.0.0.1:<port>/... over PLAIN HTTP (no TLS at
// all, so no cipher problem). This proxy accepts that connection and forwards each request
// — Range header included — to the real googlevideo HTTPS URL through the curl bridge
// (libcurl + OpenSSL), which speaks GCM/CHACHA20 fine. Response bytes are streamed straight
// back to AVPlayer. This is the same pattern as KTVHTTPCache / VIMediaCache, minus caching.
//
// Uses only raw POSIX sockets + the already-vetted curl bridge (no new third-party code).
// iOS 6/7 have no App Transport Security, so http://127.0.0.1 loads without exception.

// Every byte the proxy pulls off the network for playback (progressive and live transfers
// here, transmux segments and heads through CurlFetcher.rangeFetch), for the network line of
// the player stats. Counted on curl's threads: one locked add per chunk of ~16 KB.
enum StreamMeter {
    private static let lock = NSLock()
    private static var bytes: Int64 = 0
    static func add(_ n: Int) { lock.lock(); bytes += Int64(n); lock.unlock() }
    static var total: Int64 { lock.lock(); defer { lock.unlock() }; return bytes }
}

// What a URL handed to the player stands for, for the player stats: the route and the
// googlevideo URLs behind it (empty when there are none). See StreamProxy.source(for:).
struct ProxySource {
    enum Kind { case mp4, hls, offlineHLS, live }
    let kind: Kind
    var videoURL = ""
    var audioURL = ""
    var liveHeight = 0
    var liveFps = 0
}

private final class ProxyConn {
    let clientFd: Int32
    // The route generation this connection was created for. When StreamProxy.currentGen moves
    // past this (a newer video was requested), the progress callback aborts this transfer so a
    // superseded/stuck stream can't hold the feed turnstile past AVPlayer's readiness window.
    let gen: UInt64
    // googlevideo response head, accumulated line-by-line from libcurl's header callback.
    // Reset whenever a new "HTTP/" status line arrives so only the FINAL response (after any
    // redirects curl followed) is forwarded.
    var responseHead = ""
    var headersSent = false
    var aborted = false
    // Set once the feed lane (paused during this stream's handshake) has been reopened, so we
    // never signal the turnstile more than once per connection (which would break its balance).
    var feedResumed = false
    // Body bytes already handed to AVPlayer. A dropped upstream transfer resumes from this
    // offset (see StreamProxy.proxy) so the client never sees a truncated response.
    var bytesRelayed: Int64 = 0
    // How many body bytes the head we forwarded promised (its Content-Length). -1 = unknown,
    // in which case a resume is not attempted: without it there is no way to tell a completed
    // transfer from a truncated one.
    var expectedBody: Int64 = -1
    // Set while a resume leg is in flight. Its head must be a 206 continuation — a fresh
    // 200/403/416 body would be spliced into the middle of the stream and corrupt it.
    var isResumeLeg = false
    var resumeAccepted = false
    init(_ fd: Int32, gen: UInt64) { clientFd = fd; self.gen = gen }
}

// MARK: - C-compatible libcurl callbacks (file scope)

// Header callback: libcurl hands us one response header line at a time (CRLF-terminated),
// including the status line and the trailing blank line. We rebuild the head verbatim,
// dropping hop-by-hop headers that would corrupt our own framing.
private let proxyHeaderCallback: @convention(c) (UnsafeRawPointer?, Int, Int, UnsafeMutableRawPointer?) -> Int = { ptr, size, nmemb, userdata in
    let bytes = size * nmemb
    guard let ptr = ptr, let userdata = userdata else { return bytes }
    let conn = Unmanaged<ProxyConn>.fromOpaque(userdata).takeUnretainedValue()
    let line = String(bytes: Data(bytes: ptr, count: bytes), encoding: .isoLatin1) ?? ""
    let lower = line.lowercased()
    if lower.hasPrefix("http/") {
        conn.responseHead = line            // new response block — discard any redirect head
        if conn.isResumeLeg { conn.resumeAccepted = line.contains(" 206") }
        if !conn.headersSent { conn.expectedBody = -1 }
    } else if line == "\r\n" || line == "\n" || line.isEmpty {
        // blank line = end of head; keep buffered lines, don't append the terminator
    } else if lower.hasPrefix("transfer-encoding:") || lower.hasPrefix("connection:") {
        // hop-by-hop — libcurl already de-framed the body; forwarding these would break it
    } else {
        conn.responseHead += line
        if !conn.headersSent, lower.hasPrefix("content-length:") {
            conn.expectedBody = Int64(line.dropFirst(15)
                .trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1
        }
    }
    return bytes
}

// Body callback: on the first byte, flush the rebuilt response head to AVPlayer, then relay
// body bytes. A blocking send() gives natural backpressure — libcurl only reads more from
// googlevideo as fast as AVPlayer drains, so nothing is buffered to disk or RAM.
private let proxyBodyCallback: @convention(c) (UnsafeRawPointer?, Int, Int, UnsafeMutableRawPointer?) -> Int = { ptr, size, nmemb, userdata in
    let bytes = size * nmemb
    guard let ptr = ptr, let userdata = userdata else { return 0 }
    let conn = Unmanaged<ProxyConn>.fromOpaque(userdata).takeUnretainedValue()
    StreamMeter.add(bytes)
    if conn.aborted { return 0 }
    // A resume leg that didn't come back as a 206 isn't a continuation of what we already sent:
    // swallow its body rather than splicing it into the stream (the leg is retried/abandoned by
    // the loop in StreamProxy.proxy, which sees bytesRelayed stand still).
    if conn.isResumeLeg && !conn.resumeAccepted { return bytes }
    if !conn.headersSent {
        // First body byte = handshake done and bytes flowing → reopen the feed lane we paused.
        if !conn.feedResumed { conn.feedResumed = true; CurlFetcher.resumeFeed() }
        let head = (conn.responseHead.isEmpty ? "HTTP/1.1 200 OK\r\n" : conn.responseHead) + "Connection: close\r\n\r\n"
        if !StreamProxy.sendAll(conn.clientFd, Array(head.utf8)) { conn.aborted = true; return 0 }
        conn.headersSent = true
    }
    let ok = StreamProxy.sendAll(conn.clientFd, ptr.assumingMemoryBound(to: UInt8.self), bytes)
    if !ok { conn.aborted = true; return 0 }   // returning < bytes tells libcurl to abort
    conn.bytesRelayed += Int64(bytes)
    return bytes
}

// Progress callback: libcurl invokes this periodically (at least ~once/second) throughout the
// transfer — crucially INCLUDING the connect/TLS-handshake phase. Returning non-zero aborts the
// transfer. We abort as soon as this connection's generation is stale (a newer video has been
// requested), so a stuck handshake on the OLD stream can't keep the feed turnstile closed and
// starve the NEW stream past AVPlayer's readiness window (the download-fallback trigger).
private let proxyProgressCallback: @convention(c) (UnsafeMutableRawPointer?, Int64, Int64, Int64, Int64) -> Int32 = { clientp, _, _, _, _ in
    guard let clientp = clientp else { return 0 }
    let conn = Unmanaged<ProxyConn>.fromOpaque(clientp).takeUnretainedValue()
    if conn.aborted { return 1 }
    if StreamProxy.shared.isSuperseded(conn.gen) { conn.aborted = true; return 1 }
    return 0
}

// MARK: - HLS session (HLS transmux)

// One >360p playback: a video-only + audio-only DASH fMP4 pair served to AVPlayer as a local
// HLS VOD stream (/hls/<id>/index.m3u8 + segN.ts, transmuxed on demand by HLSTransmuxer).
// `info`/`playlistText` are parsed lazily on the FIRST playlist request (one ranged GET of each
// stream's init+sidx head) and cached; parseLock serializes that against AVPlayer's habit of
// opening parallel connections. `gen` follows the same generation-abort rules as mp4 routes.
private final class HLSSession {
    let videoURL: String
    let audioURL: String
    let videoIndexEnd: Int64
    let audioIndexEnd: Int64
    var gen: UInt64
    var info: HLSStreamInfo?
    var playlistText: String?
    let parseLock = NSLock()
    // Non-nil = an OFFLINE bundle (a completed download): index.m3u8 and every seg<i>.ts
    // already exist in this directory, so serving is a plain file read — no head parse, no
    // ranged GET, no mux. The transmuxed bytes were written once, at download time, by
    // OfflineDownloader running this very same pipeline.
    let localDir: String?
    // Names the two encoded files behind the urls (see StreamProxy.headKey), so a later session
    // for the same files can reuse the parsed heads. nil when the urls don't say.
    let headKey: String?
    // The segment after the one AVPlayer last asked for, being fetched before it asks (see
    // StreamProxy.makeSegment). Guarded by StreamProxy.lock.
    var ahead: PrefetchSlot?
    // The segment AVPlayer asked for most recently, -1 before the first. Only that request
    // may start a read-ahead (see startReadAhead). Guarded by StreamProxy.lock.
    var lastAsked = -1
    // The first segment googlevideo refused with HTTP 403, nil while none has been. Every
    // segment from there on is answered at once without asking again (see makeSegment).
    // Guarded by StreamProxy.lock.
    var refusedFrom: Int?
    init(videoURL: String, audioURL: String, videoIndexEnd: Int64, audioIndexEnd: Int64,
         gen: UInt64, localDir: String? = nil, headKey: String? = nil) {
        self.videoURL = videoURL
        self.audioURL = audioURL
        self.videoIndexEnd = videoIndexEnd
        self.audioIndexEnd = audioIndexEnd
        self.gen = gen
        self.localDir = localDir
        self.headKey = headKey
    }
}

// MARK: - Live session

// A stream on air, played from YouTube's live HLS playlist. Nothing is transmuxed: a live
// variant is already MPEG-TS with H.264 + AAC, the format iOS has played since HLS began. The
// proxy is only there because iOS 5/6 cannot open googlevideo's TLS. It:
//  - serves the master playlist with its variants pointed at itself (p<i>.m3u8),
//  - fetches a variant playlist afresh each time AVPlayer polls it (every target duration)
//    and points its segments at itself (s<n>.ts),
//  - relays each segment untouched, through the same streaming path as a plain video.
// Every field is guarded by StreamProxy.lock.
private final class LiveSession {
    let masterURL: String
    // The one quality served, from the Settings: its height (Default Quality) and, between
    // two variants of that height, its frame rate (Frame Rate).
    let height: Int
    let fps: Int
    var gen: UInt64
    // The variant playlists' real urls, by local index (p<i>.m3u8).
    var playlists: [String] = []
    // Real segment url by local number (s<n>.ts), and back. A segment keeps its number across
    // playlist reloads, so the urls AVPlayer sees stay stable while the window slides.
    var segments: [Int: String] = [:]
    var segmentNumbers: [String: Int] = [:]
    var nextSegment = 0
    init(masterURL: String, height: Int, fps: Int, gen: UInt64) {
        self.masterURL = masterURL
        self.height = height
        self.fps = fps
        self.gen = gen
    }
}

// The parsed heads of one stream pair, kept after its session for the next one (see
// StreamProxy.ensureParsed).
private struct CachedHeads {
    let key: String
    let info: HLSStreamInfo
    let playlist: String
}

// MARK: - StreamProxy

final class StreamProxy: NSObject {

    static let shared = StreamProxy()

    private var listenFd: Int32 = -1
    // The port listened on, kept after the listener goes so the next one can take it back
    // (see start). 0 until the first start.
    private var port: UInt16 = 0
    private var started = false
    // Bumped by every start(), so an accept loop that ends can tell whether the listener it
    // served is still the current one — fd numbers are handed out again as soon as one closes.
    private var listenerGen: UInt64 = 0
    // When the current listener was opened (systemUptime), so a dying accept loop can tell a
    // listener reclaimed after a long life from one failing straight away (see acceptLoop).
    private var listenerOpenedAt: TimeInterval = 0

    // Maps the opaque local path token -> (real googlevideo URL, generation). Avoids encoding
    // the URL into the path (addingPercentEncoding / base64 options are iOS 7+). NSLock-guarded
    // because localURL(for:) is called on the main thread while connection threads read it.
    private var routes: [String: (url: String, gen: UInt64)] = [:]
    // HLS transmux sessions, keyed by the <id> in /hls/<id>/... paths. Same lock as routes.
    private var hlsSessions: [String: HLSSession] = [:]
    // The stream on air, keyed by the <id> in /live/<id>/... paths. One at a time.
    private var liveSessions: [String: LiveSession] = [:]
    private var routeSeq: UInt64 = 0
    // Monotonic generation, bumped each time a new stream is requested. In-flight connections
    // from an older generation are aborted by proxyProgressCallback (see isSuperseded).
    private var currentGen: UInt64 = 0
    private let lock = NSLock()

    // Fetches live HLS segments ahead of AVPlayer (see makeSegment). Serial and static like every
    // queue in the app: one thread for the life of the process, and only one read-ahead is ever
    // outstanding, since every change of stream drops the old ones (dropReadAheadLocked).
    private static let readAheadQueue = AppQueue(label: "com.oldpipe.proxy.readahead")

    // Parsed heads of the last few stream pairs played, newest last. Same lock as routes.
    private var headCache: [CachedHeads] = []
    private static let headCacheSize = 4

    // Return a local http:// URL that proxies to `remote`. Starts the listener on first use.
    // nil only if the socket could not be opened.
    func localURL(for remote: String) -> URL? {
        guard start() else {
            DebugLog.log("StreamProxy", "localURL FAILED — listener could not start")
            return nil
        }
        lock.lock()
        routeSeq += 1
        currentGen += 1
        dropReadAheadLocked()
        let gen = currentGen
        let token = "\(routeSeq).mp4"
        routes[token] = (remote, gen)
        lock.unlock()
        DebugLog.log("StreamProxy", "localURL token=\(token) gen=\(gen) port=\(port)")
        return URL(string: "http://127.0.0.1:\(port)/\(token)")
    }

    // Register a >360p HLS transmux session for a DASH video+audio fMP4 pair and return the
    // local playlist URL for AVPlayer. indexEnd values come from the innertube indexRange —
    // bytes 0...indexEnd is each stream's init+sidx head. Bumps the generation exactly like
    // localURL(for:) so any previously playing stream is aborted at the switch moment.
    func hlsURL(videoURL: String, audioURL: String, videoIndexEnd: Int64, audioIndexEnd: Int64) -> URL? {
        guard videoIndexEnd > 0, audioIndexEnd > 0, start() else { return nil }
        var key: String?
        if let v = StreamProxy.headKey(videoURL, indexEnd: videoIndexEnd),
           let a = StreamProxy.headKey(audioURL, indexEnd: audioIndexEnd) { key = v + "+" + a }
        lock.lock()
        routeSeq += 1
        currentGen += 1
        dropReadAheadLocked()
        let id = "\(routeSeq)"
        hlsSessions[id] = HLSSession(videoURL: videoURL, audioURL: audioURL,
                                     videoIndexEnd: videoIndexEnd, audioIndexEnd: audioIndexEnd,
                                     gen: currentGen, headKey: key)
        lock.unlock()
        return URL(string: "http://127.0.0.1:\(port)/hls/\(id)/index.m3u8")
    }

    // Register a stream on air and return the local master playlist for AVPlayer. Bumps the generation like the other routes, so whatever played before is
    // aborted at the switch.
    func liveURL(masterURL: String) -> URL? {
        guard start() else { return nil }
        lock.lock()
        routeSeq += 1
        currentGen += 1
        dropReadAheadLocked()
        let id = "\(routeSeq)"
        liveSessions = [id: LiveSession(masterURL: masterURL, height: StreamTiers.liveHeight(),
                                        fps: Int(AppSettings.defaultFps) ?? 30, gen: currentGen)]
        lock.unlock()
        DebugLog.log("StreamProxy", "liveURL id=\(id) port=\(port)")
        return URL(string: "http://127.0.0.1:\(port)/live/\(id)/master.m3u8")
    }

    // Serve a DOWNLOADED HLS bundle (downloads/<id>/) back to AVPlayer. Offline playback still
    // goes through the proxy rather than a file:// URL because AVPlayer on iOS 6/7 will not open
    // a playlist off the filesystem — the segments are local, the transport is not.
    // Bumps the generation like the other two so switching to a download aborts a live stream.
    func offlineHLSURL(dir: String) -> URL? {
        guard FileManager.default.fileExists(atPath: (dir as NSString).appendingPathComponent("index.m3u8")),
              start() else {
            DebugLog.log("StreamProxy", "offlineHLSURL FAILED dir=\(dir)")
            return nil
        }
        lock.lock()
        routeSeq += 1
        currentGen += 1
        dropReadAheadLocked()
        let id = "\(routeSeq)"
        hlsSessions[id] = HLSSession(videoURL: "", audioURL: "", videoIndexEnd: 0, audioIndexEnd: 0,
                                     gen: currentGen, localDir: dir)
        lock.unlock()
        DebugLog.log("StreamProxy", "offlineHLSURL id=\(id) dir=\(dir)")
        return URL(string: "http://127.0.0.1:\(port)/hls/\(id)/index.m3u8")
    }

    // True once a newer stream has been requested than the given generation. Read from the
    // libcurl progress callback (off the main thread) to abort a superseded transfer.
    func isSuperseded(_ gen: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return gen < currentGen
    }

    // Which of this proxy's routes `url` is, and what it serves. nil for anything else (a
    // file, a direct googlevideo URL). Read by the player stats when a video loads.
    func source(for url: URL) -> ProxySource? {
        guard url.host == "127.0.0.1" else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        lock.lock(); defer { lock.unlock() }
        if parts.count == 1, let r = routes[parts[0]] {
            return ProxySource(kind: .mp4, videoURL: r.url)
        }
        guard parts.count >= 2 else { return nil }
        if parts[0] == "hls", let s = hlsSessions[parts[1]] {
            return s.localDir == nil
                ? ProxySource(kind: .hls, videoURL: s.videoURL, audioURL: s.audioURL)
                : ProxySource(kind: .offlineHLS)
        }
        if parts[0] == "live", let s = liveSessions[parts[1]] {
            return ProxySource(kind: .live, liveHeight: s.height, liveFps: s.fps)
        }
        return nil
    }

    // The first segment googlevideo refused on the HLS stream behind `url`, once the player has
    // reached it: AVPlayer's latest request is that segment or a later one, so whatever it still
    // has to play runs out there. nil otherwise — nothing refused, the player busy before the
    // refused part (scrubbed back into the first minute, say), or `url` is no such stream.
    // Read by VideoPlayer's watchdog.
    func refusal(for url: URL) -> Int? {
        guard url.host == "127.0.0.1" else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        guard parts.count >= 2, parts[0] == "hls" else { return nil }
        lock.lock(); defer { lock.unlock() }
        guard let s = hlsSessions[parts[1]], let from = s.refusedFrom, s.lastAsked >= from else { return nil }
        return from
    }

    // The port a listener is up on right now, nil when there is none (never started, or down
    // until something reopens it).
    var listeningPort: UInt16? {
        lock.lock(); defer { lock.unlock() }
        return started ? port : nil
    }

    // Abort any in-flight proxy transfer — called when the current video ENDS or the player is
    // torn down, so a finished/idle stream can't keep a worker thread (or the feed turnstile)
    // parked in a blocking send()/handshake. Bumping currentGen supersedes every live ProxyConn
    // (the progress callback then aborts them), while re-blessing the existing routes to the new
    // generation keeps a legitimate reconnect valid — e.g. scrubbing back after the video ended
    // re-opens the SAME token and must NOT be treated as superseded.
    func closeCurrentStream() {
        lock.lock()
        currentGen += 1
        let bumped = currentGen
        for k in routes.keys { routes[k]?.gen = bumped }
        for s in hlsSessions.values { s.gen = bumped }
        for s in liveSessions.values { s.gen = bumped }
        dropReadAheadLocked()
        lock.unlock()
        DebugLog.log("StreamProxy", "closeCurrentStream gen=\(bumped)")
    }

    // Throw every live read-ahead away. Called, under `lock`, wherever the generation moves:
    // an in-flight one is about to abort as superseded anyway, and a finished one that nobody
    // will ask for would otherwise hold a segment's bytes (1.4MB at 720p) for as long as its
    // session lives, which is the life of the process.
    private func dropReadAheadLocked() {
        for s in hlsSessions.values where s.ahead != nil {
            s.ahead?.abandon()
            s.ahead = nil
        }
    }

    // What identifies the encoded FILE behind a googlevideo url: its itag, byte length and
    // last-modified stamp, plus the head length we fetch. Every resolve signs a fresh url for
    // the same bytes, so the url itself can't be the key. nil if any field is missing, which
    // just means no reuse.
    private static func headKey(_ url: String, indexEnd: Int64) -> String? {
        guard let q = url.firstIndex(of: "?") else { return nil }
        var fields: [String: String] = [:]
        for pair in String(url[url.index(after: q)...]).components(separatedBy: "&") {
            guard let eq = pair.firstIndex(of: "=") else { continue }
            fields[String(pair[..<eq])] = String(pair[pair.index(after: eq)...])
        }
        guard let itag = fields["itag"], let clen = fields["clen"], let lmt = fields["lmt"] else { return nil }
        return "\(itag)/\(clen)/\(lmt)/\(indexEnd)"
    }

    // Called by AppDelegate each time the app becomes active. iOS reclaims loopback listening
    // sockets while an app is SUSPENDED in the background; on resume the old socket/port is dead,
    // so localURL would hand AVPlayer a URL to a closed port → no bytes → the stream stalls past
    // AVPlayer's readiness window → download fallback. But an app that kept playing in the
    // background was never suspended, and becoming active also follows a Notification Center
    // pull or a declined call: tearing the listener down unconditionally, as this used to, sent
    // the playing video's next segment (every HLS segment is a new connection) to a closed port.
    // So it is only rebuilt when it no longer answers: the probe sends a request (handled as an
    // unknown path → 404), which a socket left with no accept loop cannot answer even though it
    // still completes the connect. Loopback replies in a few ms; 500 ms per step only bounds a
    // dead one. With no socket to probe from (-1) there is no verdict, and the listener stays.
    //
    // A dead or downed listener is reopened HERE, not at the next stream: the item already
    // loaded — typically a video paused before the app went to the background — holds URLs on
    // the old port, and only a listener back on that port (see start) brings it back. Waiting
    // for "next use" left it asking a port nobody listened on, dead until the video was closed
    // and opened again (2026-12-19, iOS 12: "accept loop ended (errno 9)" on resume, then
    // nothing). Also called by VideoPlayer before every start.
    func resetIfDead() {
        lock.lock()
        let live = started, p = port
        lock.unlock()
        if live {
            guard curl_bridge_loopback_answers(p, 500) == 0 else { return }
            DebugLog.log("StreamProxy", "listener on port \(p) does not answer — reopening it")
            reset()
            reopen("did not answer")
        } else if p != 0 {
            // It went down since (an accept loop that died straight after opening is left down,
            // see acceptLoop) and nothing has needed it again yet.
            reopen("was down")
        }
    }

    // Open the listener again after it went down, on the same port when it can (see start).
    private func reopen(_ why: String) {
        lock.lock(); let before = port, already = started; lock.unlock()
        // The dying accept loop and an app-active check can race to it; the first one does it.
        if already { return }
        guard start() else {
            DebugLog.log("StreamProxy", "listener reopen FAILED (\(why))")
            return
        }
        lock.lock(); let now = port; lock.unlock()
        DebugLog.log("StreamProxy", "listener reopened (\(why)) on port \(now)"
            + (now == before ? ", the same as before" : " — port \(before) could not be taken back"))
    }

    // Tear down the listen socket so the NEXT localURL(for:) opens a fresh one. Closing
    // listenFd unblocks acceptLoop's accept() so that thread exits cleanly; flipping `started`
    // back to false makes start() rebind on next use. No-op if the listener was never started.
    func reset() {
        lock.lock()
        guard started else { lock.unlock(); return }
        started = false
        let fd = listenFd
        listenFd = -1
        lock.unlock()
        DebugLog.log("StreamProxy", "reset — closing listen socket, will rebind on next use")
        if fd >= 0 { close(fd) }
    }

    // MARK: - Listener

    @discardableResult
    private func start() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if started { return true }

        CurlFetcher.ensureGlobalInit()
        signal(SIGPIPE, SIG_IGN)   // belt-and-suspenders; per-socket SO_NOSIGPIPE is also set

        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return false }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        // Back on the port the last listener had, when there was one and it is free: a loaded
        // item's URLs name that port, so taking it back is what keeps them working across a
        // listener iOS reclaimed (see resetIfDead). Otherwise an ephemeral port from the kernel,
        // and VideoPlayer reloads such an item on the new one when it next starts.
        var bindOk = StreamProxy.bindLoopback(fd, port: port)
        if bindOk != 0 && port != 0 { bindOk = StreamProxy.bindLoopback(fd, port: 0) }
        guard bindOk == 0, listen(fd, 8) == 0 else { close(fd); return false }

        // Read back the port the kernel chose.
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameOk = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        guard nameOk == 0 else { close(fd); return false }
        port = UInt16(bigEndian: bound.sin_port)

        listenFd = fd
        started = true
        listenerGen += 1
        listenerOpenedAt = ProcessInfo.processInfo.systemUptime
        // Raw Thread (not GCD): the accept loop blocks forever, and per-connection threads
        // block in a synchronous curl_easy_perform for the whole stream — parking those on a
        // GCD concurrent queue would exhaust its width. NSThread each owns a real OS thread.
        let args: NSArray = [NSNumber(value: fd), NSNumber(value: listenerGen)]
        let t = Thread(target: self, selector: #selector(acceptLoop(_:)), object: args)
        t.stackSize = 512 * 1024
        t.start()
        return true
    }

    // Bind `fd` to 127.0.0.1:`port` — loopback only, never exposed off-device; port 0 lets the
    // kernel pick an ephemeral one. 0 on success, as bind(2).
    private static func bindLoopback(_ fd: Int32, port: UInt16) -> Int32 {
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = port.bigEndian
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    @objc private func acceptLoop(_ obj: Any) {
        guard let args = obj as? NSArray, args.count == 2,
              let fdNum = args[0] as? NSNumber, let genNum = args[1] as? NSNumber else { return }
        let fd = fdNum.int32Value, gen = genNum.uint64Value
        var acceptErr: Int32 = 0
        var transientErrors = 0
        while true {
            let client = accept(fd, nil, nil)
            if client < 0 {
                let e = errno
                if e == EINTR { continue }
                // A client that reset while it waited in the backlog, or a passing shortage of
                // descriptors or buffers (every connection costs a thread and curl's sockets):
                // the listener itself is fine, so try again shortly. Only so many times in a
                // row, though — a socket reclaimed during a suspension can keep failing the
                // same way, and this loop must end for it to be replaced.
                if [ECONNABORTED, EMFILE, ENFILE, ENOBUFS, ENOMEM].contains(e), transientErrors < 20 {
                    transientErrors += 1
                    usleep(50_000)
                    continue
                }
                acceptErr = e
                break
            }
            transientErrors = 0
            var yes: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            let t = Thread(target: self, selector: #selector(handleConnection(_:)), object: NSNumber(value: client))
            t.stackSize = 512 * 1024
            t.start()
        }
        // Nobody accepts on this socket any more. If it is still the current listener (it was
        // not closed by reset() but failed — e.g. reclaimed while the app was suspended), drop
        // it and open another straight away, on the same port (see start): the item loaded may
        // be paused on URLs naming that port, and this runs the moment the app is resumed —
        // before it becomes active, and even when it never does (a lock-screen play).
        // A listener that dies within seconds of opening is left down instead, so a socket
        // that keeps failing cannot spin this into a loop; resetIfDead reopens it on demand.
        lock.lock()
        let current = started && listenerGen == gen
        let lived = ProcessInfo.processInfo.systemUptime - listenerOpenedAt
        if current { started = false; listenFd = -1 }
        lock.unlock()
        if current {
            close(fd)
            if lived >= 2 {
                DebugLog.log("StreamProxy", "accept loop ended (errno \(acceptErr)) after \(Int(lived))s — reopening")
                reopen("accept loop ended")
            } else {
                DebugLog.log("StreamProxy", "accept loop ended (errno \(acceptErr)) \(Int(lived * 1000))ms after opening — left down until needed")
            }
        }
    }

    // MARK: - Per-connection handling

    @objc private func handleConnection(_ obj: Any) {
        guard let num = obj as? NSNumber else { return }
        let clientFd = num.int32Value
        defer { close(clientFd) }

        guard let request = readRequestHead(clientFd) else { return }
        let lines = request.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return }

        // "GET /<token> HTTP/1.1"
        let parts = requestLine.components(separatedBy: " ")
        guard parts.count >= 2 else { StreamProxy.sendAll(clientFd, Array("HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n".utf8)); return }
        var token = parts[1]
        if token.hasPrefix("/") { token.removeFirst() }
        if let q = token.firstIndex(of: "?") { token = String(token[..<q]) }

        // HLS transmux: "hls/<id>/index.m3u8" or "hls/<id>/segN.ts"
        if token.hasPrefix("hls/") {
            let comps = token.components(separatedBy: "/")
            lock.lock()
            let session = comps.count == 3 ? hlsSessions[comps[1]] : nil
            lock.unlock()
            guard let session = session else {
                StreamProxy.sendAll(clientFd, Array("HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n".utf8))
                return
            }
            serveHLS(session, file: comps[2], clientFd: clientFd)
            return
        }

        // Live: "live/<id>/master.m3u8", "live/<id>/p<i>.m3u8" or "live/<id>/s<n>.ts"
        if token.hasPrefix("live/") {
            let comps = token.components(separatedBy: "/")
            lock.lock()
            let session = comps.count == 3 ? liveSessions[comps[1]] : nil
            lock.unlock()
            guard let session = session else {
                StreamProxy.sendAll(clientFd, Array("HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n".utf8))
                return
            }
            serveLive(session, file: comps[2], clientFd: clientFd)
            return
        }

        lock.lock(); let route = routes[token]; lock.unlock()
        guard let route = route else {
            StreamProxy.sendAll(clientFd, Array("HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n".utf8))
            return
        }

        // Forward the client's Range header verbatim so AVPlayer's byte-range requests work.
        var rangeHeader: String?
        for line in lines.dropFirst() where line.lowercased().hasPrefix("range:") {
            rangeHeader = line
        }

        proxy(remoteURL: route.url, gen: route.gen, rangeHeader: rangeHeader, clientFd: clientFd)
    }

    // MARK: - Live serving

    private func serveLive(_ session: LiveSession, file: String, clientFd: Int32) {
        let notFound = "HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n"
        let badGateway = "HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\n\r\n"
        lock.lock(); let gen = session.gen; lock.unlock()

        if file == "master.m3u8" {
            guard let text = StreamProxy.fetchText(session.masterURL) else {
                DebugLog.log("StreamProxy", "live master fetch FAILED")
                StreamProxy.sendAll(clientFd, Array(badGateway.utf8)); return
            }
            let body = rewriteLiveMaster(text, session)
            sendResponse(clientFd, contentType: "application/vnd.apple.mpegurl", body: Data(body.utf8))
            return
        }

        if file.hasPrefix("p"), file.hasSuffix(".m3u8"), let i = Int(String(file.dropFirst().dropLast(5))) {
            lock.lock()
            let remote = i >= 0 && i < session.playlists.count ? session.playlists[i] : nil
            lock.unlock()
            guard let r = remote else { StreamProxy.sendAll(clientFd, Array(notFound.utf8)); return }
            guard let text = StreamProxy.fetchText(r) else {
                DebugLog.log("StreamProxy", "live playlist p\(i) fetch FAILED")
                StreamProxy.sendAll(clientFd, Array(badGateway.utf8)); return
            }
            let body = rewriteLiveMedia(text, base: r, session)
            sendResponse(clientFd, contentType: "application/vnd.apple.mpegurl", body: Data(body.utf8))
            return
        }

        if file.hasPrefix("s"), file.hasSuffix(".ts"), let n = Int(String(file.dropFirst().dropLast(3))) {
            lock.lock(); let remote = session.segments[n]; lock.unlock()
            guard let r = remote else {
                DebugLog.log("StreamProxy", "live segment s\(n) unknown")
                StreamProxy.sendAll(clientFd, Array(notFound.utf8)); return
            }
            proxy(remoteURL: r, gen: gen, rangeHeader: nil, clientFd: clientFd)
            return
        }

        StreamProxy.sendAll(clientFd, Array(notFound.utf8))
    }

    private static func fetchText(_ url: String) -> String? {
        guard let data = CurlFetcher.getSync(url: url, timeout: 15) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // The master as iOS 5's player can take it, with ONE variant: the quality the Settings ask
    // for, as every other video plays it (Default Quality, else the best below it; Frame Rate
    // between two of the same height). Given several, the player moves between them by
    // itself, up to qualities the device or the connection can't hold. Plain attributes only.
    // Separate audio renditions (EXT-X-MEDIA) are not handled: the ANDROID client's master
    // carries the sound in every variant.
    private func rewriteLiveMaster(_ text: String, _ session: LiveSession) -> String {
        var variants: [(height: Int, fps: Int, inf: String, url: String)] = []
        var pendingInf: [String: String]?
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                pendingInf = StreamProxy.attributes(String(line.dropFirst(18)))
            } else if !line.isEmpty, !line.hasPrefix("#"), let attrs = pendingInf {
                pendingInf = nil
                var height = 0
                if let res = attrs["RESOLUTION"], let x = res.firstIndex(of: "x") {
                    height = Int(res[res.index(after: x)...]) ?? 0
                }
                guard height > 0 else { continue }
                let fps = Int((Double(attrs["FRAME-RATE"] ?? "") ?? 30).rounded())
                var inf = "#EXT-X-STREAM-INF:BANDWIDTH=\(attrs["BANDWIDTH"] ?? "1000000")"
                if let c = attrs["CODECS"] { inf += ",CODECS=\(c)" }
                if let r = attrs["RESOLUTION"] { inf += ",RESOLUTION=\(r)" }
                variants.append((height, fps, inf, line))
            }
        }
        // The tallest at or under the asked height; with none that low, the lowest there is.
        let fitting = variants.filter { $0.height <= session.height }
        let target = fitting.map { $0.height }.max() ?? (variants.map { $0.height }.min() ?? 0)
        let sameHeight = variants.filter { $0.height == target }
        if let pick = sameHeight.first(where: { $0.fps == session.fps }) ?? sameHeight.first {
            variants = [pick]
            DebugLog.log("StreamProxy", "live quality \(pick.height)p\(pick.fps) (asked \(session.height)p\(session.fps))")
        }
        lock.lock()
        session.playlists = variants.map { $0.url }
        lock.unlock()
        var out = ["#EXTM3U"]
        for (i, v) in variants.enumerated() {
            out.append(v.inf)
            out.append("p\(i).m3u8")
        }
        return out.joined(separator: "\n") + "\n"
    }

    // One reload of a variant playlist: segments pointed at the proxy, tags newer than iOS 5's
    // player dropped (the spec says to skip unknown tags; this doesn't count on it).
    private func rewriteLiveMedia(_ text: String, base: String, _ session: LiveSession) -> String {
        var out: [String] = []
        lock.lock()
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            if line.hasPrefix("#") {
                if line.hasPrefix("#EXT-X-DISCONTINUITY-SEQUENCE") || line.hasPrefix("#EXT-X-INDEPENDENT-SEGMENTS")
                    || line.hasPrefix("#EXT-X-PROGRAM-DATE-TIME") { continue }
                out.append(line)
                continue
            }
            let remote = line.hasPrefix("http") ? line
                : (URL(string: line, relativeTo: URL(string: base))?.absoluteString ?? line)
            let n: Int
            if let known = session.segmentNumbers[remote] {
                n = known
            } else {
                n = session.nextSegment
                session.nextSegment += 1
                session.segmentNumbers[remote] = n
                session.segments[n] = remote
            }
            out.append("s\(n).ts")
        }
        // The window slides: forget segments long gone from it (all variants share the count).
        let keepFrom = session.nextSegment - 200
        if keepFrom > 0 {
            for (k, v) in session.segments where k < keepFrom {
                session.segments[k] = nil
                session.segmentNumbers[v] = nil
            }
        }
        lock.unlock()
        return out.joined(separator: "\n") + "\n"
    }

    // An HLS attribute list ("BANDWIDTH=1,CODECS=\"a,b\",RESOLUTION=2x3") into its pairs, with
    // quoted values kept quoted. Commas inside quotes don't split.
    private static func attributes(_ list: String) -> [String: String] {
        var out: [String: String] = [:]
        var parts: [String] = []
        var cur = ""
        var quoted = false
        for ch in list {
            if ch == "\"" { quoted.toggle() }
            if ch == ",", !quoted { parts.append(cur); cur = ""; continue }
            cur.append(ch)
        }
        parts.append(cur)
        for p in parts {
            guard let eq = p.firstIndex(of: "=") else { continue }
            out[String(p[..<eq])] = String(p[p.index(after: eq)...])
        }
        return out
    }

    // MARK: - HLS transmux serving

    // Serve one HLS request for a session: the VOD playlist (parsing the stream heads lazily on
    // first hit) or one transmuxed TS segment (two bounded ranged GETs + mux, ~1.4MB for 720p).
    // Runs on the per-connection thread — blocking here is fine, AVPlayer just waits.
    private func serveHLS(_ session: HLSSession, file: String, clientFd: Int32) {
        // Offline bundle — every byte is already on disk, nothing to fetch or mux.
        if let dir = session.localDir {
            serveOfflineHLS(dir: dir, file: file, clientFd: clientFd)
            return
        }

        lock.lock(); let gen = session.gen; lock.unlock()

        guard let info = ensureParsed(session, gen: gen) else {
            StreamProxy.sendAll(clientFd, Array("HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\n\r\n".utf8))
            return
        }

        if file == "index.m3u8" {
            session.parseLock.lock(); let text = session.playlistText ?? ""; session.parseLock.unlock()
            sendResponse(clientFd, contentType: "application/vnd.apple.mpegurl", body: Data(text.utf8))
            return
        }

        guard file.hasPrefix("seg"), file.hasSuffix(".ts"),
              let seg = Int(String(file.dropFirst(3).dropLast(3))),
              seg >= 0, seg < info.segmentCount else {
            StreamProxy.sendAll(clientFd, Array("HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n".utf8))
            return
        }
        guard let ts = makeSegment(session, info: info, seg: seg, gen: gen) else {
            StreamProxy.sendAll(clientFd, Array("HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\n\r\n".utf8))
            return
        }
        sendResponse(clientFd, contentType: "video/MP2T", body: ts)
    }

    // One TS segment: its two DASH fragments, transmuxed. AVPlayer asks for segments one at a
    // time, and each used to wait out two ranged GETs and the mux, so above 360p on a slow link
    // the network sat idle in every gap between segments. Now the NEXT segment starts fetching
    // as soon as this one's bytes are in hand, during the mux, the send and whatever AVPlayer
    // does before asking again, and is usually there already when it does.
    //
    // One segment ahead, no more, and never two fetches at once (as in OfflineDownloader's
    // PrefetchSlot): a second parallel transfer would split the same link and could cost a fresh
    // TLS handshake, 1-3 s on an iPhone 4S. A request for any other segment (a seek) drops the
    // read-ahead without waiting for it.
    private func makeSegment(_ session: HLSSession, info: HLSStreamInfo, seg: Int, gen: UInt64) -> Data? {
        guard let vr = HLSTransmuxer.videoRange(info, seg: seg),
              let ar = HLSTransmuxer.audioRange(info, seg: seg) else { return nil }
        let wait0 = Date()
        lock.lock()
        let ahead = session.ahead
        session.ahead = nil
        session.lastAsked = seg
        let refusedFrom = session.refusedFrom
        lock.unlock()

        // googlevideo has refused this stream from an earlier segment on. When it limits a video
        // it refuses everything past the first minute, for minutes at a time (seen 2026-12 on the
        // VISIONOS urls; NewPipe#13824 is the same thing), and a failed segment only sends
        // AVPlayer on to the next one: asked each time, the rest of
        // the video went by as ~150 refused requests in 13 s, for every reload the watchdog
        // made. They are answered here instead. Segments before the refused one still go out —
        // the viewer can scrub back into the part that plays.
        if let from = refusedFrom, seg >= from {
            ahead?.abandon()
            return nil
        }

        var slot: PrefetchSlot?
        if let a = ahead {
            if a.seg == seg {
                slot = a
            } else {
                a.abandon()
                DebugLog.log("StreamProxy", "hls seg \(seg) asked, read-ahead had seg \(a.seg) — dropped")
            }
        }
        var got: (v: Data?, a: Data?) = (nil, nil)
        if let s = slot { got = s.waitResult() }
        // Nothing read ahead, or the read-ahead failed (aborted when the stream was closed, then
        // asked for again by a scrub back): fetch it here, on AVPlayer's time. Not one googlevideo
        // refused: asking again would only be refused again.
        let wasAhead = got.v != nil && got.a != nil
        let aheadRefused = slot.map { StreamProxy.failedHalf($0, got)?.timing.httpCode == 403 } ?? false
        if !wasAhead && !aheadRefused && !isSuperseded(gen) {
            let s = PrefetchSlot(seg: seg)
            s.meter = true
            s.fill(vURL: session.videoURL, vr: vr, aURL: session.audioURL, ar: ar,
                   abort: { StreamProxy.shared.isSuperseded(gen) })
            got = s.waitResult()
            slot = s
        }
        let waitMs = Int(Date().timeIntervalSince(wait0) * 1000)
        guard let v = got.v, let a = got.a, let done = slot else {
            let failed = slot.flatMap { StreamProxy.failedHalf($0, got) }
            if let f = failed, f.timing.httpCode == 403, !isSuperseded(gen) {
                lock.lock()
                if session.refusedFrom.map({ seg < $0 }) ?? true { session.refusedFrom = seg }
                lock.unlock()
                DebugLog.log("StreamProxy", "hls seg \(seg)/\(info.segmentCount) REFUSED (\(f.name) HTTP 403) "
                    + "after \(waitMs)ms — seg \(seg)+ of this stream answered here from now on")
                return nil
            }
            DebugLog.log("StreamProxy", "hls seg \(seg)/\(info.segmentCount) FETCH FAILED after \(waitMs)ms"
                + (failed.map { " (\($0.name) \($0.timing.status))" } ?? "")
                + (isSuperseded(gen) ? " (superseded)" : ""))
            return nil
        }

        startReadAhead(session, info: info, after: seg, gen: gen)

        let mux0 = Date()
        let ts = HLSTransmuxer.muxSegment(info, seg: seg, videoBlob: v, audioBlob: a)
        let muxMs = Int(Date().timeIntervalSince(mux0) * 1000)
        // wait = how long AVPlayer waited for the bytes, ~0 when the read-ahead was in time.
        let vt = done.vTiming, at = done.aTiming
        DebugLog.log("StreamProxy", "hls seg \(seg)/\(info.segmentCount) \(wasAhead ? "ahead" : "inline") "
            + "wait=\(waitMs)ms (v \(vt.ms)ms\(vt.reusedConnection ? "" : " FRESH tls \(vt.tlsMs)ms"), "
            + "a \(at.ms)ms\(at.reusedConnection ? "" : " FRESH tls \(at.tlsMs)ms")) "
            + "mux=\(muxMs)ms \((ts?.count ?? 0) / 1024)KB")
        return ts
    }

    // Which half of a segment fetch failed and how it ended, nil when both arrived. The audio
    // half is only fetched once the video half is in, so a missing video half is the failure.
    private static func failedHalf(_ slot: PrefetchSlot, _ got: (v: Data?, a: Data?))
        -> (name: String, timing: CurlTiming)? {
        if got.v == nil { return ("video", slot.vTiming) }
        if got.a == nil { return ("audio", slot.aTiming) }
        return nil
    }

    // Start fetching the segment after `asked`, for when AVPlayer asks for it. Not if the stream
    // has been superseded meanwhile: dropReadAheadLocked has already run for that change, and a
    // slot installed after it would never be dropped.
    //
    // Nor if AVPlayer has asked for another segment since `asked`. Starting a video at a saved
    // position, it asks for seg 0 and seg 1, then jumps while seg 1 is still being made; seg 1's
    // read-ahead of seg 2 then ran alongside the fetch AVPlayer was actually waiting on, forcing
    // a second connection: the jump target took 2.0 s instead of ~1 s. The newest request starts
    // its own read-ahead.
    private func startReadAhead(_ session: HLSSession, info: HLSStreamInfo, after asked: Int, gen: UInt64) {
        let seg = asked + 1
        guard seg < info.segmentCount,
              let vr = HLSTransmuxer.videoRange(info, seg: seg),
              let ar = HLSTransmuxer.audioRange(info, seg: seg) else { return }
        let slot = PrefetchSlot(seg: seg)
        slot.meter = true
        lock.lock()
        let latest = session.lastAsked
        if latest != asked {
            lock.unlock()
            DebugLog.log("StreamProxy", "hls seg \(asked) superseded by seg \(latest) — no read-ahead")
            return
        }
        // A second request for the same segment (AVPlayer retrying) finds it already under way.
        if gen < currentGen || session.ahead?.seg == seg { lock.unlock(); return }
        session.ahead?.abandon()
        session.ahead = slot
        lock.unlock()
        let vURL = session.videoURL, aURL = session.audioURL
        StreamProxy.readAheadQueue.async {
            slot.fill(vURL: vURL, vr: vr, aURL: aURL, ar: ar,
                      abort: { StreamProxy.shared.isSuperseded(gen) })
        }
    }

    // Serve one file out of a downloaded HLS bundle. The requested name is VALIDATED against
    // the two shapes the playlist can reference rather than joined blindly, so a crafted path
    // ("../../Library/...") can't read its way out of the bundle directory — the listener is
    // bound to the loopback interface, but any app on the device can still reach it.
    private func serveOfflineHLS(dir: String, file: String, clientFd: Int32) {
        let isPlaylist = (file == "index.m3u8")
        let isSegment = file.hasPrefix("seg") && file.hasSuffix(".ts")
            && Int(String(file.dropFirst(3).dropLast(3))) != nil
        guard isPlaylist || isSegment else {
            StreamProxy.sendAll(clientFd, Array("HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n".utf8))
            return
        }
        let path = (dir as NSString).appendingPathComponent(file)
        guard let body = FileManager.default.contents(atPath: path) else {
            DebugLog.log("StreamProxy", "offline HLS MISS \(file) in \(dir)")
            StreamProxy.sendAll(clientFd, Array("HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n".utf8))
            return
        }
        sendResponse(clientFd,
                     contentType: isPlaylist ? "application/vnd.apple.mpegurl" : "video/MP2T",
                     body: body)
    }

    // Fetch + parse both streams' init+sidx heads once per session; cache info + playlist.
    // parseLock (NOT the routes lock — network I/O happens inside) serializes AVPlayer's
    // parallel connections so the heads are fetched exactly once.
    //
    // A session for files played recently — a recovery reload, reopening the video, switching
    // back to a quality — takes their heads from headCache instead: the same two ranged GETs,
    // in turn, before AVPlayer has even seen the segment list.
    private func ensureParsed(_ session: HLSSession, gen: UInt64) -> HLSStreamInfo? {
        session.parseLock.lock()
        defer { session.parseLock.unlock() }
        if let info = session.info { return info }
        if let key = session.headKey {
            lock.lock()
            let hit = headCache.first(where: { $0.key == key })
            lock.unlock()
            if let hit = hit {
                session.info = hit.info
                session.playlistText = hit.playlist
                DebugLog.log("StreamProxy", "hls heads reused (\(hit.info.segmentCount) segments)")
                return hit.info
            }
        }
        let t0 = Date()
        guard let vHead = fetchRange(url: session.videoURL, start: 0, end: session.videoIndexEnd, gen: gen),
              let aHead = fetchRange(url: session.audioURL, start: 0, end: session.audioIndexEnd, gen: gen) else { return nil }
        guard let info = HLSTransmuxer.parse(videoHead: vHead, audioHead: aHead) else {
            return nil
        }
        let playlist = HLSTransmuxer.playlist(info)
        session.info = info
        session.playlistText = playlist
        if let key = session.headKey {
            lock.lock()
            headCache.removeAll { $0.key == key }
            headCache.append(CachedHeads(key: key, info: info, playlist: playlist))
            if headCache.count > StreamProxy.headCacheSize { headCache.removeFirst() }
            lock.unlock()
        }
        DebugLog.log("StreamProxy", "hls heads fetched in \(Int(Date().timeIntervalSince(t0) * 1000))ms "
            + "(\(info.segmentCount) segments\(session.headKey == nil ? ", no key — not cached" : ""))")
        return info
    }

    // Bounded ranged GET, with the superseded-generation abort layered on: if a newer video is
    // requested while a head fetch is mid-flight, the progress callback kills it within ~1s
    // so it can't hold the feed turnstile. The transfer itself lives in CurlFetcher.rangeFetch,
    // shared with OfflineDownloader (which passes its own cancellation check instead).
    // Segments are fetched through PrefetchSlot, with the same check (see makeSegment).
    private func fetchRange(url: String, start: Int64, end: Int64, gen: UInt64) -> Data? {
        return CurlFetcher.rangeFetch(url: url, start: start, end: end, meter: true) {
            StreamProxy.shared.isSuperseded(gen)
        }
    }

    private func sendResponse(_ clientFd: Int32, contentType: String, body: Data) {
        let head = "HTTP/1.1 200 OK\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        guard StreamProxy.sendAll(clientFd, Array(head.utf8)) else { return }
        body.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            if let base = raw.baseAddress {
                _ = StreamProxy.sendAll(clientFd, base.assumingMemoryBound(to: UInt8.self), body.count)
            }
        }
    }

    // Read the request head (up to the blank line). Requests from AVPlayer are small.
    private func readRequestHead(_ fd: Int32) -> String? {
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 2048)
        while data.range(of: Data("\r\n\r\n".utf8)) == nil {
            let n = recv(fd, &buf, buf.count, 0)
            if n <= 0 { return data.isEmpty ? nil : String(data: data, encoding: .isoLatin1) }
            data.append(buf, count: n)
            if data.count > 16 * 1024 { break }   // guard against a runaway/malformed head
        }
        return String(data: data, encoding: .isoLatin1)
    }

    // How many times a dropped transfer is reconnected before giving up.
    private static let maxProxyResumes = 3

    private func proxy(remoteURL: String, gen: UInt64, rangeHeader: String?, clientFd: Int32) {
        let conn = ProxyConn(clientFd, gen: gen)
        let connPtr = Unmanaged.passUnretained(conn).toOpaque()

        // Where AVPlayer's request starts and ends, so a resume can ask for the remainder.
        // nil = the header exists but isn't a form we can offset into (e.g. a suffix range),
        // which disables resuming rather than reconnecting at a guessed position.
        let range = StreamProxy.parseByteRange(rangeHeader)

        // Pause the feed lane while this stream's TLS handshake to googlevideo runs, then reopen
        // it as soon as bytes flow (in the body callback). Guarantees the handshake isn't stalled
        // by concurrent feed TLS on OpenSSL's global locks — the cause of the download fallback
        // when tapping play during feed load. Balanced by the defer below for zero-body/error paths.
        CurlFetcher.pauseFeed()
        defer { if !conn.feedResumed { conn.feedResumed = true; CurlFetcher.resumeFeed() } }

        // googlevideo drops a long-lived progressive transfer mid-file often enough to matter
        // (CURLE_RECV_ERROR, seen ~2min into a 2m41s video). Left alone, the client socket just
        // closes and AVPlayer reads the short body as end-of-stream — the video stops before the
        // end. So reconnect from the byte we last relayed and keep writing into the SAME socket:
        // the head, Content-Length included, went out on the first leg, so the continuation is
        // invisible to AVPlayer and the promised byte count is still delivered exactly.
        var legRange = rangeHeader
        var resumes = 0
        while true {
            let result = performLeg(remoteURL: remoteURL, rangeHeader: legRange, connPtr: connPtr)
            let complete = result == 0 && (conn.expectedBody < 0 || conn.bytesRelayed >= conn.expectedBody)
            if complete || conn.aborted { break }
            DebugLog.log("StreamProxy", "proxy connection gen=\(gen) curlResult=\(result) aborted=\(conn.aborted) superseded=\(isSuperseded(gen)) relayed=\(conn.bytesRelayed)/\(conn.expectedBody) url=\(remoteURL.prefix(80))")
            // Only resumable once a head has been committed to AVPlayer AND its Content-Length
            // told us how much is still owed. Anything else keeps the old behaviour (give up, let
            // the caller close the socket) rather than guessing at the stream position.
            guard let range = range, conn.headersSent, conn.expectedBody > 0,
                  !isSuperseded(gen), resumes < StreamProxy.maxProxyResumes else { break }
            resumes += 1
            conn.isResumeLeg = true
            conn.resumeAccepted = false
            let from = range.start + conn.bytesRelayed
            legRange = "Range: bytes=\(from)-" + (range.end.map { String($0) } ?? "")
            DebugLog.log("StreamProxy", "proxy resume gen=\(gen) attempt=\(resumes) from=\(from)")
        }

        // Zero-body responses (e.g. 304/416) never reach the body callback — flush the head now.
        if !conn.headersSent && !conn.aborted {
            let head = (conn.responseHead.isEmpty ? "HTTP/1.1 502 Bad Gateway\r\n" : conn.responseHead) + "Connection: close\r\n\r\n"
            StreamProxy.sendAll(clientFd, Array(head.utf8))
        }
    }

    // One upstream GET attempt. A fresh handle per leg — libcurl handles are not reusable once a
    // transfer has been aborted, and a resume needs a different Range header anyway.
    private func performLeg(remoteURL: String, rangeHeader: String?,
                            connPtr: UnsafeMutableRawPointer) -> Int32 {
        let h = curl_bridge_init()
        defer { curl_bridge_cleanup(h) }
        remoteURL.withCString { curl_bridge_set_url(h, $0) }
        curl_bridge_set_ssl_noverify(h)
        curl_bridge_set_follow_redirects(h)
        curl_bridge_set_timeout(h, 0)   // 0 = no overall timeout; a stream can run for a while
        "com.google.android.youtube/19.09.37 (Linux; U; Android 11) gzip".withCString {
            curl_bridge_set_useragent(h, $0)
        }
        if let r = rangeHeader { r.withCString { curl_bridge_add_header(h, $0) } }
        curl_bridge_set_header_fn(h, proxyHeaderCallback, connPtr)
        curl_bridge_set_write_fn(h, proxyBodyCallback, connPtr)
        // Abort this transfer promptly if a newer video is requested (see proxyProgressCallback).
        curl_bridge_set_progress_fn(h, proxyProgressCallback, connPtr)
        return curl_bridge_perform(h)
    }

    // "Range: bytes=START-END" -> (START, END). No header at all means a plain GET, i.e. start 0
    // with no end. nil is returned for anything else (suffix range "bytes=-500", multi-range,
    // garbage) so the caller knows it cannot compute a resume offset.
    private static func parseByteRange(_ header: String?) -> (start: Int64, end: Int64?)? {
        guard let header = header else { return (0, nil) }
        guard let eq = header.range(of: "bytes=") else { return nil }
        let spec = header[eq.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        let bounds = spec.components(separatedBy: "-")
        guard bounds.count == 2, let start = Int64(bounds[0]) else { return nil }
        if bounds[1].isEmpty { return (start, nil) }
        guard let end = Int64(bounds[1]) else { return nil }
        return (start, end)
    }

    // MARK: - Socket write helpers (called from the C callbacks too)

    @discardableResult
    static func sendAll(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
        return bytes.withUnsafeBufferPointer { sendAll(fd, $0.baseAddress!, $0.count) }
    }

    @discardableResult
    static func sendAll(_ fd: Int32, _ ptr: UnsafePointer<UInt8>, _ count: Int) -> Bool {
        var sent = 0
        while sent < count {
            let n = send(fd, ptr + sent, count - sent, 0)
            if n <= 0 {
                if n < 0 && errno == EINTR { continue }
                return false
            }
            sent += n
        }
        return true
    }
}
