import LurosProtocol
import Foundation

/// A conversation row or an ordered entry in its summary's trace.
struct ChatMessage: Identifiable, Hashable {
    enum Role: Hashable {
        case user
        case assistant
        case thinking(seconds: Int?, tools: Int)
        case tool
        case approval(ApprovalDecision?)
        /// Where the reader's Compact… compacted the conversation; the
        /// row's text is the summary it goes on from, empty for a session
        /// that did not keep it.
        case compaction
        /// The header of a turn (`ChatTurnHeaderRow`): the run's state, said
        /// once for the whole turn rather than by each stretch inside it.
        /// `seconds` is how long the turn took, once it has ended.
        case turn(running: Bool, seconds: Int?)

        var isActivity: Bool {
            switch self {
            case .thinking, .tool: true
            default: false
            }
        }

        var isApproval: Bool {
            if case .approval = self {
                return true
            }
            return false
        }

        var needsApproval: Bool {
            if case .approval(nil) = self {
                return true
            }
            return false
        }

        var isThinking: Bool {
            if case .thinking(nil, _) = self {
                return true
            }
            return false
        }
    }

    var id: UUID
    var role: Role
    var text: String
    var detail = ""
    /// A tool row's call, by the name the model used (`AgentToolName`): which
    /// tool it is, for the symbol its line is drawn with.
    var tool: String?
    var trace: [ChatMessage] = []
    var attachments: [ComposerAttachment]
    /// A user message sent during a run that the run has not taken yet.
    var isQueued = false
    /// The requested delivery of durable input: queue or steer.
    var queueDelivery: String?
    /// A user message another conversation's agent sent: the line shown
    /// over the bubble naming that conversation.
    var sender: String?
    /// The message came from another conversation's agent, or is the host's
    /// report about one. It is shown as one quiet row that opens its text,
    /// not as a bubble of the reader's own.
    var isCooperating = false
    /// Only the currently running summary names the message it is processing.
    /// A queued message must not replace this until the model takes it.
    var processingSource: String?
    /// A tool row's call, and on a running summary its newest call, for the
    /// line under the summary.
    var banner: ToolCallBanner?
    /// A tool row whose result has not come back yet.
    var awaitsResult = false
    /// What a running summary says of a model request that failed, while
    /// nothing has come of it yet.
    enum Recovery: Hashable {
        /// It failed with no route to the network and waits for one (the
        /// session's `waitingForNetwork`).
        case waitingForNetwork
        /// It is being made again (the session's `reconnecting`).
        case reconnecting
    }

    /// On the running summary, the failed model request it waits on.
    var recovery: Recovery?
    /// An error the session recorded, shown as one rather than as a reply
    /// (`ChatFailureRow`); `text` keeps the words it came with.
    var failure: ChatFailure?
    /// A custom rich HTML card emitted by a Luros JS plugin (`ChatPluginCardRow`).
    var pluginCard: PluginChatCard?
    /// On the turn's latest summary while the run goes, the output tokens
    /// the run has received so far (the session's `received`); nil before
    /// the first count, once the run has ended, and for a session older
    /// than the count.
    var receivedTokens: Int?
    /// The summary's count belongs to a reply the run is writing after it:
    /// the figure settles in half a second, not five (`TokenClimb`).
    var receivedSettles = false
    /// An approval of a command that runs as root (`ApprovalCardText`):
    /// the card says so, and Approve checks the device owner first.
    var runsAsRoot = false
    var approvalSections: [ApprovalCardText.Section] = []
    /// An approval whose card offers a note field: a run mode switch, where
    /// what the reader adds goes to the agent with their answer
    /// (`AgentApproveRequest.note`).
    var allowsNote = false
    /// An approval that is a question the agent asked
    /// (`luros_question_ask`): the card offers its options instead of
    /// Approve and Deny, and the decision sends the answer.
    var question: AgentQuestion?
    /// When the reader sent it: a user message's, for the line under it.
    var sentAt: Date?
    /// Text the model wrote (`text`, `message`), not an error or a tool's
    /// images: the rows a reply's menu acts on.
    var isReply = false
    /// The turn this row belongs to, by the id of the message that began it:
    /// a user message's own, and a reply's. Every turn has one, a turn
    /// another conversation began included — its header and the rows under
    /// it hang on it, so a turn without one drew no header at all.
    var turnMessageID: UUID?
    /// The reader's message Edit, Delete and Rewind name. Nil for a turn
    /// another conversation began: those changes act on a message carrying
    /// the text the reader typed, and a delivered report has none, so the
    /// history operation refuses it. What needs no message — Copy Text, and
    /// the turn to fork through — is offered there instead.
    var historyMessageID: UUID?
    /// A user message whose run saved the code first: Checkpoint & Rewind
    /// can put it back.
    var hasCheckpoint = false
    /// On a turn's last reply: what the turn cost and how long it took.
    var turnStats: ChatTurnStats?
    /// The conversation's newest reply, while no run goes: Copy and More
    /// under it.
    var offersActions = false
    /// A reply the reader deleted (`replyDeleted`): left out of the rows
    /// shown.
    var isRemoved = false
    /// A summary a folded turn draws for its whole process: the row shows its
    /// line and the call it is on, and none of the steps under them — they are
    /// what opening the turn's header is for.
    var foldsProcessSteps = false
    /// Adjacent process segments share one boundary inset, not two.
    var activityJoinsPrevious = false
    /// On a running turn's header, folded or expanded: the output tokens
    /// received so far, and whether the run is writing a reply so the count
    /// settles sooner (`receivedSettles`).
    var headerReceivedTokens: Int?
    var headerReceivedSettles = false

