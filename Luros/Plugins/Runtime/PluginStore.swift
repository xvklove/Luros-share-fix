import CAppXPC
import CryptoKit
import Darwin
import Foundation
import LurosCore
import LurosProtocol

extension JSONValue {
    var objectValue: [String: JSONValue]? {
        if case let .object(dict) = self { return dict }
        return nil
    }

    var arrayValue: [JSONValue]? {
        if case let .array(arr) = self { return arr }
        return nil
    }
}

enum PluginStoreError: LocalizedError {
    case invalidID(String)
    case missingManifest
    case invalidManifest(String)
    case unsafePath(String)
    case invalidURL
    case downloadFailed
    case checksumMismatch(expected: String, actual: String)
    case pluginNotFound(String)

    var errorDescription: String? {
        switch self {
        case let .invalidID(id):
            String(localized: "Invalid plugin identifier: \(id)")
        case .missingManifest:
            String(localized: "The plugin package does not contain a manifest.json file.")
        case let .invalidManifest(detail):
            String(localized: "Invalid plugin manifest: \(detail)")
        case let .unsafePath(path):
            String(localized: "Unsafe plugin path: \(path)")
        case .invalidURL:
            String(localized: "Invalid plugin URL.")
        case .downloadFailed:
            String(localized: "Failed to download plugin package.")
        case let .checksumMismatch(expected, actual):
            String(localized: "Plugin SHA-256 verification failed (expected \(expected.prefix(12)), got \(actual.prefix(12))).")
        case let .pluginNotFound(id):
            String(localized: "Plugin not found: \(id)")
        }
    }
}

struct InstalledPluginRecord: Sendable, Hashable {
    var manifest: PluginManifest
    var directory: URL
    var enabled: Bool
    var sourceURL: String?
    var config: [String: JSONValue]
}

/// Manages installed plugins, `state.json`, ZIP installation/export, and
/// remote GitHub plugin catalog sources under `<DataRoot>/Plugins/`.
final class PluginStore: @unchecked Sendable {
    static let shared = PluginStore(root: DataFolder.app.root)

    let dataRoot: URL
    let pluginsDirectory: URL
    let stateURL: URL
    private let lock = NSLock()

    init(root: URL) {
        self.dataRoot = root
        self.pluginsDirectory = root.appendingPathComponent(PluginPaths.directoryName, isDirectory: true)
        self.stateURL = pluginsDirectory.appendingPathComponent(PluginPaths.stateFileName)
    }

    func ensureDirectory() throws {
        try FileManager.default.createDirectory(at: pluginsDirectory, withIntermediateDirectories: true)
    }

    func readState() -> PluginRegistryState {
        lock.lock()
        defer { lock.unlock() }
        return readStateUnlocked()
    }

    private func readStateUnlocked() -> PluginRegistryState {
        guard FileManager.default.fileExists(atPath: stateURL.path) else {
            return PluginRegistryState()
        }
        do {
            let data = try Data(contentsOf: stateURL)
            var state = try JSONDecoder().decode(PluginRegistryState.self, from: data)
            ensureDefaultSource(in: &state)
            return state
        } catch {
            // Preserve unreadable state rather than silently overwriting it with empty data.
            _ = try? UnreadableFile.setAside(stateURL)
            NSLog("Luros: set aside unreadable plugin state: %@", String(describing: error))
            return PluginRegistryState()
        }
    }

    private func ensureDefaultSource(in state: inout PluginRegistryState) {
        if !state.sources.items.contains(where: { $0.url == PluginPaths.defaultCatalogURL }) {
            var list = state.sources.items
            list.insert(
                PluginCatalogSource(
                    name: PluginPaths.defaultCatalogName,
                    url: PluginPaths.defaultCatalogURL,
                    isDefault: true
                ),
                at: 0
            )
            state.sources.items = list
        }
    }

    func writeState(_ state: PluginRegistryState) throws {
        lock.lock()
        defer { lock.unlock() }
        try writeStateUnlocked(state)
    }

    private func writeStateUnlocked(_ state: PluginRegistryState) throws {
        try ensureDirectory()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(state)
        try data.write(to: stateURL, options: .atomic)
        notify_post(PluginPaths.changedNotification)
        if state.hasEnabledPlugins {
            notify_post(PluginPaths.controlNotification)
        }
    }

    func installedPlugins() -> [InstalledPluginRecord] {
        let state = readState()
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: pluginsDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            // persisted-read: missing Plugins directory simply yields no plugins and writes nothing back.
            return []
        }

