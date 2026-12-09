import os
import SnapKit
import UIKit

/// The steps behind a summary, drawn under it in the transcript: a thought
/// as one line that opens into what the model said to itself
/// (`ChatThoughtRow`), a call as one line that opens into what it was told
/// and what it answered (`ChatToolCallRow`). aimini's chat unfolds a run
/// this way; the trace's own page (`TraceController`) is still there, on a
/// long press, for a step read whole and copied.
@MainActor
final class ChatTraceSteps: UIView {
    /// A line inside was folded or unfolded: the row holding this has to
    /// measure itself again.
    @objc dynamic var onExpansionChange: (() -> Void)?

    private let stack = UIStackView()
    var hasSteps: Bool { !order.isEmpty }
    private var order: [UUID] = []
    private var views: [UUID: UIView] = [:]
    /// What each view shows now. Compare only the fields it draws rather
    /// than the whole message, its attachments and nested trace.
    private var shown: [UUID: ChatMessageShape] = [:]

    override init(frame: CGRect) {
        super.init(frame: frame)
        stack.axis = .vertical
        stack.spacing = Self.spacing
        stack.translatesAutoresizingMaskIntoConstraints = true
        addSubview(stack)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    /// The summary's steps as they are now: one that has not changed keeps
    /// what is on screen, so a stream grows the last of them in place.
    func show(_ summary: ChatMessage) {
        let steps = Self.drawn(summary).map { Self.paced($0) }
        let nextOrder = steps.map(\.id)
        if nextOrder != order {
            reconcile(with: steps, order: nextOrder)
        }
        for (index, step) in steps.enumerated() {
            let shape = ChatMessageShape(step)
            // A placeholder and its replacement can share an ID. Reuse the
            // view only while it can still display that kind of step.
            let isThought: Bool
            if case .thinking = step.role {
                isThought = true
            } else {
                isThought = false
            }
            if let view = views[step.id], (view is ChatThoughtRow) != isThought {
                stack.removeArrangedSubview(view)
                view.removeFromSuperview()
                let replacement = makeView(for: step)
                stack.insertArrangedSubview(replacement, at: index)
                views[step.id] = replacement
            }
            if shown[step.id] != shape {
                if let row = views[step.id] as? ChatToolCallRow {
                    row.show(step)
                } else if let row = views[step.id] as? ChatThoughtRow {
                    row.show(step)
                }
                shown[step.id] = shape
            }
            // Expansion lives outside the message. A remounted row follows
            // the current expansion state even if its text is unchanged.
            if let row = views[step.id] as? ChatToolCallRow {
                row.applyExpansion()
            } else if let row = views[step.id] as? ChatThoughtRow {
                row.applyExpansion()
            }
        }
    }

    private func reconcile(with steps: [ChatMessage], order nextOrder: [UUID]) {
        // The common streaming edit is an append. Apply only the changed
        // positions so that a panel doing a pan or decelerating stays mounted.
        let edits = nextOrder.difference(from: order).inferringMoves()
        for edit in edits.removals {
            guard case let .remove(_, id, movedTo) = edit, let view = views[id] else { continue }
            stack.removeArrangedSubview(view)
            if movedTo == nil {
                view.removeFromSuperview()
                views[id] = nil
                shown[id] = nil
            }
        }
        for edit in edits.insertions {
            guard case let .insert(index, id, _) = edit else { continue }
            let view = views[id] ?? makeView(for: steps[index])
            stack.insertArrangedSubview(view, at: index)
            views[id] = view
        }
        order = nextOrder
    }

    private func makeView(for step: ChatMessage) -> UIView {
        shown[step.id] = ChatMessageShape(step)
        if case .thinking = step.role {
            let row = ChatThoughtRow(step: step)
            row.onToggle = { [weak self] in self?.onExpansionChange?() }
            return row
        }
        let row = ChatToolCallRow(step: step)
        row.onToggle = { [weak self] in self?.onExpansionChange?() }
        return row
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        stack.frame = bounds
    }

    /// The height the steps take at `width`, as they are drawn now.
    ///
    /// Each step is measured on its own and kept by the shape and state it
    /// was measured in (`ChatStepHeights`), so a row whose call the reader
    /// opened — or whose thought is still being written — pays for that step
    /// rather than for the run it sits in. Fitting the whole stack instead
    /// laid every step out again, and the list asks on every pass and on
    /// every event of a running turn.
    static func height(for summary: ChatMessage, width: CGFloat) -> CGFloat {
        guard width > 1 else { return 0 }
        let steps = drawn(summary).map { paced($0) }
        guard !steps.isEmpty else { return 0 }
        var total: CGFloat = 0
        for (index, step) in steps.enumerated() {
            if index > 0 { total += spacing }
            total += measuredHeight(of: step, width: width)
        }
        return ceil(total)
    }

    /// Between two steps: the stack's own, so the sum the list is given and
    /// the stack that draws them agree.
    private static let spacing: CGFloat = 4

    /// What a step's height depends on besides its own shape.
    /// A thought keeps its original text's box height while translating and
    /// while showing a translation, so translation never changes row height.
    private struct StepStamp: Equatable {
        var shape: ChatMessageShape
        var opened: Bool
        var width: CGFloat
        var size: UIContentSizeCategory
    }

    private static var heights = ChatStepHeights<StepStamp>()

    /// One view per kind of step, kept out of the hierarchy. The tool probe
    /// measures only enough text to fill its capped viewport.
    private static var sizingCall: ChatToolCallRow?
    private static var sizingThought: ChatThoughtRow?

    /// A step that takes longer than a whole frame to measure is worth a line
    /// in the log the first time a device reports a stutter.
    private static let slowStep: CFTimeInterval = 0.004
    private static let log = Logger(subsystem: "com.fluoxetine.luros", category: "ChatTranscript")

    private static func measuredHeight(of step: ChatMessage, width: CGFloat) -> CGFloat {
        let stamp = StepStamp(
            shape: ChatMessageShape(step),
            opened: isOpened(step),
            width: width,
            size: UIApplication.shared.preferredContentSizeCategory,
        )
        return heights.height(for: step.id, stamp: stamp) {
            let started = CACurrentMediaTime()
            let height = fittedHeight(of: step, width: width)
            let elapsed = CACurrentMediaTime() - started
            if elapsed > slowStep {
                log.notice("step measured in \(elapsed * 1000, privacy: .public) ms at \(width, privacy: .public) pt, \(step.text.utf8.count, privacy: .public) bytes")
            }
            return height
        }
    }

    private static func fittedHeight(of step: ChatMessage, width: CGFloat) -> CGFloat {
        let row: UIView
        if case .thinking = step.role {
            let thought = sizingThought ?? ChatThoughtRow(step: step)
            sizingThought = thought
            // The step's own text and the reader's wanting it open are both
            // what its height is; the row reads them for itself.
            thought.show(step)
            thought.applyExpansion()
            row = thought
        } else {
            let call = sizingCall ?? ChatToolCallRow(step: step, measuring: true)
            sizingCall = call
            call.show(step)
            call.applyExpansion()
            row = call
        }
        row.frame = CGRect(x: 0, y: 0, width: width, height: 1)
        row.setNeedsLayout()
        row.layoutIfNeeded()
        return row.systemLayoutSizeFitting(
            CGSize(width: width, height: 0),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel,
        ).height
    }

    /// Measurement and display consume the same immutable step snapshot.
    /// Preview animations throttle themselves; body text must not change
    /// between the list's height pass and row configuration.
    static func drawn(_ summary: ChatMessage) -> [ChatMessage] {
        ChatActivityContent.steps(summary)
    }

    /// One step as it is drawn now: a thought the model is still writing is
    /// paced (`ChatStreamPacing`), so one long thought costs a redraw and a
    /// measurement a few times a second rather than one of each per event.
    /// Both callers of `drawn(_:)` take its answer from here, which is what
    /// keeps the height the list gives a row and the text the row draws the
    /// same text.
    private static func paced(_ step: ChatMessage) -> ChatMessage {
        guard case .thinking = step.role else { return step }
        var paced = step
        paced.text = ChatStreamPacing.text(of: step.id, newest: step.text, streaming: step.role.isThinking)
        return paced
    }

    /// Whether the reader has this step open: a thought by its own flag, a
    /// call by its.
    private static func isOpened(_ step: ChatMessage) -> Bool {
        if case .thinking = step.role {
            return ChatTraceExpansion.isExpanded(thought: step.id)
        }
        return ChatTraceExpansion.isExpanded(call: step.id)
    }
}

/// One thought of a run, folded into a line: how long it thought, and — once
/// the reader opens it — what it said to itself. aimini's chat keeps a
/// thought to one line for the same reason: the process reads as what the
/// run did, and the monologue is there for whoever asks for it.
final class ChatThoughtRow: UIView {
    /// The line was tapped: the text is open now or it is not.
    @objc dynamic var onToggle: (() -> Void)?
    let stepID: UUID

