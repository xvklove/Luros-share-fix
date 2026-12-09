import CAppXPC
import Foundation
import LurosCore
import UIKit

/// Manifest stored inside `<DataRoot>/Pets/<id>/manifest.json`.
struct PetPackManifest: Codable, Hashable, Sendable {
    struct StateSpec: Codable, Hashable, Sendable {
        var sheet: String
        var frames: Int?
        var fps: Double?
        var frameWidth: Int?
        var frameHeight: Int?
    }

    var id: String
    var name: String
    var localizedNames: [String: String]?
    var version: String
    var author: String?
    var description: String?
    var localizedDescriptions: [String: String]?
    var frameWidth: Int?
    var frameHeight: Int?
    var fps: Double?
    var filter: String?
    var states: [String: StateSpec]

    var localizedName: String {
        PetPackStore.localizedValue(from: localizedNames, fallback: name)
    }

    var localizedDescription: String? {
        guard let description else {
            return PetPackStore.localizedValueOrNil(from: localizedDescriptions)
        }
        let resolved = PetPackStore.localizedValue(from: localizedDescriptions, fallback: description)
        return resolved.isEmpty ? nil : resolved
    }
}

/// Entry listed in `https://raw.githubusercontent.com/1103945342/LurosPets/main/index.json`.
struct RemotePetCatalogEntry: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var name: String
    var localizedNames: [String: String]?
    var version: String
    var author: String?
    var description: String?
    var localizedDescriptions: [String: String]?
    var manifestPath: String
    var previewPath: String?

    var localizedName: String {
        PetPackStore.localizedValue(from: localizedNames, fallback: name)
    }

    var localizedDescription: String? {
        if let description {
            let resolved = PetPackStore.localizedValue(from: localizedDescriptions, fallback: description)
            return resolved.isEmpty ? nil : resolved
        }
        return PetPackStore.localizedValueOrNil(from: localizedDescriptions)
    }
}

struct RemotePetCatalogIndex: Codable, Hashable, Sendable {
    var pets: [RemotePetCatalogEntry]
}

struct PetAvatarChoice: Hashable, Identifiable, Sendable {
    var id: String
    var name: String
    var version: String?
    var author: String?
    var isBuiltin: Bool
    var hasLocalOverride: Bool = false
}

enum PetPackError: LocalizedError {
    case invalidIdentifier
    case invalidURL
    case badServerResponse
    case invalidManifest
    case unsafeAssetPath(String)
    case invalidImageAsset(String)

    var errorDescription: String? {
        switch self {
        case .invalidIdentifier: String(localized: "Invalid pet pack identifier.")
        case .invalidURL: String(localized: "Invalid repository URL.")
        case .badServerResponse: String(localized: "Unable to download pet pack from GitHub.")
        case .invalidManifest: String(localized: "The pet pack manifest is invalid.")
        case let .unsafeAssetPath(path): String(localized: "Unsafe asset path: \(path)")
        case let .invalidImageAsset(path): String(localized: "Unable to decode sprite sheet: \(path)")
        }
    }
}

/// Manages built-in pets and hot-updatable sprite packs from `1103945342/LurosPets`.
final class PetPackStore: Sendable {
    static let shared = PetPackStore()
    static let officialBaseURL = URL(string: "https://raw.githubusercontent.com/1103945342/LurosPets/main/")!

    private init() {}

    var petsDirectory: URL {
        DataFolder.app.root.appendingPathComponent(PetHUDPaths.petsDirectoryName, isDirectory: true)
    }

    var builtinChoices: [PetAvatarChoice] {
        [
            PetAvatarChoice(id: "builtin.cat", name: String(localized: "Tabby Cat"), version: nil, author: "Luros", isBuiltin: true),
            PetAvatarChoice(id: "builtin.girl", name: String(localized: "Starlight Girl"), version: nil, author: "Luros", isBuiltin: true),
            PetAvatarChoice(id: "builtin.pony", name: String(localized: "Rainbow Pony"), version: nil, author: "Luros", isBuiltin: true),
            PetAvatarChoice(id: "builtin.whale", name: String(localized: "Blue Whale"), version: nil, author: "Luros", isBuiltin: true),
        ]
    }

