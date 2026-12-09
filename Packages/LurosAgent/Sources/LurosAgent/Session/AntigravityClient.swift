import Foundation
import KWWKAI
import LurosCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Up-to-date Antigravity Hub version and User-Agent builder.
///
/// `kwwk`'s bundled `AntigravityHubVersion` falls back to `2.9.1`, caches a
/// failed manifest fetch for six hours, and omits the `(aidev_client; ...; cl=...)`
/// metadata that Code Assist expects for newer Gemini 4 and Claude 5.5 models.
public actor AntigravityHubVersionClient {
    public static let shared = AntigravityHubVersionClient()

    public static let fallbackVersion = "2.35.2"
    public static let fallbackChangelist = "1029311855"
    public static let cliUserAgent = "antigravity/cli/1.5.18 (aidev_client; os_type=darwin; arch=arm64; cl=1030252320; auth_method=consumer)"
    public static let manifestURL = URL(
        string: "https://antigravity-hub-auto-updater-974169037036.us-central1.run.app/manifest/latest-arm64-mac.yml",
    )!
    public static let cacheLifetime: TimeInterval = 6 * 60 * 60

    /// Verified Hub changelists from official `language_server` metadata.
    /// Each version and `cl=` belong to the same real build; unknown newer
    /// manifest versions stay on the newest verified `(version, cl)` pair
    /// rather than pairing an unverified version with an older build's `cl=`.
    private static let changelists: [String: String] = [
        "2.23.0": "998057262",
        "2.24.0": "1000335682",
        "2.29.0": "1013060670",
        "2.32.1": "1021296516",
        "2.32.2": "1022991777",
        "2.33.0": "1023160026",
        "2.34.0": "1026637980",
        "2.35.0": "1028447422",
        "2.35.1": "1029194470",
        "2.35.2": "1029311855",
    ]

    private let fixed: String?
    private var version = fallbackVersion
    private var lastSucceededAt: Date?
    private var inFlight: Task<String?, Never>?

    public init(fixed: String? = nil) {
        self.fixed = fixed
    }

    public func currentVersion(client: any HTTPClient = URLSessionHTTPClient.shared) async -> String {
        if let fixed { return fixed }
        if let lastSucceededAt, Date().timeIntervalSince(lastSucceededAt) < Self.cacheLifetime {
            return version
        }
        if let inFlight {
            return await inFlight.value ?? version
        }
        let task = Task<String?, Never> {
            await Self.fetch(client: client)
        }
        inFlight = task
        let fetched = await task.value
        inFlight = nil
        if let fetched {
            version = Self.isAtLeast(fetched, floor: Self.fallbackVersion) ? fetched : Self.fallbackVersion
            lastSucceededAt = Date()
        }
        return version
    }

    public func userAgent(client: any HTTPClient = URLSessionHTTPClient.shared) async -> String {
        let resolved = await currentVersion(client: client)
        return Self.formatUserAgent(version: resolved)
    }

    public static func formatUserAgent(version: String) -> String {
        if isAtLeast(version, floor: fallbackVersion), let cl = changelists[version] {
            return "antigravity/hub/\(version) (aidev_client; os_type=darwin; arch=arm64; cl=\(cl))"
        }
        if let cl = changelists[version], isAtLeast(version, floor: "2.32.1") {
            return "antigravity/hub/\(version) (aidev_client; os_type=darwin; arch=arm64; cl=\(cl))"
        }
        return "antigravity/hub/\(fallbackVersion) (aidev_client; os_type=darwin; arch=arm64; cl=\(fallbackChangelist))"
    }

    static func fetch(client: any HTTPClient) async -> String? {
        let cancellation = CancellationHandle()
        let timeout = Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            cancellation.cancel()
        }
        defer { timeout.cancel() }
        guard let (response, body) = try? await client.request(
            url: manifestURL,
            method: "GET",
            headers: [
                "User-Agent": "electron-builder",
                "Cache-Control": "no-cache",
            ],
            body: nil,
            cancellation: cancellation,
        ), (200 ..< 300).contains(response.statusCode)
        else { return nil }
        return parse(manifest: String(decoding: body.prefix(64 << 10), as: UTF8.self))
    }

    static func parse(manifest: String) -> String? {
        for line in manifest.split(whereSeparator: \.isNewline) {
            guard line.hasPrefix("version:") else { continue }
            let value = line.dropFirst("version:".count)
                .trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
            guard !value.isEmpty, value.allSatisfy({ $0.isNumber || $0 == "." }) else { return nil }
            return value
        }
        return nil
    }

    static func isAtLeast(_ candidate: String, floor: String) -> Bool {
        let left = candidate.split(separator: ".").compactMap { Int($0) }
        let right = floor.split(separator: ".").compactMap { Int($0) }
        let count = max(left.count, right.count)
        for index in 0 ..< count {
            let l = index < left.count ? left[index] : 0
            let r = index < right.count ? right[index] : 0
            if l != r { return l > r }
        }
        return true
    }
}