    private var step: ChatMessage
    /// The line over the text. They are a stack's, so a folded thought's
    /// text takes no room at all — a hidden view of constraints would keep
    /// its height and leave the row as tall as the text it does not show.
    private let stack = UIStackView()
    private let line = UIControl()
    private let icon = UIImageView()
    private let titleLabel = UILabel()
    /// The words the thought is writing now, after its title while folded: a
    /// line that rolls as more arrives (`ChatRollingLine`).
    private let preview = ChatRollingLine()
    private let chevron = UIImageView()
    /// The thought in a box of its own, capped like a command's result: a
    /// long monologue scrolls inside it instead of pushing the transcript
    /// down, and while the model is still writing it follows its own bottom
    /// until the reader scrolls away.
    private let thoughtPanel = UIView()
    private let thoughtScroll = BlockScrollView()
    private let thoughtLabel = UILabel()
    /// Where the box goes on its next layout: pinned to its bottom, or back
    /// at the place the reader left.
    private var pendingFollow = false
    private var pendingOffset: CGFloat?
    private var followScheduled = false
    /// The translate button's row: shown only for a thought that has finished
    /// and is open, since there is nothing to translate in a line.
    private let translateRow = UIStackView()
    private let translateButton = UIButton(type: .system)
    private var showsBody = false
    /// What this row was last given, without its strings. A translation
    /// changing under the same step is what `shownTranslationRevision` catches.
    private var shownShape: ChatMessageShape?
    private var shownTranslationRevision = 0
    /// `fitsHeightConstraint` sizes the box to the label's own height when
    /// showing the original text; `lockedHeightConstraint` holds that exact
    /// original height while translating or showing a translation so the box
    /// never grows or shrinks.
    private var fitsHeightConstraint: NSLayoutConstraint!
    private var lockedHeightConstraint: NSLayoutConstraint!