    /// What a summary's title line says: a stretch still going names the run
    /// and what it waits on, a finished one names what it did. aimini titles
    /// a group of calls the same way, and no stretch calls itself finished
    /// while the turn still works — one turn is not two processes, one
    /// finished and one running, with a reply between them.
    var activityTitle: String {
        guard case let .thinking(seconds, _) = role else { return text }
        // An unfinished summary counts only the calls still running; between
        // them the model is at work again, so it reads "Thinking…", or
        // "Waiting for Network…" while a failed request waits for a route,
        // or "Reconnecting…" while one is made again.
        guard let seconds else {
            switch recovery {
            case .waitingForNetwork: return String(localized: "Waiting for Network…")
            case .reconnecting: return String(localized: "Reconnecting…")
            case nil: break
            }
            let running = runningTools
            guard running > 0 else { return String(localized: "Thinking…") }
            return running == 1
                ? String(localized: "Executing tool…")
                : String(localized: "Executing \(running) tools…")
        }
        // A finished stretch says nothing of its own: what it thought and
        // called is in its steps, and a count of them reads better there than
        // over them.
        return ""
    }

    /// What a stretch of a run did, in aimini's words: "Thought for 3
    /// seconds and called 2 tools", and the shorter forms of it. A turn's
    /// header says the same of the whole turn while it runs.
    static func workTitle(seconds: Int, tools: Int) -> String {
        if seconds <= 0 {
            guard tools > 0 else { return "" }
            return tools == 1 ? String(localized: "Called 1 tool") : String(localized: "Called \(tools) tools")
        }
        if tools <= 0 {
            return seconds == 1
                ? String(localized: "Thought for 1 second")
                : String(localized: "Thought for \(seconds) seconds")
        }
        if seconds == 1 {
            return tools == 1
                ? String(localized: "Thought for 1 second and called 1 tool")
                : String(localized: "Thought for 1 second and called \(tools) tools")
        }
        return tools == 1
            ? String(localized: "Thought for \(seconds) seconds and called 1 tool")
            : String(localized: "Thought for \(seconds) seconds and called \(tools) tools")
    }

    /// The calls this summary's trace is still waiting on.
    var runningTools: Int {
        trace.count(where: { $0.role == .tool && $0.awaitsResult })
    }

    var approvalTitle: String {
        text.components(separatedBy: "\n\n").first ?? ""
    }

    var approvalDetail: String {
        text.components(separatedBy: "\n\n").dropFirst().joined(separator: "\n\n")
    }

    init(id: UUID = UUID(), role: Role, text: String, attachments: [ComposerAttachment] = []) {
        self.id = id
        self.role = role
        self.text = text
        self.attachments = attachments
    }
}

