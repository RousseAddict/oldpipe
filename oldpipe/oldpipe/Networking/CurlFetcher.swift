import Foundation

// MARK: - C-compatible callbacks (file scope)

private let curlDataWriteCallback: @convention(c) (UnsafeRawPointer?, Int, Int, UnsafeMutableRawPointer?) -> Int = { ptr, size, nmemb, userdata in
    guard let ptr = ptr, let userdata = userdata else { return 0 }
    let bytes = size * nmemb
    Unmanaged<NSMutableData>.fromOpaque(userdata).takeUnretainedValue().append(ptr, length: bytes)
    return bytes
}

private let curlFileWriteCallback: @convention(c) (UnsafeRawPointer?, Int, Int, UnsafeMutableRawPointer?) -> Int = { ptr, size, nmemb, userdata in
    guard let ptr = ptr, let userdata = userdata else { return 0 }
    let bytes = size * nmemb
    let box = Unmanaged<CurlDownloadBox>.fromOpaque(userdata).takeUnretainedValue()
    box.fileHandle?.write(Data(bytes: ptr, count: bytes))
    box.bytesReceived += Int64(bytes)
    return bytes
}

private let curlProgressCallback: @convention(c) (UnsafeMutableRawPointer?, Int64, Int64, Int64, Int64) -> Int32 = { clientp, dltotal, dlnow, _, _ in
    guard let clientp = clientp else { return 0 }
    let box = Unmanaged<CurlDownloadBox>.fromOpaque(clientp).takeUnretainedValue()
    if box.shouldAbort() { return 1 }   // non-zero makes libcurl abort the transfer
    guard dltotal > 0, box.progressHandler != nil else { return 0 }
    let progress = Float(dlnow) / Float(dltotal)
    // libcurl lands here on every pass of its transfer loop — many times a second on Wi-Fi —
    // and each hop to main is a wakeup the UI pays for while the user scrolls. Every screen
    // shows a whole percent, so only a new one is sent: at most ~100 per download.
    let pct = Int(progress * 100)
    guard pct != box.lastSentPercent else { return 0 }
    box.lastSentPercent = pct
    AppQueue.main.async { box.progressHandler?(progress) }
    return 0
}

private class CurlDownloadBox {
    var fileHandle: FileHandle?
    var bytesReceived: Int64 = 0
    var progressHandler: ((Float) -> Void)?
    var shouldAbort: () -> Bool = { false }
    var lastSentPercent = -1   // touched only by the progress callback, on the transfer's thread
}

// MARK: - Ranged GET

// Accumulator for one bounded ranged GET. `shouldAbort` is polled from the libcurl progress
// callback (off the main thread) so a caller can kill a mid-flight transfer: StreamProxy uses
// it for its superseded-generation check, OfflineDownloader for user cancellation.
// Phase timings of one transfer, filled by rangeFetch when the caller passes one.
// `reusedConnection` is the question this exists to answer: a fresh TCP+TLS handshake
// costs 1-3s on an iPhone 4S, so a segment loop that silently reconnects every time is
// slow for a reason no amount of mux optimisation will fix.
final class CurlTiming {
    var namelookup = 0.0
    var connect = 0.0
    var appconnect = 0.0
    var total = 0.0
    // libcurl reports 0 for a phase that did not happen. No connect AND no TLS handshake
    // means this transfer rode an existing connection out of the shared cache.
    var reusedConnection: Bool { return connect == 0 && appconnect == 0 }
    var ms: Int { return Int(total * 1000) }
    var tlsMs: Int { return Int(appconnect * 1000) }
}

final class CurlRangeCtx {
    var data = Data()
    var aborted = false
    // Whether the feed lane rangeFetch paused has been reopened yet (on the first body byte),
    // and when to give up if it still hasn't been.
    var feedResumed = false
    var firstByteDeadline: TimeInterval = .greatestFiniteMagnitude   // systemUptime: monotonic
    // Count the bytes in StreamMeter: a playback fetch, not an offline download.
    var meter = false
    let shouldAbort: () -> Bool
    init(shouldAbort: @escaping () -> Bool) { self.shouldAbort = shouldAbort }
}