    func installedExternalChoices() -> [PetAvatarChoice] {
        let dir = petsDirectory
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles],
        ) else {
            // persisted-read: absent or unreadable Pets folder yields no external packs without overwriting anything.
            return []
        }

        var result: [PetAvatarChoice] = []
        for folder in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let manifestURL = folder.appendingPathComponent("manifest.json")
            // persisted-read: a single broken pack is skipped rather than discarding the others.
            guard let data = try? Data(contentsOf: manifestURL),
                  let manifest = try? JSONDecoder().decode(PetPackManifest.self, from: data),
                  Self.isSafeIdentifier(folder.lastPathComponent)
            else { continue }
            let resolvedName = manifest.localizedName
            result.append(PetAvatarChoice(
                id: folder.lastPathComponent,
                name: resolvedName.isEmpty ? folder.lastPathComponent : resolvedName,
                version: manifest.version,
                author: manifest.author,
                isBuiltin: folder.lastPathComponent.hasPrefix("builtin."),
                hasLocalOverride: true,
            ))
        }
        return result
    }

    func allInstalledChoices() -> [PetAvatarChoice] {
        let builtins = builtinChoices
        let builtinIDs = Set(builtins.map(\.id))
        let external = installedExternalChoices()
        let externalByID = Dictionary(external.map { ($0.id, $0) }) { first, _ in first }

        let mergedBuiltins = builtins.map { choice -> PetAvatarChoice in
            if let ext = externalByID[choice.id] {
                return PetAvatarChoice(
                    id: choice.id,
                    name: ext.name.isEmpty ? choice.name : ext.name,
                    version: ext.version,
                    author: ext.author ?? choice.author,
                    isBuiltin: true,
                    hasLocalOverride: true,
                )
            }
            return choice
        }
        let customPacks = external.filter { !builtinIDs.contains($0.id) }
        return mergedBuiltins + customPacks
    }

    func hasLocalOverride(id: String) -> Bool {
        guard Self.isSafeIdentifier(id) else { return false }
        let manifest = petsDirectory
            .appendingPathComponent(id, isDirectory: true)
            .appendingPathComponent("manifest.json")
        return FileManager.default.fileExists(atPath: manifest.path)
    }

    func displayName(for id: String) -> String {
        allInstalledChoices().first(where: { $0.id == id })?.name ?? builtinChoices[0].name
    }

    func fetchCatalog() async throws -> [RemotePetCatalogEntry] {
        let indexURL = Self.officialBaseURL.appendingPathComponent("index.json")
        var request = URLRequest(url: indexURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 20
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else {
            throw PetPackError.badServerResponse
        }
        let decoded = try JSONDecoder().decode(RemotePetCatalogIndex.self, from: data)
        return decoded.pets.filter { Self.isSafeIdentifier($0.id) }
    }

    func fetchPreviewImage(for entry: RemotePetCatalogEntry) async -> UIImage? {
        guard let previewPath = entry.previewPath,
              let url = resolveRelativeURL(base: Self.officialBaseURL, relative: previewPath)
        else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode)
        else { return nil }
        return UIImage(data: data)
    }

    func installOrUpdate(_ entry: RemotePetCatalogEntry) async throws {
        guard Self.isSafeIdentifier(entry.id) else {
            throw PetPackError.invalidIdentifier
        }
        guard let manifestURL = resolveRelativeURL(base: Self.officialBaseURL, relative: entry.manifestPath) else {
            throw PetPackError.invalidURL
        }
        var manifestReq = URLRequest(url: manifestURL)
        manifestReq.cachePolicy = .reloadIgnoringLocalCacheData
        manifestReq.timeoutInterval = 20
        let (manifestData, manifestResp) = try await URLSession.shared.data(for: manifestReq)
        guard let http = manifestResp as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else {
            throw PetPackError.badServerResponse
        }

        let manifest: PetPackManifest
        do {
            manifest = try JSONDecoder().decode(PetPackManifest.self, from: manifestData)
        } catch {
            throw PetPackError.invalidManifest
        }
        guard manifest.id == entry.id,
              !manifest.states.isEmpty,
              manifest.states["idle"] != nil
        else {
            throw PetPackError.invalidManifest
        }

        let manifestFolderURL = manifestURL.deletingLastPathComponent()
        var uniqueSheets: Set<String> = []
        for spec in manifest.states.values {
            guard Self.isSafeFilename(spec.sheet) else {
                throw PetPackError.unsafeAssetPath(spec.sheet)
            }
            uniqueSheets.insert(spec.sheet)
        }

        let fm = FileManager.default
        try fm.createDirectory(at: petsDirectory, withIntermediateDirectories: true)
        let stagingDir = petsDirectory.appendingPathComponent(".\(entry.id).staging-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingDir) }

        try manifestData.write(to: stagingDir.appendingPathComponent("manifest.json"), options: .atomic)

        for sheetName in uniqueSheets {
            guard let assetURL = resolveRelativeURL(base: manifestFolderURL, relative: sheetName) else {
                throw PetPackError.unsafeAssetPath(sheetName)
            }
            var assetReq = URLRequest(url: assetURL)
            assetReq.cachePolicy = .reloadIgnoringLocalCacheData
            assetReq.timeoutInterval = 25
            let (assetData, assetResp) = try await URLSession.shared.data(for: assetReq)
            guard let assetHTTP = assetResp as? HTTPURLResponse, (200 ..< 300).contains(assetHTTP.statusCode) else {
                throw PetPackError.badServerResponse
            }
            guard UIImage(data: assetData)?.cgImage != nil else {
                throw PetPackError.invalidImageAsset(sheetName)
            }
            try assetData.write(to: stagingDir.appendingPathComponent(sheetName), options: .atomic)
        }

        let destinationDir = petsDirectory.appendingPathComponent(entry.id, isDirectory: true)
        if fm.fileExists(atPath: destinationDir.path) {
            _ = try fm.replaceItemAt(destinationDir, withItemAt: stagingDir)
        } else {
            try fm.moveItem(at: stagingDir, to: destinationDir)
        }

        notifyAppearanceReload()
    }

    func removePack(id: String) throws {
        guard Self.isSafeIdentifier(id) else {
            throw PetPackError.invalidIdentifier
        }
        let target = petsDirectory.appendingPathComponent(id, isDirectory: true)
        if FileManager.default.fileExists(atPath: target.path) {
            try FileManager.default.removeItem(at: target)
        }
        if !id.hasPrefix("builtin."), LPLoadAvatarID() == id {
            LPSaveAvatarID("builtin.cat")
        }
        notifyAppearanceReload()
    }

    func notifyAppearanceReload() {
        LPClearExternalAvatarCache()
        _ = app_notify_post(PetHUDPaths.appearanceChangedNotification)
        Task { @MainActor in
            PetHUDController.shared.reloadAppearanceIfRunning()
        }
    }

    private func resolveRelativeURL(base: URL, relative: String) -> URL? {
        let trimmed = relative.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains(".."),
              !trimmed.hasPrefix("/"),
              !trimmed.contains("://")
        else { return nil }
        return URL(string: trimmed, relativeTo: base)?.absoluteURL
    }

    static func isSafeIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 128 && value != "." && value != ".."
            && !value.contains("/") && !value.contains("..")
            && !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    static func isSafeFilename(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 128 && value != "." && value != ".."
            && !value.contains("/") && !value.contains("\\")
            && !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    static func localizedValue(
        from map: [String: String]?,
        fallback: String,
        preferredLanguages: [String] = Bundle.main.preferredLocalizations + Locale.preferredLanguages
    ) -> String {
        localizedValueOrNil(from: map, preferredLanguages: preferredLanguages) ?? fallback
    }

    static func localizedValueOrNil(
        from map: [String: String]?,
        preferredLanguages: [String] = Bundle.main.preferredLocalizations + Locale.preferredLanguages
    ) -> String? {
        guard let map, !map.isEmpty else { return nil }
        var normalized: [String: String] = [:]
        for (key, value) in map {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            normalized[key.replacingOccurrences(of: "_", with: "-").lowercased()] = trimmed
        }
        guard !normalized.isEmpty else { return nil }

        for tag in preferredLanguages {
            for candidate in languageCandidates(for: tag) {
                if let match = normalized[candidate] {
                    return match
                }
            }
        }
        return normalized["en"]
    }

    private static func languageCandidates(for rawTag: String) -> [String] {
        let lower = rawTag.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
            .lowercased()
        guard !lower.isEmpty else { return [] }

        var candidates: [String] = [lower]
        if lower.hasPrefix("zh") {
            if lower.contains("hant") || lower.contains("-tw") || lower.contains("-hk") || lower.contains("-mo") {
                candidates.append("zh-hant")
            } else {
                candidates.append("zh-hans")
            }
        } else if lower.hasPrefix("pt") {
            candidates.append("pt-br")
            candidates.append("pt")
        } else if let primary = lower.split(separator: "-").first {
            candidates.append(String(primary))
        }
        return candidates
    }
}
