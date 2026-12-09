import Foundation

/// Resolves concurrent conversation updates into a single non-conflicting pet presentation.
enum PetHUDArbiter {
    /// Window (in seconds) during which a completed or failed state remains highlighted.
    static let completionHighlightSeconds: Double = 4.0
    static let failureUrgentSeconds: Double = 30.0
    static let sleepIdleSeconds: Double = 90.0
    static let celebrationFlashSeconds: Double = 3.0

    /// Picks one focus session using: urgent approval > recent failure > pinned > sticky > newest.
    static func resolve(
        snapshot: PetHUDStateSnapshot,
        pinnedID: String?,
        currentFocusID: String?,
        now: Double = Date().timeIntervalSince1970
    ) -> PetHUDDecision {
        let sorted = snapshot.sessions.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt > rhs.updatedAt
            }
            return lhs.id < rhs.id
        }

        let active = sorted.filter { $0.isWorking || $0.waitingApproval }
        let waitingSessions = sorted.filter(\.waitingApproval)
        let recentFailures = sorted.filter {
            $0.isFailed && !$0.isWorking && (now - $0.updatedAt) <= failureUrgentSeconds
        }
        let recentCompletions = sorted.filter {
            if let done = $0.completedAt {
                return !$0.isWorking && !$0.isFailed && (now - done) <= completionHighlightSeconds
            }
            return false
        }

        var focus: PetHUDSessionState?
        if let firstWaiting = waitingSessions.first {
            // Sticky among waiting sessions if pinned or already focused.
            if let pinnedID, let match = waitingSessions.first(where: { $0.id == pinnedID }) {
                focus = match
            } else if let currentFocusID, let match = waitingSessions.first(where: { $0.id == currentFocusID }) {
                focus = match
            } else {
                focus = firstWaiting
            }
        } else if let pinnedID, let match = active.first(where: { $0.id == pinnedID }) {
            focus = match
        } else if let recentFailure = recentFailures.first, active.isEmpty {
            focus = recentFailure
        } else if let currentFocusID, let match = active.first(where: { $0.id == currentFocusID }) {
            focus = match
        } else if let firstActive = active.first {
            focus = firstActive
        } else if let recentFailure = recentFailures.first {
            focus = recentFailure
        } else if let recentDone = recentCompletions.first {
            focus = recentDone
        } else {
            focus = sorted.first
        }

        // Check whether a non-focused session just finished so we can flash a brief celebration.
        let nonFocusDone = recentCompletions.first {
            $0.id != focus?.id && ($0.completedAt.map { (now - $0) <= celebrationFlashSeconds } ?? false)
        }

        // Urgent preemption on recent failure even when another session is active.
        if waitingSessions.isEmpty, let recentFailure = recentFailures.first,
           (now - recentFailure.updatedAt) <= 8.0,
           focus?.id != recentFailure.id,
           pinnedID == nil
        {
            focus = recentFailure
        }

        let badgeUrgent = !waitingSessions.isEmpty || !recentFailures.isEmpty
        let badgeText: String? = if !waitingSessions.isEmpty {
            (focus?.pendingApproval?.questionText != nil) ? "?" : "!"
        } else if !recentFailures.isEmpty {
            "!"
        } else if active.count > 1 {
            "\(active.count)"
        } else {
            nil
        }

        guard let focus else {
            let mood: PetHUDMood = (snapshot.updatedAt > 0 && (now - snapshot.updatedAt) >= sleepIdleSeconds)
                ? .sleeping
                : .idle
            return PetHUDDecision(
                focusSession: nil,
                mood: mood,
                headline: "Idle",
                marqueeText: "No active conversation",
                badgeText: nil,
                badgeUrgent: false,
                activeSessions: [],
                celebrationFlash: false,
                celebrationTitle: nil
            )
        }

        let resolvedMood: PetHUDMood
        if focus.isWorking || focus.waitingApproval {
            resolvedMood = focus.mood
        } else if focus.isFailed && (now - focus.updatedAt) <= failureUrgentSeconds {
            resolvedMood = .sad
        } else if let done = focus.completedAt, (now - done) <= completionHighlightSeconds {
            resolvedMood = .happy
        } else if (now - focus.updatedAt) >= sleepIdleSeconds {
            resolvedMood = .sleeping
        } else {
            resolvedMood = .idle
        }

        let headline = focus.activityTitle.isEmpty
            ? (focus.isWorking ? "Working…" : focus.title)
            : focus.activityTitle
        let marquee = focus.marqueeText.isEmpty ? focus.title : focus.marqueeText

        return PetHUDDecision(
            focusSession: focus,
            mood: resolvedMood,
            headline: headline,
            marqueeText: marquee,
            badgeText: badgeText,
            badgeUrgent: badgeUrgent,
            activeSessions: active,
            celebrationFlash: nonFocusDone != nil,
            celebrationTitle: nonFocusDone?.title
        )
    }
}
