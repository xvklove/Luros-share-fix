import CAppXPC
import Darwin
import Foundation
import LurosCore
import LurosProtocol

/// Aggregates live agent session events inside `lurosd-session` and writes
/// `~/Documents/com.fluoxetine.luros/pet-state.json` atomically so the desktop
/// pet HUD stays updated even when the main app is suspended in the background.
actor PetHUDStateTracker {
    private struct MutableSession {
        var id: String
        var title: String
        var project: String?
        var mood: PetHUDMood = .idle
        var activityTitle: String = "Idle"
        var marqueeText: String = ""
        var thinkingExcerpt: String = ""
        var messageExcerpt: String = ""
        var activeTools: [(id: String, name: String, banner: String)] = []
        var stickyToolMood: PetHUDMood?
        var stickyToolTitle: String?
        var stickyToolBanner: String?
        var waitingApprovals: [PetHUDPendingApproval] = []
        var isWorking: Bool = false
        var isFailed: Bool = false
        var lastError: String?
        var completedAt: Double?
        var updatedAt: Double = Date().timeIntervalSince1970

        func snapshot() -> PetHUDSessionState {
            PetHUDSessionState(
                id: id,
                title: title,
                project: project,
                mood: mood,
                activityTitle: activityTitle,
                marqueeText: marqueeText,
                runningTools: activeTools.count,
                waitingApproval: !waitingApprovals.isEmpty,
                isWorking: isWorking,
                isFailed: isFailed,
                completedAt: completedAt,
                updatedAt: updatedAt,
                pendingApproval: waitingApprovals.last
            )
        }
    }

    private let stateURL: URL
    private let dataRoot: URL
    private var sessions: [String: MutableSession] = [:]
    private var flushTask: Task<Void, Never>?
    private var flushDeadline: TimeInterval?
    private var lastWriteTime: TimeInterval = 0
    private static let throttleInterval: TimeInterval = 0.2
    private static let streamingInterval: TimeInterval = 0.5
    private static let maxTrackedSessions = 16

    init(root: URL) {
        self.dataRoot = root
        self.stateURL = root.appendingPathComponent(PetHUDPaths.stateFileName)
    }

    func retitled(session: String, title: String) async {
        guard var current = sessions[session] else { return }
        current.title = title
        current.updatedAt = Date().timeIntervalSince1970
        sessions[session] = current
        scheduleFlush(immediate: false)
    }

    func workerExited(session: String) async {
        guard var current = sessions[session] else { return }
        if current.isWorking || !current.waitingApprovals.isEmpty {
            current.isWorking = false
            current.waitingApprovals.removeAll()
            current.activeTools.removeAll()
            current.mood = .idle
            current.activityTitle = "Idle"
            current.updatedAt = Date().timeIntervalSince1970
            sessions[session] = current
            scheduleFlush(immediate: true)
        }
    }

    func relayed(_ record: TaskRegistry.Record, kind: String, payload: JSONValue?) async {
        guard record.kind == .agent, let sessionID = record.ownerKey else { return }
        guard payload?["historical"]?.boolValue != true else { return }
        let now = Date().timeIntervalSince1970
        var session = await ensureSession(sessionID, existing: sessions[sessionID], now: now)

        let previousMood = session.mood
        let wasWorking = session.isWorking
        var immediate = false
        switch kind {
        case "prompt", "steer", "messageStarted":
            session.isWorking = true
            session.isFailed = false
            session.lastError = nil
            session.completedAt = nil
            session.thinkingExcerpt = ""
            session.messageExcerpt = ""
            session.activeTools.removeAll()
            session.stickyToolMood = nil
            session.stickyToolTitle = nil
            session.stickyToolBanner = nil
            session.waitingApprovals.removeAll()
            session.mood = .thinking
            session.activityTitle = "Thinking…"
            if let prompt = payload?["text"]?.stringValue {
                let compact = Self.compactExcerpt(prompt, tail: false, maxChars: 140)
                if !compact.isEmpty {
                    session.marqueeText = compact
                }
            }
            immediate = true

        case "messageDiscarded":
            session.messageExcerpt = ""
            if session.isWorking {
                Self.refreshPresentation(&session)
            }

        case "thinking":
            if let delta = payload?["text"]?.stringValue ?? payload?["delta"]?.stringValue, !delta.isEmpty {
                session.stickyToolMood = nil
                session.stickyToolTitle = nil
                session.stickyToolBanner = nil
                session.thinkingExcerpt = Self.appendStream(session.thinkingExcerpt, chunk: delta)
                session.isWorking = true
                Self.refreshPresentation(&session)
            }

        case "text", "message":
            if let text = payload?["text"]?.stringValue ?? payload?["delta"]?.stringValue, !text.isEmpty {
                session.stickyToolMood = nil
                session.stickyToolTitle = nil
                session.stickyToolBanner = nil
                let isDelta = (payload?["delta"]?.stringValue != nil) || kind == "text"
                if isDelta {
                    session.messageExcerpt = Self.appendStream(session.messageExcerpt, chunk: text)
                } else {
                    session.messageExcerpt = Self.compactExcerpt(text, tail: true, maxChars: 220)
                }
                if !session.isWorking && kind == "message" {
                    // Final message update on turn wrap-up keeps the summary visible.
                    session.marqueeText = session.messageExcerpt
                } else {
                    session.isWorking = true
                    Self.refreshPresentation(&session)
                }
            }

        case "toolCallPreparing":
            session.isWorking = true
            let tool = payload?["tool"]?.stringValue ?? ""
            if !tool.isEmpty {
                let toolMood: PetHUDMood = Self.isFileEditTool(tool) ? .typing : .toolUse
                let canonical = AgentToolName.canonical(tool)?.rawValue ?? tool
                session.stickyToolMood = toolMood
                session.stickyToolTitle = "Executing tool…"
                session.stickyToolBanner = canonical
                session.mood = toolMood
                session.activityTitle = "Executing tool…"
                session.marqueeText = canonical
            }
            immediate = true

        case "toolCall":
            session.isWorking = true
            let id = payload?["id"]?.stringValue ?? UUID().uuidString
            let tool = payload?["tool"]?.stringValue ?? "tool"
            let banner = Self.toolBannerText(tool: tool, arguments: payload?["arguments"]?.stringValue)
            session.activeTools.removeAll { $0.id == id }
            session.activeTools.append((id: id, name: tool, banner: banner))
            let toolMood: PetHUDMood = session.activeTools.count > 1
                ? .waitingTool
                : (Self.isFileEditTool(tool) ? .typing : .toolUse)
            session.stickyToolMood = toolMood
            session.stickyToolTitle = session.activeTools.count == 1
                ? "Executing tool…"
                : "Executing \(session.activeTools.count) tools…"
            session.stickyToolBanner = banner
            Self.refreshPresentation(&session)
            immediate = true

        case "toolResult":
            let id = payload?["id"]?.stringValue
            if let id, let idx = session.activeTools.firstIndex(where: { $0.id == id }) {
                let entry = session.activeTools.remove(at: idx)
                let output = payload?["output"]?.stringValue ?? ""
                if let change = Self.lineChangeSuffix(in: output) {
                    session.stickyToolBanner = "\(entry.banner) \(change)"
                } else {
                    session.stickyToolBanner = entry.banner
                }
            } else if !session.activeTools.isEmpty {
                session.activeTools.removeLast()
            }
            Self.refreshPresentation(&session)
            immediate = true

        case "approvalRequested":
            session.isWorking = true
            let approval = PetHUDApprovalParser.parse(from: payload)
            session.waitingApprovals.removeAll { $0.id == approval.id }
            session.waitingApprovals.append(approval)
            Self.refreshPresentation(&session)
            immediate = true

        case "approvalResolved":
            if let id = payload?["approvalID"]?.stringValue {
                session.waitingApprovals.removeAll { $0.id == id }
            } else {
                session.waitingApprovals.removeAll()
            }
            Self.refreshPresentation(&session)
            immediate = true

        case "reconnecting":
            session.stickyToolMood = nil
            session.stickyToolTitle = nil
            session.stickyToolBanner = nil
            session.isWorking = true
            session.mood = .retrying
            session.activityTitle = "Reconnecting…"
            session.marqueeText = "Reconnecting to model…"
            immediate = true

        case "waitingForNetwork":
            session.stickyToolMood = nil
            session.stickyToolTitle = nil
            session.stickyToolBanner = nil
            session.isWorking = true
            session.mood = .retrying
            session.activityTitle = "Waiting for Network…"
            session.marqueeText = "Waiting for Network…"
            immediate = true

        case "compactionStarted":
            session.stickyToolMood = nil
            session.stickyToolTitle = nil
            session.stickyToolBanner = nil
            session.isWorking = true
            session.mood = .thinking
            session.activityTitle = "Compacting context…"
            immediate = true

        case "compactionFinished":
            if session.isWorking {
                Self.refreshPresentation(&session)
                immediate = true
            }

        case "error":
            if let msg = payload?["message"]?.stringValue, !msg.isEmpty {
                session.lastError = Self.compactExcerpt(msg, tail: false, maxChars: 160)
            }
            immediate = true

        case "finished":
            let reason = payload?["reason"]?.stringValue ?? ""
            session.isWorking = false
            session.activeTools.removeAll()
            session.stickyToolMood = nil
            session.stickyToolTitle = nil
            session.stickyToolBanner = nil
            session.waitingApprovals.removeAll()
            if reason == "failed" {
                session.isFailed = true
                session.mood = .sad
                session.activityTitle = "Failed"
                session.marqueeText = session.lastError ?? "Turn failed"
            } else {
                session.isFailed = false
                session.completedAt = now
                session.mood = .happy
                session.activityTitle = "Done"
                if !session.messageExcerpt.isEmpty {
                    session.marqueeText = session.messageExcerpt
                } else {
                    session.marqueeText = session.title
                }
            }
            immediate = true

        case TaskEvent.stateKind:
            if let name = payload?["state"]?.stringValue,
               let state = TaskState(rawValue: name),
               state.isTerminal
            {
                if session.isWorking {
                    session.isWorking = false
                    session.activeTools.removeAll()
                    session.stickyToolMood = nil
                    session.stickyToolTitle = nil
                    session.stickyToolBanner = nil
                    session.waitingApprovals.removeAll()
                    if state == .failed || state == .interrupted {
                        session.isFailed = true
                        session.mood = .sad
                        session.activityTitle = state == .interrupted ? "Interrupted" : "Failed"
                        session.marqueeText = session.lastError ?? session.activityTitle
                    } else {
                        session.completedAt = now
                        session.mood = .happy
                        session.activityTitle = "Done"
                    }
                    immediate = true
                }
            }

        default:
            return
        }

        session.updatedAt = now
        sessions[sessionID] = session
        pruneIfNeeded()
        // Only repeated excerpt updates take the slower path. A transition
        // to a new mood or work state must not wait behind a text flush.
        let streaming = (kind == "thinking" || kind == "text")
            && session.mood == previousMood && session.isWorking == wasWorking
        let streamTransition = (kind == "thinking" || kind == "text") && !streaming
        scheduleFlush(immediate: immediate || streamTransition, streaming: streaming)
    }

    private func ensureSession(_ id: String, existing: MutableSession?, now: Double) async -> MutableSession {
        if var existing {
            if existing.title == "New Chat" || existing.title == id,
               let entry = await AgentSessionTable.shared.entry(id)
            {
                if let title = entry.title, !title.isEmpty {
                    existing.title = title
                }
                if !entry.project.isTemporary {
                    existing.project = entry.project.name
                }
            }
            return existing
        }
        let entry = await AgentSessionTable.shared.entry(id)
        let title = (entry?.title?.isEmpty == false ? entry?.title : nil) ?? "New Chat"
        let project = (entry?.project.isTemporary == false) ? entry?.project.name : nil
        return MutableSession(id: id, title: title, project: project, updatedAt: now)
    }

    private func pruneIfNeeded() {
        guard sessions.count > Self.maxTrackedSessions else { return }
        let inactive = sessions.values
            .filter { !$0.isWorking && $0.waitingApprovals.isEmpty }
            .sorted { $0.updatedAt < $1.updatedAt }
        for item in inactive.prefix(sessions.count - Self.maxTrackedSessions) {
            sessions.removeValue(forKey: item.id)
        }
    }

    private func scheduleFlush(immediate: Bool, streaming: Bool = false) {
        let now = Date().timeIntervalSince1970
        let interval = streaming ? Self.streamingInterval : Self.throttleInterval
        let due = lastWriteTime + interval
        if immediate || now >= due {
            flushTask?.cancel()
            flushFromTimer()
            return
        }
        // An existing earlier flush can cover this update. Never delay a
        // pending ordinary update to wait for the slower text cadence.
        if let flushDeadline, flushDeadline <= due { return }
        flushTask?.cancel()
        flushDeadline = due
        let delay = max(0.05, due - now)
        flushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            await self?.flushIfTimerIsCurrent()
        }
    }

    private func flushIfTimerIsCurrent() {
        // Check after the actor hop as well: a critical event may already
        // have canceled this timer and scheduled another one.
        guard !Task.isCancelled else { return }
        flushFromTimer()
    }

    private func flushFromTimer() {
        flushTask = nil
        flushDeadline = nil
        writeSnapshot()
    }

    private func writeSnapshot() {
        lastWriteTime = Date().timeIntervalSince1970
        let snapshot = PetHUDStateSnapshot(
            updatedAt: lastWriteTime,
            sessions: sessions.values.map { $0.snapshot() }
        )
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        do {
            try FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)
            try data.write(to: stateURL, options: .atomic)
            if geteuid() == 0 {
                _ = chown(stateURL.path, SpawnIdentity.mobile.uid, SpawnIdentity.mobile.gid)
            }
            _ = chmod(stateURL.path, 0o644)
            _ = app_notify_post(PetHUDPaths.stateChangedNotification)
        } catch {
            NSLog("lurosd-session: failed to write pet state: %@", String(describing: error))
        }
    }

    private static func refreshPresentation(_ session: inout MutableSession) {
        if let approval = session.waitingApprovals.last {
            session.mood = .needsInput
            if let question = approval.questionText {
                session.activityTitle = "Question"
                session.marqueeText = question
            } else {
                session.activityTitle = approval.tool.isEmpty
                    ? "Approval Required"
                    : "Approval: \(approval.tool)"
                session.marqueeText = approval.detail.isEmpty
                    ? (approval.tool.isEmpty ? "Waiting for approval" : approval.tool)
                    : approval.detail
            }
            return
        }

        if !session.activeTools.isEmpty {
            let count = session.activeTools.count
            let latest = session.activeTools.last!
            session.mood = count > 1
                ? .waitingTool
                : (isFileEditTool(latest.name) ? .typing : .toolUse)
            session.activityTitle = count == 1
                ? "Executing tool…"
                : "Executing \(count) tools…"
            session.marqueeText = latest.banner
            return
        }

        if let stickyMood = session.stickyToolMood {
            session.mood = stickyMood
            session.activityTitle = session.stickyToolTitle ?? "Executing tool…"
            session.marqueeText = session.stickyToolBanner ?? session.title
            return
        }

        if !session.messageExcerpt.isEmpty {
            session.mood = .happy
            session.activityTitle = "Replying…"
            session.marqueeText = session.messageExcerpt
            return
        }

        session.mood = .thinking
        session.activityTitle = "Thinking…"
        if !session.thinkingExcerpt.isEmpty {
            session.marqueeText = session.thinkingExcerpt
        } else {
            session.marqueeText = session.title
        }
    }

    private static func isFileEditTool(_ raw: String) -> Bool {
        guard let tool = AgentToolName.canonical(raw) else { return false }
        return tool == .fileEdit || tool == .fileWrite || tool == .fileCreate
    }

    private static func appendStream(_ current: String, chunk: String) -> String {
        let combined = current + chunk
        return compactExcerpt(combined, tail: true, maxChars: 220)
    }

    private static func compactExcerpt(_ raw: String, tail: Bool, maxChars: Int) -> String {
        let squashed = raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard squashed.count > maxChars else { return squashed }
        if tail {
            return String(squashed.suffix(maxChars))
        }
        return String(squashed.prefix(maxChars - 1)) + "…"
    }

    private static func toolBannerText(tool: String, arguments: String?) -> String {
        let canonical = AgentToolName.canonical(tool)?.rawValue ?? tool
        var reason = ""
        var fileComponent: String?
        if let arguments,
           let data = arguments.data(using: .utf8),
           let parsed = try? JSONCoding.decode(JSONValue.self, from: data)
        {
            reason = parsed["reason"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if let path = parsed["path"]?.stringValue, !path.isEmpty {
                fileComponent = (path as NSString).lastPathComponent
            }
        }
        let base = reason.isEmpty ? canonical : reason
        if let fileComponent, !base.contains(fileComponent) {
            return "\(base) · \(fileComponent)"
        }
        return base
    }

    private static func lineChangeSuffix(in output: String) -> String? {
        let firstLine = output.prefix { $0 != "\n" }
        guard firstLine.hasSuffix(")"), let open = firstLine.lastIndex(of: "(") else { return nil }
        let inner = firstLine[firstLine.index(after: open) ..< firstLine.index(before: firstLine.endIndex)]
        let parts = inner.components(separatedBy: ", ").last?.split(separator: " ") ?? []
        guard parts.count == 2, parts[0].hasPrefix("+"), parts[1].hasPrefix("-"),
              let added = Int(parts[0].dropFirst()), let removed = Int(parts[1].dropFirst())
        else { return nil }
        return "+\(added) -\(removed)"
    }
}
