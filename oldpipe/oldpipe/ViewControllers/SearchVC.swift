import UIKit

class SearchVC: UIViewController, UISearchBarDelegate, UITableViewDataSource, UITableViewDelegate {

    // MARK: - State
    // One list: the channels first, then the videos. A plain search lists videos, led by the
    // channel its words name ("veritasium"), taken from the first page only so that no row is
    // ever inserted above what is on screen. The Channels tab lists channels alone, each with
    // its Subscribe button — "Find channels" on an empty feed opens Search on it.
    private enum Mode { case videos, channels }
    private var mode = Mode.videos
    private var channels: [Channel] = []
    private var results: [Video] = []
    private var didSetupUI = false
    private var isLoading = false
    private var pendingQuery: String?   // see search(for:)

    // Further pages load by themselves as the end of the list comes near (see
    // loadMoreIfNearEnd), one at a time. A failure stops that: the footer turns into a
    // tap-to-retry, and pages load by themselves again once a retry has worked.
    private var nextToken = ""          // next page ("" = none left)
    private var moreLoading = false
    private var moreFailed = false
    private var seen = Set<String>()    // ids listed so far (videos and channels) — a later page can repeat one
    private var emptyPages = 0          // pages in a row that added nothing (see appendPage)
    // Bumped by every new search: a page still on its way for the previous query is dropped.
    private var searchGen = 0

    private lazy var moreFooter: SearchMoreFooter = {
        let f = SearchMoreFooter(frame: CGRect(x: 0, y: 0, width: UIScreen.main.bounds.width, height: 56))
        f.addTarget(self, action: #selector(retryMoreTapped), for: .touchUpInside)
        return f
    }()

    // Set by Navigator's Search button. An empty page brings the keyboard up; one still
    // holding results is shown as it was, keyboard down, since iOS 6 has no way to put the
    // keyboard away by scrolling the results.
    var focusOnAppear = false

    // One line each: on a 3.5" iPhone the prompt has 112pt above the keyboard (EmptyStateView).
    private static let idleTitle = "Search YouTube"
    private static let idleBody = "Find videos by title or topic."
    private static let channelsTitle = "Find channels"
    private static let channelsBody = "Search for a name or a topic."

    // The Videos / Channels tabs under the field, drawn like Home's and a channel page's.
    private static let tabBarH: CGFloat = 44
    private var tabBar: UIView!
    private var tabButtons: [UIButton] = []
    private var tabIndicator: UIView!

    // lazy so creation is deferred to viewDidAppear — avoids work during push animation
    private lazy var searchBar: UISearchBar = {
        let sb = UISearchBar()
        sb.placeholder = "Search YouTube"
        sb.barStyle = .black
        sb.delegate = self
        // iOS 6: tintColor on UISearchBar is fine (it's a direct property, not UIAppearance)
        sb.tintColor = Theme.accent
        return sb
    }()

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

    // The prompt before the first search, and "No results" after an empty one. Compact, so it
    // stays clear of the keyboard the field usually has up.
    private lazy var emptyView = EmptyStateView(mark: .search, title: SearchVC.idleTitle,
                                                body: SearchVC.idleBody, compact: true)

    // A search in flight: a spinner over a "Searching…" line, where the prompt was.
    private lazy var spinner: UIActivityIndicatorView = {
        let s = UIActivityIndicatorView(style: .white)
        s.hidesWhenStopped = true
        return s
    }()

    private lazy var statusLabel: UILabel = {
        let l = UILabel()
        l.backgroundColor = .clear  // iOS 6: UILabel defaults to white bg
        l.textColor = UIColor(white: 0.5, alpha: 1)
        l.textAlignment = .center
        l.font = UIFont.systemFont(ofSize: 15)
        l.text = "Searching\u{2026}"
        l.isHidden = true
        return l
    }()

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Search"
        view.backgroundColor = UIColor(red: 0.07, green: 0.07, blue: 0.07, alpha: 1)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !didSetupUI {
            didSetupUI = true
            setupUI()
        }
        if let q = pendingQuery {
            pendingQuery = nil
            search(for: q)
        }
        if focusOnAppear {
            focusOnAppear = false
            if rowCount == 0 && !isLoading { searchBar.becomeFirstResponder() }
        }
    }