/// Live Antigravity discovery & metadata refresh using the current Hub
/// User-Agent and daily/prod host routing.
public enum AntigravityLiveDiscovery {
    public static let dailyHost = AntigravityOAuth.dailyHost
    public static let sandboxDailyHost = "https://daily-cloudcode-pa.sandbox.googleapis.com"
    public static let productionHost = AntigravityOAuth.productionHost

    public struct DiscoveryError: Error, LocalizedError, Sendable, Equatable {
        public let method: String
        public let status: Int
        public let message: String

        public init(method: String, status: Int, message: String) {
            self.method = method
            self.status = status
            self.message = message
        }

        public var errorDescription: String? {
            "Antigravity: \(message) (\(method) \(status))"
        }
    }

    public struct AccountMetadata: Sendable, Equatable {
        public var projectId: String?
        public var tier: String?
        public var paidTier: String?
    }

    /// Queries `loadCodeAssist` on `dailyHost` first (matching `agy` and
    /// `CLIProxyAPI`), falling back to `productionHost`, so `projectId`,
    /// `tier`, and `paidTier` stay current when a Google One plan changes.
    public static func loadCodeAssist(
        access: String,
        client: any HTTPClient = URLSessionHTTPClient.shared,
        versionClient: AntigravityHubVersionClient = .shared,
    ) async -> AccountMetadata? {
        let userAgent = await versionClient.userAgent(client: client)
        let body = (try? JSONSerialization.data(withJSONObject: ["metadata": ["ideType": "ANTIGRAVITY"]])) ?? Data("{}".utf8)
        for host in [dailyHost, productionHost] {
            guard let url = URL(string: "\(host)/v1internal:loadCodeAssist") else { continue }
            let cancellation = CancellationHandle()
            let timeout = Task {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                cancellation.cancel()
            }
            defer { timeout.cancel() }
            guard let (response, data) = try? await client.request(
                url: url,
                method: "POST",
                headers: [
                    "Content-Type": "application/json",
                    "Authorization": "Bearer \(access)",
                    "User-Agent": userAgent,
                ],
                body: body,
                cancellation: cancellation,
            ), (200 ..< 300).contains(response.statusCode),
                let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { continue }
            let projectId: String? = {
                if let id = object["cloudaicompanionProject"] as? String, !id.isEmpty { return id }
                if let proj = object["cloudaicompanionProject"] as? [String: Any],
                   let id = proj["id"] as? String, !id.isEmpty
                {
                    return id
                }
                return nil
            }()
            let tier = (object["currentTier"] as? [String: Any])?["id"] as? String
            let paidTier = (object["paidTier"] as? [String: Any])?["id"] as? String
            if projectId != nil || tier != nil || paidTier != nil {
                return AccountMetadata(projectId: projectId, tier: tier, paidTier: paidTier)
            }
        }
        return nil
    }

