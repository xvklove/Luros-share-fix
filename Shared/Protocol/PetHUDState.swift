import Foundation

/// Animation moods supported by the desktop pet HUD.
enum PetHUDMood: String, Codable, Hashable, Sendable {
    case idle
    case thinking
    case typing
    case happy
    case sad
    case sleeping
    case toolUse
    case waitingTool
    case needsInput
    case retrying

    /// Stable numeric code passed across the Swift/ObjC bridge.
    var rawCode: Int {
        switch self {
        case .idle: 0
        case .thinking: 1
        case .typing: 2
        case .happy: 3
        case .sad: 4
        case .sleeping: 5
        case .toolUse: 6
        case .waitingTool: 7
        case .needsInput: 8
        case .retrying: 9
        }
    }
}

/// Option inside a pending `AskUserQuestion` prompt surfaced on the pet HUD.
struct PetHUDQuestionOption: Codable, Hashable, Sendable {
    var label: String
    var detail: String?
}

/// Pending approval or `AskUserQuestion` request for direct handling from the pet HUD.
struct PetHUDPendingApproval: Codable, Hashable, Sendable {
    var id: String
    var tool: String
    var title: String
    var detail: String
    var allowsSessionScope: Bool = false
    var requiresRoot: Bool = false
    var questionText: String?
    var questionOptions: [PetHUDQuestionOption] = []
    var questionMultiple: Bool = false
}

/// Live summary of one agent conversation shown by the pet HUD.
struct PetHUDSessionState: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var title: String
    var project: String?
    var mood: PetHUDMood
    var activityTitle: String
    var marqueeText: String
    var runningTools: Int
    var waitingApproval: Bool
    var isWorking: Bool
    var isFailed: Bool
    var completedAt: Double?
    var updatedAt: Double
    var pendingApproval: PetHUDPendingApproval? = nil
}

/// Aggregated state snapshot written atomically to disk by the app or session host.
struct PetHUDStateSnapshot: Codable, Hashable, Sendable {
    var updatedAt: Double = 0
    var sessions: [PetHUDSessionState] = []

    static let empty = PetHUDStateSnapshot()
}

/// Desired HUD state written atomically by the app or HUD menu for supervisor reconciliation.
struct PetHUDDesiredState: Codable, Hashable, Sendable {
    var enabled: Bool
    var interactive: Bool
    var updatedAt: Double
}

/// Resolved presentation state for a single pet and its mini marquee bubble.
struct PetHUDDecision: Hashable, Sendable {
    var focusSession: PetHUDSessionState?
    var mood: PetHUDMood
    var headline: String
    var marqueeText: String
    var badgeText: String?
    var badgeUrgent: Bool
    var activeSessions: [PetHUDSessionState]
    var celebrationFlash: Bool
    var celebrationTitle: String?
}

/// Shared constants for the pet HUD files and Darwin notifications.
enum PetHUDPaths {
    static let stateFileName = "pet-state.json"
    static let desiredStateFileName = "pet-hud-desired.json"
    static let petsDirectoryName = "Pets"
    static let settingsFileName = "pet-settings.json"
    static let stopSessionFileName = "pet-stop-request.json"
    static let stateChangedNotification = "com.fluoxetine.luros/pet-state-changed"
    static let appearanceChangedNotification = "com.fluoxetine.luros/pet-appearance-changed"
    static let controlNotification = "com.fluoxetine.luros/pet-hud-control"
    static let stopSessionNotification = "com.fluoxetine.luros/pet-stop-session"
}
