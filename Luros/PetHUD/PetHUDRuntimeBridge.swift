import CAppXPC
import Foundation
import LurosCore
import LurosProtocol

/// Mirrors foreground `ChatRuntime` conversations into `pet-state.json` so the
/// pet HUD stays responsive in real time even when running without the daemon.
///
/// Streaming fires `chatsChanged()` on every batch. Each conversation's state
/// is maintained incrementally from the last event count scanned so a long
/// transcript is never re-parsed from index 0 on the main thread.
@MainActor
final class PetHUDRuntimeBridge {
    static let shared = PetHUDRuntimeBridge()

    private struct IncrementalState {
        var scannedCount: Int = 0
        var waiting: [PetHUDPendingApproval] = []
        var activeTools: [(id: String, name: String, text: String)] = []
        var stickyToolMood: PetHUDMood?
        var stickyToolTitle: String?
        var stickyToolBanner: String?
        var thinking: String = ""
        var messageText: String = ""
        var lastCompletedReply: String?
        var lastError: String?
        var recoveryTitle: String?
        var recoveryMarquee: String?
        var turnOpen: Bool = false
        var failed: Bool = false
        var lastEventAt: Double = 0

        var lastIsWorking: Bool = false
        var lastTitle: String = ""
        var lastProjectName: String?
        var lastSessionID: String = ""
        var cachedSnapshot: PetHUDSessionState?
    }

    private struct EventActivity {
        var count = 0
        var newest = Date.distantPast
    }

    private struct Publication: Equatable, Sendable {
        let states: [PetHUDSessionState]
        let replayingIDs: Set<String>
        let inactiveOutsideSnapshot: [String: Double]
    }

    private weak var runtime: ChatRuntime?
    private var projectNames: [String: String] = [:]
    private var cache: [UUID: IncrementalState] = [:]
    private var eventActivity: [UUID: EventActivity] = [:]
    private var desiredPublication: Publication?
    private var published: Publication?
    private var writing = false
    private var retryScheduled = false
    private var retryDelay: TimeInterval = 0.25
    private var isScheduled = false
    private var lastLook = Date.distantPast
    private let writer = DispatchQueue(label: "com.fluoxetine.luros.pethud.writer", qos: .utility)

    private init() {
        NotificationCenter.default.addObserver(
            forName: .lurosProjectsChanged,
            object: nil,
            queue: .main,
        ) { _ in
            MainActor.assumeIsolated { PetHUDRuntimeBridge.shared.reloadProjectNames() }
        }
    }

    func attach(_ runtime: ChatRuntime) {
        self.runtime = runtime
        reloadProjectNames()
        chatsChanged()
    }

