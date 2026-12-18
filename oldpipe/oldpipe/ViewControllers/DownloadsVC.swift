import UIKit

// MARK: - DownloadsVC
// Lists downloads, finished and not: one list, newest first, each row's status line saying where
// it stands ("Downloading 34%", "Queued • 2nd", "Paused • 40%", "Refused by YouTube", "720p •
// 48.2 MB"). Tap a row to open the video. An unfinished row has one button for what to do about
// it (Pause, Resume, Retry); a long press on any row opens its menu (also Download Next, Change
// Quality, Add to Queue, Save to Photos / as File, Delete). Swipe or Edit deletes. A Save to
// Photos or Save as File shows its progress in the row's status line.

class DownloadsVC: UIViewController, UITableViewDataSource, UITableViewDelegate, UIActionSheetDelegate {

    // The long-press menu's rows. Titles double as the actions: the handler switches on them.
    private enum MenuRow {
        static let pause = "Pause"
        static let resume = "Resume"
        static let retry = "Retry"
        static let next = "Download Next"
        static let quality = "Change Quality..."
        static let photos = "Save to Photos"
        static let file = "Save as File"
        static let delete = "Delete Download"
    }
    private var menuVideo: Video?   // the row the open menu is about

    private var videos: [Video] = []
    private var sizeText: [String: String] = [:]   // precomputed per CLAUDE.md (no per-cell file I/O)
    private var qualityText: [String: String] = [:]  // ditto — a UserDefaults scan per cell would be worse
    private var incomplete: Set<String> = []       // ids of partial (unfinished) downloads
    private var playedFrac: [String: CGFloat] = [:] // resume-position / duration, for the progress bar
    private var didSetupUI = false
    private var pollTimer: Timer?   // refreshes rows while a download is in flight
    private var shownState = RowState()   // what the rows were built from (see RowState)

    // What the rows depend on besides the moving percentages: which downloads are in flight
    // and whether each has anything on disk yet (an HLS one is only listed once its playlist is
    // written), and which listed videos are exporting. A download that finishes straight into
    // its Save to Photos changes both halves at once.
    private struct RowState: Equatable {
        var downloads: [String: Bool] = [:]   // in-flight id → has files on disk
        var exports: Set<String> = []
        var jobs: [String: String] = [:]      // queued / running / paused / failed, per id
    }

    private lazy var tableView: UITableView = {
        let tv = UITableView()
        tv.backgroundColor = UIColor(red: 0.07, green: 0.07, blue: 0.07, alpha: 1)
        tv.separatorColor = UIColor(white: 0.2, alpha: 1)
        tv.dataSource = self
        tv.delegate = self
        tv.contentInset = UIEdgeInsets(top: 0, left: 0, bottom: 60, right: 0)   // mini player bar
        tv.tableFooterView = UIView()   // no empty separator rows under a short or empty list
        return tv
    }()

