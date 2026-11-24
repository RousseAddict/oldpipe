import UIKit

class AsyncImageView: UIImageView {

    // MARK: - Memory cache
    private static let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        // The memory the cache used to settle at — 20 thumbnails decoded at 806 KB each — now
        // holds ~70 of them at 230 KB (see downscaleAndDecode). At 20, about three screens of
        // rows, a list scrolled back any further re-decoded them from disk.
        c.countLimit = 100
        c.totalCostLimit = 16 * 1024 * 1024  // 16 MB decoded bytes
        return c
    }()

    // MARK: - Disk cache
    private static let diskCacheDir: String = {
        let dirs = NSSearchPathForDirectoriesInDomains(.cachesDirectory, .userDomainMask, true)
        let base = dirs.first ?? NSTemporaryDirectory()
        let dir = (base as NSString).appendingPathComponent("com.oldpipe.images")
        try? FileManager.default.createDirectory(atPath: dir,
                                                  withIntermediateDirectories: true,
                                                  attributes: nil)
        return dir
    }()

    private static let nonAlphanumerics = CharacterSet.alphanumerics.inverted

    private static func diskPath(for url: String) -> String {
        let safe = url.components(separatedBy: nonAlphanumerics).joined(separator: "_")
        let key = safe.count > 120 ? String(safe.suffix(120)) : safe
        return (diskCacheDir as NSString).appendingPathComponent("\(key).jpg")
    }

    // The bytes downloaded for `url`, exactly as they arrived; nil when not on disk. Any thread:
    // the cache writes its files atomically, so a reader never sees half of one. FileExporter
    // uses it for an export's cover art when the network has nothing better.
    static func cachedData(for url: String) -> Data? {
        return try? Data(contentsOf: URL(fileURLWithPath: diskPath(for: url)))
    }

    // MARK: - Decode queue (serial — UIGraphicsBeginImageContextWithOptions unsafe concurrent on iOS 6)
    private static let decodeQueue = AppQueue(label: "com.oldpipe.imagedecode")

    // MARK: - In-flight registry
    // One pipeline per URL, shared by every view that asks for it (two cells showing the
    // same thumbnail cost one transfer, not two). When the last waiter cancels, the
    // underlying CurlFetcher is cancelled too — that is what stops an abandoned screen's
    // thumbnails from occupying the 2-wide curl gate ahead of the screen you just opened.
    //
    // Touched ONLY on the main thread (same invariant as DownloadManager.inFlight), so no
    // lock: every entry/exit below is either already on main or hops to main first.

    fileprivate final class ImageRequest {
        var token: CurlFetcher?
        var waiters: [Int: (UIImage) -> Void] = [:]
        var nextWaiterId = 0
        // Set on main when the last waiter withdraws, read on decodeQueue — the one field
        // here touched off main, hence the lock.
        private var _cancelled = false
        var cancelled: Bool {
            get { objc_sync_enter(self); defer { objc_sync_exit(self) }; return _cancelled }
            set { objc_sync_enter(self); _cancelled = newValue; objc_sync_exit(self) }
        }
    }

    // Opaque handle a caller keeps so it can withdraw its own waiter later. It names the
    // request it joined, not just the URL: a later request for the same URL numbers its
    // waiters from 0 again, so a ticket left over from a finished one (a failed load never
    // clears it) used to withdraw some other view's waiter.
    final class ImageRequestTicket {
        fileprivate let url: String
        fileprivate let waiterId: Int
        fileprivate weak var request: ImageRequest?
        fileprivate init(url: String, waiterId: Int, request: ImageRequest) {
            self.url = url; self.waiterId = waiterId; self.request = request
        }
    }

    private static var inflight: [String: ImageRequest] = [:]

    // MARK: - Instance state
    private var ticket: ImageRequestTicket?

    // MARK: - Load into self

    func load(url: String) {
        // Drop any previous request on THIS view first — cell reuse, or the mini bar
        // switching tracks, would otherwise leave the old transfer running.
        cancel()
        if let cached = AsyncImageView.cache.object(forKey: url as NSString) {
            image = cached; return
        }
        image = nil
        ticket = AsyncImageView.fetch(url: url) { [weak self] img in
            guard let self = self else { return }
            self.ticket = nil
            self.image = img
        }
    }

    func cancel() {
        AsyncImageView.cancel(ticket)
        ticket = nil
    }

    // Views that are simply thrown away (VideoPlayerVC rebuilds its related rows from
    // scratch on every relayout) never get a cancel() call. The registry only holds a
    // [weak self] closure, so it does not retain the view and this always fires.
    deinit { AsyncImageView.cancel(ticket) }

    // MARK: - Load for table/collection cell
    // For cells whose image view isn't an AsyncImageView (UITableViewCell.imageView).
    // Store the returned ticket on the cell and cancel it in prepareForReuse.

    @discardableResult
    static func loadCell(url: String, completion: @escaping (UIImage) -> Void) -> ImageRequestTicket? {
        if let cached = cache.object(forKey: url as NSString) { completion(cached); return nil }
        return fetch(url: url, completion: completion)
    }

    static func cancel(_ ticket: ImageRequestTicket?) {
        guard let t = ticket, let req = t.request, inflight[t.url] === req else { return }
        req.waiters.removeValue(forKey: t.waiterId)
        guard req.waiters.isEmpty else { return }   // another view still wants this image
        // Torn down on the next turn of the main queue, not now. A reloadData cancels every
        // visible row in prepareForReuse, and the same rows ask for the same URLs again moments
        // later in the same layout pass: tearing down at once threw away each request's place
        // in the 2-wide curl queue, so every progressive Home reload sent the thumbnails on
        // screen to the back of it again (and one already downloading was fetched twice).
        // Asked for again before this runs, the request has a waiter and simply carries on.
        AppQueue.main.async {
            guard req.waiters.isEmpty, inflight[t.url] === req else { return }
            req.cancelled = true
            req.token?.cancel()
            inflight.removeValue(forKey: t.url)
        }
    }

    // MARK: - Shared pipeline: disk → network → decode → cache

    private static func fetch(url: String, completion: @escaping (UIImage) -> Void) -> ImageRequestTicket? {
        // Join the pipeline already running for this URL.
        if let existing = inflight[url] {
            let id = existing.nextWaiterId
            existing.nextWaiterId += 1
            existing.waiters[id] = completion
            return ImageRequestTicket(url: url, waiterId: id, request: existing)
        }

        // Register BEFORE hopping to decodeQueue, otherwise two cells asking for the same
        // URL in the same run loop pass both miss and both open a socket.
        let req = ImageRequest()
        req.waiters[0] = completion
        req.nextWaiterId = 1
        inflight[url] = req

        let path = diskPath(for: url)
        decodeQueue.async {
            // Rows scrolled past in a fling queue their reads here faster than they run; one
            // whose view has since let go is skipped rather than read, decoded and cached ahead
            // of the rows now on screen. (Its entry left `inflight` when it was cancelled.)
            if req.cancelled { return }
            // A request for the same URL queued just ahead may already have decoded it.
            if let img = cache.object(forKey: url as NSString) {
                AppQueue.main.async { finish(req, url: url, image: img) }
                return
            }
            if let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
               let img = safeDecode(data) {
                markSeen(path)
                cache.setObject(img, forKey: url as NSString, cost: bitmapCost(img))
                AppQueue.main.async { finish(req, url: url, image: img) }
                return
            }
            AppQueue.main.async {
                // Cancelled while the disk read was queued → don't open a socket at all.
                guard inflight[url] === req else { return }
                req.token = CurlFetcher.fetchData(url: url, timeout: 15) { data in
                    guard let data = data else { finish(req, url: url, image: nil); return }
                    decodeQueue.async {
                        let img = safeDecode(data)
                        if let img = img {
                            try? data.write(to: URL(fileURLWithPath: path), options: .atomicWrite)
                            cache.setObject(img, forKey: url as NSString, cost: bitmapCost(img))
                        }
                        // Every exit path lands here, including a decode failure —
                        // otherwise the URL stays stuck in `inflight` forever and later
                        // requests for it join a pipeline that will never complete.
                        AppQueue.main.async { finish(req, url: url, image: img) }
                    }
                }
            }
        }
        return ImageRequestTicket(url: url, waiterId: 0, request: req)
    }

    // Identity check: cancel-then-re-request for the same URL puts a NEW ImageRequest in
    // the table. Only the current owner may clear the entry or it would strand the new
    // request's waiters.
    private static func finish(_ req: ImageRequest, url: String, image: UIImage?) {
        guard inflight[url] === req else { return }
        inflight.removeValue(forKey: url)
        guard let image = image else { return }
        for (_, waiter) in req.waiters { waiter(image) }
    }

    // MARK: - Decode helpers

    private static func safeDecode(_ data: Data) -> UIImage? {
        guard let raw = UIImage(data: data) else { return nil }
        guard raw.size.width > 0, raw.size.height > 0 else { return nil }
        return downscaleAndDecode(raw)
    }

    // Decoded at the source's own pixels, never more, with the long side capped at maxPx: 320
    // is the width of the mqdefault frame every list thumbnail is, so those decode 1:1 and only
    // larger sources, such as channel avatars, come out smaller. Drawn at scale 1 — the cap
    // used to be applied in points with the screen's scale, which turned a 320x180 thumbnail
    // into a 600x336 bitmap: 3.5x the memory for no detail the source didn't have.
    private static func downscaleAndDecode(_ image: UIImage, maxPx: CGFloat = 320) -> UIImage {
        let w = image.size.width * image.scale, h = image.size.height * image.scale
        let ratio: CGFloat = (w > maxPx || h > maxPx) ? min(maxPx / w, maxPx / h) : 1.0
        let target = CGSize(width: floor(w * ratio), height: floor(h * ratio))
        guard target.width > 0, target.height > 0 else { return image }
        UIGraphicsBeginImageContextWithOptions(target, false, 1)
        image.draw(in: CGRect(origin: .zero, size: target))
        let result = UIGraphicsGetImageFromCurrentImageContext() ?? image
        UIGraphicsEndImageContext()
        return result
    }

    private static func bitmapCost(_ image: UIImage) -> Int {
        Int(image.size.width * image.scale * image.size.height * image.scale) * 4
    }

    // MARK: - Disk cache upkeep
    //
    // The disk cache used to grow for as long as the app was installed: one file per thumbnail
    // or avatar ever shown, gone only with Settings → Reset Cache. Now a file not seen for 30
    // days is deleted, and if the folder is still over 50 MB the oldest go until it is under 40.
    //
    // "Seen" is the file's modification date. A file is written once, when it is downloaded,
    // so a read from disk moves the date forward — only once it is over a week old, so a
    // thumbnail shown every day costs one metadata write a week, not one per read.
    //
    // Plain stat / utimes / unlink, not FileManager: attributesOfItem builds and bridges a
    // dictionary per file, which over a few thousand files is seconds on a 4S.

    private static let maxAge = 30 * 86_400            // seconds unseen before a file goes
    private static let touchAge = 7 * 86_400           // how stale a date gets before a read renews it
    private static let sizeCap: Int64 = 50 * 1024 * 1024
    private static let sizeTarget: Int64 = 40 * 1024 * 1024
    private static let trimInterval: Double = 86_400   // a run at most once a day
    // Deletions per run. The first run after this shipped can find thousands of old files; a
    // capped run keeps each trip to the background short and the rest waits for the next one.
    private static let trimBatch = 1000
    private static let trimmedAtKey = "image_cache_trimmed_at"
    private static let trimQueue = AppQueue(label: "com.oldpipe.imagetrim")
    private static var trimRunning = false             // main thread only

    private struct CacheFile {
        let name: String
        let mtime: Int
        let size: Int64
    }

    // decodeQueue, on every disk hit: one stat, and a utimes at most once a week per file.
    private static func markSeen(_ path: String) {
        var st = stat()
        guard stat(path, &st) == 0 else { return }
        if Int(time(nil)) - Int(st.st_mtimespec.tv_sec) > touchAge {
            utimes(path, nil)
        }
    }

    // Every file in the cache with its date and size.
    private static func scanDiskCache() -> [CacheFile] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: diskCacheDir) else { return [] }
        var out: [CacheFile] = []
        out.reserveCapacity(names.count)
        var st = stat()
        for name in names {
            guard stat(diskCacheDir + "/" + name, &st) == 0 else { continue }
            out.append(CacheFile(name: name, mtime: Int(st.st_mtimespec.tv_sec), size: Int64(st.st_size)))
        }
        return out
    }

    // Total bytes of every thumbnail on disk, for Settings. Int64: Int is 32 bits on armv7 and
    // would trap past 2 GB.
    static func diskCacheSize() -> Int64 {
        return scanDiskCache().reduce(0) { $0 + $1.size }
    }

    // Applies the rule above. Returns false when it stopped before the end — the batch cap, or
    // iOS ending the background time — so the next run picks up the rest.
    private static func trimDiskCache(shouldStop: () -> Bool) -> Bool {
        let cutoff = Int(time(nil)) - maxAge
        var doomed: [String] = []
        var kept: [CacheFile] = []
        var total: Int64 = 0
        for f in scanDiskCache() {
            if f.mtime < cutoff { doomed.append(f.name) } else { kept.append(f); total += f.size }
        }
        if total > sizeCap {
            kept.sort { $0.mtime < $1.mtime }
            for f in kept {
                if total <= sizeTarget { break }
                doomed.append(f.name)
                total -= f.size
            }
        }
        for (i, name) in doomed.enumerated() {
            if i >= trimBatch || shouldStop() { return false }
            unlink(diskCacheDir + "/" + name)
        }
        return true
    }

    // Set from the expiration handler (main), read on trimQueue.
    private final class TrimRun {
        var task = UIBackgroundTaskIdentifier.invalid   // main thread only
        private var _stop = false
        var stop: Bool {
            get { objc_sync_enter(self); defer { objc_sync_exit(self) }; return _stop }
            set { objc_sync_enter(self); _stop = newValue; objc_sync_exit(self) }
        }
    }

    // From applicationDidEnterBackground, so it never competes with a launch or a scroll: at
    // most once a day, on its own queue, inside a background task so iOS lets it finish. A run
    // cut short leaves the day unmarked and the next trip to the background carries on.
    // Returns whether a run started (AppDelegate hangs the day's other upkeep on it).
    @discardableResult
    static func trimDiskCacheIfDue() -> Bool {
        guard !trimRunning else { return false }
        let now = Date().timeIntervalSince1970
        let last = UserDefaults.standard.double(forKey: trimmedAtKey)
        guard now - last >= trimInterval || now < last else { return false }   // now < last: clock moved back
        trimRunning = true
        let run = TrimRun()
        run.task = UIApplication.shared.beginBackgroundTask(expirationHandler: {
            run.stop = true
            endTrim(run)   // iOS kills an app whose task outlives its time
        })
        trimQueue.async {
            let finished = trimDiskCache(shouldStop: { run.stop })
            AppQueue.main.async {
                if finished { UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: trimmedAtKey) }
                trimRunning = false
                endTrim(run)
            }
        }
        return true
    }

    private static func endTrim(_ run: TrimRun) {
        guard run.task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(run.task)
        run.task = .invalid
    }

    // MARK: - Cache purge (Settings → Reset Cache)
    // Clears decoded images from memory and every cached thumbnail on disk.
    static func purgeCache() {
        cache.removeAllObjects()
        if let files = try? FileManager.default.contentsOfDirectory(atPath: diskCacheDir) {
            for f in files {
                try? FileManager.default.removeItem(atPath: (diskCacheDir as NSString).appendingPathComponent(f))
            }
        }
    }
}
