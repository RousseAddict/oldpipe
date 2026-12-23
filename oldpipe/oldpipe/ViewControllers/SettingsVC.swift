import UIKit

// MARK: - SettingsVC
// Settings is a short list of categories, each opening a page of its own:
//
//   Playback      Default Quality, Frame Rate, Double-Tap Seek
//   Captions      Caption Language, Caption Size
//   Home          Shorts on Home
//   Backup        Export, Import
//   Storage       cache size + Reset Cache, Reset All
//   Diagnostics   Debug Log, Player Stats, Crash Log, App Folder
//
// It used to be one form ~2000 pt tall (five or six screens on a 4S) that built the export
// JSON and scanned the thumbnail cache on every open, even to change a caption size. Now only
// Backup builds the JSON and only Storage scans the cache, so the list and the preference pages
// open at once. One class draws every page (`page` picks which), so the layout helpers, the
// choice menus and the alerts stay in one place.
//
// The list's rows show the value in force on the right, so the configuration reads without
// opening anything; it refreshes them on every appear, i.e. on the way back from a page.
// Every other page opens with a short intro saying what it is for.
//
// Export / import carry the user's config (subscriptions, playlists, groups) as plain JSON
// text. iOS 6 has no usable file-sharing / document infrastructure, so transport is the
// system pasteboard: Export builds a pretty-printed JSON blob into a read-only text
// view (+ Copy button); Import parses pasted JSON and MERGES it into existing data
// (subscriptions de-duplicated by channel id, playlists upserted by playlist id).
//
// Rows are built by addPreferenceRow / addSwitchRow / addHeader / addSubtitle, which each
// take `y` as inout or return it advanced — the form is laid out by manual running offset, so
// a row that forgets to advance silently stacks on top of the next one.

class SettingsVC: UIViewController, UIGestureRecognizerDelegate, UIAlertViewDelegate, UIActionSheetDelegate {

    enum Page: Int {
        case root, playback, captions, language, home, backup, storage, diagnostics

        var title: String {
            switch self {
            case .root: return "Settings"
            case .playback: return "Playback"
            case .captions: return "Captions"
            case .language: return "Language"
            case .home: return "Home"
            case .backup: return "Backup"
            case .storage: return "Storage"
            case .diagnostics: return "Diagnostics"
            }
        }

        // What the page is for, at its top. The list has none: its rows say what is inside.
        var intro: String? {
            switch self {
            case .root:
                return nil
            case .playback:
                return "How videos play: which version is picked when a video opens, and what a double tap on the video does."
            case .captions:
                return "How captions look, and when they turn on by themselves. The player's Captions menu can still change them for a single video."
            case .language:
                return "Search, channels and suggestions come in your language: titles where the creator translated them, view counts and dates always. Dubbed videos can play in it too."
            case .home:
                return "What the Home screen shows."
            case .backup:
                return "oldpipe has no account: your subscriptions, playlists and channel groups exist only on this device. Export them to keep a copy or to move them to another device."
            case .storage:
                return "Thumbnails and the Home feed are saved on the device so pages load faster. Clearing them is safe: they download again as you browse."
            case .diagnostics:
                return "Tools for reporting a problem. Nothing is sent anywhere: logs stay on the device until you copy one and share it yourself."
            }
        }
    }

    // The list, by group: each group is one rounded block of rows under a small grey label.
    private static let groups: [(label: String, pages: [Page])] = [
        ("WATCHING", [.playback, .captions, .language, .home]),
        ("YOUR DATA", [.backup, .storage]),
        ("ADVANCED", [.diagnostics])
    ]

    private let page: Page

    private var scrollView: UIScrollView!
    // Each of these exists on one page only, hence optional: a handler reached on another page
    // (or by the emulator's press hook) finds nil instead of trapping on an unset IUO.
    private var exportView: UITextView?
    private var importView: UITextView?
    private var statusLabel: UILabel?
    private var cacheSizeLabel: UILabel?
    private var debugCountLabel: UILabel?
    private var copyBtn: UIButton?
    private var resetCacheBtn: UIButton?
    private var exportJSON: String?   // nil until loadExportJSON has built it
    private var exportSpinner: UIActivityIndicatorView?
    private var qualityBtn: UIButton?
    private var fpsBtn: UIButton?
    private var captionLangBtn: UIButton?
    private var captionSizeBtn: UIButton?
    private var languageBtn: UIButton?
    private var seekStepBtn: UIButton?
    private var copyDebugBtn: UIButton?
    private var copyCrashBtn: UIButton?
    private var copyFolderBtn: UIButton?
    private var summaryLabels: [Page: UILabel] = [:]   // the list's grey values, by row
    private weak var pressedRow: UIButton?             // lit until we are back on the list
    private var didSetupUI = false

    private let bg = UIColor(red: 0.07, green: 0.07, blue: 0.07, alpha: 1)
    private let fieldBg = UIColor(white: 0.12, alpha: 1)
    private let rowBg = UIColor(white: 0.20, alpha: 1)        // = makeButton's grey
    private let rowPressed = UIColor(white: 0.28, alpha: 1)

