import Foundation
import KWWKAI
import LurosCore
import LurosProtocol

/// One model served by an Antigravity account, parsed from Code Assist's
/// `fetchAvailableModels` response so both `AccountDesk` and chat sessions
/// use the account's live model roster (including models newer than kwwk's
/// bundled seed, and excluding tier-disabled/internal models).
public struct AntigravityCachedModel: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var contextWindow: Int
    public var maxTokens: Int
    public var acceptsImages: Bool
    public var reasoning: Bool
    public var efforts: [String]
    public var thinkingLevelMap: [String: String?]?
    /// Maps each served wire variant ID (or the model's own ID) to Code Assist's
    /// internal `model` enum string (`MODEL_PLACEHOLDER_...`) used in
    /// `request.labels.model_enum`.
    public var variantEnums: [String: String]?
    /// Maps each served wire variant ID to Code Assist's `modelProvider` string
    /// (`MODEL_PROVIDER_GOOGLE`, `MODEL_PROVIDER_ANTHROPIC`, ...).
    public var variantProviders: [String: String]?

    public init(
        id: String,
        name: String,
        contextWindow: Int,
        maxTokens: Int,
        acceptsImages: Bool,
        reasoning: Bool,
        efforts: [String],
        thinkingLevelMap: [String: String?]? = nil,
        variantEnums: [String: String]? = nil,
        variantProviders: [String: String]? = nil,
    ) {
        self.id = id
        self.name = name
        self.contextWindow = contextWindow
        self.maxTokens = maxTokens
        self.acceptsImages = acceptsImages
        self.reasoning = reasoning
        self.efforts = efforts
        self.thinkingLevelMap = thinkingLevelMap
        self.variantEnums = variantEnums
        self.variantProviders = variantProviders
    }

    /// Applies this live entry onto `model` while keeping `model.api`,
    /// `model.provider`, `model.baseURL`, `model.headers` and `model.cost`.
    public func applying(to original: Model) -> Model {
        var model = original
        model.name = name
        if contextWindow > 0 { model.contextWindow = contextWindow }
        if maxTokens > 0 { model.maxTokens = maxTokens }
        model.input = acceptsImages ? [.text, .image] : [.text]
        model.reasoning = reasoning
        model.thinkingLevelMap = thinkingLevelMap
        return model
    }
}

/// Up-to-date Antigravity model family defaults for models newer than kwwk's
/// bundled `antigravity-models.json` seed (e.g. `gemini-4-neon`), so even
/// before a live `fetchAvailableModels` cache is populated, requests send valid
/// variant IDs instead of bare family slugs that Code Assist rejects with 404.
public enum AntigravityCatalogSupplement {
    public static let entries: [AntigravityCachedModel] = [
        AntigravityCachedModel(
            id: "gemini-4-neon",
            name: "Gemini 4 Neon",
            contextWindow: 512_000,
            maxTokens: 65_536,
            acceptsImages: true,
            reasoning: true,
            efforts: ["low", "medium", "high", "xhigh"],
            thinkingLevelMap: [
                AgentReasoningEffort.off.rawValue: nil,
                AgentReasoningEffort.minimal.rawValue: nil,
                AgentReasoningEffort.low.rawValue: "gemini-4-neon-low",
                AgentReasoningEffort.medium.rawValue: "gemini-4-neon-medium",
                AgentReasoningEffort.high.rawValue: "gemini-4-neon-high",
                AgentReasoningEffort.xhigh.rawValue: "gemini-4-neon-xhigh",
                AgentReasoningEffort.max.rawValue: nil,
            ],
        ),
    ]

    private static let byID: [String: AntigravityCachedModel] = Dictionary(
        uniqueKeysWithValues: entries.map { ($0.id, $0) },
    )

