import LurosProtocol

/// The provider, model, effort, tier, model limits and model figures a session
/// runs with now: what its open request named, then what each of the app's
/// prompts named. A conversation the session opens starts with the same.
public actor SessionModelChoice {
    public struct Choice: Sendable, Equatable {
        public var provider: AgentProvider?
        public var accountID: String?
        public var model: String?
        public var reasoningEffort: AgentReasoningEffort?
        public var serviceTier: AgentServiceTier?
        public var modelLimits: AgentModelLimits?
        public var modelParameters: AgentModelParameters?
    }

    public private(set) var current = Choice()

    /// The app's model defaults, as the last open or prompt carried them: a
    /// conversation this session opens reads the model delegated chats are
    /// given here, since the backend keeps only the open's copy.
    public private(set) var defaults: AgentModelDefaults?

    public func setDefaults(_ defaults: AgentModelDefaults?) {
        self.defaults = defaults
    }

    public init(
        provider: AgentProvider? = nil,
        accountID: String? = nil,
        model: String? = nil,
        reasoningEffort: AgentReasoningEffort? = nil,
        serviceTier: AgentServiceTier? = nil,
        modelLimits: AgentModelLimits? = nil,
        modelParameters: AgentModelParameters? = nil,
    ) {
        current = Choice(
            provider: provider,
            accountID: accountID,
            model: model,
            reasoningEffort: reasoningEffort,
            serviceTier: serviceTier,
            modelLimits: modelLimits,
            modelParameters: modelParameters,
        )
    }

    public func set(
        provider: AgentProvider?,
        accountID: String? = nil,
        model: String?,
        reasoningEffort: AgentReasoningEffort?,
        serviceTier: AgentServiceTier?,
        modelLimits: AgentModelLimits? = nil,
        modelParameters: AgentModelParameters? = nil,
    ) {
        current = Choice(
            provider: provider,
            accountID: accountID,
            model: model,
            reasoningEffort: reasoningEffort,
            serviceTier: serviceTier,
            modelLimits: modelLimits,
            modelParameters: modelParameters,
        )
    }
}
