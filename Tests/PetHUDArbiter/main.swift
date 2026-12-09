import Foundation

func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

func makeSession(
    id: String,
    title: String,
    mood: PetHUDMood = .thinking,
    activity: String = "Working…",
    marquee: String = "hello",
    waiting: Bool = false,
    working: Bool = true,
    failed: Bool = false,
    completedAt: Double? = nil,
    updatedAt: Double
) -> PetHUDSessionState {
    PetHUDSessionState(
        id: id,
        title: title,
        project: nil,
        mood: waiting ? .needsInput : mood,
        activityTitle: activity,
        marqueeText: marquee,
        runningTools: 0,
        waitingApproval: waiting,
        isWorking: working,
        isFailed: failed,
        completedAt: completedAt,
        updatedAt: updatedAt
    )
}

// Wait: `.working` is not a case of PetHUDMood; use `.thinking`.
let now = 1_700_000_000.0
let sA = makeSession(id: "A", title: "Alpha", mood: .thinking, updatedAt: now - 2)
let sB = makeSession(id: "B", title: "Beta", mood: .typing, updatedAt: now - 1)
let snap = PetHUDStateSnapshot(updatedAt: now, sessions: [sA, sB])

// Sticky focus prevents flicker between two concurrently working sessions.
let d1 = PetHUDArbiter.resolve(snapshot: snap, pinnedID: nil, currentFocusID: "A", now: now)
require(d1.focusSession?.id == "A", "Sticky focus keeps A instead of jumping to B")
require(d1.badgeText == "2" && !d1.badgeUrgent, "Concurrency badge shows 2")

// Waiting approval preempts even sticky/pinned non-waiting session.
let sBWaiting = makeSession(id: "B", title: "Beta", mood: .needsInput, waiting: true, updatedAt: now)
let d2 = PetHUDArbiter.resolve(
    snapshot: PetHUDStateSnapshot(updatedAt: now, sessions: [sA, sBWaiting]),
    pinnedID: "A",
    currentFocusID: "A",
    now: now
)
require(d2.focusSession?.id == "B", "Waiting approval preempts focus")
require(d2.badgeText == "!" && d2.badgeUrgent, "Urgent badge shows !")

// Non-focus completion shows brief celebration flash without stealing focus from A.
let sBDone = makeSession(
    id: "B",
    title: "Beta",
    mood: .happy,
    activity: "Done",
    waiting: false,
    working: false,
    completedAt: now - 1,
    updatedAt: now - 1
)
let d3 = PetHUDArbiter.resolve(
    snapshot: PetHUDStateSnapshot(updatedAt: now, sessions: [sA, sBDone]),
    pinnedID: nil,
    currentFocusID: "A",
    now: now
)
require(d3.focusSession?.id == "A" && d3.celebrationFlash, "Non-focus completion triggers celebration flash without stealing focus")

print("ok: PetHUDArbiter")
