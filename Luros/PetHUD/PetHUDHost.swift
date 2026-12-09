import Foundation
import LurosCore
import LurosProtocol

/// Entry point and Swift callbacks for the background `--pet-hud` / `--pet-hud-touch` child process.
enum PetHUDHost {
    /// Atomic replacement changes the inode even if size and mtime match.
    /// Cache only a successful, stable read: a failed read is retried on the
    /// next notification or heartbeat, never served from a stale cache.
    private final class SnapshotReader<Value: Decodable & Sendable>: @unchecked Sendable {
        private struct Stamp: Equatable {
            let device: NSNumber
            let inode: NSNumber
            let modified: Date
            let size: NSNumber

            init?(_ url: URL) {
                guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                      let device = attrs[.systemNumber] as? NSNumber,
                      let inode = attrs[.systemFileNumber] as? NSNumber,
                      let modified = attrs[.modificationDate] as? Date,
                      let size = attrs[.size] as? NSNumber else { return nil }
                self.device = device
                self.inode = inode
                self.modified = modified
                self.size = size
            }
        }

        private let lock = NSLock()
        private let url: URL
        private var cached: (stamp: Stamp, value: Value)?

        init(_ url: URL) { self.url = url }

        func read() -> Value? {
            lock.lock()
            defer { lock.unlock() }
            let stamp = Stamp(url)
            if let stamp, let cached, cached.stamp == stamp { return cached.value }
            cached = nil
            // persisted-read: HUD telemetry is read-only in this process.
            guard let data = try? Data(contentsOf: url),
                  let decoded = try? JSONDecoder().decode(Value.self, from: data) else { return nil }
            if let stamp, Stamp(url) == stamp { cached = (stamp, decoded) }
            return decoded
        }
    }

    static func run(interactive: Bool) {
        let root = DataFolder.app.root
        let states = SnapshotReader<PetHUDStateSnapshot>(root.appendingPathComponent(PetHUDPaths.stateFileName))
        let plugins = SnapshotReader<PluginPetBridgeSnapshot>(root
            .appendingPathComponent(PluginPaths.directoryName, isDirectory: true)
            .appendingPathComponent("pet-bridge.json"))
        LPPetHUDRegisterCallbacks(
            { root.path },
            { pinnedID, currentFocusID in
                resolveSnapshot(
                    states: states,
                    plugins: plugins,
                    pinnedID: pinnedID,
                    currentFocusID: currentFocusID,
                )
            },
            { sessionID in
                stopSession(sessionID: sessionID)
            },
            {
                listInstalledAvatarIDs()
            },
            { key in
                localizedText(for: key)
            }
        )
        LPPetHUDRegisterApprovalCallback { sessionID, approvalID, approved, sessionScope, selectedOptions in
            submitApproval(
                sessionID: sessionID,
                approvalID: approvalID,
                approved: approved,
                sessionScope: sessionScope,
                selectedOptions: selectedOptions
            )
        }
        LPPetHUDRegisterPluginActionCallback { pluginID, actionID in
            Task.detached {
                _ = try? await PluginHostClient.shared.runPetAction(pluginID: pluginID, actionID: actionID)
            }
        }
        _ = LPPetHUDRun(interactive)
    }

    private static func resolveSnapshot(
        states: SnapshotReader<PetHUDStateSnapshot>,
        plugins: SnapshotReader<PluginPetBridgeSnapshot>,
        pinnedID: String?,
        currentFocusID: String?,
    ) -> LPHUDResolvedSnapshot {
        let snapshot = states.read() ?? .empty

        let decision = PetHUDArbiter.resolve(
            snapshot: snapshot,
            pinnedID: pinnedID,
            currentFocusID: currentFocusID
        )

        let out = LPHUDResolvedSnapshot()
        out.mood = LPMood(rawValue: decision.mood.rawCode) ?? .idle
        out.headline = localizedHeadline(decision.headline)
        out.marqueeText = localizedMarquee(decision.marqueeText)
        out.badgeText = decision.badgeText
        out.badgeUrgent = decision.badgeUrgent
        out.celebrationFlash = decision.celebrationFlash
        out.focusCompletedAt = decision.focusSession?.completedAt ?? 0
        out.focusSessionID = decision.focusSession?.id

        out.activeSessions = decision.activeSessions.map { session in
            let item = LPHUDMenuSessionItem()
            item.sessionID = session.id
            item.title = session.title
            item.project = session.project
            item.statusLabel = localizedHeadline(session.activityTitle)
            item.waitingApproval = session.waitingApproval
            item.isWorking = session.isWorking
            item.isFailed = session.isFailed
            return item
        }

        let approvalSource = decision.focusSession?.pendingApproval != nil
            ? decision.focusSession
            : decision.activeSessions.first(where: { $0.pendingApproval != nil })
        if let owner = approvalSource, let pending = owner.pendingApproval {
            let obj = LPHUDPendingApproval()
            obj.sessionID = owner.id
            obj.approvalID = pending.id
            obj.sessionTitle = owner.title
            obj.tool = pending.tool
            obj.title = localizedHeadline(pending.title)
            obj.detail = pending.detail
            obj.allowsSessionScope = pending.allowsSessionScope
            obj.requiresRoot = pending.requiresRoot
            obj.questionText = pending.questionText
            obj.questionMultiple = pending.questionMultiple
            obj.questionOptions = pending.questionOptions.map { opt in
                let mapped = LPHUDQuestionOption()
                mapped.label = opt.label
                mapped.detail = opt.detail
                return mapped
            }
            out.pendingApproval = obj
        }

        // Load plugin-contributed pet actions & recent plugin bubble broadcasts.
        if let bridge = plugins.read() {
            out.pluginActions = bridge.actions.prefix(4).map { act in
                let obj = LPHUDPluginAction()
                obj.pluginID = act.pluginID
                obj.actionID = act.actionID
                obj.title = act.title
                return obj
            }
            if let bubble = bridge.latestBubble,
               Date().timeIntervalSince1970 - bubble.timestamp <= max(bubble.duration + 3.0, 12.0)
            {
                out.pluginBubbleID = bubble.id
                out.pluginBubbleText = bubble.text
                out.pluginBubbleDuration = bubble.duration
            }
        } else {
            out.pluginActions = []
        }
        return out
    }