    private lazy var emptyView = EmptyStateView(mark: .download, title: "No downloads yet",
                                                body: "Tap Download under any video to keep a copy you can watch offline.")

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Downloads"
        view.backgroundColor = UIColor(red: 0.07, green: 0.07, blue: 0.07, alpha: 1)
        navigationItem.rightBarButtonItem = editButtonItem
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !didSetupUI {
            didSetupUI = true
            setupUI()
        }
        reload()
        startPollTimer()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        pollTimer?.invalidate()
        pollTimer = nil
    }

    // Polls on .common, so it also fires while scrolling, to keep a running download's or Save
    // to Photos' % live (not while editing). The rows themselves only change with RowState —
    // a download starting, getting files, finishing; an export starting or ending — so that is
    // when it reloads. In between, only the running rows' status line is rewritten: a full
    // reload twice a second read every store and walked every bundle's segments to size it.
    private func startPollTimer() {
        pollTimer?.invalidate()
        let t = Timer(timeInterval: 0.5, target: DownloadsPollProxy { [weak self] in
            guard let self = self, !self.tableView.isEditing else { return }
            if self.currentRowState() != self.shownState {
                self.reload()
            } else {
                self.refreshRunningRows()
            }
        }, selector: #selector(DownloadsPollProxy.fire), userInfo: nil, repeats: true)
        RunLoop.main.add(t, forMode: .common)
        pollTimer = t
    }

    private func currentRowState() -> RowState {
        var s = RowState()
        for id in DownloadManager.downloadingIds() { s.downloads[id] = DownloadManager.fileExists(id) }
        for v in videos where PhotoExporter.shared.isBusy(v.id) || FileExporter.shared.isBusy(v.id) {
            s.exports.insert(v.id)
        }
        s.jobs = DownloadManager.jobStates()
        return s
    }

    // Rewrites, in place, the status line of the visible rows with a download or export running.
    private func refreshRunningRows() {
        for path in tableView.indexPathsForVisibleRows ?? [] where path.row < videos.count {
            let video = videos[path.row]
            guard DownloadManager.isDownloading(video.id) || PhotoExporter.shared.isBusy(video.id)
                    || FileExporter.shared.isBusy(video.id),
                  let cell = tableView.cellForRow(at: path) as? DownloadCell else { continue }
            applyStatus(to: cell, for: video)
            cell.setNeedsLayout()   // the stock cell sizes its labels to their text in layout
        }
    }

    private func setupUI() {
        let w = UIScreen.main.bounds.width
        let h = UIScreen.main.bounds.height
        let navH: CGFloat = 64
        tableView.frame = CGRect(x: 0, y: 0, width: w, height: h - navH)
        // iPad rotates natively; these masks reflow the layout in landscape. iPhone is
        // portrait-locked in the pbxproj so autoresizing never triggers there.
        tableView.autoresizingMask = iPadFlexWidthHeight
        view.addSubview(tableView)
        // A long press opens the row's menu (which also carries Add to Queue).
        HoldToQueue.attachMenu(to: tableView, in: self, onHold: { [weak self] ip in
            self?.showRowMenu(at: ip)
        })
        emptyView.frame = CGRect(x: 0, y: 0, width: w, height: tableView.bounds.height)
        tableView.addSubview(emptyView)
    }

    private func reload() {
        let snap = DownloadManager.snapshot()   // one read of each store for the whole list
        videos = snap.videos
        sizeText.removeAll()
        qualityText.removeAll()
        incomplete = snap.incomplete
        playedFrac.removeAll()
        // Sizes come from DownloadManager's cache. One it does not have yet (a download that
        // just finished, the first visit after an update) is measured off the main thread and
        // fills its row in when it arrives. A running download's row shows its percentage, not
        // a size, so it is not measured.
        var unsized: [String] = []
        for v in videos {
            if let b = DownloadManager.cachedSize(for: v.id) {
                sizeText[v.id] = DownloadManager.sizeText(bytes: b)
            } else if !DownloadManager.isDownloading(v.id) {
                unsized.append(v.id)
            }
            qualityText[v.id] = snap.quality[v.id] ?? ""
            if snap.watched.contains(v.id) {
                playedFrac[v.id] = 1   // fully played → full bar (resume position is cleared)
            } else {
                let dur = DownloadsVC.durationSeconds(v.durationText)
                if dur > 0 {
                    let f = CGFloat((snap.positions[v.id] ?? 0) / dur)
                    playedFrac[v.id] = max(0, min(1, f))
                }
            }
        }
        shownState = currentRowState()
        updateEmpty()
        tableView.reloadData()
        if !unsized.isEmpty {
            DownloadManager.measureSizes(unsized) { [weak self] sizes in self?.showSizes(sizes) }
        }
    }

    // Measured sizes, into the rows still listing those videos.
    private func showSizes(_ sizes: [String: Int64]) {
        var changed = Set<String>()
        for (id, b) in sizes where videos.contains(where: { $0.id == id }) {
            let text = DownloadManager.sizeText(bytes: b)
            if sizeText[id] != text { sizeText[id] = text; changed.insert(id) }
        }
        guard !changed.isEmpty else { return }
        for path in tableView.indexPathsForVisibleRows ?? [] where path.row < videos.count {
            let video = videos[path.row]
            guard changed.contains(video.id),
                  let cell = tableView.cellForRow(at: path) as? DownloadCell else { continue }
            applyStatus(to: cell, for: video)
            cell.setNeedsLayout()
        }
    }

    // The empty screen, and Edit only while there is something to delete.
    private func updateEmpty() {
        let empty = videos.isEmpty
        emptyView.isHidden = !empty
        if empty && isEditing { setEditing(false, animated: true) }
        editButtonItem.isEnabled = !empty
    }

    override func setEditing(_ editing: Bool, animated: Bool) {
        super.setEditing(editing, animated: animated)
        tableView.setEditing(editing, animated: animated)
        // The rows' Pause / Resume / Retry buttons step aside for the delete controls.
        for path in tableView.indexPathsForVisibleRows ?? [] where path.row < videos.count {
            if let cell = tableView.cellForRow(at: path) as? DownloadCell {
                applyStatus(to: cell, for: videos[path.row])
            }
        }
    }

    // MARK: - UITableViewDataSource

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return videos.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let id = "DownloadCell"
        let cell = (tableView.dequeueReusableCell(withIdentifier: id) as? DownloadCell)
            ?? DownloadCell(style: .subtitle, reuseIdentifier: id)
        let video = videos[indexPath.row]

        cell.backgroundColor = UIColor(red: 0.07, green: 0.07, blue: 0.07, alpha: 1)
        cell.textLabel?.backgroundColor = .clear
        cell.detailTextLabel?.backgroundColor = .clear
        cell.textLabel?.textColor = UIColor(white: 0.95, alpha: 1)
        cell.textLabel?.numberOfLines = 2
        cell.textLabel?.font = UIFont.systemFont(ofSize: 14)
        cell.detailTextLabel?.font = UIFont.systemFont(ofSize: 12)
        cell.detailTextLabel?.textColor = UIColor(white: 0.55, alpha: 1)

        cell.textLabel?.text = video.title
        if cell.actionButton.allTargets.isEmpty {
            cell.actionButton.addTarget(self, action: #selector(rowActionTapped(_:)), for: .touchUpInside)
        }
        applyStatus(to: cell, for: video)

        cell.imageView?.image = DownloadsVC.placeholder
        cell.imageView?.layer.cornerRadius = 4
        cell.imageView?.clipsToBounds = true
        // Rounded and clipped (the progress bar inside must not poke past the corners), so
        // rasterized, or the corners are rendered off-screen on every frame of a scroll.
        cell.imageView?.layer.shouldRasterize = true
        cell.imageView?.layer.rasterizationScale = UIScreen.main.scale
        cell.playedFraction = playedFrac[video.id] ?? 0
        AsyncImageView.cancel(cell.thumbTicket)
        cell.thumbTicket = AsyncImageView.loadCell(url: video.thumbnailURL) { [weak cell] img in
            guard let cell = cell else { return }
            cell.thumbTicket = nil
            cell.imageView?.image = img
            cell.setNeedsLayout()
        }

        let selView = UIView()
        selView.backgroundColor = UIColor(white: 0.15, alpha: 1)
        cell.selectedBackgroundView = selView
        return cell
    }

    // The channel (line 3) and the status (line 4, coloured) under the title. Also what the
    // poll rewrites on the rows still running.
    private func applyStatus(to cell: DownloadCell, for video: Video) {
        let isDownloading = DownloadManager.isDownloading(video.id)
        let isPartial = incomplete.contains(video.id)
        let isExporting = PhotoExporter.shared.isBusy(video.id) || FileExporter.shared.isBusy(video.id)
        // A Save as File's progress reads like a Save to Photos' ("File • Saving 34%").
        let exportText = PhotoExporter.shared.statusText(video.id)
            ?? FileExporter.shared.statusText(video.id).map { "File \u{2022} \($0)" }
        let sz = sizeText[video.id] ?? ""
        let status: String
        if let s = DownloadManager.statusText(for: video.id) {
            // A queued, running, paused or failed download: "Downloading 34%", "Queued • 2nd",
            // "Paused • 40%", "Refused by YouTube". No size: the line shares its width with the
            // row's button, and the reason is what matters until the download is done.
            status = s
        } else if isPartial {
            // A partial download with no job: one left from before the queue existed.
            status = "Incomplete"
        } else if let t = exportText {
            status = t   // "Saving 34%" while exporting, "Saved to Photos ✓" after
        } else {
            // "720p • 48.2 MB" — the quality an entry was saved at is otherwise invisible now
            // that a download is no longer always 360p.
            let q = qualityText[video.id] ?? ""
            status = [q, sz].filter { !$0.isEmpty }.joined(separator: " \u{2022} ")
        }
        if isDownloading || isPartial || isExporting {
            cell.statusLabel.textColor = UIColor(red: 0.95, green: 0.6, blue: 0.2, alpha: 1)  // amber
        } else if exportText != nil {
            cell.statusLabel.textColor = UIColor(red: 0.45, green: 0.8, blue: 0.45, alpha: 1)  // saved
        } else {
            cell.statusLabel.textColor = UIColor(white: 0.55, alpha: 1)
        }
        cell.detailTextLabel?.text = video.channelName
        cell.statusLabel.text = status
        cell.actionTitle = tableView.isEditing ? nil : actionTitle(for: video.id, partial: isPartial)
    }

    // The row button's title: what to do about the download as it stands. nil = finished.
    private func actionTitle(for videoId: String, partial: Bool) -> String? {
        switch DownloadManager.jobState(for: videoId) {
        case .running?, .queued?: return MenuRow.pause
        case .paused?:            return MenuRow.resume
        case .failed?:            return MenuRow.retry
        case nil:                 return partial ? MenuRow.retry : nil   // a partial from before the queue
        }
    }

    // MARK: - Row button and row menu

    @objc private func rowActionTapped(_ sender: UIButton) {
        let center = sender.convert(CGPoint(x: sender.bounds.midX, y: sender.bounds.midY), to: tableView)
        guard let ip = tableView.indexPathForRow(at: center), ip.row < videos.count,
              let title = sender.title(for: .normal) else { return }
        perform(title, on: videos[ip.row])
    }

    private func showRowMenu(at ip: IndexPath) {
        guard ip.row < videos.count else { return }
        let video = videos[ip.row]
        let id = video.id
        // Built a button at a time: the variadic init crashes on the 5.1.5 runtime.
        let sheet = UIActionSheet()
        sheet.delegate = self
        sheet.title = video.title
        switch DownloadManager.jobState(for: id) {
        case .running?:
            sheet.addButton(withTitle: MenuRow.pause)
        case .queued?:
            if !DownloadManager.isNextInLine(id) { sheet.addButton(withTitle: MenuRow.next) }
            sheet.addButton(withTitle: MenuRow.pause)
        case .paused?:
            sheet.addButton(withTitle: MenuRow.resume)
            sheet.addButton(withTitle: MenuRow.quality)
        case .failed?:
            sheet.addButton(withTitle: MenuRow.retry)
            sheet.addButton(withTitle: MenuRow.quality)
        case nil:
            if incomplete.contains(id) {
                sheet.addButton(withTitle: MenuRow.retry)
                sheet.addButton(withTitle: MenuRow.quality)
            } else {
                // Finished: what the video page's Downloaded button offers, minus a running one.
                if PhotoExporter.canExport(id) && !PhotoExporter.shared.isBusy(id) {
                    sheet.addButton(withTitle: MenuRow.photos)
                }
                if FileExporter.canExport(id) && !FileExporter.shared.isBusy(id) {
                    sheet.addButton(withTitle: MenuRow.file)
                }
            }
        }
        if let q = QueueMenu.rowTitle(for: video) { sheet.addButton(withTitle: q) }
        sheet.destructiveButtonIndex = sheet.addButton(withTitle: MenuRow.delete)
        sheet.cancelButtonIndex = sheet.addButton(withTitle: "Cancel")
        menuVideo = video
        AppMenu.show(sheet, from: self)
    }

    func actionSheet(_ actionSheet: UIActionSheet, clickedButtonAt buttonIndex: Int) {
        guard let video = menuVideo, buttonIndex != actionSheet.cancelButtonIndex,
              let title = actionSheet.buttonTitle(at: buttonIndex) else { menuVideo = nil; return }
        menuVideo = nil
        perform(title, on: video)
    }

    // One action, from the row button or the menu.
    private func perform(_ title: String, on video: Video) {
        let id = video.id
        switch title {
        case MenuRow.pause:
            DownloadManager.pause(id)
        case MenuRow.resume, MenuRow.retry:
            DownloadManager.resume(id)
        case MenuRow.next:
            DownloadManager.moveToNext(id)
        case MenuRow.quality:
            // The video page's Download picker: another quality replaces this download.
            navigationController?.openVideo(video, downloadPicker: true)
            return
        case MenuRow.photos, MenuRow.file:
            // Either may answer with an alert (no room, a quality Photos refuses), which has to
            // wait for the menu to finish closing — the video page waits the same 0.35 s.
            let t = Timer(timeInterval: 0.35, target: DownloadsPollProxy {
                if title == MenuRow.photos { PhotoExporter.shared.export(video) }
                else { FileExporter.shared.export(video) }
            }, selector: #selector(DownloadsPollProxy.fire), userInfo: nil, repeats: false)
            RunLoop.main.add(t, forMode: .common)
        case MenuRow.delete:
            if let row = videos.firstIndex(where: { $0.id == id }) {
                deleteRow(at: IndexPath(row: row, section: 0))
            }
            return
        case QueueMenu.addTitle, QueueMenu.removeTitle:
            QueueMenu.apply(title, to: video)
            return
        default:
            return
        }
        // A pause or resume changes the row's line and button now, not at the next poll tick.
        reload()
    }

    // Two title lines + channel + status come to ~69pt; 80 leaves ~5pt above and below.
    func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        return 80
    }

    // MARK: - Delete

    func tableView(_ tableView: UITableView, canEditRowAt indexPath: IndexPath) -> Bool {
        return true
    }

    func tableView(_ tableView: UITableView, commit editingStyle: UITableViewCell.EditingStyle, forRowAt indexPath: IndexPath) {
        guard editingStyle == .delete else { return }
        deleteRow(at: indexPath)
    }

    // Swipe, Edit and the row menu's Delete Download all end here. A running download is
    // stopped first (DownloadManager.remove).
    private func deleteRow(at indexPath: IndexPath) {
        guard indexPath.row < videos.count else { return }
        let video = videos[indexPath.row]
        DownloadManager.remove(video.id)
        videos.remove(at: indexPath.row)
        sizeText[video.id] = nil
        tableView.deleteRows(at: [indexPath], with: .automatic)
        shownState = currentRowState()   // or the next poll tick reloads for the removed job
        updateEmpty()
    }

    // MARK: - UITableViewDelegate

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        navigationController?.openVideo(videos[indexPath.row])
    }

    // MARK: - Helpers

    // Drawn once and shared by every row, not once per cellForRow.
    private static let placeholder: UIImage? = {
        let size = CGSize(width: 80, height: 45)
        UIGraphicsBeginImageContextWithOptions(size, false, UIScreen.main.scale)
        UIColor(red: 0.15, green: 0.15, blue: 0.15, alpha: 1).setFill()
        UIRectFill(CGRect(origin: .zero, size: size))
        let img = UIGraphicsGetImageFromCurrentImageContext()
        UIGraphicsEndImageContext()
        return img
    }()

    // Parse "8:00" / "1:02:03" → seconds. Returns 0 if unparseable.
    private static func durationSeconds(_ text: String) -> Double {
        let parts = text.split(separator: ":")
        guard !parts.isEmpty else { return 0 }
        var total = 0
        for p in parts { total = total * 60 + (Int(p) ?? 0) }
        return Double(total)
    }
}