/// The identity and content a step draws. Strings are copy-on-write; keeping
/// them here distinguishes equal-length edits and different line wrapping.
/// A byte count alone let unrelated steps reuse each other's measured height.
struct ChatMessageShape: Hashable {
    let id: UUID
    let role: ChatMessage.Role
    let text: String
    let detail: String
    let tool: String?
    let banner: ToolCallBanner?
    let awaitsResult: Bool

    init(_ message: ChatMessage) {
        id = message.id
        role = message.role
        text = message.text
        detail = message.detail
        tool = message.tool
        banner = message.banner
        awaitsResult = message.awaitsResult
    }
}

/// The height measured for each step a row draws, by step.
///
/// A row asks for its height on every layout pass, and a step is expensive to
/// measure: one opened call, or a thought still being written, lays text out.
/// `Stamp` is everything the height depends on — the shape, whether the step
/// is open, the width, the text size — and a step whose stamp is unchanged
/// answers from here without being laid out again. Fitting a whole stack of
/// steps to answer for one of them is what made opening a call cost its run.
struct ChatStepHeights<Stamp: Equatable> {
    private struct Entry {
        var stamp: Stamp
        var height: CGFloat
    }

    /// Past this many the cache starts again: it holds the steps of the runs
    /// being read, and their text with them.
    private let capacity: Int
    private var entries: [UUID: Entry] = [:]

    init(capacity: Int = 1024) {
        self.capacity = capacity
    }

    var count: Int { entries.count }

    /// The height `id` was measured at in `stamp`, measuring it now when the
    /// stamp a step is in is not the one it was measured in.
    mutating func height(for id: UUID, stamp: Stamp, measure: () -> CGFloat) -> CGFloat {
        if let entry = entries[id], entry.stamp == stamp { return entry.height }
        let height = measure()
        if entries.count >= capacity, entries[id] == nil {
            entries.removeAll(keepingCapacity: true)
        }
        entries[id] = Entry(stamp: stamp, height: height)
        return height
    }

    /// Steps are identified by ids that are never reused, so a step that is
    /// gone costs its entry only until the cap clears them.
    mutating func forget() {
        entries.removeAll(keepingCapacity: true)
    }
}

/// Which rows a list already showing some rows has to be given again to show
/// the next ones.
enum ChatRowDelta {
    /// The rows that differ, when each of them can be handed to the list on
    /// its own (`ListView.update(_:)`), or nil when the list has to diff: a
    /// row came, went or moved, or more rows changed than updating them one
    /// at a time is worth.
    ///
    /// A run's last row changes on every event of it, and the list's general
    /// path diffs and lays the whole list out again for that. Only the two
    /// ends are walked: a stream changes the end of a run, and a change
    /// anywhere else is rare enough to take the general path.
    static func changed(_ shown: [ChatMessage], _ next: [ChatMessage], limit: Int = 4) -> [Int]? {
        guard shown.count == next.count else { return nil }
        guard !next.isEmpty else { return [] }
        for index in next.indices where shown[index].id != next[index].id {
            return nil
        }
        var head = 0
        while head < next.count, shown[head] == next[head] {
            head += 1
        }
        guard head < next.count else { return [] }
        var tail = next.count - 1
        while tail > head, shown[tail] == next[tail] {
            tail -= 1
        }
        guard tail - head + 1 <= limit else { return nil }
        return Array(head ... tail)
    }
}

/// What one turn of the conversation cost, as the provider counted it
/// (the `usage` of each reply in it, summed), and how long it ran.
struct ChatTurnStats: Hashable {
    /// Read fresh, not from the provider's prompt cache.
    var inputTokens = 0
    var outputTokens = 0
    var cacheReadTokens = 0
    var cacheWriteTokens = 0
    /// From the message to the turn's end; nil while it has not ended.
    var seconds: Int?

    /// Everything the model read: fresh, from the cache and into it.
    var promptTokens: Int {
        inputTokens + cacheReadTokens + cacheWriteTokens
    }

    /// The share of what it read that came from the cache, 0 ... 1; nil
    /// when nothing did.
    var cacheHitRate: Double? {
        guard promptTokens > 0, cacheReadTokens > 0 else { return nil }
        return min(1, Double(cacheReadTokens) / Double(promptTokens))
    }

    var hasTokens: Bool {
        promptTokens > 0 || outputTokens > 0
    }
}
