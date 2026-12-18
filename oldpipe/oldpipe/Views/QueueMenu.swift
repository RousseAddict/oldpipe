import UIKit

// MARK: - QueueMenu
// "Add to Queue": any video can be lined up behind the one playing, for this session only.
// Two ways in:
//   - a long press on a video row in any list (HoldToQueue below): Home, Search, a channel's
//     Videos and Shorts, History, a playlist, a YouTube playlist, and the video page's Related
//     rows — and in Downloads, as one row of that list's own menu (Pause, Retry, Delete...);
//   - the Queue row of the video page's Playlist menu, for a video opened just to look at.
// Both only while something plays (or is cast) and the video is not that one. A video
// already waiting offers "Remove from Queue" instead.
// The queue itself is VideoPlayer's ("Queued by hand"): this is only the way in.
final class QueueMenu: NSObject, UIActionSheetDelegate {

    static let addTitle = "Add to Queue"
    static let removeTitle = "Remove from Queue"

    // The menu's delegate. AppMenu holds a delegate weakly, so it has to outlive the menu.
    private static let shared = QueueMenu()
    private var pending: Video?
    private var onChange: (() -> Void)?

    // Opens the menu for `video` over `page`, if there is something playing for it to follow
    // and it is not that video. `onChange` runs once the queue changed (the video page redraws
    // its Up next row with it).
    static func offer(_ video: Video, from page: UIViewController, onChange: (() -> Void)? = nil) {
        guard let title = rowTitle(for: video) else { return }
        // Built a button at a time: the variadic init crashes on the 5.1.5 runtime.
        let sheet = UIActionSheet()
        sheet.delegate = shared
        sheet.title = video.title
        if title == removeTitle {
            sheet.destructiveButtonIndex = sheet.addButton(withTitle: removeTitle)
        } else {
            sheet.addButton(withTitle: addTitle)
        }
        sheet.cancelButtonIndex = sheet.addButton(withTitle: "Cancel")
        shared.pending = video
        shared.onChange = onChange
        AppMenu.show(sheet, from: page)
    }

    // The queue row a menu about `video` should carry: "Add to Queue", "Remove from Queue", or
    // nil while nothing plays or it is the video playing. For menus that hold other rows too
    // (the Downloads row menu), which then pass the picked title to apply().
    static func rowTitle(for video: Video) -> String? {
        let sp = VideoPlayer.shared
        guard let anchor = sp.queueAnchor, anchor.id != video.id else { return nil }
        return sp.isQueued(video.id) ? removeTitle : addTitle
    }

    static func apply(_ title: String, to video: Video) {
        if title == addTitle { add(video) } else if title == removeTitle { remove(video) }
    }

    func actionSheet(_ actionSheet: UIActionSheet, clickedButtonAt buttonIndex: Int) {
        guard let v = pending else { return }
        let changed = onChange
        pending = nil
        onChange = nil
        switch actionSheet.buttonTitle(at: buttonIndex) {
        case QueueMenu.addTitle:
            guard QueueMenu.add(v) else { return }
        case QueueMenu.removeTitle:
            QueueMenu.remove(v)
        default:
            return
        }
        changed?()
    }

    // Queue `video` and say so in the mini bar, which is up whenever something plays — the
    // list the video was picked from shows no change of its own. Also the Playlist menu's.
    @discardableResult
    static func add(_ video: Video) -> Bool {
        guard VideoPlayer.shared.enqueue(video) else { return false }
        let n = VideoPlayer.shared.queuedCount
        // Short: the bar's text column holds about 18 characters on a 320pt screen.
        MiniPlayerBar.note(n > 1 ? "\(n) videos in queue" : "Added to queue")
        return true
    }

    static func remove(_ video: Video) {
        VideoPlayer.shared.removeFromQueue(video.id)
        // What is left, rather than "Removed from queue", which the bar cuts short.
        let n = VideoPlayer.shared.queuedCount
        MiniPlayerBar.note(n == 0 ? "Queue is empty" : (n == 1 ? "1 video in queue" : "\(n) videos in queue"))
    }
}

