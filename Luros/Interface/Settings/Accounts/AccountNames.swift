import Foundation
import LurosProtocol

extension Notification.Name {
    static let accountNamesChanged = Notification.Name("com.fluoxetine.luros.accountNamesChanged")
}

/// User-assigned display names for individual provider accounts, stored locally
/// in UserDefaults without secrets so multiple accounts of the same provider
/// are clearly distinguishable across Settings, the model picker, and tests.
enum AccountNames {
    static let maximumLength = 64

    static func storageKey(provider: AgentProvider, storeID: String?) -> String {
        if let storeID, !storeID.isEmpty, AgentAccountID.number(of: storeID) != nil {
            return storeID
        }
        return provider.rawValue
    }

    private static func defaultsKey(provider: AgentProvider, storeID: String?) -> String {
        "accountName.\(storageKey(provider: provider, storeID: storeID))"
    }

    static func customName(for provider: AgentProvider, storeID: String?, defaults: UserDefaults = .standard) -> String? {
        let raw = defaults.string(forKey: defaultsKey(provider: provider, storeID: storeID))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let raw, !raw.isEmpty else { return nil }
        return raw
    }

    static func save(_ name: String?, for provider: AgentProvider, storeID: String?, defaults: UserDefaults = .standard) {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            defaults.removeObject(forKey: defaultsKey(provider: provider, storeID: storeID))
        } else {
            defaults.set(String(trimmed.prefix(maximumLength)), forKey: defaultsKey(provider: provider, storeID: storeID))
        }
        NotificationCenter.default.post(name: .accountNamesChanged, object: nil)
    }

    static func remove(for provider: AgentProvider, storeID: String?, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: defaultsKey(provider: provider, storeID: storeID))
        NotificationCenter.default.post(name: .accountNamesChanged, object: nil)
    }

    static func matching(_ account: AgentAccount, provider: AgentProvider, storeID: String?) -> Bool {
        storageKey(provider: account.provider, storeID: account.storeID)
            == storageKey(provider: provider, storeID: storeID)
    }

    /// Primary title for an account row or detail screen: custom name if set,
    /// otherwise the provider's display name.
    static func title(for account: AgentAccount, defaults: UserDefaults = .standard) -> String {
        title(for: account.provider, storeID: account.storeID, defaults: defaults)
    }

    static func title(for provider: AgentProvider, storeID: String?, defaults: UserDefaults = .standard) -> String {
        if let custom = customName(for: provider, storeID: storeID, defaults: defaults) {
            return custom
        }
        return provider.displayName
    }

    /// Group header in model pickers and settings headers: always keeps enough
    /// context to tell multiple accounts of the same provider apart.
    static func groupTitle(
        for account: AgentAccount,
        among accounts: [AgentAccount] = [],
        defaults: UserDefaults = .standard,
    ) -> String {
        if let custom = customName(for: account.provider, storeID: account.storeID, defaults: defaults) {
            return "\(custom) · \(account.provider.displayName)"
        }
        if let label = account.account?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            if account.provider.kind == .openAICompatible {
                return label
            }
            return "\(account.provider.displayName) · \(label)"
        }
        let sameProviderCount = accounts.count { $0.provider == account.provider }
        if let number = account.storeID.flatMap(AgentAccountID.number(of:)) {
            return "\(account.provider.displayName) #\(number)"
        }
        if sameProviderCount > 1 {
            return "\(account.provider.displayName) #1"
        }
        return account.provider.displayName
    }
}