    /// Measures `step.text` at the scroll view's width so the box keeps the
    /// original thought's height even after a cell rebuild or rotation.
    private static let originalHeightProbe: UILabel = {
        let label = UILabel()
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        return label
    }()

    private enum Style {
        static let lineHeight: CGFloat = 28
        static let iconSize: CGFloat = 15
        static let chevronSize: CGFloat = 11
        static let spacing: CGFloat = 6
        /// Between the line and the text under it.
        static let bodySpacing: CGFloat = 6
        /// The tallest the thought's box is drawn; past it the text scrolls
        /// inside, as a command's result does.
        static let blockHeightLimit: CGFloat = 180
        static let panelPadding: CGFloat = 8
        static let panelCorner: CGFloat = 8

        static var titleFont: UIFont {
            UIFontMetrics(forTextStyle: .subheadline).scaledFont(
                for: .systemFont(ofSize: 14, weight: .medium),
            )
        }

        static var bodyFont: UIFont { UIFont.preferredFont(forTextStyle: .subheadline) }
    }

    init(step: ChatMessage) {
        stepID = step.id
        self.step = step
        super.init(frame: .zero)

        line.addTarget(self, action: #selector(toggle), for: .touchUpInside)

        stack.axis = .vertical
        stack.spacing = 0
        addSubview(stack)
        stack.snp.makeConstraints { make in make.edges.equalToSuperview() }
        stack.addArrangedSubview(line)

        icon.image = UIImage(systemName: "brain.head.profile")
        icon.contentMode = .scaleAspectFit
        icon.tintColor = .secondaryLabel
        icon.isAccessibilityElement = false
        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.setContentCompressionResistancePriority(.required, for: .horizontal)
        line.addSubview(icon)

        titleLabel.font = Style.titleFont
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = .secondaryLabel
        titleLabel.numberOfLines = 1
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        line.addSubview(titleLabel)

        // After the title, while the thought is folded: the words it is
        // writing now, the newest at the trailing end.
        preview.font = Style.bodyFont
        preview.textColor = .tertiaryLabel
        preview.isHidden = true
        line.addSubview(preview)

        chevron.image = UIImage(
            systemName: "chevron.right",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: Style.chevronSize, weight: .semibold),
        )
        chevron.tintColor = .tertiaryLabel
        chevron.contentMode = .scaleAspectFit
        chevron.isAccessibilityElement = false
        chevron.setContentHuggingPriority(.required, for: .horizontal)
        chevron.setContentCompressionResistancePriority(.required, for: .horizontal)
        line.addSubview(chevron)

        thoughtPanel.backgroundColor = .secondarySystemFill
        thoughtPanel.layer.cornerRadius = Style.panelCorner
        thoughtPanel.layer.cornerCurve = .continuous
        thoughtPanel.isHidden = true
        thoughtScroll.alwaysBounceVertical = false
        thoughtScroll.showsVerticalScrollIndicator = true
        thoughtScroll.delegate = thoughtScroll
        thoughtScroll.onScrolled = { [weak self] offset in self?.thoughtScrolled(offset) }
        thoughtLabel.font = Style.bodyFont
        thoughtLabel.adjustsFontForContentSizeCategory = true
        thoughtLabel.textColor = .secondaryLabel
        thoughtLabel.numberOfLines = 0
        thoughtLabel.lineBreakMode = .byWordWrapping
        // The text keeps its whole height inside the box; the cap is the
        // scroll view's, not the label's, as in a command's result.
        thoughtLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        thoughtLabel.setContentHuggingPriority(.required, for: .vertical)
        thoughtPanel.addSubview(thoughtScroll)
        thoughtScroll.addSubview(thoughtLabel)

        translateButton.tintColor = .secondaryLabel
        translateButton.addTarget(self, action: #selector(translateTapped), for: .touchUpInside)
        translateButton.setContentHuggingPriority(.required, for: .horizontal)
        translateButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        translateRow.axis = .horizontal
        translateRow.alignment = .center
        translateRow.addArrangedSubview(UIView())
        translateRow.addArrangedSubview(translateButton)
        translateRow.isHidden = true
        stack.addArrangedSubview(translateRow)
        stack.addArrangedSubview(thoughtPanel)

        stack.setCustomSpacing(Style.bodySpacing, after: translateRow)
        translateRow.snp.makeConstraints { make in
            make.height.greaterThanOrEqualTo(22).priority(999)
        }
        line.snp.makeConstraints { make in
            make.height.greaterThanOrEqualTo(Style.lineHeight)
        }
        icon.snp.makeConstraints { make in
            make.leading.centerY.equalToSuperview()
            make.size.equalTo(Style.iconSize)
        }
        chevron.snp.makeConstraints { make in
            make.trailing.centerY.equalToSuperview()
            make.size.equalTo(Style.chevronSize + 4)
        }
        titleLabel.snp.makeConstraints { make in
            make.leading.equalTo(icon.snp.trailing).offset(Style.spacing)
            make.centerY.equalToSuperview()
        }
        preview.snp.makeConstraints { make in
            make.leading.equalTo(titleLabel.snp.trailing).offset(Style.spacing)
            make.trailing.equalTo(chevron.snp.leading).offset(-Style.spacing)
            make.centerY.equalToSuperview()
            make.height.equalTo(titleLabel)
        }

        thoughtScroll.snp.makeConstraints { make in
            make.edges.equalToSuperview().inset(Style.panelPadding)
        }
        thoughtLabel.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            thoughtLabel.leadingAnchor.constraint(equalTo: thoughtScroll.contentLayoutGuide.leadingAnchor),
            thoughtLabel.trailingAnchor.constraint(equalTo: thoughtScroll.contentLayoutGuide.trailingAnchor),
            thoughtLabel.topAnchor.constraint(equalTo: thoughtScroll.contentLayoutGuide.topAnchor),
            thoughtLabel.bottomAnchor.constraint(equalTo: thoughtScroll.contentLayoutGuide.bottomAnchor),
            thoughtLabel.widthAnchor.constraint(equalTo: thoughtScroll.frameLayoutGuide.widthAnchor),
        ])
        // As tall as the text while that fits, as tall as the limit once it
        // does not; both are constraints, so a row measured before it is laid
        // out and the row drawn come out the same height.
        let fits = thoughtScroll.heightAnchor.constraint(equalTo: thoughtLabel.heightAnchor)
        fits.priority = UILayoutPriority(999)
        fits.isActive = true
        fitsHeightConstraint = fits