    // The container id is different on every install, so the path is read at runtime — there is
    // nowhere it could be written down. Resolved once: it cannot change while the app runs.
    private static let documentsDir: String =
        NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true).first ?? ""

    // Just the container directory name — the only unguessable part of the path; everything
    // around it is fixed per OS version. Taking the parent of Documents gets it on both
    // layouts: /var/mobile/Applications/<id>/Documents on iOS 5-7, and
    // /var/mobile/Containers/Data/Application/<id>/Documents on iOS 8.
    private static let containerId: String =
        ((documentsDir as NSString).deletingLastPathComponent as NSString).lastPathComponent

    // The two slow bits of Settings — serializing every subscription/playlist to JSON (Backup)
    // and scanning the on-disk thumbnail cache to sum its size (Storage) — run here off the
    // main thread so the page shows a spinner / "Calculating" instead of freezing.
    private static let loadQueue = AppQueue(label: "com.oldpipe.settings.load")

    init(page: Page = .root) {
        self.page = page
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = page.title
        view.backgroundColor = bg
    }

    // Back on the list from a page: show what was changed there, and let go of the row that
    // opened it (it stays lit through the push, as in iOS's own Settings).
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        pressedRow?.backgroundColor = .clear
        pressedRow = nil
        for (p, label) in summaryLabels { label.text = summary(for: p) }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !didSetupUI else { return }
        didSetupUI = true
        setupUI()
        switch page {
        case .backup: loadExportJSON()
        case .storage: refreshCacheSize()
        default: break
        }
    }

    // Builds the export JSON on loadQueue and shows it the moment it is ready. It is every
    // subscription, playlist and group, which takes a few seconds on a 4S with a big library;
    // until then exportSpinner sits in the field, and Copy copies nothing.
    private func loadExportJSON() {
        SettingsVC.loadQueue.async { [weak self] in
            let json = self?.buildExportJSON() ?? "{}"
            AppQueue.main.async {
                guard let self = self else { return }
                self.exportJSON = json
                self.exportView?.text = json
                self.exportSpinner?.stopAnimating()
                self.exportSpinner?.removeFromSuperview()
                self.exportSpinner = nil
            }
        }
    }

    private func setupUI() {
        let w = UIScreen.main.bounds.width
        let h = UIScreen.main.bounds.height
        let navH: CGFloat = 64
        let pad: CGFloat = 16
        let contentW = w - pad * 2

        scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: w, height: h - navH))
        scrollView.backgroundColor = bg
        // iPad rotates natively; the flexible masks (here + on every child below, via the
        // layout helpers) stretch the form to the landscape width. iPhone is portrait-locked
        // in the pbxproj so autoresizing never triggers there.
        scrollView.autoresizingMask = iPadFlexWidthHeight
        view.addSubview(scrollView)

        var y: CGFloat = 16
        if let intro = page.intro {
            addIntro(intro, at: &y, width: contentW, pad: pad)
        }

        switch page {
        case .root:        buildList(at: &y, width: contentW, pad: pad)
        case .playback:    buildPlayback(at: &y, width: contentW, pad: pad)
        case .captions:    buildCaptions(at: &y, width: contentW, pad: pad)
        case .language:    buildLanguage(at: &y, screenWidth: w, width: contentW, pad: pad)
        case .home:        buildHome(at: &y, screenWidth: w, width: contentW, pad: pad)
        case .backup:      buildBackup(at: &y, width: contentW, pad: pad)
        case .storage:     buildStorage(at: &y, width: contentW, pad: pad)
        case .diagnostics: buildDiagnostics(at: &y, screenWidth: w, width: contentW, pad: pad)
        }

        scrollView.contentSize = CGSize(width: w, height: y + 80)   // +80 covers mini player bar
    }

    // MARK: - The list

    private func buildList(at y: inout CGFloat, width: CGFloat, pad: CGFloat) {
        for (i, group) in SettingsVC.groups.enumerated() {
            if i > 0 { y += 22 }
            addGroupLabel(group.label, at: &y, width: width, pad: pad)
            addRowGroup(group.pages, at: &y, width: width, pad: pad)
        }
    }

    // The grey value on a list row: what the page is set to, short enough to sit beside its
    // title on a 320 pt screen (the label truncates if a long language + size still overflow).
    private func summary(for p: Page) -> String {
        let dot = " \u{00B7} "
        switch p {
        case .root, .storage:
            return ""
        case .playback:
            let q = AppSettings.defaultQuality == "auto" ? "Auto" : AppSettings.defaultQualityLabel()
            return q + dot + AppSettings.defaultFpsLabel() + dot + "\(AppSettings.seekStep) s"
        case .captions:
            guard AppSettings.captionLanguage != "off" else { return "Off" }
            return AppSettings.captionLanguageLabel() + dot + AppSettings.captionSizeLabel()
        case .language:
            return AppSettings.languageLabel() + dot + (AppSettings.dubbedAudio ? "Dubbed" : "Original")
        case .home:
            return AppSettings.shortsOnHome ? "Shorts on" : "Shorts off"
        case .backup:
            return "Export, Import"
        case .diagnostics:
            return (AppSettings.debugLoggingEnabled ? "Logging on" : "Logging off")
                 + (AppSettings.playerStats ? dot + "Stats on" : "")
        }
    }

    // Opens the row's page. Once only: during the push the new page is already on top, so a
    // second tap on the list (or a double tap) lands here and goes nowhere.
    @objc private func pageRowTapped(_ row: UIButton) {
        guard navigationController?.topViewController === self,
              let p = Page(rawValue: row.tag) else { return }
        row.backgroundColor = rowPressed
        pressedRow = row
        navigationController?.pushViewController(SettingsVC(page: p), animated: true)
    }

    @objc private func rowDown(_ row: UIButton) {
        row.backgroundColor = rowPressed
    }

    // A touch that slid off or was cancelled. A completed tap keeps the row lit instead
    // (pageRowTapped), until the list reappears.
    @objc private func rowUp(_ row: UIButton) {
        row.backgroundColor = .clear
    }

    // MARK: - Pages

    private func buildPlayback(at y: inout CGFloat, width: CGFloat, pad: CGFloat) {
        qualityBtn = addPreferenceRow(
            subtitle: "Automatically use this quality for playback instead of picking each time (falls back to a lower tier if the exact quality isn't available for a video).",
            title: "Default Quality: \(AppSettings.defaultQualityLabel())",
            action: #selector(qualityTapped), at: &y, width: width, pad: pad)

        fpsBtn = addPreferenceRow(
            subtitle: "Which version to play when a video offers the same quality at both frame rates. Videos published only at 60 fps still play at 60 fps.",
            title: "Frame Rate: \(AppSettings.defaultFpsLabel())",
            action: #selector(fpsTapped), at: &y, width: width, pad: pad)

        // NOTE: there is deliberately NO download-quality row. The download modal lists every
        // option with its size and remembers what was picked last, so a stored preference here
        // would be a second, worse way to say the same thing.
        seekStepBtn = addPreferenceRow(
            subtitle: "How far a double tap on either side of the video skips. The cast remote uses it too.",
            title: "Double-Tap Seek: \(AppSettings.seekStepLabel())",
            action: #selector(seekStepTapped), at: &y, width: width, pad: pad)
    }

    private func buildCaptions(at y: inout CGFloat, width: CGFloat, pad: CGFloat) {
        captionLangBtn = addPreferenceRow(
            subtitle: "Turn captions on in this language when a video has them, auto-generated ones included.",
            title: "Caption Language: \(AppSettings.captionLanguageLabel())",
            action: #selector(captionLanguageTapped), at: &y, width: width, pad: pad)

        captionSizeBtn = addPreferenceRow(
            subtitle: "Size of the closed-caption text during playback. Auto scales it with the size of the video on screen.",
            title: "Caption Size: \(AppSettings.captionSizeLabel())",
            action: #selector(captionSizeTapped), at: &y, width: width, pad: pad)
    }

    private func buildLanguage(at y: inout CGFloat, screenWidth w: CGFloat, width: CGFloat, pad: CGFloat) {
        languageBtn = addPreferenceRow(
            subtitle: "Titles, view counts and dates in this language when YouTube has them. With Dubbed Audio on, a video dubbed into it plays in it.",
            title: "Language: \(AppSettings.languageLabel())",
            action: #selector(languageTapped), at: &y, width: width, pad: pad)

        addSwitchRow(subtitle: "Play a video in your language when it has a dubbed version, an automatic one if that is all there is. Otherwise it plays in its original language.",
                     label: "Dubbed Audio",
                     isOn: AppSettings.dubbedAudio,
                     action: #selector(dubbedAudioSwitchChanged(_:)),
                     at: &y, screenWidth: w, width: width, pad: pad)
    }

    private func buildHome(at y: inout CGFloat, screenWidth w: CGFloat, width: CGFloat, pad: CGFloat) {
        addSwitchRow(subtitle: "Show a Shorts tab on the Home screen with short videos from your subscribed channels.",
                     label: "Enable Shorts on Home Screen",
                     isOn: AppSettings.shortsOnHome,
                     action: #selector(shortsSwitchChanged(_:)),
                     at: &y, screenWidth: w, width: width, pad: pad)
    }

    private func buildBackup(at y: inout CGFloat, width: CGFloat, pad: CGFloat) {
        // Tap anywhere outside the import field to dismiss the keyboard. cancelsTouchesInView
        // = false so the tap still reaches the Copy/Paste/Import buttons (iOS 6 button-tap
        // conflict avoided); the delegate ignores taps that land inside importView itself.
        let tap = UITapGestureRecognizer(target: self, action: #selector(dismissKeyboard))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        scrollView.addGestureRecognizer(tap)

        // ── Export ───────────────────────────────────────────────────────────────
        y = addHeader("Export", at: y, width: width, pad: pad)
        y = addSubtitle("Copy this text somewhere safe (Notes, email). Downloads and watch history are not included.",
                        at: y, width: width, pad: pad)

        exportView = makeTextField(at: y, width: width, pad: pad, editable: false)

        // In the field until loadExportJSON fills it. Centring margins keep it in the middle
        // when the iPad form widens.
        let spin = UIActivityIndicatorView(style: .white)
        spin.center = CGPoint(x: pad + width / 2, y: y + 75)
        spin.autoresizingMask = [.flexibleLeftMargin, .flexibleRightMargin]
        spin.startAnimating()
        scrollView.addSubview(spin)
        exportSpinner = spin
        y += 150 + 10

        let copy = makeButton("Copy to Clipboard", at: y, width: width, pad: pad, accent: false)
        copy.addTarget(self, action: #selector(copyTapped), for: .touchUpInside)
        scrollView.addSubview(copy)
        copyBtn = copy
        y += 44 + 28

        // ── Import ───────────────────────────────────────────────────────────────
        y = addHeader("Import", at: y, width: width, pad: pad)
        y = addSubtitle("Paste exported text below, then tap Import. Your current data is kept; new items are merged in.",
                        at: y, width: width, pad: pad)

        importView = makeTextField(at: y, width: width, pad: pad, editable: true)
        y += 150 + 10

        let paste = makeButton("Paste from Clipboard", at: y, width: width, pad: pad, accent: false)
        paste.addTarget(self, action: #selector(pasteTapped), for: .touchUpInside)
        scrollView.addSubview(paste)
        y += 44 + 10

        let importBtn = makeButton("Import", at: y, width: width, pad: pad, accent: true)
        importBtn.addTarget(self, action: #selector(importTapped), for: .touchUpInside)
        scrollView.addSubview(importBtn)
        y += 44
    }

    private func buildStorage(at y: inout CGFloat, width: CGFloat, pad: CGFloat) {
        // ── Cache ──────────────────────────────────────────────────────────────────
        y = addHeader("Cache", at: y, width: width, pad: pad)
        y = addSubtitle("Thumbnails not seen for 30 days are removed automatically. Reset Cache clears them all now, with the saved Home feed.",
                        at: y, width: width, pad: pad)

        let size = UILabel(frame: CGRect(x: pad, y: y, width: width, height: 20))
        size.backgroundColor = .clear
        size.textColor = UIColor(white: 0.7, alpha: 1)
        size.font = UIFont.boldSystemFont(ofSize: 13)
        size.autoresizingMask = iPadFlexWidth
        size.text = "Calculating cache size\u{2026}"
        scrollView.addSubview(size)
        cacheSizeLabel = size
        y += 20 + 8

        let reset = makeButton("Reset Cache", at: y, width: width, pad: pad, accent: true)
        reset.addTarget(self, action: #selector(resetTapped), for: .touchUpInside)
        scrollView.addSubview(reset)
        resetCacheBtn = reset
        y += 44 + 36

        // ── Reset All ────────────────────────────────────────────────────────────────
        // Last on the page and set apart: the one action here that touches the user's data.
        y = addHeader("Reset All", at: y, width: width, pad: pad)
        y = addSubtitle("Erases everything: subscriptions, playlists, watch history, downloads and all caches. This cannot be undone.",
                        at: y, width: width, pad: pad)

        let resetAll = makeButton("Reset All", at: y, width: width, pad: pad, accent: true)
        resetAll.addTarget(self, action: #selector(resetAllTapped), for: .touchUpInside)
        scrollView.addSubview(resetAll)
        y += 44 + 12

        let status = UILabel(frame: CGRect(x: pad, y: y, width: width, height: 40))
        status.backgroundColor = .clear
        status.textColor = UIColor(white: 0.55, alpha: 1)
        status.font = UIFont.systemFont(ofSize: 13)
        status.numberOfLines = 2
        status.autoresizingMask = iPadFlexWidth
        scrollView.addSubview(status)
        statusLabel = status
        y += 40
    }

    private func buildDiagnostics(at y: inout CGFloat, screenWidth w: CGFloat, width: CGFloat, pad: CGFloat) {
        addSwitchRow(subtitle: "Records a breadcrumb trail through video playback to help diagnose \"video won't play\" reports. Off by default, no cost when disabled.",
                     label: "Enable Debug Logging",
                     isOn: AppSettings.debugLoggingEnabled,
                     action: #selector(debugSwitchChanged(_:)),
                     at: &y, screenWidth: w, width: width, pad: pad)

        let count = UILabel(frame: CGRect(x: pad, y: y, width: width, height: 20))
        count.backgroundColor = .clear
        count.textColor = UIColor(white: 0.7, alpha: 1)
        count.font = UIFont.boldSystemFont(ofSize: 13)
        count.autoresizingMask = iPadFlexWidth
        count.text = "\(DebugLog.count()) log entries"
        scrollView.addSubview(count)
        debugCountLabel = count
        y += 20 + 8

        let copyDebug = makeButton("Copy Debug Log", at: y, width: width, pad: pad, accent: false)
        copyDebug.addTarget(self, action: #selector(copyDebugTapped), for: .touchUpInside)
        scrollView.addSubview(copyDebug)
        copyDebugBtn = copyDebug
        y += 44 + 10

        let clearDebug = makeButton("Clear Debug Log", at: y, width: width, pad: pad, accent: false)
        clearDebug.addTarget(self, action: #selector(clearDebugTapped), for: .touchUpInside)
        scrollView.addSubview(clearDebug)
        y += 44 + 28

        addSwitchRow(subtitle: "Shows playback numbers over the video: format, dropped frames, buffer, network speed and memory. With Debug Logging on, each video also adds a one-line summary to the log.",
                     label: "Player Stats",
                     isOn: AppSettings.playerStats,
                     action: #selector(statsSwitchChanged(_:)),
                     at: &y, screenWidth: w, width: width, pad: pad)
        y += 16

        // The crash log is separate from the debug log above: always recorded, written straight
        // to disk, and it covers the launch path — so it is the one to ask a user for when the
        // app dies before it can show anything.
        let hasFolder = !SettingsVC.containerId.isEmpty
        y = addSubtitle("Crash log is always on. If the app won't start, copy the oldpipe-launch*.log file(s) from Documents in the "
                        + (hasFolder ? "app folder below." : "app's folder."),
                        at: y, width: width, pad: pad)

        let copyCrash = makeButton("Copy Crash Log", at: y, width: width, pad: pad, accent: false)
        copyCrash.addTarget(self, action: #selector(copyCrashTapped), for: .touchUpInside)
        scrollView.addSubview(copyCrash)
        copyCrashBtn = copyCrash
        y += 44

        // ── App folder ───────────────────────────────────────────────────────────────
        // The container id is unguessable and changes on every reinstall, yet it is what you
        // look for in Filza to reach the crash logs above and the files Save as File writes.
        // Same shape as the page's other blocks (help text, bold grey value line, grey button),
        // like the log count + Copy Debug Log. The id alone on its line, no "Folder:" prefix:
        // 36 Courier characters fill a 4S's width, and a prefix in another font would need
        // attributed text, which UILabel lacks before iOS 6.
        guard hasFolder else { return }
        y += 28
        y = addSubtitle("The name of oldpipe's folder on this device, to find crash logs and saved files in Filza. It changes with every reinstall.",
                        at: y, width: width, pad: pad)

        let folder = UILabel(frame: CGRect(x: pad, y: y, width: width, height: 20))
        folder.backgroundColor = .clear
        folder.textColor = UIColor(white: 0.7, alpha: 1)
        // Courier so the hex groups line up and 0/O are tellable apart.
        folder.font = UIFont(name: "Courier-Bold", size: 12) ?? UIFont.boldSystemFont(ofSize: 12)
        folder.lineBreakMode = .byTruncatingMiddle
        folder.autoresizingMask = iPadFlexWidth
        folder.text = SettingsVC.containerId
        scrollView.addSubview(folder)
        y += 20 + 8

        let copyFolder = makeButton("Copy App Folder", at: y, width: width, pad: pad, accent: false)
        copyFolder.addTarget(self, action: #selector(copyFolderTapped), for: .touchUpInside)
        scrollView.addSubview(copyFolder)
        copyFolderBtn = copyFolder
        y += 44
    }

    // MARK: - Preferences

    @objc private func shortsSwitchChanged(_ sender: UISwitch) {
        AppSettings.shortsOnHome = sender.isOn
    }

    @objc private func dubbedAudioSwitchChanged(_ sender: UISwitch) {
        AppSettings.dubbedAudio = sender.isOn
    }

    // Sheet tags are a space of their own here (VideoPlayerVC uses 1-7 for its own sheets):
    // 10 = playback quality, 11 = caption size, 12 = frame rate, 13 = caption language (13 was
    // the download quality sheet before that setting was removed), 14 = double-tap seek,
    // 15 = language.
    //
    // What each choice menu offers: the values stored, the rows that name them (index-aligned),
    // and the value in force, which gets the tick. The menu and its answer both read this, so
    // the two lists can't drift apart.
    private func choices(for tag: Int) -> (values: [String], rows: [String], current: String)? {
        switch tag {
        case 10:
            return (["auto", "480", "720", "1080"], ["Auto (360p)", "480p", "720p", "1080p"],
                    AppSettings.defaultQuality)
        case 11:
            return (["auto", "small", "medium", "large", "xlarge"],
                    ["Auto", "Small", "Medium", "Large", "Extra Large"], AppSettings.captionSize)
        case 12:
            return (["30", "60"], ["30 fps", "60 fps"], AppSettings.defaultFps)
        case 13:
            let codes = AppSettings.captionLanguageChoices()
            return (codes, codes.map { AppSettings.captionLanguageName($0) }, AppSettings.captionLanguage)
        case 14:
            return (AppSettings.seekStepChoices, AppSettings.seekStepChoices.map { "\($0) seconds" },
                    AppSettings.seekStep)
        case 15:
            let codes = AppSettings.languageChoices
            return (codes, codes.map { AppSettings.captionLanguageName($0) }, AppSettings.language)
        default:
            return nil
        }
    }

    // Empty init + addButton, NOT the variadic otherButtonTitles: convenience init, which
    // crashes on the 5.1.5 runtime. The sheet only describes the menu: AppMenu draws it, with
    // the "✓ " row in red and scrolled into view, as the player's Speed and Captions menus are.
    private func showChoiceSheet(tag: Int, title: String) {
        guard let c = choices(for: tag) else { return }
        let sheet = UIActionSheet()
        sheet.delegate = self
        sheet.tag = tag
        sheet.title = title
        for (i, row) in c.rows.enumerated() {
            sheet.addButton(withTitle: (c.values[i] == c.current ? "\u{2713} " : "") + row)
        }
        sheet.addButton(withTitle: "Cancel")
        sheet.cancelButtonIndex = c.rows.count
        AppMenu.show(sheet, from: self)
    }

    @objc private func qualityTapped() {
        showChoiceSheet(tag: 10, title: "Default Video Quality")
    }

    @objc private func fpsTapped() {
        showChoiceSheet(tag: 12, title: "Frame Rate")
    }

    @objc private func captionSizeTapped() {
        showChoiceSheet(tag: 11, title: "Caption Size")
    }

    @objc private func captionLanguageTapped() {
        showChoiceSheet(tag: 13, title: "Caption Language")
    }

    @objc private func seekStepTapped() {
        showChoiceSheet(tag: 14, title: "Double-Tap Seek")
    }

    @objc private func languageTapped() {
        showChoiceSheet(tag: 15, title: "Language")
    }

    // Every menu has the same shape: store the picked value, then retitle its button. Cancel
    // sits one past the end of the values, so its index, like any out-of-range one, changes
    // nothing.
    func actionSheet(_ actionSheet: UIActionSheet, clickedButtonAt buttonIndex: Int) {
        guard let c = choices(for: actionSheet.tag), buttonIndex >= 0, buttonIndex < c.values.count else { return }
        let value = c.values[buttonIndex]
        switch actionSheet.tag {
        case 10:
            AppSettings.defaultQuality = value
            qualityBtn?.setTitle("Default Quality: \(AppSettings.defaultQualityLabel())", for: .normal)
        case 11:
            AppSettings.captionSize = value
            captionSizeBtn?.setTitle("Caption Size: \(AppSettings.captionSizeLabel())", for: .normal)
        case 12:
            AppSettings.defaultFps = value
            fpsBtn?.setTitle("Frame Rate: \(AppSettings.defaultFpsLabel())", for: .normal)
        case 13:
            AppSettings.captionLanguage = value
            captionLangBtn?.setTitle("Caption Language: \(AppSettings.captionLanguageLabel())", for: .normal)
        case 14:
            AppSettings.seekStep = value
            seekStepBtn?.setTitle("Double-Tap Seek: \(AppSettings.seekStepLabel())", for: .normal)
        case 15:
            let changed = value != AppSettings.language
            AppSettings.language = value
            languageBtn?.setTitle("Language: \(AppSettings.languageLabel())", for: .normal)
            if changed { HomeVC.languageChanged() }
        default:
            break
        }
    }

    // MARK: - Diagnostics

    @objc private func debugSwitchChanged(_ sender: UISwitch) {
        AppSettings.debugLoggingEnabled = sender.isOn
    }

    @objc private func statsSwitchChanged(_ sender: UISwitch) {
        AppSettings.playerStats = sender.isOn
        VideoPlayer.shared.statsSettingChanged()
    }

    @objc private func copyDebugTapped() {
        UIPasteboard.general.string = DebugLog.exportText()
        flash(copyDebugBtn, "Copied \u{2713}", revertTo: "Copy Debug Log")
    }

    @objc private func copyCrashTapped() {
        UIPasteboard.general.string = CrashLog.exportText()
        flash(copyCrashBtn, "Copied \u{2713}", revertTo: "Copy Crash Log")
    }

    // Copies exactly what is on screen — the id, not the whole path. Tapping something that
    // shows an id and silently getting a path instead is the kind of mismatch that wastes a
    // paste.
    @objc private func copyFolderTapped() {
        UIPasteboard.general.string = SettingsVC.containerId
        flash(copyFolderBtn, "Copied \u{2713}", revertTo: "Copy App Folder")
    }

    @objc private func clearDebugTapped() {
        DebugLog.clear()
        debugCountLabel?.text = "0 log entries"
    }

    // MARK: - Cache size

    private func refreshCacheSize() {
        cacheSizeLabel?.text = "Calculating cache size\u{2026}"
        SettingsVC.loadQueue.async { [weak self] in
            let bytes = AsyncImageView.diskCacheSize()
            AppQueue.main.async {
                guard let self = self else { return }
                self.cacheSizeLabel?.text = "Current cache size: \(self.formatBytes(bytes))"
            }
        }
    }

    private func formatBytes(_ bytes: Int64) -> String {
        if bytes <= 0 { return "0 KB" }
        let mb = Double(bytes) / (1024.0 * 1024.0)
        if mb >= 1.0 { return String(format: "%.1f MB", mb) }
        return String(format: "%.0f KB", Double(bytes) / 1024.0)
    }

    // MARK: - Layout helpers

    // The page's opening line: what it is for. A shade lighter than the help text under each
    // setting and set off from it by a hairline, so it reads as the page's own introduction
    // rather than the first setting's help.
    private func addIntro(_ text: String, at y: inout CGFloat, width: CGFloat, pad: CGFloat) {
        y = addSubtitle(text, at: y, width: width, pad: pad, color: UIColor(white: 0.75, alpha: 1))
        let line = UIView(frame: CGRect(x: pad, y: y + 4, width: width, height: 1))
        line.backgroundColor = UIColor(white: 0.2, alpha: 1)
        line.autoresizingMask = iPadFlexWidth
        scrollView.addSubview(line)
        y += 4 + 1 + 18
    }

    // A group's small grey label on the list, above its block of rows.
    private func addGroupLabel(_ text: String, at y: inout CGFloat, width: CGFloat, pad: CGFloat) {
        let l = UILabel(frame: CGRect(x: pad + 2, y: y, width: width - 2, height: 18))
        l.backgroundColor = .clear
        l.textColor = UIColor(white: 0.55, alpha: 1)
        l.font = UIFont.boldSystemFont(ofSize: 13)
        l.text = text
        l.autoresizingMask = iPadFlexWidth
        scrollView.addSubview(l)
        y += 18 + 6
    }

    // One rounded block of list rows: title, grey value, chevron (Theme.chevron, as Playlists
    // and Channel draw it). The rows are clear buttons on the block's grey with hairlines
    // between them, so the block's corners stay round without clipsToBounds (which would cost
    // an off-screen render every frame). A pressed row lightens; the first and last are rounded
    // too so the lighter grey keeps the block's corners. Labels and chevron don't take touches,
    // so the whole row is the button.
    private func addRowGroup(_ pages: [Page], at y: inout CGFloat, width: CGFloat, pad: CGFloat) {
        let rowH: CGFloat = 44
        let block = UIView(frame: CGRect(x: pad, y: y, width: width, height: rowH * CGFloat(pages.count)))
        block.backgroundColor = rowBg
        block.layer.cornerRadius = 8
        block.autoresizingMask = iPadFlexWidth
        scrollView.addSubview(block)

        for (i, p) in pages.enumerated() {
            let top = rowH * CGFloat(i)
            if i > 0 {
                let line = UIView(frame: CGRect(x: 14, y: top, width: width - 14, height: 1 / UIScreen.main.scale))
                line.backgroundColor = UIColor(white: 0.12, alpha: 1)
                line.autoresizingMask = iPadFlexWidth
                block.addSubview(line)
            }

            let row = UIButton(type: .custom)
            row.frame = CGRect(x: 0, y: top, width: width, height: rowH)
            row.backgroundColor = .clear
            row.tag = p.rawValue
            if i == 0 || i == pages.count - 1 { row.layer.cornerRadius = 8 }
            row.autoresizingMask = iPadFlexWidth
            row.addTarget(self, action: #selector(rowDown(_:)), for: [.touchDown, .touchDragEnter])
            row.addTarget(self, action: #selector(rowUp(_:)), for: [.touchUpOutside, .touchCancel, .touchDragExit])
            row.addTarget(self, action: #selector(pageRowTapped(_:)), for: .touchUpInside)
            block.addSubview(row)

            let chevron = Theme.chevron()
            chevron.frame.origin = CGPoint(x: width - 12 - chevron.frame.width,
                                           y: (rowH - chevron.frame.height) / 2)
            chevron.autoresizingMask = iPadFlexLeft
            row.addSubview(chevron)

            let title = UILabel()
            title.backgroundColor = .clear
            title.textColor = .white
            title.font = UIFont.systemFont(ofSize: 16)
            title.text = p.title
            let titleW = ceil(title.sizeThatFits(CGSize(width: width, height: rowH)).width)
            title.frame = CGRect(x: 14, y: 0, width: titleW, height: rowH)
            row.addSubview(title)

            let detailX = 14 + titleW + 12
            let detail = UILabel(frame: CGRect(x: detailX, y: 0,
                                               width: chevron.frame.minX - 8 - detailX, height: rowH))
            detail.backgroundColor = .clear
            detail.textColor = UIColor(white: 0.55, alpha: 1)
            detail.font = UIFont.systemFont(ofSize: 14)
            detail.textAlignment = .right
            detail.lineBreakMode = .byTruncatingTail
            detail.text = summary(for: p)
            detail.autoresizingMask = iPadFlexWidth   // right edge follows the chevron on iPad
            row.addSubview(detail)
            summaryLabels[p] = detail
        }
        y += block.frame.height
    }

    // One preference row: explanatory subtitle + a button that opens its choice sheet. Returns
    // the button so the caller can keep it and retitle it after a pick.
    @discardableResult
    private func addPreferenceRow(subtitle: String, title: String, action: Selector,
                                  at y: inout CGFloat, width: CGFloat, pad: CGFloat) -> UIButton {
        y = addSubtitle(subtitle, at: y, width: width, pad: pad)
        let b = makeButton(title, at: y, width: width, pad: pad, accent: false)
        b.addTarget(self, action: action, for: .touchUpInside)
        scrollView.addSubview(b)
        y += 44 + 12
        return b
    }

    // One switch row: subtitle, then a right-anchored UISwitch with its label filling the space
    // to the left. The switch is built FIRST on purpose — on iOS 6 a UISwitch is ~79pt wide
    // (vs ~51pt on later OSes), so sizing the label against a fixed gutter let long text run
    // underneath it. Right-anchored so it stays pinned when the iPad form widens.
    private func addSwitchRow(subtitle: String, label text: String, isOn: Bool, action: Selector,
                              at y: inout CGFloat, screenWidth w: CGFloat,
                              width: CGFloat, pad: CGFloat) {
        y = addSubtitle(subtitle, at: y, width: width, pad: pad)
        let rowH: CGFloat = 44

        let sw = UISwitch()
        let swW = max(sw.bounds.width, 51)
        sw.frame = CGRect(x: w - pad - swW, y: y + (rowH - sw.bounds.height) / 2,
                          width: swW, height: sw.bounds.height)
        sw.onTintColor = Theme.accent
        sw.isOn = isOn
        sw.autoresizingMask = iPadFlexLeft
        sw.addTarget(self, action: action, for: .valueChanged)
        scrollView.addSubview(sw)

        let l = UILabel(frame: CGRect(x: pad, y: y, width: sw.frame.origin.x - pad - 10, height: rowH))
        l.backgroundColor = .clear
        l.textColor = .white
        l.font = UIFont.systemFont(ofSize: 16)
        l.adjustsFontSizeToFitWidth = true
        #if IOS5_TARGET
        // minimumScaleFactor is iOS 6; its iOS 2 predecessor is an absolute size.
        // Swift hides minimumFontSize outright (pre-iOS-7 deprecations are marked
        // unavailable), so it has to be reached through KVC.
        l.setValue(12.8, forKey: "minimumFontSize")   // 16pt * 0.8
        #else
        l.minimumScaleFactor = 0.8
        #endif
        l.text = text
        l.autoresizingMask = iPadFlexWidth
        scrollView.addSubview(l)
        y += rowH + 12
    }

    private func addHeader(_ text: String, at y: CGFloat, width: CGFloat, pad: CGFloat) -> CGFloat {
        let l = UILabel(frame: CGRect(x: pad, y: y, width: width, height: 26))
        l.backgroundColor = .clear
        l.textColor = .white
        l.font = UIFont.boldSystemFont(ofSize: 20)
        l.text = text
        l.autoresizingMask = iPadFlexWidth
        scrollView.addSubview(l)
        return y + 26 + 4
    }

    // As tall as its text. A fixed two-line box cut the longer ones off with "..." on an
    // iPhone. Before iOS 7, sizeThatFits measures one line unless BOTH numberOfLines 0 and
    // word wrapping are set.
    private func addSubtitle(_ text: String, at y: CGFloat, width: CGFloat, pad: CGFloat,
                             fontSize: CGFloat = 13,
                             color: UIColor = UIColor(white: 0.55, alpha: 1)) -> CGFloat {
        let l = UILabel()
        l.backgroundColor = .clear
        l.textColor = color
        l.font = UIFont.systemFont(ofSize: fontSize)
        l.numberOfLines = 0
        l.lineBreakMode = .byWordWrapping
        l.text = text
        let h = ceil(l.sizeThatFits(CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)).height)
        l.frame = CGRect(x: pad, y: y, width: width, height: h)
        l.autoresizingMask = iPadFlexWidth
        scrollView.addSubview(l)
        return y + h + 8
    }

    // The Backup page's two JSON fields. NOTE: do NOT set isSelectable on the read-only one —
    // it's iOS 7+ and crashes on iOS 6; copying goes through the Copy button instead.
    private func makeTextField(at y: CGFloat, width: CGFloat, pad: CGFloat, editable: Bool) -> UITextView {
        let t = UITextView(frame: CGRect(x: pad, y: y, width: width, height: 150))
        t.backgroundColor = fieldBg
        t.textColor = UIColor(white: 0.9, alpha: 1)
        t.font = UIFont(name: "Courier", size: 12) ?? UIFont.systemFont(ofSize: 12)
        t.isEditable = editable
        t.layer.cornerRadius = 6
        t.autoresizingMask = iPadFlexWidth
        scrollView.addSubview(t)
        return t
    }

    private func makeButton(_ title: String, at y: CGFloat, width: CGFloat, pad: CGFloat, accent isAccent: Bool) -> UIButton {
        let b = UIButton(type: .custom)
        b.frame = CGRect(x: pad, y: y, width: width, height: 44)
        b.setTitle(title, for: .normal)
        b.setTitleColor(.white, for: .normal)
        b.titleLabel?.font = UIFont.boldSystemFont(ofSize: 16)
        b.backgroundColor = isAccent ? Theme.accent : rowBg
        b.layer.cornerRadius = 8
        b.autoresizingMask = iPadFlexWidth
        return b
    }

    // MARK: - Export

    private func buildExportJSON() -> String {
        let payload: [String: Any] = [
            "version": 1,
            "subscriptions": SubscriptionManager.all().map { $0.toDict() },
            "playlists": PlaylistManager.all().map { $0.toDict() },
            "groups": ChannelGroupManager.all().map { $0.toDict() }
        ]
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload, options: .prettyPrinted),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    // Copies the JSON itself, so a tap while the spinner is still up copies nothing rather
    // than an empty field.
    @objc private func copyTapped() {
        guard let json = exportJSON else { return }
        UIPasteboard.general.string = json
        flash(copyBtn, "Copied \u{2713}", revertTo: "Copy to Clipboard")
    }

    private func flash(_ btn: UIButton?, _ text: String, revertTo: String) {
        btn?.setTitle(text, for: .normal)
        let t = Timer(timeInterval: 1.5, target: SettingsBlockTarget { [weak btn] in
            btn?.setTitle(revertTo, for: .normal)
        }, selector: #selector(SettingsBlockTarget.fire), userInfo: nil, repeats: false)
        RunLoop.main.add(t, forMode: .common)
    }

    // MARK: - Import

    @objc private func dismissKeyboard() {
        view.endEditing(true)
    }

    // Don't let the dismiss-tap fire when the user is tapping into the import field.
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if let field = importView, let v = touch.view, v.isDescendant(of: field) { return false }
        return true
    }

    @objc private func pasteTapped() {
        importView?.text = UIPasteboard.general.string ?? ""
    }

    @objc private func importTapped() {
        importView?.resignFirstResponder()
        let raw = (importView?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data, options: []),
              let dict = obj as? [String: Any] else {
            showImportResult("Import Failed", "Could not read the pasted text. Make sure it's the full exported JSON.")
            return
        }

        var subCount = 0
        if let subs = dict["subscriptions"] as? [[String: Any]] {
            let channels = subs.compactMap { Channel.from(dict: $0) }
            SubscriptionManager.subscribe(channels)   // one write for the whole list
            subCount = channels.count
        }

        var plCount = 0
        if let pls = dict["playlists"] as? [[String: Any]] {
            let parsed = pls.compactMap { Playlist.from(dict: $0) }
            PlaylistManager.merge(parsed)
            plCount = parsed.count
        }

        var grCount = 0
        if let grs = dict["groups"] as? [[String: Any]] {
            let parsed = grs.compactMap { ChannelGroup.from(dict: $0) }
            ChannelGroupManager.merge(parsed)
            grCount = parsed.count
        }

        if subCount == 0 && plCount == 0 && grCount == 0 {
            showImportResult("Nothing Imported", "No subscriptions, playlists or groups found in the pasted text.")
        } else {
            showImportResult("Import Complete", "Imported \(subCount) subscription(s), \(plCount) playlist(s) and \(grCount) group(s).")
        }
    }

    // Import answers with an alert: the Backup page has no status line, and one under the
    // Import button would sit below the fold on a 4S. No delegate — it only says what
    // happened, and alertView(_:clickedButtonAt:) belongs to the two reset alerts.
    // Empty init + addButton: the variadic otherButtonTitles: init crashes on the 5.1.5 runtime.
    private func showImportResult(_ title: String, _ message: String) {
        let alert = UIAlertView()
        alert.title = title
        alert.message = message
        alert.addButton(withTitle: "OK")
        alert.show()
    }

    private func setStatus(_ text: String, ok: Bool) {
        statusLabel?.textColor = ok ? UIColor(red: 0.4, green: 0.8, blue: 0.4, alpha: 1)
                                    : UIColor(red: 0.95, green: 0.5, blue: 0.4, alpha: 1)
        statusLabel?.text = text
    }

    // MARK: - Reset cache / Reset All

    // Empty-init + addButton (NOT the variadic otherButtonTitles: convenience init, which
    // crashes on the 5.1.5 runtime). Cancel = index 0, Reset = index 1.
    @objc private func resetTapped() {
        let alert = UIAlertView()
        alert.delegate = self
        alert.tag = 1
        alert.title = "Reset Cache?"
        alert.message = "This clears the cached home feed and downloaded thumbnails. Your subscriptions and playlists are kept."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Reset")
        alert.cancelButtonIndex = 0
        alert.show()
    }

    @objc private func resetAllTapped() {
        let alert = UIAlertView()
        alert.delegate = self
        alert.tag = 2
        alert.title = "Reset Everything?"
        alert.message = "This erases ALL subscriptions, playlists, groups, watch history, downloads and caches. This cannot be undone."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Reset All")
        alert.cancelButtonIndex = 0
        alert.show()
    }

    // Cancel = index 0 for both alerts; the confirm button is index 1. Distinguished by tag.
    // Reset Cache answers on its own button (and the size line drops to 0 KB): the status
    // line sits under Reset All, and a message there would read as Reset All's.
    func alertView(_ alertView: UIAlertView, clickedButtonAt buttonIndex: Int) {
        guard buttonIndex == 1 else { return }
        if alertView.tag == 2 {
            SubscriptionManager.clearAll()
            PlaylistManager.clearAll()
            ChannelGroupManager.clearAll()
            HistoryManager.clear()
            DownloadManager.clearAll()
            HomeVC.clearFeedCache()
            AsyncImageView.purgeCache()
            refreshCacheSize()
            setStatus("Everything reset. Subscriptions, playlists, groups, history, downloads and caches cleared.", ok: true)
        } else {
            HomeVC.clearFeedCache()
            AsyncImageView.purgeCache()
            refreshCacheSize()
            flash(resetCacheBtn, "Cache Cleared \u{2713}", revertTo: "Reset Cache")
        }
    }
}

// Small NSObject closure wrapper so the one-shot revert Timer doesn't retain the VC.
private class SettingsBlockTarget: NSObject {
    private let block: () -> Void
    init(_ block: @escaping () -> Void) { self.block = block }
    @objc func fire() { block() }
}