    func chatsChanged() {
        guard !isScheduled else { return }
        isScheduled = true
        let delay = max(0, 0.25 - Date().timeIntervalSince(lastLook))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.isScheduled = false
            self.lastLook = Date()
            self.publish()
        }
    }

    private func reloadProjectNames() {
        Task {
            guard let projects = try? await ProjectSummary.load() else { return }
            let names = Dictionary(projects.map { ($0.name, $0.displayTitle) }) { first, _ in first }
            guard names != projectNames else { return }
            projectNames = names
            chatsChanged()
        }
    }

    private func publish() {
        guard let runtime, runtime.isReconciled else { return }
        cache = cache.filter { runtime.records[$0.key] != nil }
        eventActivity = eventActivity.filter { runtime.records[$0.key] != nil }

        var activeCount = 0
        var replayingIDs = Set<String>()
        var inactive: [String: Double] = [:]
        var ranked: [(record: ChatRecord, id: String, updatedAt: Double)] = []
        for record in runtime.records.values {
            if record.summary.isWorking { activeCount += 1 }
            let id = record.sessionID ?? record.summary.id.uuidString
            if record.replay != nil {
                replayingIDs.insert(id)
            } else if record.isListedInWidgets {
                let updatedAt = activityTime(for: record)
                ranked.append((record, id, updatedAt))
                if !record.summary.isWorking {
                    inactive[id] = max(inactive[id] ?? updatedAt, updatedAt)
                }
            }
        }

        PetHUDController.shared.handleActiveWorkCountChanged(activeCount)

        // Rank by the same timestamp the HUD sees. A turn may finish long
        // after the reader last interacted with its conversation.
        ranked.sort { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.id < rhs.id
        }
        let states = ranked.prefix(16).map { item in
            inactive.removeValue(forKey: item.id)
            let project = item.record.summary.projectName.map { projectNames[$0] ?? $0 }
            return sessionState(for: item.record, projectName: project, updatedAt: item.updatedAt)
        }
        desiredPublication = Publication(states: states, replayingIDs: replayingIDs, inactiveOutsideSnapshot: inactive)
        startWriteIfNeeded(refreshReplay: !replayingIDs.isEmpty)
    }

    private func activityTime(for record: ChatRecord) -> Double {
        let key = record.summary.id
        let events = record.events
        var activity = eventActivity[key] ?? EventActivity()
        if activity.count > events.count {
            activity = EventActivity()
            eventActivity[key] = activity
        }
        if activity.count < events.count {
            // Only look at timestamps; derive mood and excerpts for the
            // chosen sessions alone. Subsequent looks read only new dates.
            for event in events[activity.count...] {
                activity.newest = max(activity.newest, event.time)
            }
            activity.count = events.count
            eventActivity[key] = activity
        }
        return max(record.summary.lastInteraction, activity.newest).timeIntervalSince1970
    }

    private func startWriteIfNeeded(refreshReplay: Bool = false) {
        guard !writing, !retryScheduled, let publication = desiredPublication,
              publication != published || refreshReplay else { return }
        writing = true
        let url = DataFolder.app.root.appendingPathComponent(PetHUDPaths.stateFileName)
        let now = Date().timeIntervalSince1970
        writer.async { [weak self] in
            let success = Self.write(publication, to: url, now: now)
            DispatchQueue.main.async { [weak self] in
                self?.writeFinished(publication, success: success)
            }
        }
    }

    private func writeFinished(_ publication: Publication, success: Bool) {
        writing = false
        if success {
            published = publication
            retryDelay = 0.25
            startWriteIfNeeded()
        } else {
            // Retry even if the last event was terminal and no more changes
            // arrive. A queued retry always writes the newest desired state.
            published = nil
            retryScheduled = true
            let delay = retryDelay
            retryDelay = min(8, retryDelay * 2)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                self.retryScheduled = false
                self.startWriteIfNeeded()
            }
        }
    }

    private nonisolated static func write(_ publication: Publication, to url: URL, now: Double) -> Bool {
        // Merge with any newer background updates written by `lurosd-session`.
        var mergedByID = Dictionary(publication.states.map { ($0.id, $0) }) { first, _ in first }
        // persisted-read: pet-state.json is transient live telemetry; unreadable data is simply overwritten.
        if let existingData = try? Data(contentsOf: url),
           let existing = try? JSONDecoder().decode(PetHUDStateSnapshot.self, from: existingData)
        {
            for bg in existing.sessions {
                if publication.replayingIDs.contains(bg.id) {
                    mergedByID[bg.id] = bg
                } else if let local = mergedByID[bg.id] {
                    if bg.updatedAt > local.updatedAt + 0.3 {
                        mergedByID[bg.id] = bg
                    }
                } else if bg.isWorking || bg.waitingApproval {
                    // A known terminal state outside the top 16 must still
                    // displace its previous working or waiting state on disk.
                    if let inactiveAt = publication.inactiveOutsideSnapshot[bg.id], bg.updatedAt <= inactiveAt {
                        continue
                    }
                    mergedByID[bg.id] = bg
                }
            }
        }

        let ordered = mergedByID.values.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.id < rhs.id
        }
        let snapshot = PetHUDStateSnapshot(updatedAt: now, sessions: Array(ordered.prefix(16)))
        do {
            let encoded = try JSONEncoder().encode(snapshot)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoded.write(to: url, options: .atomic)
            _ = app_notify_post(PetHUDPaths.stateChangedNotification)
            return true
        } catch {
            return false
        }
    }

    private func sessionState(for record: ChatRecord, projectName: String?, updatedAt: Double) -> PetHUDSessionState {
        let key = record.summary.id
        let isWorking = record.summary.isWorking
        let title = String(record.summary.displayTitle.prefix(80))
        let id = record.sessionID ?? key.uuidString
        let events = record.events

        var state = cache[key] ?? IncrementalState()
        var dirty = state.cachedSnapshot == nil
            || state.lastIsWorking != isWorking
            || state.lastTitle != title
            || state.lastProjectName != projectName
            || state.lastSessionID != id
            || state.lastEventAt != updatedAt

        if state.scannedCount > events.count {
            state = IncrementalState()
            dirty = true
        }
        state.lastEventAt = updatedAt

        if state.scannedCount < events.count {
            let cold = state.scannedCount == 0
            let start = cold ? Self.coldScanStart(in: events) : state.scannedCount
            Self.consume(events[start...], into: &state)
            if cold, state.lastCompletedReply == nil {
                state.lastCompletedReply = Self.replyBefore(start, in: events)
            }
            state.scannedCount = events.count
            dirty = true
        }

        if !dirty, let cached = state.cachedSnapshot {
            return cached
        }

        let snapshot = Self.buildSnapshot(
            from: state,
            id: id,
            title: title,
            projectName: projectName,
            isWorking: isWorking
        )
        state.lastIsWorking = isWorking
        state.lastTitle = title
        state.lastProjectName = projectName
        state.lastSessionID = id
        state.cachedSnapshot = snapshot
        cache[key] = state
        return snapshot
    }

    /// Cold-start scan begins at the second-to-last `prompt` so a 50,000-event
    /// conversation still recovers the current turn and `lastCompletedReply`
    /// without parsing its entire archived history on the main thread.
    private static func coldScanStart(in events: [TaskEvent]) -> Int {
        var promptsSeen = 0
        var index = events.count - 1
        while index >= 0 {
            if events[index].kind == "prompt" {
                promptsSeen += 1
                if promptsSeen >= 2 {
                    return index
                }
            }
            index -= 1
        }
        return 0
    }

    /// Find the latest reply in the skipped prefix. Only replay its own
    /// chunks, not the old tools, approvals or reasoning between them.
    private static func replyBefore(_ end: Int, in events: [TaskEvent]) -> String? {
        guard let last = events[..<end].lastIndex(where: { replyChunk($0) != nil }) else { return nil }
        var start = last
        while start > 0, replyChunk(events[start])?.isDelta != false {
            let previous = events[start - 1]
            switch previous.kind {
            case "prompt", "steer", "messageStarted", "messageDiscarded", "finished":
                break
            case TaskEvent.stateKind where previous.payload?["state"]?.stringValue.flatMap(TaskState.init(rawValue:))?.isTerminal == true:
                break
            default:
                start -= 1
                continue
            }
            break
        }
        var text = ""
        for event in events[start...last] {
            if let chunk = replyChunk(event) {
                text = appendReply(chunk, to: text)
            }
        }
        return text
    }

    private static func replyChunk(_ event: TaskEvent) -> (text: String, isDelta: Bool)? {
        guard event.kind == "text" || event.kind == "message",
              let text = event.payload?["text"]?.stringValue ?? event.payload?["delta"]?.stringValue,
              !text.isEmpty else { return nil }
        return (text, event.kind == "text" || event.payload?["delta"]?.stringValue != nil)
    }

    private static func appendReply(_ chunk: (text: String, isDelta: Bool), to current: String) -> String {
        compact(chunk.isDelta ? current + chunk.text : chunk.text, tail: true, maxChars: 220)
    }

    private static func consume(_ slice: ArraySlice<TaskEvent>, into state: inout IncrementalState) {
        for event in slice {
            let payload = event.payload

            switch event.kind {
            case "prompt", "steer", "messageStarted":
                state.turnOpen = true
                state.failed = false
                state.lastError = nil
                state.recoveryTitle = nil
                state.recoveryMarquee = nil
                state.thinking = ""
                state.messageText = ""
                state.activeTools.removeAll()
                state.stickyToolMood = nil
                state.stickyToolTitle = nil
                state.stickyToolBanner = nil
                state.waiting.removeAll()
            case "messageDiscarded":
                state.messageText = ""
            case "thinking":
                if let delta = payload?["text"]?.stringValue ?? payload?["delta"]?.stringValue, !delta.isEmpty {
                    state.thinking = compact(state.thinking + delta, tail: true, maxChars: 220)
                }
                state.stickyToolMood = nil
                state.stickyToolTitle = nil
                state.stickyToolBanner = nil
                state.recoveryTitle = nil
            case "text", "message":
                if let chunk = replyChunk(event) {
                    state.messageText = appendReply(chunk, to: state.messageText)
                    state.lastCompletedReply = state.messageText
                }
                state.stickyToolMood = nil
                state.stickyToolTitle = nil
                state.stickyToolBanner = nil
                state.recoveryTitle = nil
            case "toolCallPreparing":
                let tool = payload?["tool"]?.stringValue ?? ""
                if !tool.isEmpty {
                    let canonical = AgentToolName.canonical(tool)?.rawValue ?? tool
                    state.stickyToolMood = isFileEditTool(tool) ? .typing : .toolUse
                    state.stickyToolTitle = "Executing tool…"
                    state.stickyToolBanner = canonical
                }
                state.recoveryTitle = nil
            case "toolCall":
                let id = payload?["id"]?.stringValue ?? UUID().uuidString
                let tool = payload?["tool"]?.stringValue ?? "tool"
                let banner = ToolCallBanner(tool: tool, arguments: payload?["arguments"]?.stringValue, title: tool)
                let label = banner.file.map { "\(banner.reason) · \($0)" } ?? banner.reason
                state.activeTools.removeAll { $0.id == id }
                state.activeTools.append((id, tool, label))
                state.stickyToolMood = state.activeTools.count > 1 ? .waitingTool : (isFileEditTool(tool) ? .typing : .toolUse)
                state.stickyToolTitle = state.activeTools.count == 1 ? "Executing tool…" : "Executing \(state.activeTools.count) tools…"
                state.stickyToolBanner = label
                state.recoveryTitle = nil
            case "toolResult":
                let id = payload?["id"]?.stringValue
                if let id, let idx = state.activeTools.firstIndex(where: { $0.id == id }) {
                    let entry = state.activeTools.remove(at: idx)
                    let output = payload?["output"]?.stringValue ?? ""
                    if let change = ToolCallBanner.lineChange(in: output) {
                        state.stickyToolBanner = "\(entry.text) +\(change.added) -\(change.removed)"
                    } else {
                        state.stickyToolBanner = entry.text
                    }
                } else if !state.activeTools.isEmpty {
                    state.activeTools.removeLast()
                }
            case "approvalRequested":
                if payload?["approvalID"]?.stringValue != nil {
                    let parsed = PetHUDApprovalParser.parse(from: payload)
                    state.waiting.removeAll { $0.id == parsed.id }
                    state.waiting.append(parsed)
                }
            case "approvalResolved":
                let id = payload?["approvalID"]?.stringValue
                state.waiting.removeAll { $0.id == id }
            case "reconnecting":
                state.stickyToolMood = nil
                state.stickyToolTitle = nil
                state.stickyToolBanner = nil
                state.recoveryTitle = "Reconnecting…"
                state.recoveryMarquee = "Reconnecting to model…"
            case "waitingForNetwork":
                state.stickyToolMood = nil
                state.stickyToolTitle = nil
                state.stickyToolBanner = nil
                state.recoveryTitle = "Waiting for Network…"
                state.recoveryMarquee = "Waiting for Network…"
            case "error":
                if let msg = payload?["message"]?.stringValue, !msg.isEmpty {
                    state.lastError = compact(msg, tail: false, maxChars: 160)
                }
            case "finished":
                state.failed = payload?["reason"]?.stringValue == "failed"
                state.turnOpen = false
                state.thinking = ""
                state.messageText = ""
                state.activeTools.removeAll()
                state.stickyToolMood = nil
                state.stickyToolTitle = nil
                state.stickyToolBanner = nil
                state.waiting.removeAll()
            case TaskEvent.stateKind:
                if let taskState = payload?["state"]?.stringValue.flatMap(TaskState.init(rawValue:)), taskState.isTerminal {
                    if state.turnOpen, taskState == .failed || taskState == .interrupted {
                        state.failed = true
                    }
                    state.turnOpen = false
                    state.thinking = ""
                    state.messageText = ""
                    state.activeTools.removeAll()
                    state.stickyToolMood = nil
                    state.stickyToolTitle = nil
                    state.stickyToolBanner = nil
                    state.waiting.removeAll()
                }
            default:
                break
            }
        }
    }

    private static func buildSnapshot(
        from state: IncrementalState,
        id: String,
        title: String,
        projectName: String?,
        isWorking: Bool
    ) -> PetHUDSessionState {
        let hasWaiting = isWorking && !state.waiting.isEmpty

        let mood: PetHUDMood
        let activityTitle: String
        let marquee: String
        var completedAt: Double?

        if isWorking {
            if let approval = state.waiting.last {
                mood = .needsInput
                if let question = approval.questionText {
                    activityTitle = "Question"
                    marquee = question
                } else {
                    activityTitle = approval.tool.isEmpty ? "Approval Required" : "Approval: \(approval.tool)"
                    marquee = approval.detail.isEmpty ? (approval.tool.isEmpty ? "Waiting for approval" : approval.tool) : approval.detail
                }
            } else if let rTitle = state.recoveryTitle {
                mood = .retrying
                activityTitle = rTitle
                marquee = state.recoveryMarquee ?? title
            } else if !state.activeTools.isEmpty {
                let latest = state.activeTools.last!
                mood = state.activeTools.count > 1 ? .waitingTool : (isFileEditTool(latest.name) ? .typing : .toolUse)
                activityTitle = state.activeTools.count == 1 ? "Executing tool…" : "Executing \(state.activeTools.count) tools…"
                marquee = latest.text
            } else if let stickyMood = state.stickyToolMood {
                mood = stickyMood
                activityTitle = state.stickyToolTitle ?? "Executing tool…"
                marquee = state.stickyToolBanner ?? title
            } else if !state.messageText.isEmpty {
                mood = .happy
                activityTitle = "Replying…"
                marquee = state.messageText
            } else {
                mood = .thinking
                activityTitle = "Thinking…"
                marquee = state.thinking.isEmpty ? title : state.thinking
            }
        } else if state.failed {
            mood = .sad
            activityTitle = "Failed"
            marquee = state.lastError ?? "Turn failed"
        } else {
            mood = .idle
            activityTitle = "Done"
            let reply = state.lastCompletedReply ?? ""
            marquee = reply.isEmpty ? title : reply
            completedAt = state.lastEventAt
        }

        return PetHUDSessionState(
            id: id,
            title: title,
            project: projectName,
            mood: mood,
            activityTitle: activityTitle,
            marqueeText: marquee,
            runningTools: state.activeTools.count,
            waitingApproval: hasWaiting,
            isWorking: isWorking,
            isFailed: !isWorking && state.failed,
            completedAt: completedAt,
            updatedAt: state.lastEventAt,
            pendingApproval: hasWaiting ? state.waiting.last : nil
        )
    }

    private static func isFileEditTool(_ raw: String) -> Bool {
        guard let tool = AgentToolName.canonical(raw) else { return false }
        return tool == .fileEdit || tool == .fileWrite || tool == .fileCreate
    }

    private static func compact(_ raw: String, tail: Bool, maxChars: Int) -> String {
        let squashed = raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard squashed.count > maxChars else { return squashed }
        return tail ? String(squashed.suffix(maxChars)) : String(squashed.prefix(maxChars - 1)) + "…"
    }
}
