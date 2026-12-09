import LurosProtocol
import Foundation

/// What the reader chose for the app as a whole, kept in the device's
/// defaults beside the composer's own behaviour.
enum Preferences {
    /// A model used by an agent operation that is not the conversation's main turn.
    enum DefaultModelKind: String, CaseIterable {
        case promptRewrite
        case compression
        case title
        case vision
        case imageGeneration
        /// A conversation an agent opens (`luros_conversation_create`),
        /// listed in the sidebar under Delegated Chats.
        case derivedConversation

        var title: String {
            switch self {
            case .promptRewrite: String(localized: "Prompt Optimization")
            case .compression: String(localized: "Conversation Compression")
            case .title: String(localized: "Title Generation")
            case .vision: String(localized: "Image Understanding")
            case .imageGeneration: String(localized: "Image Generation")
            case .derivedConversation: String(localized: "Delegated Conversations")
            }
        }

        /// What the row says when nothing is chosen: an auxiliary operation
        /// follows the conversation's model, a delegated chat the one of the
        /// conversation that opened it.
        var followingTitle: String {
            switch self {
            case .derivedConversation: String(localized: "Follow the Opening Chat")
            default: String(localized: "Use Conversation Model")
            }
        }
    }

    struct DefaultModelSelection: Equatable {
        let provider: AgentProvider
        let accountID: String?
        let model: String

        init(provider: AgentProvider, accountID: String? = nil, model: String) {
            self.provider = provider
            self.accountID = accountID
            self.model = model
        }
    }

    /// The model defaults used by agent operations. An unset value means that
    /// operation follows the conversation's selected model.
    enum DefaultModels {
        static let changed = Notification.Name("com.fluoxetine.luros.defaultModelsChanged")

        static func selection(for kind: DefaultModelKind, defaults: UserDefaults = .standard) -> DefaultModelSelection? {
            guard let provider = defaults.string(forKey: providerKey(kind)).flatMap(AgentProvider.init(rawValue:)),
                  let model = defaults.string(forKey: modelKey(kind)),
                  !model.isEmpty
            else { return nil }
            let accountID = defaults.string(forKey: accountKey(kind))
            return DefaultModelSelection(provider: provider, accountID: accountID, model: model)
        }

        static func save(_ selection: DefaultModelSelection, for kind: DefaultModelKind, defaults: UserDefaults = .standard) {
            defaults.set(selection.provider.rawValue, forKey: providerKey(kind))
            if let accountID = selection.accountID, !accountID.isEmpty {
                defaults.set(accountID, forKey: accountKey(kind))
            } else {
                defaults.removeObject(forKey: accountKey(kind))
            }
            defaults.set(selection.model, forKey: modelKey(kind))
            NotificationCenter.default.post(name: changed, object: kind)
        }

        static func remove(for kind: DefaultModelKind, defaults: UserDefaults = .standard) {
            defaults.removeObject(forKey: providerKey(kind))
            defaults.removeObject(forKey: accountKey(kind))
            defaults.removeObject(forKey: modelKey(kind))
            NotificationCenter.default.post(name: changed, object: kind)
        }

        static func summary(for kind: DefaultModelKind, defaults: UserDefaults = .standard) -> String {
            guard let selection = selection(for: kind, defaults: defaults) else {
                return kind.followingTitle
            }
            let accountTitle = AccountNames.title(for: selection.provider, storeID: selection.accountID, defaults: defaults)
            return "\(accountTitle) · \(selection.model)"
        }

        static var summary: String {
            let count = DefaultModelKind.allCases.count { selection(for: $0) != nil }
            guard count > 0 else { return String(localized: "Use Conversation Model") }
            return String(localized: "\(count) configured")
        }

        static var wire: AgentModelDefaults {
            func convert(_ kind: DefaultModelKind) -> AgentModelSelection? {
                guard let value = selection(for: kind) else { return nil }
                return AgentModelSelection(provider: value.provider, model: value.model, accountID: value.accountID)
            }
            return AgentModelDefaults(
                promptRewrite: convert(.promptRewrite),
                compression: convert(.compression),
                title: convert(.title),
                vision: convert(.vision),
                imageGeneration: convert(.imageGeneration),
                derivedConversation: convert(.derivedConversation)
            )
        }

        private static func providerKey(_ kind: DefaultModelKind) -> String {
            "agent.defaultModel.\(kind.rawValue).provider"
        }

        private static func accountKey(_ kind: DefaultModelKind) -> String {
            "agent.defaultModel.\(kind.rawValue).accountID"
        }

        private static func modelKey(_ kind: DefaultModelKind) -> String {
            "agent.defaultModel.\(kind.rawValue).model"
        }
    }

    /// The text the reader wants every conversation to start under: what the
    /// agent's system prompt carries before anything else. Kept beside the
    /// other settings; a session's open carries it, and so does every prompt
    /// (`forPrompt`), so turning it on or off reaches a chat that is already
    /// open at its next message.
    enum PromptInjection {
        /// What one prompt may carry, as project instructions are capped.
        static let maximumCharacters = 16 * 1024

