import LurosCore
import LurosProtocol
import Foundation

/// Display metadata lives in the real manifest; folder and project identities
/// do not change. Build and packaging digests deliberately exclude these fields.
public enum ProjectMetadata {
    /// A new project's manifest, the template's document in the written
    /// form (`ProjectManifestFormat`), with a generated name when it has one.
    public static func initial(_ data: Data, name: String, automaticallyName: Bool) throws -> Data {
        guard automaticallyName else { return ProjectManifestFormat.formatted(data) ?? data }
        guard case var .object(document) = try StrictJSON.parse(data) else {
            throw LurosError(.badRequest, "The project manifest is not an object.")
        }
        if document["displayName"] != nil || document["autoName"] != nil {
            document["displayName"] = .string(name)
            document["autoName"] = .bool(true)
        } else {
            // First, where a reader looks for the name. Existing templates
            // have neither optional field, so only two members are added.
            document = JSONObject([("displayName", .string(name)), ("autoName", .bool(true))] + document.entries)
        }
        return ProjectManifestFormat.data(.object(document))
    }

    public static func rename(_ request: ProjectRenameRequest, in folder: DataFolder) throws -> ProjectRenameResponse {
        guard ProjectDisplayName.isValid(request.displayName) else {
            throw LurosError(
                .badRequest,
                "Use a project name of 1–\(ProjectDisplayName.maximumLength) characters on one line, without leading or trailing spaces.",
            )
        }
        ProjectManifestFile.lock.lock()
        defer { ProjectManifestFile.lock.unlock() }
        let located = try? ProjectStore(dataFolder: folder).root(of: request.projectID)
        guard let candidate = located?.root ?? folder.project(named: request.projectID),
              let projects = CanonicalPath.resolve(folder.projects.path),
              let root = CanonicalPath.resolve(candidate.path),
              CanonicalPath.isCanonical(root, inside: projects),
              CanonicalPath.components(root).count == CanonicalPath.components(projects).count + 1
        else {
            throw LurosError(.notFound, "The project folder is no longer available.")
        }
        let file = try ProjectManifestFile(root: root)
        guard case var .object(document) = try StrictJSON.parse(file.original),
              let projectID = document["projectID"]?.stringValue
        else {
            throw LurosError(.badRequest, "The project manifest has no identity.")
        }
        let current = document["displayName"]?.stringValue ?? candidate.lastPathComponent
        if request.onlyIfAutomatic, document["autoName"]?.boolValue != true || current != candidate.lastPathComponent {
            return ProjectRenameResponse(projectID: projectID, displayName: current, changed: false)
        }
        document["displayName"] = .string(request.displayName)
        document["autoName"] = .bool(false)
        // Refuse a concurrent manifest replacement or in-place edit.
        guard try file.replace(with: ProjectManifestFormat.data(.object(document)), ownerRequired: false) else {
            throw LurosError(.conflict, "The project changed while it was being renamed. Try again.")
        }
        return ProjectRenameResponse(projectID: projectID, displayName: request.displayName, changed: true)
    }

    /// The Distribute page's obfuscation quick switch. Writes only the preset
    /// members matching what the project compiles (`deadStrip` and
    /// `stringEncryption` for every project; `stripAll` on app/executable
    /// products; `autoObjCRename` on Objective-C; `hideInlines`/`cxxObfusheader`
    /// on C++ / C++ interop; `swiftReflection: "none"` on Swift), so a
    /// hand-written symbol map, exclusions or pass plugins survive it.
    private static let obfuscationPresetMembers = [
        "deadStrip", "hideInlines", "swiftReflection", "stripAll", "cxxObfusheader",
        "stringEncryption", "bogusControlFlow", "instructionSubstitution", "autoObjCRename",
    ]

    /// The members the options page writes one at a time: true turns one on,
    /// false takes it out, and nothing else in the object moves.
    private static let obfuscationToggleMembers: Set<String> = [
        "deadStrip", "hideInlines", "swiftReflection", "stripAll", "cxxObfusheader",
        "stringEncryption", "bogusControlFlow", "instructionSubstitution", "autoObjCRename",
    ]