    static func tiersToAsk(tier: String?, paidTier: String?) -> [String] {
        var out: [String] = []
        for candidate in [paidTier, tier] {
            guard let candidate, !candidate.isEmpty,
                  candidate != "free-tier", candidate != "legacy-tier",
                  !out.contains(candidate)
            else { continue }
            out.append(candidate)
        }
        return out + [""]
    }

    /// Fetches `fetchAvailableModels` with the updated Hub User-Agent and
    /// account entitlements, returning the raw JSON payload.
    public static func fetchAvailableModels(
        credentials: OAuthCredentials,
        client: any HTTPClient = URLSessionHTTPClient.shared,
        versionClient: AntigravityHubVersionClient = .shared,
        refusedTiers: AntigravityRefusedTiers = .shared,
    ) async throws -> [String: Any] {
        guard let projectId = AntigravityOAuth.projectId(credentials) else {
            throw OAuthError.invalidResponse("the Antigravity login names no Google Cloud project")
        }
        let userAgent = await versionClient.userAgent(client: client)
        let tiers = tiersToAsk(
            tier: AntigravityOAuth.tier(credentials),
            paidTier: AntigravityOAuth.paidTier(credentials),
        )
        var lastError: Error = OAuthError.invalidResponse("Antigravity listed no models")
        var had404 = false
        for host in [dailyHost, productionHost, sandboxDailyHost] {
            for tier in tiers {
                var bodyObj: [String: Any] = ["project": projectId]
                if !tier.isEmpty {
                    bodyObj["entitlement"] = ["userTier": tier]
                }
                let bodyData = try JSONSerialization.data(withJSONObject: bodyObj)
                guard let url = URL(string: "\(host)/v1internal:fetchAvailableModels") else { continue }
                let (response, data) = try await client.request(
                    url: url,
                    method: "POST",
                    headers: [
                        "Content-Type": "application/json",
                        "Authorization": "Bearer \(credentials.access)",
                        "User-Agent": userAgent,
                    ],
                    body: bodyData,
                )
                let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                if (200 ..< 300).contains(response.statusCode) {
                    if let object, let models = object["models"] as? [String: Any], !models.isEmpty {
                        return object
                    }
                    continue
                }
                let message = apiErrorText(object, data: data)
                let err = DiscoveryError(
                    method: "fetchAvailableModels",
                    status: response.statusCode,
                    message: message,
                )
                if response.statusCode == 401 {
                    throw err
                }
                if response.statusCode == 404 {
                    had404 = true
                }
                if !tier.isEmpty, response.statusCode == 400 || response.statusCode == 404 {
                    lastError = err
                    continue
                }
                lastError = err
                if host == dailyHost, response.statusCode == 403 {
                    break
                }
            }
        }
        if had404, let url = URL(string: "\(dailyHost)/v1internal:fetchAvailableModels") {
            let bodyData = try JSONSerialization.data(withJSONObject: ["project": projectId])
            if let (response, data) = try? await client.request(
                url: url,
                method: "POST",
                headers: [
                    "Content-Type": "application/json",
                    "Authorization": "Bearer \(credentials.access)",
                    "User-Agent": AntigravityHubVersionClient.cliUserAgent,
                ],
                body: bodyData,
            ), (200 ..< 300).contains(response.statusCode),
                let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                let models = object["models"] as? [String: Any], !models.isEmpty
            {
                return object
            }
        }
        _ = refusedTiers
        throw lastError
    }

