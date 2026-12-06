import UIKit

// MARK: - SubscribeButton
// The red "Subscribe" / grey "Subscribed" button, the same wherever a channel can be
// subscribed to: its channel page, Search's channel rows and the video page's channel line.
// A tap toggles the subscription. Every button follows SubscriptionManager.didChange, so one
// tapped in one place updates the others still alive (the video page under a channel page,
// a search list under both).
final class SubscribeButton: UIButton {

    // Big enough for "Subscribed" in the 13pt bold title; the same width for both states so
    // the button does not jump when tapped. The channel page draws its own, wider one.
    static let size = CGSize(width: 92, height: 28)

    // The channel the button subscribes to. Name and avatar are stored with the subscription,
    // so the caller updates them when it learns better ones (the channel page's browse call).
    var channel: Channel? {
        didSet { refresh() }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        titleLabel?.font = UIFont.boldSystemFont(ofSize: 13)
        layer.cornerRadius = 6
        addTarget(self, action: #selector(subscribeTapped), for: .touchUpInside)
        // Removed in deinit: before iOS 9 the center keeps an unretained pointer, and a post
        // to a freed observer crashes.
        NotificationCenter.default.addObserver(self, selector: #selector(refresh),
                                               name: SubscriptionManager.didChange, object: nil)
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func subscribeTapped() {
        guard let c = channel, !c.id.isEmpty else { return }
        if SubscriptionManager.isSubscribed(c.id) {
            SubscriptionManager.unsubscribe(c.id)
        } else {
            SubscriptionManager.subscribe(c)
        }
        // The title follows through didChange, like every other button for this channel.
    }

    @objc private func refresh() {
        let on = channel.map { SubscriptionManager.isSubscribed($0.id) } ?? false
        setTitle(on ? "Subscribed" : "Subscribe", for: .normal)
        setTitleColor(on ? UIColor(white: 0.7, alpha: 1) : .white, for: .normal)
        backgroundColor = on ? UIColor(white: 0.18, alpha: 1) : Theme.accent
    }
}