    private func setupUI() {
        let w = UIScreen.main.bounds.width
        let h = UIScreen.main.bounds.height
        let navH: CGFloat = 64 // nav bar + status bar

        searchBar.frame = CGRect(x: 0, y: 0, width: w, height: 44)
        searchBar.autoresizingMask = iPadFlexWidth
        view.addSubview(searchBar)

        setupTabs(width: w)
        let top = 44 + SearchVC.tabBarH

        tableView.registerCell(VideoRowCell.self, VideoRowCell.reuseId)
        tableView.registerCell(ChannelResultCell.self, ChannelResultCell.reuseId)
        tableView.frame = CGRect(x: 0, y: top, width: w, height: h - navH - top)
        // iPad rotates natively; these masks reflow the layout in landscape. iPhone is
        // portrait-locked in the pbxproj so autoresizing never triggers there.
        tableView.autoresizingMask = iPadFlexWidthHeight
        view.addSubview(tableView)
        // A long press queues the row's video behind the one playing (QueueMenu). Not a
        // channel row's: those come first.
        HoldToQueue.attach(to: tableView, in: self) { [weak self] ip in
            guard let self = self else { return nil }
            let i = ip.row - self.channels.count
            return (i >= 0 && i < self.results.count) ? self.results[i] : nil
        }

        emptyView.frame = CGRect(x: 0, y: 0, width: w, height: tableView.bounds.height)
        tableView.addSubview(emptyView)
        showIdleText()

        spinner.center = CGPoint(x: floor(w / 2), y: top + 48)
        spinner.autoresizingMask = [.flexibleLeftMargin, .flexibleRightMargin]   // centred on a rotated iPad
        view.addSubview(spinner)

        statusLabel.frame = CGRect(x: 20, y: top + 70, width: w - 40, height: 20)
        statusLabel.autoresizingMask = iPadFlexWidth
        view.addSubview(statusLabel)
    }

    // MARK: - Videos / Channels tabs