    public static func retrieveUserQuotaSummary(
        credentials: OAuthCredentials,
        client: any HTTPClient = URLSessionHTTPClient.shared,
        versionClient: AntigravityHubVersionClient = .shared,
    ) async throws -> [String: Any] {
        guard let projectId = AntigravityOAuth.projectId(credentials) else {
            throw OAuthError.invalidResponse("the Antigravity login names no Google Cloud project")
        }
        let userAgent = await versionClient.userAgent(client: client)
        let bodyData = try JSONSerialization.data(withJSONObject: ["project": projectId])
        var lastError: Error = OAuthError.invalidResponse("Antigravity returned no quota summary")
        for host in [dailyHost, productionHost] {
            guard let url = URL(string: "\(host)/v1internal:retrieveUserQuotaSummary") else { continue }
            let (response, data) = try await client.request(
                url: url,
                method: "POST",
                headers: [
                    "Content-Type": "application/json",
                    "Authorization": "Bearer \(credentials.access)",
                    "User-Agent": userAgent,
                ],
                body: bodyData,
            )
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            if (200 ..< 300).contains(response.statusCode) {
                return object ?? [:]
            }
            let err = DiscoveryError(
                method: "retrieveUserQuotaSummary",
                status: response.statusCode,
                message: apiErrorText(object, data: data),
            )
            if response.statusCode == 401 || response.statusCode == 403 || response.statusCode == 429 {
                throw err
            }
            lastError = err
        }
        throw lastError
    }

    private static func apiErrorText(_ object: [String: Any]?, data: Data) -> String {
        if let error = object?["error"] as? [String: Any],
           let message = error["message"] as? String, !message.isEmpty
        {
            return message
        }
        if let message = object?["message"] as? String, !message.isEmpty {
            return message
        }
        let text = String(decoding: data.prefix(300), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "HTTP error" : text
    }
}

/// `HTTPClient` wrapper for Antigravity `streamGenerateContent` requests.
///
/// Upgrades `kwwk`'s outgoing requests without modifying pinned `kwwk` source:
/// 1. Replaces `User-Agent` with the current `antigravity/hub/<ver> (aidev_client; ...)` string.
/// 2. Injects Antigravity's `requestId` (`agent/<cascade>/<stamp>/<trajectory>/<step>`)
///    and `request.labels` (`cascade_id`, `root_cascade_id`, `trajectory_id`,
///    `request_id`, `last_step_index`, `model_enum`, `used_claude`,
///    `used_claude_conservative`, `used_non_gemini_model`).
/// 3. Preserves `xhigh` / `max` `thinkingLevel` when `sent` is an `-xhigh` or
///    `-max` variant (`kwwk` clamps `.xhigh` and `.max` to `"high"`).
/// 4. When `dailyHost` answers HTTP 404 `"Requested entity was not found"`,
///    retries once against alternate Code Assist hosts (`cloudcode-pa`,
///    `daily-cloudcode-pa.sandbox`) or a live-cached variant ID, returning an
///    alternate only on a `2xx` response.
public final class AntigravityTransportClient: HTTPClient, @unchecked Sendable {
    public static let shared = AntigravityTransportClient()

    private struct SessionIDs {
        var cascade: String
        var trajectory: String
        var lastMillis: Int64
    }

    private let inner: any HTTPClient
    private let versionClient: AntigravityHubVersionClient
    private let lock = NSLock()
    private var sessions: [String: SessionIDs] = [:]

    public init(
        inner: any HTTPClient = URLSessionHTTPClient.shared,
        versionClient: AntigravityHubVersionClient = .shared,
    ) {
        self.inner = inner
        self.versionClient = versionClient
    }

    public func stream(
        url: URL,
        method: String,
        headers: [String: String],
        body: Data?,
        cancellation: CancellationHandle?,
    ) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        try await stream(
            url: url,
            method: method,
            headers: headers,
            body: body,
            cancellation: cancellation,
            timeoutSeconds: URLSessionHTTPClient.defaultIdleTimeoutSeconds,
        )
    }

    public func stream(
        url: URL,
        method: String,
        headers: [String: String],
        body: Data?,
        cancellation: CancellationHandle?,
        timeoutSeconds: TimeInterval,
    ) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        guard url.path.contains("v1internal:") else {
            return try await inner.stream(
                url: url,
                method: method,
                headers: headers,
                body: body,
                cancellation: cancellation,
                timeoutSeconds: timeoutSeconds,
            )
        }