// MARK: - DownloadCell
// Stock subtitle cell with a thin "watched progress" bar pinned to the bottom edge of the
// thumbnail (red fill over a dark track). Positioned in layoutSubviews from imageView.bounds
// so it tracks the thumb's frame after the async image loads.
//
// Four lines of text: the title (up to two), the channel, then the status on a line of its
// own — sharing one line, a long channel name cut "Downloading 34%" off the end. The stock
// layout still places the thumbnail and decides where the text starts; layoutText then
// stacks the lines, centred as a block, so a one-line title leaves no gap.

private class DownloadCell: UITableViewCell {

    var playedFraction: CGFloat = 0 { didSet { setNeedsLayout() } }

    // "720p • 48.2 MB", "Audio only • 12.3 MB", "Downloading 34%", "Saved to Photos ✓"…
    let statusLabel = UILabel()

    // The one thing to do about an unfinished download — Pause, Resume or Retry — at the row's
    // right edge, so it does not hide behind the long press. nil (a finished download, or the
    // table in Edit mode) = no button, and the text takes the whole width again.
    // A .custom button with a target, the iOS 6 rules: no tintColor, no tap recognizer.
    let actionButton = UIButton(type: .custom)
    var actionTitle: String? {
        didSet {
            guard actionTitle != oldValue else { return }
            actionButton.setTitle(actionTitle, for: .normal)
            actionButton.isHidden = actionTitle == nil
            setNeedsLayout()
        }
    }
    private static let actionSize = CGSize(width: 52, height: 28)
    private static let thumbMaxH: CGFloat = 72
    // Sizes the title. Not the title label itself: before iOS 7 a label measures as one line
    // unless it is word-wrapping with no line limit (iOS 5: truncating with 2 lines measured
    // one line, and so did word-wrapping with 2) — two-line titles came out cut to one. This
    // unlimited stand-in measures the real height, capped at two lines by the caller, and the
    // title keeps its "…". Main thread only.
    private static let titleMeasurer: UILabel = {
        let l = UILabel()
        l.numberOfLines = 0
        l.lineBreakMode = .byWordWrapping
        return l
    }()