    private func setupTabs(width w: CGFloat) {
        let tb = UIView(frame: CGRect(x: 0, y: 44, width: w, height: SearchVC.tabBarH))
        tb.backgroundColor = UIColor(red: 0.10, green: 0.10, blue: 0.10, alpha: 1)
        tb.autoresizingMask = iPadFlexWidth
        view.addSubview(tb)
        tabBar = tb
        for (i, t) in ["Videos", "Channels"].enumerated() {
            let b = UIButton(type: .custom)
            b.titleLabel?.font = UIFont.boldSystemFont(ofSize: 14)
            b.setTitle(t, for: .normal)
            b.tag = i
            b.addTarget(self, action: #selector(searchTabTapped(_:)), for: .touchUpInside)
            tb.addSubview(b)
            tabButtons.append(b)
        }
        let hair = UIView(frame: CGRect(x: 0, y: SearchVC.tabBarH - 0.5, width: w, height: 0.5))
        hair.backgroundColor = UIColor(white: 0.2, alpha: 1)
        hair.autoresizingMask = iPadFlexWidth
        tb.addSubview(hair)
        let ind = UIView()
        ind.backgroundColor = Theme.accent
        tb.addSubview(ind)
        tabIndicator = ind
        layoutTabs()
    }

    // Also on every layout pass, for a rotated iPad: the tabs split the width in two.
    private func layoutTabs() {
        guard let tb = tabBar else { return }
        let bw = floor(tb.bounds.width / CGFloat(max(tabButtons.count, 1)))
        let sel = (mode == .videos) ? 0 : 1
        for (i, b) in tabButtons.enumerated() {
            b.frame = CGRect(x: bw * CGFloat(i), y: 0, width: bw, height: SearchVC.tabBarH)
            b.setTitleColor(i == sel ? Theme.tabSelected : Theme.tabIdle, for: .normal)
        }
        tabIndicator.frame = CGRect(x: bw * CGFloat(sel), y: SearchVC.tabBarH - 2, width: bw, height: 2)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutTabs()
    }

    @objc private func searchTabTapped(_ sender: UIButton) {
        selectMode(sender.tag == 1 ? .channels : .videos)
    }

    // Opens on the Channels tab: the empty feed's and empty Subscriptions page's "Find
    // channels" (Navigator.goSearch). Before the page is built it only sets the tab.
    func showChannels() {
        selectMode(.channels)
    }

    // A switch runs what the field holds again in the new tab, or shows that tab's prompt
    // when it is empty.
    private func selectMode(_ m: Mode) {
        guard m != mode else { return }
        mode = m
        guard didSetupUI else { return }
        layoutTabs()
        let q = (searchBar.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty {
            // The other tab's list (the field was cleared after it) does not stay under this one.
            searchGen += 1
            isLoading = false
            spinner.stopAnimating()
            statusLabel.isHidden = true
            results = []
            channels = []
            seen.removeAll()
            nextToken = ""
            moreLoading = false
            moreFailed = false
            updateFooter()
            tableView.reloadData()
            showIdleText()
        } else {
            searchBar.resignFirstResponder()
            performSearch(query: q)
        }
    }

    // The tab's prompt, and the field's placeholder, while nothing has been searched.
    private func showIdleText() {
        searchBar.placeholder = (mode == .channels) ? "Search channels" : "Search YouTube"
        guard !isLoading, results.isEmpty, channels.isEmpty else { return }
        if mode == .channels {
            emptyView.setText(title: SearchVC.channelsTitle, body: SearchVC.channelsBody)
        } else {
            emptyView.setText(title: SearchVC.idleTitle, body: SearchVC.idleBody)
        }
        emptyView.isHidden = false
    }

    // Runs `query` as if typed and submitted: at once when the page is on screen, otherwise as
    // soon as it appears (the iOS 5 build's oldpipe://search hook).
    func search(for query: String) {
        guard didSetupUI, view.window != nil else {
            pendingQuery = query
            return
        }
        searchBar.text = query
        searchBar.resignFirstResponder()
        performSearch(query: query)
    }

    // MARK: - UISearchBarDelegate

    func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
        searchBar.resignFirstResponder()
        guard let query = searchBar.text, !query.isEmpty else { return }
        performSearch(query: query)
    }

    // A search already on its way is dropped (searchGen), so a tab switch mid-search starts
    // over in the new tab rather than waiting.
    private func performSearch(query: String) {
        isLoading = true
        searchGen += 1
        let gen = searchGen
        let channelsOnly = (mode == .channels)
        results = []
        channels = []
        seen.removeAll()
        nextToken = ""
        moreLoading = false
        moreFailed = false
        emptyPages = 0
        updateFooter()
        tableView.reloadData()
        tableView.setContentOffset(CGPoint(x: 0, y: 0), animated: false)   // new results start at the top
        emptyView.isHidden = true
        spinner.startAnimating()
        statusLabel.isHidden = false

        YoutubeAPI.search(query: query, channelsOnly: channelsOnly) { [weak self] videos, found, next in
            guard let self = self, gen == self.searchGen else { return }
            self.isLoading = false
            self.spinner.stopAnimating()
            self.statusLabel.isHidden = true
            self.appendPage(videos, found, next: next ?? "", first: true)
            if self.results.isEmpty && self.channels.isEmpty {
                // A failed request comes back empty too, so this can't promise there is nothing.
                self.emptyView.setText(title: "No results",
                                       body: "Nothing came back. Check your connection or try other words.")
                self.emptyView.isHidden = false
            }
        }
    }

    // MARK: - Further pages

    // Asks for the next page once the bottom of the list is within three rows of the screen,
    // so it has usually arrived by the time the last row is reached.
    private func loadMoreIfNearEnd() {
        guard !nextToken.isEmpty, !moreLoading, !moreFailed, !isLoading, rowCount > 0 else { return }
        let visibleBottom = tableView.contentOffset.y + tableView.bounds.height - tableView.contentInset.bottom
        guard visibleBottom >= tableView.contentSize.height - VideoRowCell.rowHeight * 3 else { return }
        loadMore()
    }

    private func loadMore() {
        guard !nextToken.isEmpty, !moreLoading else { return }
        moreLoading = true
        moreFailed = false
        updateFooter()
        let gen = searchGen
        YoutubeAPI.searchContinuation(token: nextToken) { [weak self] videos, found, next in
            guard let self = self, gen == self.searchGen else { return }
            self.moreLoading = false
            if let next = next {
                self.appendPage(videos, found, next: next, first: false)
                // Still at the end (a short page, a tall iPad screen): carry on.
                self.loadMoreIfNearEnd()
            } else {
                // Failed. nextToken is kept: it is the page that still has to be asked for.
                self.moreFailed = true
                self.updateFooter()
            }
        }
    }

    // A page that lists nothing new still moves the token on, and the next one is asked for
    // straight away if the end is still in view. Three such pages in a row are taken as the
    // end of the results rather than asked for indefinitely.
    // The Channels tab lists channels only; the Videos tab takes a channel from its first page
    // only, since the channel rows sit above the videos.
    private func appendPage(_ videos: [Video], _ found: [Channel], next: String, first: Bool) {
        let before = rowCount
        if mode == .channels || first {
            for c in found where !seen.contains(c.id) {
                seen.insert(c.id)
                channels.append(c)
            }
        }
        if mode == .videos {
            for v in videos where !seen.contains(v.id) {
                seen.insert(v.id)
                results.append(v)
            }
        }
        emptyPages = (rowCount == before) ? emptyPages + 1 : 0
        nextToken = (emptyPages >= 3) ? "" : next
        tableView.reloadData()
        updateFooter()
    }

    @objc private func retryMoreTapped() {
        guard moreFailed else { return }
        loadMore()
    }

    // The footer is there only while there is a next page: "Loading more…" with a spinner,
    // or a tap-to-retry after a failure. Without one, a plain view, which also stops the
    // table drawing empty separator rows under a short list.
    private func updateFooter() {
        guard rowCount > 0, !nextToken.isEmpty else {
            moreFooter.spinner.stopAnimating()
            if tableView.tableFooterView === moreFooter { tableView.tableFooterView = UIView() }
            return
        }
        moreFooter.showFailed(moreFailed)
        if tableView.tableFooterView !== moreFooter { tableView.tableFooterView = moreFooter }
    }

    // UITableViewDelegate inherits the scroll view's callbacks. Only a few comparisons until
    // the end is near.
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView === tableView else { return }
        loadMoreIfNearEnd()
    }

