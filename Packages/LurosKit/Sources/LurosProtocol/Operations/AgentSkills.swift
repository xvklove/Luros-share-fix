import Foundation

/// Where a skill comes from: built into Luros, or the skills folder,
/// `~/Documents/com.fluoxetine.luros/skills`.
public enum AgentSkillSource: String, Codable, Sendable {
    case builtIn
    case user
}

/// A skill every chat is offered, as Settings ▸ Skills lists it.
public struct AgentSkill: Codable, Sendable, Equatable {
    public var name: String
    public var description: String
    public var source: AgentSkillSource
    /// The instructions, cut where `luros_skill_read` cuts them.
    public var body: String
    /// The other files `luros_skill_read` serves for it, relative to its folder.
    public var files: [String]
    /// A user skill's place in the skills folder, relative to it: its
    /// folder, or its file for a `.md` at the top. Absent for a built-in.
    public var location: String?

    public init(
        name: String,
        description: String,
        source: AgentSkillSource,
        body: String,
        files: [String] = [],
        location: String? = nil,
    ) {
        self.name = name
        self.description = description
        self.source = source
        self.body = body
        self.files = files
        self.location = location
    }
}

/// Something in the skills folder that is not offered as it stands, or is
/// offered with a warning.
public struct AgentSkillProblem: Codable, Sendable, Equatable {
    /// What removing it takes away, relative to the skills folder, as
    /// `AgentSkill.location`; absent when that cannot be told.
    public var location: String?
    public var message: String

    public init(location: String?, message: String) {
        self.location = location
        self.message = message
    }
}

/// The skills the agent's sessions are offered, read the way a session
/// reads them. The app's alone.
public struct AgentSkillListRequest: OperationRequest {
    public typealias Response = AgentSkillListResponse
    public static let operation = AppOperation.agentSkillList
    public init() {}
}

public struct AgentSkillListResponse: Codable, Sendable, Equatable {
    public var skills: [AgentSkill]
    public var problems: [AgentSkillProblem]

    public init(skills: [AgentSkill] = [], problems: [AgentSkillProblem] = []) {
        self.skills = skills
        self.problems = problems
    }
}

public extension LurosService {
    func agentSkillList() async throws -> AgentSkillListResponse {
        try await send(AgentSkillListRequest())
    }

    /// One turn of a model with no session: the composer's rewrite.
    func agentRewritePrompt(
        text: String,
        provider: AgentProvider?,
        accountID: String? = nil,
        model: String?,
    ) async throws -> AgentRewritePromptResponse {
        try await send(AgentRewritePromptRequest(text: text, provider: provider, accountID: accountID, model: model))
    }

    /// The same turn with instructions of its own: a commit message is asked
    /// for in a shape the prompt optimization file does not describe.
    func agentRewritePrompt(
        text: String,
        provider: AgentProvider?,
        accountID: String? = nil,
        model: String?,
        instructions: String,
    ) async throws -> AgentRewritePromptResponse {
        try await send(AgentRewritePromptRequest(
            text: text,
            provider: provider,
            accountID: accountID,
            model: model,
            instructions: instructions,
        ))
    }
}