        var upgradedHeaders = headers
        let incomingUA = upgradedHeaders.first { $0.key.caseInsensitiveCompare("User-Agent") == .orderedSame }?.value
        if incomingUA?.lowercased().hasPrefix("antigravity/cli/") != true {
            upgradedHeaders["User-Agent"] = await versionClient.userAgent(client: inner)
        }
        let rewrittenBody = body.map(enhanceEnvelope) ?? body

        let (response, stream) = try await inner.stream(
            url: url,
            method: method,
            headers: upgradedHeaders,
            body: rewrittenBody,
            cancellation: cancellation,
            timeoutSeconds: timeoutSeconds,
        )

        if response.statusCode == 403, url.path.contains("streamGenerateContent") {
            let errorBytes = await Self.drain(stream)
            return (response, Self.replay(Self.enriched403Payload(errorBytes)))
        }

        guard response.statusCode == 404,
              url.path.contains("streamGenerateContent")
        else {
            return (response, stream)
        }

        let errorBytes = await Self.drain(stream)
        let errorText = String(decoding: errorBytes, as: UTF8.self)
        guard errorText.lowercased().contains("requested entity was not found") else {
            return (response, Self.replay(errorBytes))
        }

        // If the request carried a bare family slug (or stale suffix), try any
        // live-cached variant first on the same host, then try alternate Code
        // Assist hosts. Only accept a 2xx response so an unrelated 429 on
        // production never masks a clean 404.
        if let alternateVariantBody = rewrittenBody.flatMap(fallbackVariantBody(for:)),
           let result = try? await inner.stream(
               url: url,
               method: method,
               headers: upgradedHeaders,
               body: alternateVariantBody,
               cancellation: cancellation,
               timeoutSeconds: timeoutSeconds,
           ),
           (200 ..< 300).contains(result.0.statusCode)
        {
            return result
        }

        let currentHost = url.host?.lowercased()
        let fallbackHosts = [
            AntigravityLiveDiscovery.productionHost,
            AntigravityLiveDiscovery.sandboxDailyHost,
            AntigravityLiveDiscovery.dailyHost,
        ]
        for base in fallbackHosts {
            guard let hostURL = URL(string: base),
                  hostURL.host?.lowercased() != currentHost,
                  var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            else { continue }
            components.scheme = hostURL.scheme
            components.host = hostURL.host
            components.port = hostURL.port
            guard let altURL = components.url else { continue }
            if let result = try? await inner.stream(
                url: altURL,
                method: method,
                headers: upgradedHeaders,
                body: rewrittenBody,
                cancellation: cancellation,
                timeoutSeconds: timeoutSeconds,
            ), (200 ..< 300).contains(result.0.statusCode) {
                return result
            }
        }

        // Try once with the Antigravity CLI signature on dailyHost when Hub UA returns 404.
        var cliHeaders = upgradedHeaders
        cliHeaders["User-Agent"] = AntigravityHubVersionClient.cliUserAgent
        if let result = try? await inner.stream(
            url: url,
            method: method,
            headers: cliHeaders,
            body: rewrittenBody,
            cancellation: cancellation,
            timeoutSeconds: timeoutSeconds,
        ), (200 ..< 300).contains(result.0.statusCode) {
            return result
        }