        var records: [InstalledPluginRecord] = []
        for folder in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let id = folder.lastPathComponent
            guard PluginManifest.isValidID(id) else { continue }
            let manifestURL = folder.appendingPathComponent("manifest.json")
            // persisted-read: skip one malformed plugin without discarding the rest.
            guard let data = try? Data(contentsOf: manifestURL),
                  let manifest = try? JSONDecoder().decode(PluginManifest.self, from: data),
                  manifest.id == id
            else {
                continue
            }
            let entry = state.entry(for: id)
            records.append(InstalledPluginRecord(
                manifest: manifest,
                directory: folder,
                enabled: entry?.enabled ?? false,
                sourceURL: entry?.sourceURL,
                config: entry?.config ?? [:]
            ))
        }
        return records
    }

    func pluginRecord(id: String) -> InstalledPluginRecord? {
        installedPlugins().first { $0.manifest.id == id }
    }

    func pluginDirectory(id: String) throws -> URL {
        guard PluginManifest.isValidID(id) else { throw PluginStoreError.invalidID(id) }
        return pluginsDirectory.appendingPathComponent(id, isDirectory: true)
    }

    func setEnabled(_ enabled: Bool, for id: String) throws {
        lock.lock()
        defer { lock.unlock() }
        var state = readStateUnlocked()
        var entry = state.entry(for: id) ?? PluginStateEntry(id: id, enabled: enabled)
        entry.enabled = enabled
        state.upsert(entry)
        try writeStateUnlocked(state)
        if !enabled { onNativeRestore?(id) }
    }

    // MARK: Native capability governance

    /// Set by the app to the executor's restore; nil in the standalone host.
    /// `nil` argument restores every plugin (master switch off).
    var onNativeRestore: ((String?) -> Void)?

    var nativeMasterEnabled: Bool { readState().nativeMasterOn }

    func setNativeMasterEnabled(_ enabled: Bool) throws {
        lock.lock()
        var state = readStateUnlocked()
        state.nativeMasterEnabled = enabled
        try writeStateUnlocked(state)
        lock.unlock()
        if !enabled { onNativeRestore?(nil) }
    }

    func nativeGranted(pluginID: String) -> Bool {
        readState().entry(for: pluginID)?.nativeGranted == true
    }

    func setNativeGranted(_ granted: Bool, pluginID: String) throws {
        lock.lock()
        var state = readStateUnlocked()
        var entry = state.entry(for: pluginID) ?? PluginStateEntry(id: pluginID, enabled: true)
        entry.nativeGranted = granted
        state.upsert(entry)
        try writeStateUnlocked(state)
        lock.unlock()
        if !granted { onNativeRestore?(pluginID) }
    }

    func updateConfig(_ config: [String: JSONValue], for id: String) throws {
        lock.lock()
        defer { lock.unlock() }
        var state = readStateUnlocked()
        var entry = state.entry(for: id) ?? PluginStateEntry(id: id, enabled: true)
        entry.config = config
        state.upsert(entry)
        try writeStateUnlocked(state)
    }

    func addSource(name: String, url: String) throws {
        guard let parsed = URL(string: url),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "https" || scheme == "http"
        else {
            throw PluginStoreError.invalidURL
        }
        lock.lock()
        defer { lock.unlock() }
        var state = readStateUnlocked()
        var sources = state.sources.items
        if !sources.contains(where: { $0.url == url }) {
            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            sources.append(PluginCatalogSource(
                name: trimmedName.isEmpty ? (parsed.host ?? url) : trimmedName,
                url: url,
                isDefault: false
            ))
            state.sources.items = sources
            try writeStateUnlocked(state)
        }
    }

    func removeSource(url: String) throws {
        lock.lock()
        defer { lock.unlock() }
        var state = readStateUnlocked()
        var sources = state.sources.items
        sources.removeAll { $0.url == url && !$0.isDefault }
        state.sources.items = sources
        try writeStateUnlocked(state)
    }

    func uninstall(id: String) throws {
        guard PluginManifest.isValidID(id) else { throw PluginStoreError.invalidID(id) }
        let target = pluginsDirectory.appendingPathComponent(id, isDirectory: true)
        if FileManager.default.fileExists(atPath: target.path) {
            guard let rootReal = canonicalPath(pluginsDirectory.path),
                  let targetReal = canonicalPath(target.path),
                  targetReal.hasPrefix(rootReal + "/")
            else {
                throw PluginStoreError.unsafePath(target.path)
            }
            try FileManager.default.removeItem(atPath: targetReal)
        }
        lock.lock()
        defer { lock.unlock() }
        var state = readStateUnlocked()
        state.remove(id: id)
        try writeStateUnlocked(state)
        onNativeRestore?(id)
    }

    func installFromZip(data: Data, expectedSHA256: String? = nil, sourceURL: String? = nil, enable: Bool = true) throws -> PluginManifest {
        if let expected = expectedSHA256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !expected.isEmpty {
            let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard actual == expected else {
                throw PluginStoreError.checksumMismatch(expected: expected, actual: actual)
            }
        }

        try ensureDirectory()
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("luros-plugin-stage-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }

        try PluginZipArchive.extract(data: data, to: staging)
        let pluginRoot = try locatePluginRoot(in: staging)
        let manifestURL = pluginRoot.appendingPathComponent("manifest.json")
        let manifestData = try Data(contentsOf: manifestURL)
        let manifest: PluginManifest
        do {
            manifest = try JSONDecoder().decode(PluginManifest.self, from: manifestData)
        } catch {
            throw PluginStoreError.invalidManifest(error.localizedDescription)
        }
        guard PluginManifest.isValidID(manifest.id) else {
            throw PluginStoreError.invalidID(manifest.id)
        }

        let destination = pluginsDirectory.appendingPathComponent(manifest.id, isDirectory: true)
        let existingStorage = destination.appendingPathComponent(".storage.json")
        var preservedStorage: Data?
        if FileManager.default.fileExists(atPath: existingStorage.path) {
            preservedStorage = try? Data(contentsOf: existingStorage)
        }

        let backup = pluginsDirectory.appendingPathComponent(".\(manifest.id).backup-\(UUID().uuidString.lowercased())", isDirectory: true)
        let hadExisting = FileManager.default.fileExists(atPath: destination.path)
        if hadExisting {
            try FileManager.default.moveItem(at: destination, to: backup)
        }
        do {
            try FileManager.default.copyItem(at: pluginRoot, to: destination)
            if let preservedStorage {
                try? preservedStorage.write(to: destination.appendingPathComponent(".storage.json"), options: .atomic)
            }
            if hadExisting {
                try? FileManager.default.removeItem(at: backup)
            }
        } catch {
            if hadExisting, FileManager.default.fileExists(atPath: backup.path) {
                try? FileManager.default.removeItem(at: destination)
                try? FileManager.default.moveItem(at: backup, to: destination)
            }
            throw error
        }

        lock.lock()
        defer { lock.unlock() }
        var state = readStateUnlocked()
        var entry = state.entry(for: manifest.id) ?? PluginStateEntry(id: manifest.id, enabled: enable)
        entry.enabled = enable
        entry.installedVersion = manifest.version
        if let sourceURL {
            entry.sourceURL = sourceURL
        }
        state.upsert(entry)
        try writeStateUnlocked(state)
        return manifest
    }

    func exportZip(id: String) throws -> Data {
        guard let record = pluginRecord(id: id) else {
            throw PluginStoreError.pluginNotFound(id)
        }
        return try PluginZipArchive.archiveDirectory(at: record.directory)
    }

    func fetchCatalog(from source: PluginCatalogSource) async throws -> [PluginCatalogEntry] {
        guard let url = URL(string: source.url) else { throw PluginStoreError.invalidURL }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("Luros-PluginStore/1.0", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200 ... 299).contains(http.statusCode) else {
            throw PluginStoreError.downloadFailed
        }
        let index = try JSONDecoder().decode(PluginCatalogIndex.self, from: data)
        return index.plugins.filter { PluginManifest.isValidID($0.id) }
    }

    func installFromCatalog(_ entry: PluginCatalogEntry, sourceURL: String) async throws -> PluginManifest {
        guard let url = URL(string: entry.downloadURL) else { throw PluginStoreError.invalidURL }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue("Luros-PluginStore/1.0", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200 ... 299).contains(http.statusCode) else {
            throw PluginStoreError.downloadFailed
        }
        return try installFromZip(data: data, expectedSHA256: entry.sha256, sourceURL: sourceURL, enable: true)
    }

    private func locatePluginRoot(in staging: URL) throws -> URL {
        let direct = staging.appendingPathComponent("manifest.json")
        if FileManager.default.fileExists(atPath: direct.path) {
            return staging
        }
        let children = (try? FileManager.default.contentsOfDirectory(
            at: staging,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        let dirs = children.filter { url in
            (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }
        if dirs.count == 1 {
            let nested = dirs[0].appendingPathComponent("manifest.json")
            if FileManager.default.fileExists(atPath: nested.path) {
                return dirs[0]
            }
        }
        throw PluginStoreError.missingManifest
    }

    private func canonicalPath(_ path: String) -> String? {
        guard !path.contains("\0"), let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