private let curlRangeWriteCallback: @convention(c) (UnsafeRawPointer?, Int, Int, UnsafeMutableRawPointer?) -> Int = { ptr, size, nmemb, userdata in
    let bytes = size * nmemb
    guard let ptr = ptr, let userdata = userdata else { return 0 }
    let ctx = Unmanaged<CurlRangeCtx>.fromOpaque(userdata).takeUnretainedValue()
    // First body byte = handshake done and bytes flowing → reopen the feed lane (the same rule
    // as StreamProxy's body callback).
    if !ctx.feedResumed { ctx.feedResumed = true; CurlFetcher.resumeFeed() }
    if ctx.aborted { return 0 }
    if ctx.meter { StreamMeter.add(bytes) }
    ctx.data.append(Data(bytes: ptr, count: bytes))
    return bytes
}

private let curlRangeProgressCallback: @convention(c) (UnsafeMutableRawPointer?, Int64, Int64, Int64, Int64) -> Int32 = { clientp, _, _, _, _ in
    guard let clientp = clientp else { return 0 }
    let ctx = Unmanaged<CurlRangeCtx>.fromOpaque(clientp).takeUnretainedValue()
    if ctx.aborted { return 1 }
    if ctx.shouldAbort() { ctx.aborted = true; return 1 }
    // Still no body byte past the deadline: give up rather than keep the feed lane closed.
    if !ctx.feedResumed && ProcessInfo.processInfo.systemUptime > ctx.firstByteDeadline {
        ctx.aborted = true
        return 1
    }
    return 0
}

// MARK: - CurlFetcher

class CurlFetcher {
    private static var active: [CurlFetcher] = []

    // Normal-lane concurrent worker queue (feed channel-browses + thumbnails) — lets independent
    // transfers run in parallel instead of one-at-a-time.
    // (No QoS — DispatchQoS is iOS 8+; this app targets iOS 6/7.)
    private static let curlQueue = AppQueue(label: "com.oldpipe.curl", attributes: .concurrent)
    // Serial gate: holds back dispatch to curlQueue until a slot frees, so we never spawn
    // a worker thread per queued request (iPhone 4S has a hard thread/stack-memory budget).
    private static let gateQueue = AppQueue(label: "com.oldpipe.curl.gate")
    // Caps concurrent in-flight transfers on the feed lane. 2 (was 4): on the dual-core A5
    // (iPhone 4S), 4 simultaneous OpenSSL/TLS transfers saturate both cores with crypto and
    // starve an interactive player request (tapped during feed load) of CPU — making its TLS
    // handshake crawl. 2 still parallelises the feed meaningfully while leaving a core free so
    // the high-priority player request on highQueue completes promptly.
    private static let curlLimit = AppSemaphore(value: 2)
    // High-priority lane = a DEDICATED SERIAL queue. A serial queue owns its own private worker
    // thread, so an interactive request (tapping a video → player/stream fetch) gets a thread
    // immediately and is NOT subject to the concurrent pool's width-throttling — which is what
    // starved it before, when all 4 normal-lane threads were blocked in a synchronous
    // curl_bridge_perform on slow/timing-out feed sockets. Player requests are sequential
    // (bootstrap visitorData → player), so serializing the high lane is fine.
    private static let highQueue = AppQueue(label: "com.oldpipe.curl.high")
    // Whole-file downloads get a lane of their own. On the feed lane each held one of the two
    // curlLimit slots for minutes, so two at once — two downloads, or a download and a Save to
    // Photos — stopped every thumbnail and feed request until one finished. Concurrent: there
    // are only ever a few, each started by the user, and none should wait for another to end.
    private static let downloadQueue = AppQueue(label: "com.oldpipe.curl.download", attributes: .concurrent)
    // Feed turnstile (preemption). Closed by a high-priority request for its whole duration so the
    // feed lane starts NO new transfers while a player request is in flight. This is the real fix:
    // the shipped OpenSSL 3.4.x serializes concurrent TLS handshakes on internal global locks, so a
    // simultaneous feed handshake stalls the player's handshake no matter how threads/cores are
    // split. Pausing new feed work lets the player run against near-zero concurrent TLS. Value 1 =
    // open; a high request waits it to 0 (closed) and signals back to 1 when done. The highQueue is
    // serial, so begin/close and end/open are always balanced (only one high request runs at once).
    private static let feedTurnstile = AppSemaphore(value: 1)
    // dispatch_once via static let — runs exactly once even under concurrent first access
    // (Swift lazy-static init is thread-safe), so curl_global_init is never called concurrently.
    private static let curlGlobalInit: Bool = { curl_bridge_global_init(); return true }()