    // MARK: - UITableViewDataSource
    // Rows 0..<channels.count are the channels, the videos follow.

    private var rowCount: Int { return channels.count + results.count }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return rowCount
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        if indexPath.row < channels.count {
            let cell = tableView.dequeueCell(ChannelResultCell.self, ChannelResultCell.reuseId, for: indexPath)
            cell.configure(with: channels[indexPath.row])
            return cell
        }
        let cell = tableView.dequeueCell(VideoRowCell.self, VideoRowCell.reuseId, for: indexPath)
        cell.configure(with: results[indexPath.row - channels.count])
        return cell
    }

    func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        return indexPath.row < channels.count ? ChannelResultCell.rowHeight : VideoRowCell.rowHeight
    }

    // MARK: - UITableViewDelegate

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if indexPath.row < channels.count {
            let c = channels[indexPath.row]
            navigationController?.openChannel(id: c.id, name: c.name)
        } else if indexPath.row - channels.count < results.count {
            navigationController?.openVideo(results[indexPath.row - channels.count])
        }
    }
}

// A channel in the search results: round avatar, name, subscriber count, and its Subscribe
// button, which subscribes in place — the row itself opens the channel page. The avatar is
// drawn like the Subscriptions page's, the button is the channel page's.
private final class ChannelResultCell: UITableViewCell {

    static let reuseId = "ChannelResultCell"
    static let rowHeight: CGFloat = 64