    public static func entry(for id: String) -> AntigravityCachedModel? {
        if let direct = byID[id] {
            return direct
        }
        for candidate in entries {
            if candidate.thinkingLevelMap?.values.contains(where: { $0 == id }) == true {
                return AntigravityCachedModel(
                    id: id,
                    name: candidate.name,
                    contextWindow: candidate.contextWindow,
                    maxTokens: candidate.maxTokens,
                    acceptsImages: candidate.acceptsImages,
                    reasoning: candidate.reasoning,
                    efforts: candidate.efforts,
                    thinkingLevelMap: nil,
                )
            }
        }
        return nil
    }

    public static func applying(to original: Model) -> Model {
        guard let supplement = entry(for: original.id) else { return original }
        return supplement.applying(to: original)
    }
}

/// Parses Code Assist's `fetchAvailableModels` JSON payload into runnable chat
/// models, folding per-level variants (`-low`, `-medium`, `-high`, `-xhigh`,
/// `-max`) and `groupedModels` families into `thinkingLevelMap` so each effort
/// selects a valid server model ID.
public enum AntigravityModelParser {
    private static let retiredModels: Set<String> = [
        "gemini-2.5-flash",
        "gemini-2.5-flash-lite",
        "gemini-2.5-flash-thinking",
        "gemini-2.5-pro",
        "gemini-3.5-flash-lite",
        "gemini-3.8-flash-tiered",
        "gpt-oss-120b-medium",
    ]

    private static let levelSuffixes: [(suffix: String, level: AgentReasoningEffort, titleSuffix: String)] = [
        ("-minimal", .minimal, " (Minimal)"),
        ("-xhigh", .xhigh, " (XHigh)"),
        ("-medium", .medium, " (Medium)"),
        ("-high", .high, " (High)"),
        ("-low", .low, " (Low)"),
        ("-max", .max, " (Max)"),
    ]