    // Public trigger for the same once-init — used by StreamProxy, which drives libcurl
    // directly (off CurlFetcher's lanes) and must guarantee curl_global_init has run first.
    static func ensureGlobalInit() { _ = curlGlobalInit }

    // StreamProxy drives libcurl directly (off these lanes) but must still PREEMPT the feed while
    // it primes a googlevideo stream handshake — otherwise concurrent feed TLS (serialized on
    // OpenSSL's global locks) stalls the stream's handshake, AVPlayer never gets bytes in time,
    // and playback falls back to download. These bracket the proxy's handshake window using the
    // SAME feedTurnstile as the high-priority API lane (binary semaphore = mutual exclusion), so
    // no new feed transfer starts until the stream is flowing. Calls MUST be balanced 1:1.
    static func pauseFeed() { feedTurnstile.wait() }
    static func resumeFeed() { feedTurnstile.signal() }

    // googlevideo rejects a generic UA; every CDN transfer (proxy, transmux, offline download)
    // presents the same android client string the player response was minted for.
    static let googlevideoUserAgent = "com.google.android.youtube/19.09.37 (Linux; U; Android 11) gzip"

    // SYNCHRONOUS plain GET. Same contract and audience as rangeFetch below: the caller is
    // already on a background queue (OfflineDownloader's), so blocking is the point. Used to
    // pull caption transcripts at download time, where the async lanes would mean threading a
    // completion chain through the middle of the segment loop.
    static func getSync(url: String, timeout: Int = 30) -> Data? {
        _ = curlGlobalInit
        pauseFeed()
        defer { resumeFeed() }
        return CurlFetcher().syncFetchData(url: url, timeout: timeout)
    }

    // SYNCHRONOUS bounded ranged GET against the googlevideo CDN — the one primitive both the
    // live transmux path (StreamProxy.fetchRange) and the offline downloader need. Callers are
    // already on a background thread (a proxy connection thread, or OfflineDownloader's serial
    // queue), so blocking here is the point.
    //
    // Pauses the feed lane until the first body byte — the same anti-concurrent-TLS rule as the
    // proxy's streaming path. By then the handshake is done; holding the lane for the rest of
    // the body only starved everything else, and an offline download, fetching segments back to
    // back, held it almost without a break. A transfer with no body byte about 20 s in is
    // abandoned, so the lane is not held much longer than that (a blocking DNS lookup aside);
    // once bytes flow, `timeout` applies.
    //
    // Requires the EXACT ranged byte count: a 200 (server ignored the range) or a truncated
    // body would silently corrupt fragment offsets downstream. Returns nil on network error,
    // non-206, abort, or any short/over-long body.
    // `meter`: count the bytes as playback traffic (StreamMeter) — the stream proxy's fetches.
    static func rangeFetch(url: String, start: Int64, end: Int64, timeout: Int = 60,
                           timing: CurlTiming? = nil, meter: Bool = false,
                           shouldAbort: @escaping () -> Bool = { false }) -> Data? {
        guard end >= start else { return nil }
        _ = curlGlobalInit
        let ctx = CurlRangeCtx(shouldAbort: shouldAbort)
        ctx.meter = meter
        let ctxPtr = Unmanaged.passUnretained(ctx).toOpaque()

        guard let h = curl_bridge_init() else { return nil }
        defer { curl_bridge_cleanup(h) }
        url.withCString { curl_bridge_set_url(h, $0) }
        curl_bridge_set_ssl_noverify(h)
        curl_bridge_set_follow_redirects(h)
        curl_bridge_set_timeout(h, CLong(timeout))
        googlevideoUserAgent.withCString { curl_bridge_set_useragent(h, $0) }
        "Range: bytes=\(start)-\(end)".withCString { curl_bridge_add_header(h, $0) }
        curl_bridge_set_write_fn(h, curlRangeWriteCallback, ctxPtr)
        curl_bridge_set_progress_fn(h, curlRangeProgressCallback, ctxPtr)

        pauseFeed()
        // The write callback reopens it on the first body byte; this covers a transfer that
        // never got one (error, abort, empty body).
        defer { if !ctx.feedResumed { ctx.feedResumed = true; resumeFeed() } }
        ctx.firstByteDeadline = ProcessInfo.processInfo.systemUptime + 20

        let rc = curl_bridge_perform(h)
        let code = curl_bridge_response_code(h)
        // Read timings BEFORE the guard: a failed transfer's phase times are the most
        // interesting ones, and the handle is cleaned up on the way out.
        if let t = timing {
            curl_bridge_timing(h, &t.namelookup, &t.connect, &t.appconnect, &t.total)
        }
        let want = end - start + 1
        guard rc == 0, code == 206, !ctx.aborted, Int64(ctx.data.count) == want else { return nil }
        return ctx.data
    }