    private static func stopSession(sessionID: String) {
        Task.detached {
            try? await LurosService.app.agentAbort(sessionID: sessionID)
        }
    }

    private static func submitApproval(
        sessionID: String,
        approvalID: String,
        approved: Bool,
        sessionScope: Bool,
        selectedOptions: [String]
    ) {
        Task.detached {
            let decision: ApprovalDecision = approved ? .approve : .deny
            let scope: ApprovalScope? = approved ? (sessionScope ? .session : .once) : nil
            let answer: AgentQuestionAnswer? = (approved && !selectedOptions.isEmpty)
                ? AgentQuestionAnswer(selected: selectedOptions, other: nil)
                : nil
            try? await LurosService.app.agentApprove(
                sessionID: sessionID,
                approvalID: approvalID,
                decision: decision,
                scope: scope,
                ownerVerified: nil,
                answer: answer,
                note: nil
            )
        }
    }

    private static func listInstalledAvatarIDs() -> [String] {
        var ids = ["builtin.cat", "builtin.girl", "builtin.pony", "builtin.whale"]
        let petsDir = DataFolder.app.root.appendingPathComponent(PetHUDPaths.petsDirectoryName, isDirectory: true)
        if let children = try? FileManager.default.contentsOfDirectory(
            at: petsDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for url in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let id = url.lastPathComponent
                let manifest = url.appendingPathComponent("manifest.json")
                if FileManager.default.fileExists(atPath: manifest.path), !ids.contains(id) {
                    ids.append(id)
                }
            }
        }
        return ids
    }

    private static func localizedText(for key: String) -> String {
        switch key {
        case "Open Luros": String(localized: "Open Luros")
        case "Pinned": String(localized: "Pinned")
        case "Focus": String(localized: "Focus")
        case "Stop": String(localized: "Stop")
        case "Pop Out": String(localized: "Pop Out")
        case "Dock to Edge": String(localized: "Dock to Edge")
        case "Switch Pet": String(localized: "Switch Pet")
        case "Pass-Through": String(localized: "Pass-Through")
        case "Pet Settings": String(localized: "Pet Settings")
        case "Close Pet HUD": String(localized: "Close Pet HUD")
        case "Allow": String(localized: "Allow")
        case "Always": String(localized: "Always")
        case "Deny": String(localized: "Deny")
        case "Verify in Luros": String(localized: "Verify in Luros")
        case "Submit": String(localized: "Submit")
        case "Skip": String(localized: "Skip")
        case "Other in Luros": String(localized: "Other in Luros")
        case "Question": String(localized: "Question")
        case "Multi-Select": String(localized: "Multi-Select")
        case "Approval Required": String(localized: "Approval Required")
        case "Root Approval": String(localized: "Root Approval")
        default: key
        }
    }

    private static func localizedHeadline(_ raw: String) -> String {
        switch raw {
        case "Idle": String(localized: "Idle")
        case "Working…": String(localized: "Working…")
        case "Thinking…": String(localized: "Thinking…")
        case "Replying…": String(localized: "Replying…")
        case "Executing tool…": String(localized: "Executing tool…")
        case "Approval Required": String(localized: "Approval Required")
        case "Root Approval": String(localized: "Root Approval")
        case "Question": String(localized: "Question")
        case "Force-push to remote": String(localized: "Force-push to remote")
        case "Switch to build mode": String(localized: "Switch to build mode")
        case "Switch to plan mode": String(localized: "Switch to plan mode")
        case "Reconnecting…": String(localized: "Reconnecting…")
        case "Waiting for Network…": String(localized: "Waiting for Network…")
        case "Compacting context…": String(localized: "Compacting context…")
        case "Failed": String(localized: "Failed")
        case "Done": String(localized: "Done")
        case "Interrupted": String(localized: "Interrupted")
        default: raw
        }
    }

    private static func localizedMarquee(_ raw: String) -> String {
        switch raw {
        case "No active conversation": String(localized: "No active conversation")
        case "Waiting for approval": String(localized: "Waiting for approval")
        case "Reconnecting to model…": String(localized: "Reconnecting to model…")
        case "Waiting for Network…": String(localized: "Waiting for Network…")
        case "Turn failed": String(localized: "Turn failed")
        default: raw
        }
    }
}