    public static func obfuscation(
        _ request: ProjectConfigureObfuscationRequest,
        in folder: DataFolder,
    ) throws -> ProjectConfigureObfuscationResponse {
        ProjectManifestFile.lock.lock()
        defer { ProjectManifestFile.lock.unlock() }
        let located = try? ProjectStore(dataFolder: folder).root(of: request.projectID)
        guard let candidate = located?.root ?? folder.project(named: request.projectID),
              let projects = CanonicalPath.resolve(folder.projects.path),
              let root = CanonicalPath.resolve(candidate.path),
              CanonicalPath.isCanonical(root, inside: projects),
              CanonicalPath.components(root).count == CanonicalPath.components(projects).count + 1
        else {
            throw LurosError(.notFound, "The project folder is no longer available.")
        }
        let file = try ProjectManifestFile(root: root)
        let configurationName: ConfigurationName = switch request.configuration {
        case .debug: .debug
        case .release: .release
        }
        guard case var .object(document) = try StrictJSON.parse(file.original),
              let projectID = document["projectID"]?.stringValue,
              var configurations = document["configurations"]?.objectValue,
              case var .object(configuration)? = configurations[configurationName.rawValue]
        else {
            throw LurosError(.badRequest, "The project manifest has no \(configurationName.rawValue) configuration.")
        }
        let parsedProject = try? ProjectDocument(document: .object(document))
        var obfuscation = configuration["obfuscation"]?.objectValue ?? JSONObject()
        guard request.enabled != nil || request.members != nil else {
            throw LurosError(.badRequest, "The obfuscation change names nothing to write.")
        }
        if let enabled = request.enabled {
            if enabled {
                for member in obfuscationPresetMembers {
                    obfuscation[member] = nil
                }
                let capabilities = obfuscationCapabilities(for: parsedProject, root: URL(fileURLWithPath: root))
                obfuscation["deadStrip"] = .bool(true)
                obfuscation["stringEncryption"] = .bool(true)
                obfuscation["bogusControlFlow"] = .bool(true)
                obfuscation["instructionSubstitution"] = .bool(true)
                if capabilities.hasAppOrExecutable {
                    obfuscation["stripAll"] = .bool(true)
                }
                if capabilities.usesObjC {
                    obfuscation["autoObjCRename"] = .bool(true)
                }
                if capabilities.usesCXX {
                    obfuscation["hideInlines"] = .bool(true)
                    obfuscation["cxxObfusheader"] = .bool(true)
                }
                if capabilities.usesSwift {
                    obfuscation["swiftReflection"] = .string("none")
                }
            } else {
                for member in obfuscationPresetMembers {
                    obfuscation[member] = nil
                }
            }
        }
        if let members = request.members {
            let capabilities = obfuscationCapabilities(for: parsedProject, root: URL(fileURLWithPath: root))
            for (member, wanted) in members.sorted(by: { $0.key < $1.key }) {
                guard obfuscationToggleMembers.contains(member) else {
                    throw LurosError(.badRequest, "There is no obfuscation option named \(member).")
                }
                if wanted {
                    if member == "stripAll", !capabilities.hasAppOrExecutable {
                        continue
                    }
                    obfuscation[member] = member == "swiftReflection" ? .string("none") : .bool(true)
                } else {
                    obfuscation[member] = nil
                }
            }
        }
        configuration["obfuscation"] = obfuscation.isEmpty ? nil : .object(obfuscation)
        configurations[configurationName.rawValue] = .object(configuration)
        document["configurations"] = .object(configurations)
        guard try file.replace(with: ProjectManifestFormat.data(.object(document)), ownerRequired: false) else {
            throw LurosError(.conflict, "The project changed while its obfuscation was being set. Try again.")
        }
        let updatedProject = try? ProjectDocument(document: .object(document))
        let isActive = updatedProject?.configuration(configurationName).obfuscation?.isActive ?? !obfuscation.isEmpty
        let digests = try? ApprovalDigests.compute(projectAt: URL(fileURLWithPath: root))
        return ProjectConfigureObfuscationResponse(
            projectID: projectID,
            configuration: request.configuration,
            enabled: isActive,
            descriptionDigests: digests.map {
                DescriptionDigests(build: $0.build.digest, packaging: $0.packaging.digest)
            },
        )
    }

    private static func obfuscationCapabilities(
        for project: ProjectDocument?,
        root: URL,
    ) -> (hasAppOrExecutable: Bool, usesObjC: Bool, usesCXX: Bool, usesSwift: Bool) {
        guard let project else { return (false, false, false, false) }
        let hasAppOrExecutable = project.products.contains { $0.type == .app || $0.type == .executable }
        var usesObjC = false
        var usesCXX = (project.swiftModules ?? []).contains { $0.cxxInterop == true }
        var usesSwift = !(project.swiftModules ?? []).isEmpty
        var anySourceFound = false
        for product in project.products {
            if product.cxxInterop == true {
                usesCXX = true
            }
            let matches = (try? ProjectGlob.expand(product.sources, in: root)) ?? []
            for match in matches {
                guard let language = SourceLanguage(path: match.relative) else { continue }
                anySourceFound = true
                if language.isObjC { usesObjC = true }
                if language.isCXX { usesCXX = true }
                if language == .swift { usesSwift = true }
            }
        }
        if !anySourceFound {
            switch project.language {
            case .c: break
            case .objc: usesObjC = true
            case .swift: usesSwift = true
            }
        }
        return (hasAppOrExecutable, usesObjC, usesCXX, usesSwift)
    }
}