    // Several ranges of one googlevideo file in ONE request, answered as multipart/byteranges.
    // What the streaming MP4 route needs to read every fragment's moof before playback starts
    // (StreamProxy.fetchFragmentHeads): one request per fragment is ~330 round trips for a
    // 20-minute 1080p video. googlevideo takes up to 48 ranges per request and answers 64 with a
    // 416 (measured 2026-11-19), so the caller batches.
    //
    // Same rules as rangeFetch: the parts come back in the order asked, each exactly as long as
    // asked, or the whole call returns nil.
    //
    // `pausesFeed` false skips rangeFetch's feed-lane pause. Background reads use it: a range
    // googlevideo has to fetch from cold storage first can take a second or two to send its
    // first byte, and holding the turnstile that long would stall every thumbnail and every
    // segment fetch of the stream playing meanwhile.
    static func multiRangeFetch(url: String, ranges: [(start: Int64, end: Int64)], timeout: Int = 60,
                                pausesFeed: Bool = true, timing: CurlTiming? = nil,
                                shouldAbort: @escaping () -> Bool = { false }) -> [Data]? {
        guard let first = ranges.first else { return [] }
        // One range is answered as a plain 206, not as a multipart body.
        if ranges.count == 1 && pausesFeed {
            return rangeFetch(url: url, start: first.start, end: first.end, timeout: timeout,
                              timing: timing, shouldAbort: shouldAbort).map { [$0] }
        }
        _ = curlGlobalInit
        let ctx = CurlRangeCtx(shouldAbort: shouldAbort)
        let ctxPtr = Unmanaged.passUnretained(ctx).toOpaque()

        guard let h = curl_bridge_init() else { return nil }
        defer { curl_bridge_cleanup(h) }
        url.withCString { curl_bridge_set_url(h, $0) }
        curl_bridge_set_ssl_noverify(h)
        curl_bridge_set_follow_redirects(h)
        curl_bridge_set_timeout(h, CLong(timeout))
        googlevideoUserAgent.withCString { curl_bridge_set_useragent(h, $0) }
        let spec = ranges.map { "\($0.start)-\($0.end)" }.joined(separator: ",")
        "Range: bytes=\(spec)".withCString { curl_bridge_add_header(h, $0) }
        curl_bridge_set_write_fn(h, curlRangeWriteCallback, ctxPtr)
        curl_bridge_set_progress_fn(h, curlRangeProgressCallback, ctxPtr)

        if pausesFeed {
            pauseFeed()
        } else {
            ctx.feedResumed = true   // nothing to reopen: the write callback must not signal
        }
        defer { if !ctx.feedResumed { ctx.feedResumed = true; resumeFeed() } }
        ctx.firstByteDeadline = ProcessInfo.processInfo.systemUptime + 20

        let rc = curl_bridge_perform(h)
        let code = curl_bridge_response_code(h)
        if let t = timing {
            curl_bridge_timing(h, &t.namelookup, &t.connect, &t.appconnect, &t.total)
        }
        guard rc == 0, code == 206, !ctx.aborted else { return nil }
        if ranges.count == 1 {
            return Int64(ctx.data.count) == first.end - first.start + 1 ? [ctx.data] : nil
        }
        return multipartParts(ctx.data, ranges: ranges)
    }