    public static func parse(payload: [String: Any]) -> [AntigravityCachedModel] {
        guard let rawModels = payload["models"] as? [String: Any], !rawModels.isEmpty else {
            return []
        }

        // Follow Antigravity's picker ordering (`agentModelSorts`) when present,
        // then any remaining enabled chat models in sorted ID order.
        var orderedIDs: [String] = []
        var seenOrder: Set<String> = []
        if let sorts = payload["agentModelSorts"] as? [[String: Any]] {
            for sort in sorts {
                for group in sort["groups"] as? [[String: Any]] ?? [] {
                    for id in group["modelIds"] as? [String] ?? [] where rawModels[id] != nil {
                        if seenOrder.insert(id).inserted {
                            orderedIDs.append(id)
                        }
                    }
                }
            }
        }
        for id in rawModels.keys.sorted() where seenOrder.insert(id).inserted {
            orderedIDs.append(id)
        }

        // Parse `groupedModels` from Code Assist when present so server-declared
        // variant groupings (e.g. `gemini-4-neon` -> `low/medium/high/xhigh`)
        // take precedence over static heuristics.
        var groupedVariantOwner: [String: (familyID: String, level: AgentReasoningEffort)] = [:]
        if let groupedModels = payload["groupedModels"] as? [String: Any] {
            for (groupID, rawGroup) in groupedModels {
                guard let groupDict = rawGroup as? [String: Any],
                      let levels = groupDict["supportedThinkingLevels"] as? [[String: Any]]
                else { continue }
                for item in levels {
                    guard let suffix = item["thinkingSuffix"] as? String,
                          let effort = AgentReasoningEffort(rawValue: suffix.lowercased())
                    else { continue }
                    let variantID = "\(groupID)-\(suffix.lowercased())"
                    groupedVariantOwner[variantID] = (groupID, effort)
                }
            }
        }

        // Precompute bundled catalog family reverse map: variantID -> (family, level)
        let catalogFamilies = ModelsCatalog.models(for: AntigravityModels.provider)
        var catalogVariantOwner: [String: (family: Model, level: AgentReasoningEffort)] = [:]
        for family in catalogFamilies {
            guard let map = family.thinkingLevelMap else { continue }
            for (levelKey, variant) in map {
                guard let variant, let effort = AgentReasoningEffort(rawValue: levelKey) else { continue }
                catalogVariantOwner[variant] = (family, effort)
            }
        }

        struct RawEntry {
            let id: String
            let dict: [String: Any]
            let familyID: String
            let level: AgentReasoningEffort?
            let isTiered: Bool
            let catalogFamily: Model?
            let modelEnum: String?
            let modelProvider: String?
        }

        var enabledEntries: [RawEntry] = []
        for id in orderedIDs {
            guard let dict = rawModels[id] as? [String: Any], isEnabledChatModel(id: id, dict: dict) else {
                continue
            }
            let modelEnum = (dict["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedEnum = (modelEnum?.isEmpty == false) ? modelEnum : nil
            let rawProvider = (dict["modelProvider"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedProvider = (rawProvider?.isEmpty == false) ? rawProvider : nil

            if let grouped = groupedVariantOwner[id] {
                let catalog = ModelsCatalog.model(provider: AntigravityModels.provider, id: grouped.familyID)
                enabledEntries.append(RawEntry(
                    id: id,
                    dict: dict,
                    familyID: grouped.familyID,
                    level: grouped.level,
                    isTiered: false,
                    catalogFamily: catalog,
                    modelEnum: resolvedEnum,
                    modelProvider: resolvedProvider,
                ))
                continue
            }
            if let mapped = catalogVariantOwner[id] {
                enabledEntries.append(RawEntry(
                    id: id,
                    dict: dict,
                    familyID: mapped.family.id,
                    level: mapped.level,
                    isTiered: false,
                    catalogFamily: mapped.family,
                    modelEnum: resolvedEnum,
                    modelProvider: resolvedProvider,
                ))
                continue
            }
            if let matched = matchSuffix(id) {
                let catalog = ModelsCatalog.model(provider: AntigravityModels.provider, id: matched.familyID)
                enabledEntries.append(RawEntry(
                    id: id,
                    dict: dict,
                    familyID: matched.familyID,
                    level: matched.level,
                    isTiered: false,
                    catalogFamily: catalog,
                    modelEnum: resolvedEnum,
                    modelProvider: resolvedProvider,
                ))
                continue
            }
            if id.lowercased().hasSuffix("-tiered"), id.count > "-tiered".count {
                let baseFamily = String(id.dropLast("-tiered".count))
                let catalog = ModelsCatalog.model(provider: AntigravityModels.provider, id: baseFamily)
                enabledEntries.append(RawEntry(
                    id: id,
                    dict: dict,
                    familyID: baseFamily,
                    level: nil,
                    isTiered: true,
                    catalogFamily: catalog,
                    modelEnum: resolvedEnum,
                    modelProvider: resolvedProvider,
                ))
                continue
            }
            let catalog = ModelsCatalog.model(provider: AntigravityModels.provider, id: id)
            enabledEntries.append(RawEntry(
                id: id,
                dict: dict,
                familyID: id,
                level: nil,
                isTiered: false,
                catalogFamily: catalog,
                modelEnum: resolvedEnum,
                modelProvider: resolvedProvider,
            ))
        }

        // Group variants under their family ID while preserving order of first appearance.
        var familyOrder: [String] = []
        var grouped: [String: [RawEntry]] = [:]
        for entry in enabledEntries {
            if grouped[entry.familyID] == nil {
                familyOrder.append(entry.familyID)
            }
            grouped[entry.familyID, default: []].append(entry)
        }

        var result: [AntigravityCachedModel] = []
        for familyID in familyOrder {
            guard let variants = grouped[familyID], let primary = variants.first else { continue }
            let leveled = variants.filter { $0.level != nil }
            let tiered = variants.first { $0.isTiered }

            var variantEnums: [String: String] = [:]
            var variantProviders: [String: String] = [:]
            for variant in variants {
                if let modelEnum = variant.modelEnum {
                    variantEnums[variant.id] = modelEnum
                }
                if let modelProvider = variant.modelProvider {
                    variantProviders[variant.id] = modelProvider
                }
            }
            let storedEnums = variantEnums.isEmpty ? nil : variantEnums
            let storedProviders = variantProviders.isEmpty ? nil : variantProviders

            if !leveled.isEmpty {
                var map: [String: String?] = [
                    AgentReasoningEffort.off.rawValue: nil,
                    AgentReasoningEffort.minimal.rawValue: nil,
                    AgentReasoningEffort.low.rawValue: nil,
                    AgentReasoningEffort.medium.rawValue: nil,
                    AgentReasoningEffort.high.rawValue: nil,
                    AgentReasoningEffort.xhigh.rawValue: nil,
                    AgentReasoningEffort.max.rawValue: nil,
                ]
                var availableLevels: Set<AgentReasoningEffort> = []
                for variant in leveled {
                    guard let level = variant.level else { continue }
                    map[level.rawValue] = variant.id
                    availableLevels.insert(level)
                }
                let efforts = AgentReasoningEffort.allCases
                    .filter { availableLevels.contains($0) }
                    .map(\.rawValue)

                let catalog = primary.catalogFamily
                let supplement = AntigravityCatalogSupplement.entry(for: familyID)
                let displayName = catalog?.name
                    ?? supplement?.name
                    ?? strippedDisplayName(
                        (primary.dict["displayName"] as? String) ?? familyID,
                        fallbackID: familyID,
                    )
                let metadata = modelMetadata(
                    id: familyID,
                    dict: primary.dict,
                    catalog: catalog,
                    supplement: supplement,
                    hasLevelVariants: true,
                )
                result.append(AntigravityCachedModel(
                    id: familyID,
                    name: displayName,
                    contextWindow: metadata.contextWindow,
                    maxTokens: metadata.maxTokens,
                    acceptsImages: metadata.acceptsImages,
                    reasoning: !efforts.isEmpty || metadata.reasoning,
                    efforts: efforts,
                    thinkingLevelMap: map,
                    variantEnums: storedEnums,
                    variantProviders: storedProviders,
                ))
            } else if let tiered {
                // When Code Assist serves only `<family>-tiered` (which takes
                // `thinkingLevel` in `generationConfig.thinkingConfig`), expose
                // the family ID with every supported effort mapped to that
                // `-tiered` wire ID so `variantId` always emits the valid ID.
                let catalog = tiered.catalogFamily
                let supplement = AntigravityCatalogSupplement.entry(for: familyID)
                let displayName = catalog?.name
                    ?? supplement?.name
                    ?? strippedDisplayName(
                        (tiered.dict["displayName"] as? String) ?? familyID,
                        fallbackID: familyID,
                    )
                let metadata = modelMetadata(
                    id: familyID,
                    dict: tiered.dict,
                    catalog: catalog,
                    supplement: supplement,
                    hasLevelVariants: true,
                )
                let map: [String: String?] = [
                    AgentReasoningEffort.off.rawValue: nil,
                    AgentReasoningEffort.minimal.rawValue: nil,
                    AgentReasoningEffort.low.rawValue: tiered.id,
                    AgentReasoningEffort.medium.rawValue: tiered.id,
                    AgentReasoningEffort.high.rawValue: tiered.id,
                    AgentReasoningEffort.xhigh.rawValue: nil,
                    AgentReasoningEffort.max.rawValue: nil,
                ]
                result.append(AntigravityCachedModel(
                    id: familyID,
                    name: displayName,
                    contextWindow: metadata.contextWindow,
                    maxTokens: metadata.maxTokens,
                    acceptsImages: metadata.acceptsImages,
                    reasoning: true,
                    efforts: [
                        AgentReasoningEffort.low.rawValue,
                        AgentReasoningEffort.medium.rawValue,
                        AgentReasoningEffort.high.rawValue,
                    ],
                    thinkingLevelMap: map,
                    variantEnums: storedEnums,
                    variantProviders: storedProviders,
                ))
            } else {
                let catalog = primary.catalogFamily
                let supplement = AntigravityCatalogSupplement.entry(for: primary.id)
                let displayName = catalog?.name ?? supplement?.name ?? {
                    let raw = (primary.dict["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    return (raw?.isEmpty == false ? raw! : primary.id)
                }()
                let metadata = modelMetadata(
                    id: primary.id,
                    dict: primary.dict,
                    catalog: catalog,
                    supplement: supplement,
                    hasLevelVariants: false,
                )
                let efforts: [String]
                if let catalog {
                    efforts = supportedThinkingLevels(catalog).map(\.rawValue)
                } else if let supplement {
                    efforts = supplement.efforts
                } else if metadata.reasoning {
                    efforts = [
                        AgentReasoningEffort.low.rawValue,
                        AgentReasoningEffort.medium.rawValue,
                        AgentReasoningEffort.high.rawValue,
                    ]
                } else {
                    efforts = []
                }
                result.append(AntigravityCachedModel(
                    id: primary.id,
                    name: displayName,
                    contextWindow: metadata.contextWindow,
                    maxTokens: metadata.maxTokens,
                    acceptsImages: metadata.acceptsImages,
                    reasoning: metadata.reasoning,
                    efforts: efforts,
                    thinkingLevelMap: nil,
                    variantEnums: storedEnums,
                    variantProviders: storedProviders,
                ))
            }
        }
        return result
    }

    private static func isEnabledChatModel(id: String, dict: [String: Any]) -> Bool {
        guard !id.isEmpty, id.count <= 256, AntigravityOAuth.isChatModel(id) else { return false }
        if dict["isInternal"] as? Bool == true { return false }
        if dict["disabled"] as? Bool == true || id.hasSuffix("-disabled") { return false }
        if let tag = dict["tagTitle"] as? String, tag.caseInsensitiveCompare("Unavailable") == .orderedSame {
            return false
        }
        if id.hasSuffix("-image") || id == "gemini-3.1-flash-image" || dict["isImageOnly"] as? Bool == true {
            return false
        }
        if retiredModels.contains(id) || id.hasPrefix("gemini-2.5-") {
            return false
        }
        return true
    }

    private static func matchSuffix(_ id: String) -> (familyID: String, level: AgentReasoningEffort)? {
        let lower = id.lowercased()
        for entry in levelSuffixes where lower.hasSuffix(entry.suffix) && id.count > entry.suffix.count {
            let prefix = String(id.dropLast(entry.suffix.count))
            return (prefix, entry.level)
        }
        return nil
    }

    private static func strippedDisplayName(_ raw: String, fallbackID: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return fallbackID }
        for entry in levelSuffixes {
            if name.lowercased().hasSuffix(entry.titleSuffix.lowercased()), name.count > entry.titleSuffix.count {
                name = String(name.dropLast(entry.titleSuffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }
        return name.isEmpty ? fallbackID : name
    }

    private static func modelMetadata(
        id: String,
        dict: [String: Any],
        catalog: Model?,
        supplement: AntigravityCachedModel?,
        hasLevelVariants: Bool,
    ) -> (contextWindow: Int, maxTokens: Int, acceptsImages: Bool, reasoning: Bool) {
        let lower = id.lowercased()
        let isClaude = lower.contains("claude")
        let defaultContext = isClaude ? 250_000 : (lower.contains("gemini-4-neon") ? 512_000 : 1_048_576)
        let defaultOutput = isClaude ? 64_000 : 65_536

        let contextWindow: Int = (dict["contextWindow"] as? Int)
            ?? (dict["maxInputTokens"] as? Int)
            ?? ((dict["maxTokens"] as? Int).flatMap { $0 >= 128_000 ? $0 : nil })
            ?? catalog?.contextWindow
            ?? supplement?.contextWindow
            ?? defaultContext
        let maxTokens: Int = (dict["maxOutputTokens"] as? Int)
            ?? catalog?.maxTokens
            ?? supplement?.maxTokens
            ?? defaultOutput
        let acceptsImages: Bool = (dict["supportsImages"] as? Bool)
            ?? catalog?.input.contains(.image)
            ?? supplement?.acceptsImages
            ?? !lower.hasPrefix("gpt-oss")
        let reasoning: Bool = (dict["supportsThinking"] as? Bool)
            ?? catalog?.reasoning
            ?? supplement?.reasoning
            ?? (hasLevelVariants || (!lower.hasPrefix("gpt-oss") && !(isClaude && !lower.contains("thinking"))))
        return (contextWindow, maxTokens, acceptsImages, reasoning)
    }
}

/// Per-account live Antigravity model catalog cache, persisted without
/// credentials under `LurosDataRoot` so both `credential-import` and chat
/// session workers resolve the exact live variants and `model_enum` labels
/// for each account.
public final class AntigravityModelCache: @unchecked Sendable {
    public static let shared = AntigravityModelCache()

    private struct StoredCatalog: Codable {
        var fetchedAt: Date
        var projectID: String?
        var models: [AntigravityCachedModel]
    }

    private struct Key: Hashable {
        var rootPath: String
        var storeID: String
    }

    private let lock = NSLock()
    private var memory: [Key: StoredCatalog] = [:]
    private var projectToStore: [String: Key] = [:]
    private var enumsByProject: [String: [String: String]] = [:]
    private var providersByProject: [String: [String: String]] = [:]

    public init() {}

    public func models(for storeID: String, dataRoot: LurosDataRoot? = nil) -> [AntigravityCachedModel]? {
        catalog(for: storeID, dataRoot: dataRoot)?.models
    }

    public func isFresh(for storeID: String, maxAge: TimeInterval, dataRoot: LurosDataRoot? = nil) -> Bool {
        guard let entry = catalog(for: storeID, dataRoot: dataRoot) else { return false }
        return Date().timeIntervalSince(entry.fetchedAt) < maxAge
    }

    public func projectID(for storeID: String, dataRoot: LurosDataRoot? = nil) -> String? {
        catalog(for: storeID, dataRoot: dataRoot)?.projectID
    }

    public func model(for storeID: String, id: String, dataRoot: LurosDataRoot? = nil) -> AntigravityCachedModel? {
        guard let list = models(for: storeID, dataRoot: dataRoot) else { return nil }
        if let exact = list.first(where: { $0.id == id }) {
            return exact
        }
        for family in list {
            if family.thinkingLevelMap?.values.contains(where: { $0 == id }) == true {
                return AntigravityCachedModel(
                    id: id,
                    name: family.name,
                    contextWindow: family.contextWindow,
                    maxTokens: family.maxTokens,
                    acceptsImages: family.acceptsImages,
                    reasoning: family.reasoning,
                    efforts: family.efforts,
                    thinkingLevelMap: nil,
                    variantEnums: family.variantEnums,
                    variantProviders: family.variantProviders,
                )
            }
        }
        return nil
    }

    public func store(
        _ models: [AntigravityCachedModel],
        for storeID: String,
        projectID: String? = nil,
        dataRoot: LurosDataRoot? = nil,
    ) {
        let root = dataRoot ?? .current
        let key = Key(rootPath: root.url.path, storeID: storeID)
        let resolvedProject = projectID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveProject = (resolvedProject?.isEmpty == false)
            ? resolvedProject
            : lock.withLock { memory[key]?.projectID }
        let entry = StoredCatalog(fetchedAt: Date(), projectID: effectiveProject, models: models)
        lock.withLock {
            memory[key] = entry
            indexLocked(entry, for: key)
        }
        writeToDisk(entry, storeID: storeID, dataRoot: root)
    }

    public func bindProject(_ projectID: String, to storeID: String, dataRoot: LurosDataRoot? = nil) {
        let trimmed = projectID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let root = dataRoot ?? .current
        let key = Key(rootPath: root.url.path, storeID: storeID)
        _ = catalog(for: storeID, dataRoot: root)
        lock.withLock {
            projectToStore[trimmed] = key
            if var entry = memory[key] {
                entry.projectID = trimmed
                memory[key] = entry
                indexLocked(entry, for: key)
            }
        }
    }

    public func modelEnum(projectID: String, variantID: String) -> String? {
        let trimmed = projectID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return lock.withLock { enumsByProject[trimmed]?[variantID] }
    }

    public func modelProvider(projectID: String, variantID: String) -> String? {
        let trimmed = projectID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return lock.withLock { providersByProject[trimmed]?[variantID] }
    }

    public func models(forProject projectID: String) -> [AntigravityCachedModel]? {
        let trimmed = projectID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return lock.withLock {
            guard let key = projectToStore[trimmed] else { return nil }
            return memory[key]?.models
        }
    }

    public func remove(storeID: String, dataRoot: LurosDataRoot? = nil) {
        let root = dataRoot ?? .current
        let key = Key(rootPath: root.url.path, storeID: storeID)
        lock.withLock {
            if let removed = memory.removeValue(forKey: key), let projectID = removed.projectID {
                if projectToStore[projectID] == key {
                    projectToStore.removeValue(forKey: projectID)
                    enumsByProject.removeValue(forKey: projectID)
                    providersByProject.removeValue(forKey: projectID)
                }
            }
            projectToStore = projectToStore.filter { $0.value != key }
        }
        let url = root.antigravityModelsFile(for: storeID)
        try? FileManager.default.removeItem(at: url)
    }

    private func catalog(for storeID: String, dataRoot: LurosDataRoot?) -> StoredCatalog? {
        let root = dataRoot ?? .current
        let key = Key(rootPath: root.url.path, storeID: storeID)
        if let cached = lock.withLock({ memory[key] }) {
            return cached
        }
        guard let disk = readFromDisk(storeID: storeID, dataRoot: root) else { return nil }
        lock.withLock {
            memory[key] = disk
            indexLocked(disk, for: key)
        }
        return disk
    }

    private func indexLocked(_ entry: StoredCatalog, for key: Key) {
        guard let projectID = entry.projectID, !projectID.isEmpty else { return }
        projectToStore[projectID] = key
        var enumMap: [String: String] = [:]
        var providerMap: [String: String] = [:]
        for model in entry.models {
            for (variantID, modelEnum) in model.variantEnums ?? [:] {
                enumMap[variantID] = modelEnum
            }
            for (variantID, modelProvider) in model.variantProviders ?? [:] {
                providerMap[variantID] = modelProvider
            }
        }
        enumsByProject[projectID] = enumMap
        providersByProject[projectID] = providerMap
    }

    private func readFromDisk(storeID: String, dataRoot: LurosDataRoot) -> StoredCatalog? {
        let url = dataRoot.antigravityModelsFile(for: storeID)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let data = try Data(contentsOf: url)
            return try JSONCoding.decode(StoredCatalog.self, from: data)
        } catch {
            UnreadableFile.setAside(url)
            return nil
        }
    }

    private func writeToDisk(_ catalog: StoredCatalog, storeID: String, dataRoot: LurosDataRoot) {
        let url = dataRoot.antigravityModelsFile(for: storeID)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONCoding.encode(catalog)
            try data.write(to: url, options: .atomic)
        } catch {
            // Non-fatal: in-memory cache still holds the fetched roster for this process.
        }
    }
}