        return (response, Self.replay(errorBytes))
    }

    private static let identityPrefix = """
    <identity>
    You are Antigravity, a powerful agentic AI coding assistant designed by the Google Deepmind team working on Advanced Agentic Coding.
    You are pair programming with a USER to solve their coding task. The task may require creating a new codebase, modifying or debugging an existing codebase, or simply answering a question.
    </identity>
    """

    /// Rewrites an Antigravity `streamGenerateContent` JSON envelope in place.
    func enhanceEnvelope(_ data: Data) -> Data {
        guard var envelope = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              var request = envelope["request"] as? [String: Any]
        else { return data }

        var modelID = (envelope["model"] as? String) ?? ""
        let projectID = (envelope["project"] as? String) ?? ""
        let sessionID = (request["sessionId"] as? String) ?? ""
        let contents = (request["contents"] as? [[String: Any]]) ?? []

        // Guard against bare family slugs when the live cache has a variant map.
        if let models = AntigravityModelCache.shared.models(forProject: projectID),
           let family = models.first(where: { $0.id == modelID }),
           let map = family.thinkingLevelMap
        {
            let requestedLevel = ((request["generationConfig"] as? [String: Any])?["thinkingConfig"] as? [String: Any])?["thinkingLevel"] as? String
            let normalizedLevel = requestedLevel?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let normalizedLevel,
               let matched = map[normalizedLevel] ?? nil,
               !matched.isEmpty
            {
                modelID = matched
                envelope["model"] = matched
            } else {
                for level in ["high", "max", "xhigh", "medium", "low", "minimal"] {
                    if let variant = map[level] ?? nil, !variant.isEmpty {
                        modelID = variant
                        envelope["model"] = variant
                        break
                    }
                }
            }
        }

        // Prepend the official Hub <identity> block on systemInstruction when absent.
        if var sys = request["systemInstruction"] as? [String: Any],
           var parts = sys["parts"] as? [[String: Any]]
        {
            let combined = parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
            if !combined.contains("<identity>") {
                if let firstIndex = parts.firstIndex(where: { ($0["text"] as? String)?.isEmpty == false }),
                   let existing = parts[firstIndex]["text"] as? String
                {
                    parts[firstIndex]["text"] = Self.identityPrefix + "\n\n" + existing
                } else {
                    parts.insert(["text": Self.identityPrefix], at: 0)
                }
                sys["parts"] = parts
                request["systemInstruction"] = sys
            }
        } else {
            request["systemInstruction"] = [
                "role": "user",
                "parts": [["text": Self.identityPrefix]],
            ]
        }

        // Fix `thinkingLevel` when kwwk clamped `-xhigh` / `-max` to `"high"`.
        if var genConfig = request["generationConfig"] as? [String: Any],
           var thinking = genConfig["thinkingConfig"] as? [String: Any]
        {
            let lowerModel = modelID.lowercased()
            if lowerModel.hasSuffix("-xhigh") {
                thinking["thinkingLevel"] = "xhigh"
            } else if lowerModel.hasSuffix("-max") {
                thinking["thinkingLevel"] = "max"
            }
            genConfig["thinkingConfig"] = thinking
            request["generationConfig"] = genConfig
        }

        // Compute session-scoped cascade/trajectory IDs and step counters.
        let sessionKey = "\(projectID)\u{0}\(sessionID)"
        let (cascade, trajectory, stamp) = nextSessionStamp(for: sessionKey)
        let (turns, results) = agentProgress(contents: contents)
        let lastStep = turns + results

        envelope["requestId"] = "agent/\(cascade)/\(stamp)/\(trajectory)/\(lastStep + 1)"

        var labels = (request["labels"] as? [String: String]) ?? [:]
        labels["cascade_id"] = cascade
        labels["root_cascade_id"] = cascade
        labels["trajectory_id"] = trajectory
        labels["request_id"] = "\(trajectory)-\(turns)"
        labels["last_step_index"] = "\(lastStep)"
        if let modelEnum = AntigravityModelCache.shared.modelEnum(projectID: projectID, variantID: modelID),
           !modelEnum.isEmpty
        {
            labels["model_enum"] = modelEnum
        }
        let lowerModel = modelID.lowercased()
        let cachedProvider = AntigravityModelCache.shared.modelProvider(projectID: projectID, variantID: modelID)
        let isClaude = (cachedProvider == "MODEL_PROVIDER_ANTHROPIC") || lowerModel.contains("claude")
        let isGemini = cachedProvider.map { $0 == "MODEL_PROVIDER_GOOGLE" } ?? lowerModel.contains("gemini")
        labels["used_claude"] = isClaude ? "true" : "false"
        labels["used_claude_conservative"] = isClaude ? "true" : "false"
        labels["used_non_gemini_model"] = isGemini ? "false" : "true"
        request["labels"] = labels

        envelope["request"] = request
        return (try? JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys, .withoutEscapingSlashes])) ?? data
    }

    private static func enriched403Payload(_ data: Data) -> Data {
        guard var root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              var error = root["error"] as? [String: Any]
        else { return data }
        let details = (error["details"] as? [[String: Any]]) ?? []
        let reason = details.compactMap { $0["reason"] as? String }.first { !$0.isEmpty }
        let message = (error["message"] as? String) ?? ""
        if let reason, !message.contains(reason) {
            error["message"] = message.isEmpty ? "[\(reason)]" : "[\(reason)] \(message)"
            root["error"] = error
            return (try? JSONSerialization.data(withJSONObject: root)) ?? data
        }
        return data
    }

    private func fallbackVariantBody(for data: Data) -> Data? {
        guard var envelope = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let modelID = envelope["model"] as? String,
              let projectID = envelope["project"] as? String,
              let models = AntigravityModelCache.shared.models(forProject: projectID)
        else { return nil }

        // Find matching family and pick a variant actually present on this account.
        guard let family = models.first(where: {
            $0.id == modelID || $0.thinkingLevelMap?.values.contains(where: { $0 == modelID }) == true
        }) else { return nil }

        let candidates = ["high", "medium", "low", "xhigh", "max"]
            .compactMap { family.thinkingLevelMap?[$0] ?? nil }
        guard let target = candidates.first(where: { $0 != modelID }) else { return nil }
        envelope["model"] = target
        if var request = envelope["request"] as? [String: Any],
           var labels = request["labels"] as? [String: String]
        {
            if let modelEnum = family.variantEnums?[target] {
                labels["model_enum"] = modelEnum
            } else {
                labels.removeValue(forKey: "model_enum")
            }
            request["labels"] = labels
            envelope["request"] = request
        }
        return try? JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private func nextSessionStamp(for key: String) -> (cascade: String, trajectory: String, stamp: Int64) {
        lock.withLock {
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            var current = sessions[key] ?? SessionIDs(
                cascade: UUID().uuidString.lowercased(),
                trajectory: UUID().uuidString.lowercased(),
                lastMillis: 0,
            )
            let stamp = max(nowMs, current.lastMillis + 1)
            current.lastMillis = stamp
            if sessions.count > 1024 {
                sessions.removeAll(keepingCapacity: true)
            }
            sessions[key] = current
            return (current.cascade, current.trajectory, stamp)
        }
    }

    private func agentProgress(contents: [[String: Any]]) -> (turns: Int, results: Int) {
        var turns = 0
        var results = 0
        for content in contents {
            let isModel = (content["role"] as? String) == "model"
            var generated = false
            for part in (content["parts"] as? [[String: Any]]) ?? [] {
                if part["functionResponse"] != nil || part["function_response"] != nil {
                    results += 1
                } else if isModel {
                    generated = true
                }
            }
            if generated {
                turns += 1
            }
        }
        return (turns, results)
    }

    private static func drain(_ stream: AsyncThrowingStream<Data, Error>) async -> Data {
        var collected = Data()
        do {
            for try await chunk in stream {
                if collected.count < 64 << 10 {
                    collected.append(chunk)
                }
            }
        } catch {}
        return collected
    }

    private static func replay(_ data: Data) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            if !data.isEmpty {
                continuation.yield(data)
            }
            continuation.finish()
        }
    }
}