    // Cut a multipart/byteranges body into the ranges asked for. Each part is
    // "--<boundary>" CRLF, its headers, a blank line, then exactly the bytes its Content-Range
    // names, so the media bytes are skipped by length and never searched for a boundary. A
    // server may merge ranges that touch, so a range is looked up in whichever part covers it.
    private static func multipartParts(_ body: Data, ranges: [(start: Int64, end: Int64)]) -> [Data]? {
        let b = [UInt8](body)
        let n = b.count
        func lineEnd(from i: Int) -> Int? {
            var j = i
            while j + 1 < n {
                if b[j] == 13 && b[j + 1] == 10 { return j }
                j += 1
            }
            return nil
        }
        var parts: [(start: Int64, bytes: ArraySlice<UInt8>)] = []
        var i = 0
        while let e = lineEnd(from: i) {
            // Anything but a boundary line (the CRLF closing a part, a preamble) is skipped.
            guard e - i >= 2, b[i] == 45, b[i + 1] == 45 else { i = e + 2; continue }
            if e - i >= 4, b[e - 1] == 45, b[e - 2] == 45 { break }   // "--<boundary>--": the end
            var j = e + 2
            var from: Int64?, to: Int64?
            while true {
                guard let he = lineEnd(from: j) else { return nil }
                if he == j { j += 2; break }   // blank line: the part's bytes follow
                let header = String(bytes: b[j..<he], encoding: .isoLatin1)?.lowercased() ?? ""
                if header.hasPrefix("content-range:"), let r = header.range(of: "bytes ") {
                    let span = header[r.upperBound...].components(separatedBy: "/")[0]
                        .components(separatedBy: "-")
                    if span.count == 2 {
                        from = Int64(span[0].trimmingCharacters(in: .whitespaces))
                        to = Int64(span[1].trimmingCharacters(in: .whitespaces))
                    }
                }
                j = he + 2
            }
            guard let s = from, let t = to, t >= s, Int64(n - j) >= t - s + 1 else { return nil }
            let len = Int(t - s + 1)
            parts.append((s, b[j..<(j + len)]))
            i = j + len
        }
        var out: [Data] = []
        for r in ranges {
            guard let p = parts.first(where: { $0.start <= r.start && $0.start + Int64($0.bytes.count) > r.end })
            else { return nil }
            let from = p.bytes.startIndex + Int(r.start - p.start)
            out.append(Data(p.bytes[from..<(from + Int(r.end - r.start + 1))]))
        }
        return out
    }

    // Submit background work. highPriority runs on the dedicated serial highQueue (its own thread)
    // and CLOSES the feed turnstile for its duration so no new feed transfer competes for TLS.
    // Normal work passes the turnstile (blocks while a player request holds it), then waits for a
    // free slot and dispatches onto the concurrent queue, releasing the slot when it returns.
    private static func submit(highPriority: Bool = false, _ work: @escaping () -> Void) {
        if highPriority {
            highQueue.async {
                feedTurnstile.wait()        // close feed lane: no new transfers start
                work()
                feedTurnstile.signal()      // reopen feed lane
            }
            return
        }
        gateQueue.async {
            feedTurnstile.wait(); feedTurnstile.signal()  // pass only when the feed lane is open
            curlLimit.wait()
            curlQueue.async {
                work()
                curlLimit.signal()
            }
        }
    }