        let locked = thoughtScroll.heightAnchor.constraint(equalToConstant: 0)
        locked.priority = UILayoutPriority(999)
        locked.isActive = false
        lockedHeightConstraint = locked

        thoughtScroll.heightAnchor.constraint(lessThanOrEqualToConstant: Style.blockHeightLimit).isActive = true
        let holds = thoughtScroll.heightAnchor.constraint(equalToConstant: Style.blockHeightLimit)
        holds.priority = UILayoutPriority(750)
        holds.isActive = true

        shownShape = ChatMessageShape(step)
        configure(step)
        updateChevron(animated: false)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(step:)")
    }

    /// The same thought as it grows, or a new one.
    func show(_ step: ChatMessage) {
        let shape = ChatMessageShape(step)
        let translation = ChatThoughtTranslation.revision(for: step.id)
        guard shape != shownShape || translation != shownTranslationRevision else { return }
        shownShape = shape
        self.step = step
        configure(step)
    }

    /// The reader folded or unfolded this thought since its step last
    /// changed: the row follows that without reading the step again.
    /// Answers whether anything changed.
    @discardableResult
    func applyExpansion() -> Bool {
        // The step, not the id this row was made with: the list measures a
        // step in a row it reuses for the next one.
        guard ChatTraceExpansion.isExpanded(thought: step.id) != showsBody else { return false }
        configure(step)
        updateChevron(animated: false)
        return true
    }

