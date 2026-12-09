import ListViewKit
import LurosProtocol
import UIKit

/// Inline chat card rendered when a JS plugin tool or `PostToolUse` hook emits a
/// `PluginChatCard` event.
final class ChatPluginCardRow: ListRowView {
    var onOpenPanel: ((String) -> Void)?

    private let cardContainer = UIView()
    private let headerBar = UIView()
    private let titleLabel = UILabel()
    private let pluginBadgeLabel = UILabel()
    private let openButton = UIButton(type: .system)
    private let separator = UIView()
    private var webView: UIWebView!

    private var currentCardID: String?
    private var currentPluginID: String?

    override init(frame: CGRect) {
        super.init(frame: frame)

        cardContainer.backgroundColor = .secondarySystemGroupedBackground
        cardContainer.layer.cornerRadius = 14
        cardContainer.layer.cornerCurve = .continuous
        cardContainer.layer.borderWidth = 1.0 / UIScreen.main.scale
        cardContainer.layer.borderColor = UIColor.separator.cgColor
        cardContainer.clipsToBounds = true
        addSubview(cardContainer)

        headerBar.backgroundColor = .tertiarySystemGroupedBackground
        cardContainer.addSubview(headerBar)

        titleLabel.font = .preferredFont(forTextStyle: .subheadline).withWeight(.semibold)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = .label
        titleLabel.numberOfLines = 1
        headerBar.addSubview(titleLabel)

        pluginBadgeLabel.font = .preferredFont(forTextStyle: .caption2)
        pluginBadgeLabel.adjustsFontForContentSizeCategory = true
        pluginBadgeLabel.textColor = .secondaryLabel
        pluginBadgeLabel.numberOfLines = 1
        headerBar.addSubview(pluginBadgeLabel)

        var buttonConfig = UIButton.Configuration.plain()
        buttonConfig.title = String(localized: "Open")
        buttonConfig.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8)
        openButton.configuration = buttonConfig
        openButton.titleLabel?.font = .preferredFont(forTextStyle: .caption1)
        openButton.addTarget(self, action: #selector(openTapped), for: .touchUpInside)
        headerBar.addSubview(openButton)

        separator.backgroundColor = .separator
        cardContainer.addSubview(separator)

        webView = UIWebView(frame: .zero)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.dataDetectorTypes = []
        webView.allowsInlineMediaPlayback = true
        cardContainer.addSubview(webView)
    }

    deinit {
        webView?.delegate = nil
        webView?.stopLoading()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    func show(_ message: ChatMessage) {
        guard let card = message.pluginCard else { return }
        titleLabel.text = card.title
        pluginBadgeLabel.text = card.pluginName
        currentPluginID = card.pluginID
        openButton.isHidden = PluginStore.shared.pluginRecord(id: card.pluginID)?.manifest.ui == nil
        openButton.accessibilityLabel = String(localized: "Open \(card.pluginName)")

        if currentCardID != card.id {
            currentCardID = card.id
            let isDark = traitCollection.userInterfaceStyle == .dark
            let wrapped = Self.wrapHTML(card.html, isDark: isDark)
            webView.loadHTMLString(wrapped, baseURL: nil)
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        onOpenPanel = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let insets = ChatMessageRow.insets(for: bounds.width)
        let cardFrame = bounds.inset(by: insets)
        cardContainer.frame = cardFrame

        let headerHeight: CGFloat = 44
        headerBar.frame = CGRect(x: 0, y: 0, width: cardFrame.width, height: headerHeight)

        let buttonSize = openButton.isHidden ? .zero : openButton.sizeThatFits(CGSize(width: 90, height: 30))
        openButton.frame = CGRect(
            x: cardFrame.width - buttonSize.width - 8,
            y: (headerHeight - buttonSize.height) / 2,
            width: buttonSize.width,
            height: buttonSize.height
        )

        let textWidth = max(40, (openButton.isHidden ? cardFrame.width - 24 : openButton.frame.minX - 18))
        titleLabel.frame = CGRect(x: 12, y: 6, width: textWidth, height: 18)
        pluginBadgeLabel.frame = CGRect(x: 12, y: 24, width: textWidth, height: 14)

        let sepHeight = 1.0 / UIScreen.main.scale
        separator.frame = CGRect(x: 0, y: headerHeight, width: cardFrame.width, height: sepHeight)
        webView.frame = CGRect(
            x: 0,
            y: headerHeight + sepHeight,
            width: cardFrame.width,
            height: max(1, cardFrame.height - headerHeight - sepHeight)
        )
    }

    @objc private func openTapped() {
        guard let pluginID = currentPluginID else { return }
        onOpenPanel?(pluginID)
    }

    static func height(for message: ChatMessage, width: CGFloat) -> CGFloat {
        let insets = ChatMessageRow.insets(for: width)
        let requested = CGFloat(message.pluginCard?.height ?? 180)
        let bodyHeight = min(max(requested, 96), 420)
        return insets.top + 45 + bodyHeight + insets.bottom
    }

    private static func wrapHTML(_ inner: String, isDark: Bool) -> String {
        """
        <!doctype html>
        <html>
        <head>
        <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1">
        <style>
        :root {
            --luros-bg: \(isDark ? "#1a1c22" : "#ffffff");
            --luros-card: \(isDark ? "#23262f" : "#f4f5f7");
            --luros-fg: \(isDark ? "#f2f3f7" : "#141519");
            --luros-muted: \(isDark ? "#9aa0ae" : "#656c7a");
            --luros-accent: \(isDark ? "#4da3ff" : "#007aff");
            --luros-border: \(isDark ? "rgba(255,255,255,0.12)" : "rgba(0,0,0,0.09)");
        }
        * { box-sizing: border-box; }
        body {
            margin: 0;
            padding: 12px;
            background: transparent;
            color: var(--luros-fg);
            font-family: -apple-system, BlinkMacSystemFont, sans-serif;
            font-size: 13px;
            line-height: 1.45;
        }
        </style>
        </head>
        <body>\(inner)</body>
        </html>
        """
    }
}

private extension UIFont {
    func withWeight(_ weight: UIFont.Weight) -> UIFont {
        let descriptor = fontDescriptor.addingAttributes([
            .traits: [UIFontDescriptor.TraitKey.weight: weight],
        ])
        return UIFont(descriptor: descriptor, size: pointSize)
    }
}