    // This cell draws into the built-in UITableViewCell.imageView (not an AsyncImageView),
    // so it holds the request ticket itself and withdraws it on reuse — otherwise a fast
    // scroll leaves every passed-over thumbnail still queued on the curl gate.
    var thumbTicket: AsyncImageView.ImageRequestTicket?

    private let progressTrack = UIView()
    private let progressFill = UIView()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        progressTrack.backgroundColor = UIColor(white: 0, alpha: 0.5)
        progressTrack.isHidden = true
        progressFill.backgroundColor = UIColor(red: 0.98, green: 0.27, blue: 0.27, alpha: 1)
        progressTrack.addSubview(progressFill)
        imageView?.addSubview(progressTrack)
        statusLabel.backgroundColor = .clear   // white by default on iOS 6
        statusLabel.font = UIFont.systemFont(ofSize: 12)
        statusLabel.lineBreakMode = .byTruncatingTail
        contentView.addSubview(statusLabel)
        actionButton.titleLabel?.font = UIFont.boldSystemFont(ofSize: 12)
        actionButton.setTitleColor(.white, for: .normal)
        actionButton.setTitleColor(UIColor(white: 0.6, alpha: 1), for: .highlighted)
        actionButton.backgroundColor = UIColor(white: 0.24, alpha: 1)
        actionButton.layer.cornerRadius = 5   // no clipsToBounds: nothing inside overflows
        actionButton.isHidden = true
        contentView.addSubview(actionButton)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func prepareForReuse() {
        super.prepareForReuse()
        AsyncImageView.cancel(thumbTicket)
        thumbTicket = nil
    }