    // GET request. priority: true routes through the high-priority lane (preempts the
    // background feed), same as postJSON — used for user-initiated GETs like captions.
    //
    // Returns the fetcher as a cancellation handle. Calling cancel() on it before the work
    // closure reaches the front of the gate means NO socket is ever opened — which is the
    // point: scrolling a list away used to leave its thumbnail GETs queued ahead of the
    // thumbnails of the screen you just pushed, behind a 2-wide semaphore.
    @discardableResult
    static func fetchData(url: String, timeout: Int = 30, priority: Bool = false,
                          completion: @escaping (Data?) -> Void) -> CurlFetcher {
        let fetcher = CurlFetcher()
        retain(fetcher)
        submit(highPriority: priority) {
            // Cancelled while queued → skip the transfer entirely. submit() still signals
            // the slot after this closure returns, so the accounting stays balanced.
            if fetcher.isCancelled {
                AppQueue.main.async { release(fetcher) }
                return
            }
            let data = fetcher.syncFetchData(url: url, timeout: timeout)
            AppQueue.main.async {
                release(fetcher)
                if fetcher.isCancelled { return }
                completion(data)
            }
        }
        return fetcher
    }

    // MARK: - Cancellation

    // Guarded by the same objc_sync lock as `active` — cancel() is called from the main
    // thread while the flag is read on a curl worker thread.
    private var cancelled = false

    func cancel() {
        objc_sync_enter(CurlFetcher.self); cancelled = true; objc_sync_exit(CurlFetcher.self)
    }

    private var isCancelled: Bool {
        objc_sync_enter(CurlFetcher.self)
        let c = cancelled
        objc_sync_exit(CurlFetcher.self)
        return c
    }

    // POST JSON request with custom headers
    static func postJSON(url: String,
                         body: String,
                         headers: [String],
                         userAgent: String = "com.google.android.youtube/19.09.37 (Linux; U; Android 11) gzip",
                         timeout: Int = 30,
                         priority: Bool = false,
                         completion: @escaping (Data?) -> Void) {
        let fetcher = CurlFetcher()
        retain(fetcher)
        submit(highPriority: priority) {
            let data = fetcher.syncPostJSON(url: url, body: body, headers: headers,
                                            userAgent: userAgent, timeout: timeout)
            AppQueue.main.async { release(fetcher); completion(data) }
        }
    }

    // File download with progress, on downloadQueue. Returns the fetcher as a cancellation
    // handle: cancel() stops the transfer at its next progress tick (about once a second, but
    // none come during a DNS lookup), and the completion reports failure — even when the
    // transfer had already finished, so a cancelled download is never handed on as complete.
    @discardableResult
    static func downloadToFile(url: String,
                               outputPath: String,
                               progress: ((Float) -> Void)?,
                               completion: @escaping (Bool) -> Void) -> CurlFetcher {
        let fetcher = CurlFetcher()
        retain(fetcher)
        downloadQueue.async {
            // Not started while a priority request has the turnstile closed — the feed lane's
            // rule, so a download's handshake doesn't land on top of the player's.
            feedTurnstile.wait(); feedTurnstile.signal()
            let ok = !fetcher.isCancelled
                && fetcher.syncDownload(url: url, outputPath: outputPath, progress: progress)
            AppQueue.main.async { release(fetcher); completion(ok && !fetcher.isCancelled) }
        }
        return fetcher
    }

    // MARK: - Lifecycle

    private static func retain(_ f: CurlFetcher) {
        objc_sync_enter(CurlFetcher.self); active.append(f); objc_sync_exit(CurlFetcher.self)
    }
    private static func release(_ f: CurlFetcher) {
        objc_sync_enter(CurlFetcher.self); active.removeAll { $0 === f }; objc_sync_exit(CurlFetcher.self)
    }

    // MARK: - Sync implementations