    private func configure(_ step: ChatMessage, animated: Bool = false) {
        titleLabel.text = Self.title(for: step)
        showsBody = ChatTraceExpansion.isExpanded(thought: step.id)
        // A folded thought draws one line of it: the whole text is only put
        // into the label when it is open, or a stream copies it on every
        // token for a label nobody is looking at.
        if showsBody {
            updateScrollHeightLock()
            thoughtLabel.text = ChatThoughtTranslation.text(for: step.id, original: step.text)
            // A reader who has not scrolled away follows the newest words;
            // one who has keeps the place they were reading. A row rebuilt by
            // the list comes back to that place too.
            if ChatThoughtScroll.state(for: step.id)?.follows ?? true {
                pendingFollow = true
                scheduleFollow()
            } else if pendingOffset == nil, let saved = ChatThoughtScroll.state(for: step.id) {
                pendingOffset = saved.offset
            }
            setNeedsLayout()
        } else {
            updateScrollHeightLock()
        }
        shownTranslationRevision = ChatThoughtTranslation.revision(for: step.id)
        // Only a finished thought has something to translate, and only an
        // open one shows the button: a folded thought stays one line.
        translateRow.isHidden = !(showsBody && !step.role.isThinking && !step.text.isEmpty)
        updateTranslateButton()
        thoughtPanel.layer.removeAllAnimations()
        thoughtPanel.alpha = 1
        thoughtPanel.transform = .identity
        thoughtPanel.isHidden = !showsBody
        stack.setCustomSpacing(showsBody ? Style.bodySpacing : 0, after: line)
        if animated, showsBody, window != nil, !UIAccessibility.isReduceMotionEnabled {
            // as aimini unfolds a thought: the box fades in and settles
            thoughtPanel.alpha = 0
            thoughtPanel.transform = CGAffineTransform(translationX: 0, y: -6)
            UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut]) {
                self.thoughtPanel.alpha = 1
                self.thoughtPanel.transform = .identity
            }
        }
        // Folded, the line keeps the words the thought is writing after its
        // title, the newest at the trailing end, and rolls as more arrives.
        preview.isHidden = showsBody || step.text.isEmpty
        preview.running = step.role.isThinking
        preview.text = step.text
        updateAccessibility()
    }

    /// "Thinking…" while it thinks, then how long it thought.
    private static func title(for step: ChatMessage) -> String {
        guard case let .thinking(seconds, _) = step.role, let seconds else {
            return String(localized: "Thinking…")
        }
        return ChatMessage.workTitle(seconds: seconds, tools: 0)
    }

    /// The button's words say what a tap does: translate, wait, switch back
    /// to the original, or try again after a refusal.
    private func updateTranslateButton() {
        let state = ChatThoughtTranslation.state(for: step.id)
        let title: String
        let running = state?.running == true
        if running {
            title = String(localized: "Translating…")
        } else if state?.failed == true {
            title = String(localized: "Unable to Translate")
        } else if state?.showingOriginal == true {
            title = String(localized: "Show Translation")
        } else if state?.text.isEmpty == false {
            title = String(localized: "Show Original")
        } else {
            title = String(localized: "Translate")
        }
        var configuration = UIButton.Configuration.plain()
        configuration.image = UIImage(systemName: "character.bubble")
        configuration.imagePadding = 4
        configuration.contentInsets = .zero
        configuration.baseForegroundColor = .secondaryLabel
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .caption1)
        configuration.showsActivityIndicator = running
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = .preferredFont(forTextStyle: .caption1)
            return outgoing
        }
        configuration.attributedTitle = AttributedString(title)
        translateButton.configuration = configuration
        translateButton.isEnabled = !running
    }

    @objc dynamic private func translateTapped() {
        let id = step.id
        if ChatThoughtTranslation.state(for: id)?.running == true { return }
        if ChatThoughtTranslation.toggle(id) {
            applyTranslationUpdate()
            return
        }
        ChatThoughtTranslation.begin(id)
        applyTranslationUpdate()
        ThinkingTranslation.translate(
            step.text,
            onChunk: { [weak self] translated in
                ChatThoughtTranslation.setText(id, translated)
                guard let self, self.step.id == id else { return }
                self.applyTranslationUpdate()
            },
            onFinish: { [weak self] failed in
                ChatThoughtTranslation.finish(id, failed: failed)
                guard let self, self.step.id == id else { return }
                self.applyTranslationUpdate()
            },
        )
    }

    /// Updates the thought text and button in place as translation streams or
    /// toggles, without resizing the box or jumping the reader's scroll place.
    private func applyTranslationUpdate() {
        shownTranslationRevision = ChatThoughtTranslation.revision(for: step.id)
        updateTranslateButton()
        guard showsBody else { return }
        let currentOffset = thoughtScroll.contentOffset.y
        updateScrollHeightLock()
        thoughtLabel.text = ChatThoughtTranslation.text(for: step.id, original: step.text)
        thoughtScroll.layoutIfNeeded()
        let highest = max(0, thoughtScroll.contentSize.height - thoughtScroll.bounds.height)
        thoughtScroll.setContentOffset(CGPoint(x: 0, y: min(max(0, currentOffset), highest)), animated: false)
    }

    private var shouldLockScrollHeight: Bool {
        guard showsBody, let state = ChatThoughtTranslation.state(for: step.id) else { return false }
        return state.running || (!state.showingOriginal && !state.text.isEmpty)
    }

    /// Holds the scroll view at the height `step.text` takes at the current
    /// width while translating or showing a translation, so streaming chunks
    /// and switching languages never resize the thought box.
    private func updateScrollHeightLock() {
        guard shouldLockScrollHeight else {
            lockedHeightConstraint.isActive = false
            fitsHeightConstraint.isActive = true
            return
        }
        let width = thoughtScroll.bounds.width
        guard width > 0 else { return }
        Self.originalHeightProbe.font = thoughtLabel.font
        Self.originalHeightProbe.text = step.text
        let natural = Self.originalHeightProbe.sizeThatFits(
            CGSize(width: width, height: .greatestFiniteMagnitude),
        ).height
        lockedHeightConstraint.constant = min(natural, Style.blockHeightLimit)
        fitsHeightConstraint.isActive = false
        lockedHeightConstraint.isActive = true
    }

    /// Puts the box where it belongs after a layout: at its bottom while the
    /// reader follows the thought, back where they left it otherwise.
    override func layoutSubviews() {
        super.layoutSubviews()
        guard showsBody else { return }
        updateScrollHeightLock()
        let highest = max(0, thoughtScroll.contentSize.height - thoughtScroll.bounds.height)
        if pendingFollow {
            thoughtScroll.setContentOffset(CGPoint(x: 0, y: highest), animated: false)
            // A pass at no width measured nothing; the one that counts comes
            // at the row's real width.
            if thoughtScroll.bounds.width > 0 { pendingFollow = false }
        } else if let offset = pendingOffset {
            thoughtScroll.setContentOffset(CGPoint(x: 0, y: min(max(0, offset), highest)), animated: false)
            if thoughtScroll.bounds.width > 0 { pendingOffset = nil }
        }
    }

    /// Once the box has reached its cap, growing text no longer changes the
    /// row's height, so the row is not laid out again: the bottom is taken on
    /// the next runloop, after the label has its new height.
    private func scheduleFollow() {
        guard !followScheduled else { return }
        followScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.followScheduled = false
            guard self.showsBody, self.pendingFollow else { return }
            self.thoughtScroll.layoutIfNeeded()
            let highest = max(0, self.thoughtScroll.contentSize.height - self.thoughtScroll.bounds.height)
            self.thoughtScroll.setContentOffset(CGPoint(x: 0, y: highest), animated: false)
            if self.thoughtScroll.bounds.width > 0 { self.pendingFollow = false }
        }
    }

    /// The reader moved the box: they follow the newest words only while
    /// they are at its bottom, and a scroll up stops the auto-follow.
    private func thoughtScrolled(_ offset: CGFloat) {
        guard showsBody else { return }
        let highest = max(0, thoughtScroll.contentSize.height - thoughtScroll.bounds.height)
        ChatThoughtScroll.set(step.id, offset: offset, follows: offset >= highest - 4)
    }

    private func updateChevron(animated: Bool) {
        let turn = CGAffineTransform(rotationAngle: showsBody ? .pi / 2 : 0)
        guard animated, window != nil, !UIAccessibility.isReduceMotionEnabled else {
            chevron.transform = turn
            return
        }
        UIView.animate(withDuration: 0.2) { self.chevron.transform = turn }
    }

    /// Folded, the row is one stop that opens the thought; open, the line and
    /// the text are read on their own.
    private func updateAccessibility() {
        if showsBody {
            isAccessibilityElement = false
            line.isAccessibilityElement = true
            line.accessibilityLabel = titleLabel.text
            line.accessibilityTraits = .button
            line.accessibilityCustomActions = [
                UIAccessibilityCustomAction(name: String(localized: "Collapse")) { [weak self] _ in
                    self?.toggle()
                    return true
                },
            ]
            thoughtLabel.isAccessibilityElement = true
            thoughtLabel.accessibilityTraits = .staticText
        } else {
            isAccessibilityElement = true
            accessibilityLabel = titleLabel.text
            accessibilityValue = preview.isHidden ? nil : preview.shownText
            accessibilityTraits = .button
            line.isAccessibilityElement = false
            thoughtLabel.isAccessibilityElement = false
        }
    }

    override func accessibilityActivate() -> Bool {
        guard !showsBody else { return false }
        toggle()
        return true
    }

    @objc dynamic private func toggle() {
        ChatTraceExpansion.setExpanded(thought: step.id, !showsBody)
        configure(step, animated: true)
        updateChevron(animated: true)
        onToggle?()
    }
}


/// Where the reader left each open thought's box, and whether they are
/// following its newest words. A row the list rebuilds reads it back, so the
/// place survives the rebuild rather than jumping to the top.
enum ChatThoughtScroll {
    struct State {
        var offset: CGFloat
        var follows: Bool
    }

    private static var states: [UUID: State] = [:]
    private static var order: [UUID] = []
    private static let limit = 128

    static func state(for id: UUID) -> State? {
        states[id]
    }

    static func set(_ id: UUID, offset: CGFloat, follows: Bool) {
        if states[id] == nil {
            order.append(id)
        }
        states[id] = State(offset: offset, follows: follows)
        while order.count > limit, let oldest = order.first {
            order.removeFirst()
            states[oldest] = nil
        }
    }
}