    deinit { AsyncImageView.cancel(thumbTicket) }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutText()
        guard let iv = imageView else { return }
        let b = iv.bounds
        guard playedFraction > 0.01, b.width > 0, b.height > 0 else {
            progressTrack.isHidden = true
            return
        }
        let barH: CGFloat = 3
        progressTrack.isHidden = false
        progressTrack.frame = CGRect(x: 0, y: b.height - barH, width: b.width, height: barH)
        progressFill.frame = CGRect(x: 0, y: 0, width: b.width * min(1, playedFraction), height: barH)
        iv.bringSubviewToFront(progressTrack)
    }

    // x comes from where the stock layout put the title (right of the thumbnail, with each
    // iOS version's own spacing); the width runs to the content view's edge, so the delete
    // button in Edit mode and the iPad's width are followed. An empty line takes no room.
    private func layoutText() {
        guard let title = textLabel, let channel = detailTextLabel,
              let titleFont = title.font, let channelFont = channel.font else { return }
        // The stock layout scales the thumbnail to the row's height, so the taller row would
        // widen it (128 -> 142pt on iOS 5) and take that width from the text. Held at the 72pt
        // tall it was before the fourth line, and the text moved left by what it gave back.
        var shift: CGFloat = 0
        if let iv = imageView, iv.frame.height > DownloadCell.thumbMaxH {
            let f = iv.frame
            let h = DownloadCell.thumbMaxH
            let tw = floor(f.width * h / f.height)
            iv.frame = CGRect(x: f.minX, y: floor((contentView.bounds.height - h) / 2), width: tw, height: h)
            shift = f.width - tw
        }
        let x = title.frame.minX - shift
        let right = contentView.bounds.width - 10
        let w = right - x
        guard w > 0 else { return }
        // The action button, when there is one, sits at the bottom right beside the channel and
        // status lines, which stop short of it; the title keeps the whole width. On a 320pt
        // iPhone a button down the full height left the text about 100pt, and "Refused by
        // YouTube" could not be read.
        let button = DownloadCell.actionSize
        // The button keeps 8pt from the edge rather than the text's 10, and 4pt from the text.
        let lowerW = actionButton.isHidden ? w : w + 2 - button.width - 4
        let m = DownloadCell.titleMeasurer
        m.font = titleFont
        m.text = title.text
        let fitted = m.sizeThatFits(CGSize(width: w, height: CGFloat.greatestFiniteMagnitude)).height
        let titleH = ceil(min(fitted, titleFont.lineHeight * 2))
        let channelH = (channel.text ?? "").isEmpty ? 0 : ceil(channelFont.lineHeight)
        let hasStatus = !(statusLabel.text ?? "").isEmpty
        let statusH = hasStatus ? ceil(statusLabel.font.lineHeight) : 0
        let gap: CGFloat = 2
        var y = floor((contentView.bounds.height - (titleH + gap + channelH + statusH)) / 2)
        title.frame = CGRect(x: x, y: y, width: w, height: titleH)
        y += titleH + gap
        let lowerTop = y
        channel.frame = CGRect(x: x, y: y, width: lowerW, height: channelH)
        y += channelH
        statusLabel.frame = CGRect(x: x, y: y, width: lowerW, height: statusH)
        statusLabel.isHidden = !hasStatus
        if !actionButton.isHidden {
            // Centred on the two lines it stands beside, kept inside the row.
            let mid = lowerTop + (channelH + statusH) / 2
            let by = min(max(floor(mid - button.height / 2), 4), contentView.bounds.height - button.height - 4)
            actionButton.frame = CGRect(x: right + 2 - button.width, y: by, width: button.width, height: button.height)
        }
    }
}

// MARK: - Timer helper (avoids retain cycles with the poll timer on iOS 6)

private class DownloadsPollProxy: NSObject {
    let block: () -> Void
    init(_ block: @escaping () -> Void) { self.block = block }
    @objc func fire() { block() }
}