    private let avatar = AsyncImageView()
    private let nameLabel = UILabel()
    private let countLabel = UILabel()
    private let subscribeBtn = SubscribeButton(frame: CGRect(origin: .zero, size: SubscribeButton.size))

    // required: the iOS 5 dequeueCell builds the cell itself through this init.
    required override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = UIColor(red: 0.07, green: 0.07, blue: 0.07, alpha: 1)   // iOS 6: white otherwise

        avatar.frame = CGRect(x: 12, y: 10, width: 44, height: 44)
        avatar.backgroundColor = VideoRowCell.thumbBG
        avatar.layer.cornerRadius = 22
        avatar.clipsToBounds = true
        avatar.layer.shouldRasterize = true   // rounded + clipped: as ChannelVC's avatar
        avatar.layer.rasterizationScale = UIScreen.main.scale
        avatar.contentMode = .scaleAspectFill
        contentView.addSubview(avatar)

        nameLabel.backgroundColor = .clear
        nameLabel.textColor = VideoRowCell.titleColor
        nameLabel.font = UIFont.boldSystemFont(ofSize: 15)
        contentView.addSubview(nameLabel)

        countLabel.backgroundColor = .clear
        countLabel.textColor = VideoRowCell.subtitleColor
        countLabel.font = VideoRowCell.subtitleFont
        contentView.addSubview(countLabel)

        contentView.addSubview(subscribeBtn)

        let sel = UIView()
        sel.backgroundColor = UIColor(white: 0.15, alpha: 1)
        selectedBackgroundView = sel
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func configure(with channel: Channel) {
        nameLabel.text = channel.name.isEmpty ? channel.id : channel.name
        countLabel.text = channel.subscriberText
        subscribeBtn.channel = channel
        if channel.thumbnailURL.isEmpty {
            avatar.cancel()
            avatar.image = nil
        } else {
            avatar.load(url: channel.thumbnailURL)   // load(url:) guards stale completions
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = contentView.bounds.width
        let h = ChannelResultCell.rowHeight
        let bs = SubscribeButton.size
        subscribeBtn.frame = CGRect(x: w - 12 - bs.width, y: floor((h - bs.height) / 2),
                                    width: bs.width, height: bs.height)
        let textX: CGFloat = 68
        let textW = max(0, subscribeBtn.frame.minX - 10 - textX)
        if (countLabel.text ?? "").isEmpty {
            countLabel.frame = .zero
            nameLabel.frame = CGRect(x: textX, y: floor((h - 20) / 2), width: textW, height: 20)
        } else {
            nameLabel.frame = CGRect(x: textX, y: 13, width: textW, height: 20)
            countLabel.frame = CGRect(x: textX, y: 35, width: textW, height: 16)
        }
    }
}

// The search list's footer while more results exist: "Loading more…" with a spinner just
// left of the text, or, after a failed page, a tap-to-retry. A button in both states so the
// retry needs no second view; disabled while loading, so a tap then does nothing.
final class SearchMoreFooter: UIButton {
    let spinner: UIActivityIndicatorView = {
        let s = UIActivityIndicatorView(style: .white)
        s.hidesWhenStopped = true
        s.isUserInteractionEnabled = false   // a touch on it must still reach the button
        return s
    }()

    override init(frame: CGRect) {
        super.init(frame: frame)
        autoresizingMask = iPadFlexWidth
        backgroundColor = .clear
        titleLabel?.font = UIFont.systemFont(ofSize: 14)
        setTitleColor(UIColor(white: 0.5, alpha: 1), for: .disabled)
        setTitleColor(.white, for: .normal)
        setTitle("Loading more\u{2026}", for: .disabled)
        setTitle("Couldn't load more \u{2022} Tap to retry", for: .normal)
        addSubview(spinner)
        showFailed(false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func showFailed(_ failed: Bool) {
        isEnabled = failed
        if failed { spinner.stopAnimating() } else { spinner.startAnimating() }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let t = titleLabel else { return }
        spinner.center = CGPoint(x: floor(t.frame.minX - 16), y: floor(bounds.midY))
    }
}