    // syncFetchData and syncPostJSON hand a whole body to a parser, so they ask for gzip:
    // innertube JSON comes down 4-10x smaller, and the RSS and caption XML compress well too.
    // Not rangeFetch or StreamProxy, which check or forward exact byte counts, nor
    // syncDownload, whose media would not compress.
    private func syncFetchData(url: String, timeout: Int) -> Data? {
        _ = CurlFetcher.curlGlobalInit
        let h = curl_bridge_init(); defer { curl_bridge_cleanup(h) }
        let buf = NSMutableData()
        let ptr = Unmanaged.passUnretained(buf).toOpaque()
        url.withCString { curl_bridge_set_url(h, $0) }
        curl_bridge_set_ssl_noverify(h)
        curl_bridge_set_follow_redirects(h)
        curl_bridge_set_timeout(h, CLong(timeout))
        curl_bridge_set_accept_gzip(h)
        curl_bridge_set_write_fn(h, curlDataWriteCallback, ptr)
        guard curl_bridge_perform(h) == 0 else { return nil }
        guard curl_bridge_response_code(h) == 200 else { return nil }
        return buf as Data
    }

    private func syncPostJSON(url: String, body: String, headers: [String],
                              userAgent: String, timeout: Int) -> Data? {
        _ = CurlFetcher.curlGlobalInit
        let h = curl_bridge_init(); defer { curl_bridge_cleanup(h) }
        let buf = NSMutableData()
        let ptr = Unmanaged.passUnretained(buf).toOpaque()
        url.withCString { curl_bridge_set_url(h, $0) }
        curl_bridge_set_ssl_noverify(h)
        curl_bridge_set_follow_redirects(h)
        curl_bridge_set_timeout(h, CLong(timeout))
        curl_bridge_set_accept_gzip(h)
        curl_bridge_set_write_fn(h, curlDataWriteCallback, ptr)
        for header in headers {
            header.withCString { curl_bridge_add_header(h, $0) }
        }
        userAgent.withCString { curl_bridge_set_useragent(h, $0) }
        // Pass body as a C string with explicit length (avoids null-terminator issues)
        let bodyData = Array(body.utf8)
        bodyData.withUnsafeBytes { rawBuf in
            let cptr = rawBuf.baseAddress!.assumingMemoryBound(to: Int8.self)
            curl_bridge_set_post_body(h, cptr, CLong(bodyData.count))
        }
        let rc = curl_bridge_perform(h)
        let code = curl_bridge_response_code(h)
        guard rc == 0 else { return nil }
        guard code == 200 else { return nil }
        return buf as Data
    }

    private func syncDownload(url: String, outputPath: String, progress: ((Float) -> Void)?) -> Bool {
        _ = CurlFetcher.curlGlobalInit
        let h = curl_bridge_init(); defer { curl_bridge_cleanup(h) }
        FileManager.default.createFile(atPath: outputPath, contents: nil, attributes: nil)
        guard let fh = FileHandle(forWritingAtPath: outputPath) else { return false }
        let box = CurlDownloadBox(); box.fileHandle = fh; box.progressHandler = progress
        box.shouldAbort = { self.isCancelled }
        let boxPtr = Unmanaged.passUnretained(box).toOpaque()
        url.withCString { curl_bridge_set_url(h, $0) }
        curl_bridge_set_ssl_noverify(h)
        curl_bridge_set_follow_redirects(h)
        // No cap on the whole transfer: a long video on a slow link takes longer than any fixed
        // limit, and the old 600 s one killed such downloads and deleted the partial file. A
        // stall is still caught — under 1 KB/s for 30 s aborts.
        curl_bridge_set_low_speed(h, 1024, 30)
        curl_bridge_set_write_fn(h, curlFileWriteCallback, boxPtr)
        // Always installed, progress handler or not: it is also where cancel() lands.
        curl_bridge_set_progress_fn(h, curlProgressCallback, boxPtr)
        let rc = curl_bridge_perform(h)
        fh.closeFile()
        guard rc == 0 else { try? FileManager.default.removeItem(atPath: outputPath); return false }
        let code = curl_bridge_response_code(h)
        guard code == 200 || code == 206 else {
            try? FileManager.default.removeItem(atPath: outputPath); return false
        }
        return box.bytesReceived > 0
    }
}