        static var enabled: Bool {
            get { UserDefaults.standard.bool(forKey: "agent.promptInjection.enabled") }
            set { UserDefaults.standard.set(newValue, forKey: "agent.promptInjection.enabled") }
        }

        static var text: String {
            get { UserDefaults.standard.string(forKey: "agent.promptInjection.text") ?? "" }
            set {
                // Kept as typed: what the page shows must be what was written,
                // and the trim happens where the prompt is made.
                UserDefaults.standard.set(
                    String(newValue.prefix(maximumCharacters)),
                    forKey: "agent.promptInjection.text",
                )
            }
        }

        /// Whether there is anything to inject at all.
        static var isEmpty: Bool {
            text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        /// What a session's open carries: the text while the switch is on and
        /// something is written, nil otherwise.
        static var wire: String? {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return enabled && !trimmed.isEmpty ? trimmed : nil
        }

        /// What every prompt carries, to a chat that was already open too:
        /// the text while the switch is on and something is written, "" while
        /// it is off — where `wire` is nil in both cases, and a prompt that
        /// said nothing would leave an open chat under instructions the reader
        /// has turned off.
        static var forPrompt: String {
            wire ?? ""
        }
    }

    /// What the next launch opens.
    enum Launch: String, CaseIterable {
        case lastConversation
        case newChat

        var title: String {
            switch self {
            case .lastConversation: String(localized: "Last Conversation")
            case .newChat: String(localized: "New Chat")
            }
        }
    }

    /// The language the interface is drawn in.
    ///
    /// A bundle settles its language once, when the process starts, from
    /// `AppleLanguages` in the app's own defaults — the key iOS Settings ▸
    /// Luros writes for its per-app language. A choice made here is written to
    /// the same key, so the two pages never disagree, and it is what the next
    /// launch opens in: `changes(_:)` says whether that is this one.
    enum Language {
        private static let key = "AppleLanguages"

        /// The language chosen, or nil while the interface follows the system.
        static var chosen: String? {
            UserDefaults.standard.stringArray(forKey: key)?.first
        }

        /// What the row says: the chosen language by the name it calls itself,
        /// or the system's while nothing is chosen.
        static var summary: String {
            guard let chosen else { return String(localized: "Follow System") }
            return name(of: chosen)
        }

        /// The languages this build carries (the tables `Localizable.xcstrings`
        /// gave it), in the reading order of the language on screen, each
        /// called what it calls itself.
        ///
        /// Deduplicated: `Bundle.main` answers each language twice — once for
        /// the `…lproj` folder, once for the `CFBundleLocalizations` entry the
        /// package's Info.plist carries beside them.
        static var choices: [(code: String, title: String)] {
            var codes: [String] = []
            for code in Bundle.main.localizations where code != "Base" && !codes.contains(code) {
                codes.append(code)
            }
            return codes
                .map { (code: $0, title: name(of: $0)) }
                .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        }

        /// `zh-Hans` as 简体中文, `ja` as 日本語.
        static func name(of code: String) -> String {
            Locale(identifier: code).localizedString(forIdentifier: code) ?? code
        }

        /// nil follows the system: the key goes, and iOS Settings' own row
        /// reads "Default" again, as this one does.
        static func choose(_ code: String?) {
            if let code {
                UserDefaults.standard.set([code], forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
            // `QuietExit` ends the process with `exit`, which never runs the
            // flush a terminated app is given: the choice has to be on disk
            // before the reader can press Quit on the notice that follows.
            CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication)
        }

        /// Whether a launch would have to start again to show what was just
        /// chosen, and whether anything changed at all. Read *before*
        /// `choose`: following the system changes nothing while the app
        /// already follows it.
        static func changes(_ code: String?) -> Bool {
            guard let code else { return chosen != nil }
            return code != Bundle.main.preferredLocalizations.first
        }
    }

    /// The share of a conversation's context that compacts it by itself.
    ///
    /// The agent compacts a conversation when what it holds reaches this
    /// share of the window the model reports, so a long one carries on
    /// without the reader asking.
    static var compressionThreshold: Double {
        get {
            let stored = UserDefaults.standard.object(forKey: "chat.compressionThreshold") as? Double
            return (stored ?? 0.75).clamped(to: 0.5 ... 0.95)
        }
        set { UserDefaults.standard.set(newValue.clamped(to: 0.5 ... 0.95), forKey: "chat.compressionThreshold") }
    }

    /// The shares the threshold may be set to.
    static let compressionChoices: [Double] = [0.5, 0.6, 0.75, 0.85, 0.9, 0.95]

    /// `0.75` as "75%", in the reader's locale.
    static func percentText(_ value: Double) -> String {
        value.formatted(.percent.precision(.fractionLength(0)))
    }

    /// Whether the diff wraps its lines or scrolls them sideways.
    static var diffWraps: Bool {
        get { UserDefaults.standard.object(forKey: "git.diffWraps") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "git.diffWraps") }
    }

    static var launch: Launch {
        get {
            UserDefaults.standard.string(forKey: "chat.launch")
                .flatMap(Launch.init(rawValue:)) ?? .lastConversation
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "chat.launch") }
    }
}

private extension Double {
    func clamped(to range: ClosedRange<Double>) -> Double {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