// MARK: - HoldToQueue
// The long press that opens QueueMenu: one recognizer per list, not one per cell, finding the
// row under the finger; or one on a plain row view that stands for a single video. It is the
// recognizer's target, kept alive by the view it watches (a recognizer does not retain its
// target). A press only begins after half a second held still, so the row's own tap — a cell
// selection, or the Related row's button — is untouched; once it does begin, it cancels the
// touch, so lifting the finger does not open the video as well.
final class HoldToQueue: NSObject {

    private static var key = 0

    private weak var page: UIViewController?
    private weak var view: UIView?
    private let video: (IndexPath?) -> Video?
    private let onChange: (() -> Void)?
    // A list whose rows have a menu of their own (Downloads): the press opens that instead of
    // QueueMenu, and the menu carries the queue row itself (QueueMenu.rowTitle).
    private var onHold: ((IndexPath) -> Void)?

    private init(page: UIViewController, view: UIView, video: @escaping (IndexPath?) -> Video?,
                 onChange: (() -> Void)?) {
        self.page = page
        self.view = view
        self.video = video
        self.onChange = onChange
    }

    // A list: `video` names the video on a row, nil for a row that is not one. It is held for
    // as long as the list is, so it must not hold the page strongly.
    static func attach(to table: UITableView, in page: UIViewController,
                       video: @escaping (IndexPath) -> Video?) {
        install(HoldToQueue(page: page, view: table, video: { ip in ip.flatMap(video) }, onChange: nil),
                on: table)
    }

    // A list with its own row menu: the same press (and the iOS 5 build's hold/<n> hook), but
    // `onHold` gets the row. A name of its own, not an overload of attach: the other lists pass
    // their closure trailing, which could not tell the two apart. Same rule as above: it must not hold the page strongly.
    static func attachMenu(to table: UITableView, in page: UIViewController,
                           onHold: @escaping (IndexPath) -> Void) {
        let hold = HoldToQueue(page: page, view: table, video: { _ in nil }, onChange: nil)
        hold.onHold = onHold
        install(hold, on: table)
    }

    // A plain row view holding one video.
    static func attach(to row: UIView, in page: UIViewController, video v: Video,
                       onChange: (() -> Void)? = nil) {
        install(HoldToQueue(page: page, view: row, video: { _ in v }, onChange: onChange), on: row)
    }

    private static func install(_ hold: HoldToQueue, on view: UIView) {
        objc_setAssociatedObject(view, &HoldToQueue.key, hold, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        view.addGestureRecognizer(UILongPressGestureRecognizer(target: hold, action: #selector(HoldToQueue.held(_:))))
    }

    @objc private func held(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began, let v = view else { return }
        if let table = v as? UITableView {
            // Not while rows are being deleted or moved: the press belongs to the edit.
            guard !table.isEditing, let ip = table.indexPathForRow(at: g.location(in: table)) else { return }
            show(ip)
        } else {
            show(nil)
        }
    }

    private func show(_ ip: IndexPath?) {
        if let menu = onHold, let ip = ip {
            menu(ip)
            return
        }
        guard let page = page, let v = video(ip) else { return }
        QueueMenu.offer(v, from: page, onChange: onChange)
    }

    #if IOS5_TARGET
    // The iOS 5 build's oldpipe://hold/<n> hook (AppDelegate), since the emulator cannot hold a
    // finger down: what a long press on the top page's row <n> does — in its list, or among its
    // plain rows (the video page's Related) when it shows no list. Visible views only.
    static func hold(row n: Int, on page: UIViewController) {
        var queue: [UIView] = [page.view]
        var rows: [HoldToQueue] = []
        while !queue.isEmpty {
            let v = queue.removeFirst()
            if let h = objc_getAssociatedObject(v, &HoldToQueue.key) as? HoldToQueue {
                if let table = v as? UITableView {
                    if n >= 0, n < table.numberOfRows(inSection: 0) { h.show(IndexPath(row: n, section: 0)) }
                    return
                }
                rows.append(h)
            }
            queue.append(contentsOf: v.subviews.filter { !$0.isHidden })
        }
        rows.sort { ($0.view?.frame.minY ?? 0) < ($1.view?.frame.minY ?? 0) }
        if n >= 0, n < rows.count { rows[n].show(nil) }
    }
    #endif
}
