import LurosCodeSign
import LurosCore
import LurosMachO
import LurosProject
import LurosProtocol
import Foundation

/// The typed step executor (Milestone 1 §8): `compile` (every source, every
/// architecture, one object each, kept), `link` (one Mach-O per
/// architecture, of the product type's kind), `bundle-resources`, `lipo`,
/// `dsym` (while the objects exist), `strip`, `sign` — last — and `script`,
/// in the order the project lists them. Every tool is the registered
/// toolchain's, run by argv through `ToolRunner`; nothing is a shell string.
public final class BuildPipeline: @unchecked Sendable {
    public let inputs: BuildInputs
    private let reporter: BuildReporter
    private let cancellation: BuildCancellation

    private var objects: [String: [Architecture: [String]]] = [:]
    private var sourcePlans: [String: ProductSourcePlan] = [:]
    private var slices: [String: [Architecture: String]] = [:]
    /// The project's own Swift modules, built once per architecture.
    private var moduleCache: [Architecture: [String: BuiltModule]] = [:]
    /// The cache key each module of an architecture was built with, so a
    /// product that imports it is invalidated with it.
    private var moduleKeys: [Architecture: [String: String]] = [:]
    /// Compiled code kept for the next build of this project (`BuildCache`):
    /// a unit is compiled again only when what it was given changed.
    private lazy var cache = BuildCache(
        root: BuildLayout.buildCache(inBuilds: buildsRoot, projectID: project.projectID),
        projectRoot: root,
        installRoot: inputs.installRoot
    )
    @objc private dynamic var bundles: [String: String] = [:]
    @objc private dynamic var merged: [String: String] = [:]
    private var dsyms: [BuildProducts.DSYM] = []
    @objc private dynamic var logHandle: FileHandle?
    private var stagedObfusheaderDirectory: String?
    private var autoObjCMaps: [String: ObfuscationSupport.AutoObjCMap] = [:]

    public init(inputs: BuildInputs, reporter: BuildReporter, cancellation: BuildCancellation) {
        self.inputs = inputs
        self.reporter = reporter
        self.cancellation = cancellation
    }

    private var project: ProjectDocument {
        inputs.project
    }

    private var configuration: ProjectDocument.Configuration {
        project.configuration(inputs.configuration)
    }

    private var obfuscation: ProjectDocument.Obfuscation? {
        configuration.obfuscation
    }

    /// The configuration's IR-level control-flow obfuscation.
    private var irControlFlow: ObfuscationSupport.IRControlFlowOptions {
        ObfuscationSupport.IRControlFlowOptions(
            bogusControlFlow: obfuscation?.bogusControlFlow == true,
            instructionSubstitution: obfuscation?.instructionSubstitution == true
        )
    }

    /// Whether a module is written as IR first and rewritten afterwards.
    private var rewritesIR: Bool {
        obfuscation?.stringEncryption == true || irControlFlow.isActive
    }

    /// Flags for the compile that turns a rewritten module into an object:
    /// the IR pipeline would fold a substitution back into the plain
    /// operation, while code generation stays at the configuration's level.
    private var irRecompileFlags: [String] {
        irControlFlow.isActive ? ["-Xclang", "-disable-llvm-passes"] : []
    }

    /// What the IR stage changed, in the words of the build log.
    private func irSummary(_ report: ObfuscationSupport.IRObfuscationReport) -> String {
        var parts: [String] = []
        if report.strings > 0 { parts.append("\(report.strings) IR string(s)") }
        if report.opaqueBranches > 0 { parts.append("\(report.opaqueBranches) opaque branch(es)") }
        if report.substitutions > 0 { parts.append("\(report.substitutions) substitution(s)") }
        return parts.isEmpty ? "IR unchanged" : parts.joined(separator: ", ")
    }

    private var architectures: [Architecture] {
        project.architectures[inputs.bootstrap] ?? []
    }

    @objc private dynamic var work: URL {
        inputs.workDirectory
    }

    /// `Builds/`: this build's work directory, the SDK module cache and the
    /// compile cache are siblings there, outside every project.
    private var buildsRoot: URL {
        work.deletingLastPathComponent().deletingLastPathComponent()
    }

    @objc private dynamic var root: String {
        inputs.projectRoot.path
    }

    @objc public dynamic var logURL: URL {
        work.appendingPathComponent("build.log")
    }

    public func run() throws -> BuildProducts {
        try FileManager.default.createDirectory(
            at: work.appendingPathComponent("tmp"),
            withIntermediateDirectories: true,
        )
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        logHandle = try FileHandle(forWritingTo: logURL)
        defer { try? logHandle?.close() }
        cache.log = { [weak self] line in self?.log(line) }
        log("luros-build \(inputs.buildID): \(project.package.id) \(project.package.version), \(inputs.configuration.rawValue), \(inputs.bootstrap.rawValue) [\(architectures.map(\.rawValue).joined(separator: " "))]")
        log("toolchain \(inputs.toolchain.id), SDK \(inputs.sdk.id) at \(inputs.sdk.path)")
        if let line = ManifestFormatting.run(projectRoot: inputs.projectRoot, checkedFiles: inputs.checkedFiles) {
            log(line)
        }

        for step in project.build.steps {
            if cancellation.isCancelled {
                throw BuildCancelled()
            }
            reporter.stage(step.typeName, product: step.product)
            switch step {
            case let .compile(id, flags): try compile(product(id), flags: flags)
            case let .link(id, flags): try link(product(id), flags: flags)
            case let .bundleResources(id): try bundleResources(product(id))
            case let .lipo(id): try lipo(product(id))
            case let .dsym(id): try dsym(product(id))
            case let .strip(id, style): try strip(product(id), style: style)
            case let .sign(id): try sign(product(id))
            case let .script(id, interpreter, file, arguments, _, _):
                try script(id: id, interpreter: interpreter, file: file, arguments: arguments)
            }
        }
        let products = try collect()
        log("compile cache: \(cache.hits) unit(s) reused, \(cache.misses) compiled")
        cache.prune()
        return products
    }

    private func product(_ id: String) throws -> ProjectDocument.Product {
        guard let product = project.product(id) else { throw BuildFailure("no product \(id)") }
        return product
    }

    // MARK: Tools

    @objc private dynamic func tool(_ name: String) throws -> String {
        let path = inputs.toolchain.tool(name).path
        guard access(path, X_OK) == 0 else {
            throw BuildFailure("toolchain \(inputs.toolchain.id) has no runnable \(name)")
        }
        return path
    }

    @objc private dynamic var environment: [String: String] {
        let bin = inputs.toolchain.tool("").deletingLastPathComponent().path
        let bootstrapBin = inputs.installRoot == "/"
            ? ""
            : inputs.installRoot + "/usr/bin:" + inputs.installRoot + "/bin:"
        return [
            "PATH": "\(bin):\(bootstrapBin)/usr/bin:/bin",
            "HOME": inputs.home,
            "TMPDIR": work.appendingPathComponent("tmp").path + "/",
            "LANG": "C",
            "LC_ALL": "C",
        ]
    }

    /// Runs a tool; its output goes to the log, its diagnostics to the
    /// reporter, and a non-zero exit is a failure carrying them.
    @discardableResult
    private func execute(
        _ executable: String,
        _ arguments: [String],
        label: String,
        workingDirectory: String? = nil,
    ) throws -> ToolResult {
        let invocation = ToolInvocation(
            executable: executable,
            arguments: arguments,
            workingDirectory: workingDirectory ?? root,
            environment: environment,
        )
        log("$ " + invocation.displayLine)
        let result = try ToolRunner.run(invocation, cancellation: cancellation) { [self] line in log(line) }
        let diagnostics = ToolDiagnostics.parse(result.output, tool: label, projectRoot: root)
        diagnostics.forEach(reporter.diagnostic)
        guard result.succeeded else {
            throw BuildFailure("\(label) failed with status \(result.status)", diagnostics: diagnostics)
        }
        return result
    }

    @objc private dynamic func log(_ line: String) {
        reporter.log(line)
        logHandle?.write(Data((line + "\n").utf8))
    }

    @objc private dynamic func makeDirectory(_ path: String) throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    // MARK: What the build always adds

    @objc private dynamic var bootstrapDefine: String {
        "LUROS_BOOTSTRAP_\(inputs.bootstrap.rawValue.uppercased())"
    }

    @objc private dynamic var configurationDefine: String {
        "LUROS_CONFIGURATION_\(inputs.configuration == .debug ? "DEBUG" : "RELEASE")"
    }

    private var defines: [(String, String)] {
        var out: [(String, String)] = [
            ("LUROS_BUILD_ID", "\"\(inputs.buildID)\""),
            ("LUROS_PACKAGE_ID", "\"\(project.package.id)\""),
            ("LUROS_VERSION", "\"\(project.package.version)\""),
            (bootstrapDefine, "1"),
            (configurationDefine, "1"),
        ]
        out += (configuration.defines ?? [:]).sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
        return out
    }

    private struct Support {
        var includes: [String] = []
        var libraryDirectories: [String] = []
        var rpaths: [String] = []
    }

    /// The extension support components a product uses, for this bootstrap.
    private func support(for product: ProjectDocument.Product) throws -> Support {
        var out = Support()
        for reference in product.extensionSupport ?? [] {
            guard let found = inputs.catalog.usableExtension(reference.extension),
                  let component = found.manifest?.support?[reference.component]
            else {
                throw BuildFailure("\(reference.extension) (\(reference.component)) is not installed")
            }
            for directory in component.includeDirectories ?? [] {
                try out.includes.append(ProjectFiles.resolve(directory, in: found.root))
            }
            if let stubs = component.linkStubDirectories?[inputs.bootstrap] {
                try out.libraryDirectories.append(ProjectFiles.resolve(stubs, in: found.root))
            } else if component.linkStubDirectories != nil {
                throw BuildFailure(
                    "\(reference.extension) (\(reference.component)) has no link stubs for \(inputs.bootstrap.rawValue)",
                )
            }
            let prefix = inputs.bootstrap == .rootless ? "/var/jb" : ""
            out.rpaths += (component.rpaths?[inputs.bootstrap] ?? [])
                .map { $0.replacingOccurrences(of: "@PREFIX@", with: prefix) }
        }
        return out
    }

    private func targetFlags(_ arch: Architecture) -> [String] {
        ["-target", swiftTarget(arch), "-isysroot", inputs.sdk.path, "-arch", arch.rawValue,
         "-mios-version-min=\(project.deploymentTarget)"]
    }

    /// The SDK's Swift interfaces are built once per toolchain and SDK, into a
    /// cache beside the builds (`Builds/.swift-module-cache/`), not again for
    /// every build. A retargeted toolchain has no libSwiftScan: the driver is
    /// told so rather than warning on every run before it falls back the same.
    @objc private dynamic var swiftToolFlags: [String] {
        let modules = buildsRoot
            .appendingPathComponent(".swift-module-cache/\(inputs.toolchain.id)-\(inputs.sdk.id)")
        var flags = ["-module-cache-path", modules.path]
        if inputs.toolchain.version.compare("15.0", options: .numeric) != .orderedAscending {
            flags.append("-nonlib-dependency-scanner")
        }
        return flags
    }

    private func swiftTarget(_ arch: Architecture) -> String {
        "\(arch.rawValue)-apple-ios\(project.deploymentTarget)"
    }

    /// The defines Swift's C++ importer may see: the platform and the
    /// project's own, never the identity strings. Clang keys its module cache
    /// on the preprocessor state it was given, so a macro that changes makes
    /// every imported header compile again, the C++ standard library's
    /// included: measured on device, a warm import of `<vector>` and
    /// `<string>` takes 4 s, the same import with one more `-D` takes 183 s
    /// and leaves a fresh copy of every module in the cache. `LUROS_BUILD_ID`
    /// changes with every build and `LUROS_VERSION` with every release, and
    /// no header's interface may depend on either; `LUROS_BOOTSTRAP_*` and
    /// `LUROS_CONFIGURATION_*` stay, since a header may legitimately select
    /// declarations by them.
    private var importerDefines: [(String, String)] {
        let identity: Set<String> = ["LUROS_BUILD_ID", "LUROS_PACKAGE_ID", "LUROS_VERSION"]
        return defines.filter { !identity.contains($0.0) }
    }

    /// The C++ importer sees the same declared standard and preprocessor flags
    /// as native C++ compilation. Settings include transitive Swift modules.
    private func cxxImportFlags(_ settings: CXXInteropSettings) throws -> [String] {
        guard settings.enabled else { return [] }
        var flags = ["-cxx-interoperability-mode=default"]
        flags += (configuration.cFlags ?? []).flatMap { ["-Xcc", $0] }
        flags += ["-Xcc", "-std=" + (settings.standard ?? "c++17")]
        for path in settings.headerSearchPaths {
            let resolved = try ProjectFiles.resolve(path, in: inputs.projectRoot)
            flags += ["-I", resolved, "-Xcc", "-I" + resolved]
        }
        if obfuscation?.cxxObfusheader == true {
            let includeDir = try ensureObfusheaderInclude()
            flags += ["-I", includeDir, "-Xcc", "-I" + includeDir]
        }
        if obfuscation?.stringEncryption != true {
            flags += ["-Xcc", "-DLUROS_OBF_STR(s)=s"]
        }
        flags += (configuration.cxxFlags ?? []).flatMap { ["-Xcc", $0] }
        if obfuscation?.hideInlines == true {
            flags += ["-Xcc", "-fvisibility-inlines-hidden"]
        }
        return flags
    }

    private func ensureObfusheaderInclude() throws -> String {
        if let existing = stagedObfusheaderDirectory {
            return existing
        }
        let directory = work.appendingPathComponent("obfusheader-include")
        try makeDirectory(directory.path)
        let headerURL = directory.appendingPathComponent("obfusheader.h")
        try Data(EmbeddedObfusheader.header.utf8).write(to: headerURL, options: .atomic)
        stagedObfusheaderDirectory = directory.path
        return directory.path
    }

    private func swiftObfuscationFlags() throws -> [String] {
        var out: [String] = []
        if let reflection = obfuscation?.swiftReflection {
            switch reflection {
            case .full:
                break
            case .withoutNames:
                out += ["-Xfrontend", "-disable-reflection-names"]
            case .none:
                out += ["-Xfrontend", "-disable-reflection-metadata"]
            }
        }
        for plugin in obfuscation?.swiftPassPlugins ?? [] {
            let resolved = try ProjectFiles.resolve(plugin, in: inputs.projectRoot)
            out.append("-load-pass-plugin=" + resolved)
        }
        return out
    }

    private func stageSwiftSources(
        _ paths: [(full: String, relative: String)],
        into subdirectory: String,
    ) throws -> (paths: [String], encrypted: Bool, passthroughStub: String?) {
        let wantsEncryption = obfuscation?.stringEncryption == true
        let hasMarker = ObfuscationSupport.containsMarker(in: paths.map(\.full))
        if !wantsEncryption {
            guard hasMarker else {
                return (paths.map(\.relative), false, nil)
            }
            let dir = work.appendingPathComponent("staged/\(subdirectory)")
            try makeDirectory(dir.path)
            let stub = dir.appendingPathComponent("LurosObfuscationSupport.swift")
            try Data(ObfuscationSupport.swiftPassthroughStub.utf8).write(to: stub, options: .atomic)
            return (paths.map(\.relative) + [stub.path], false, stub.path)
        }
        guard hasMarker else {
            return (paths.map(\.relative), false, nil)
        }
        let stageRoot = work.appendingPathComponent("staged/\(subdirectory)")
        var out: [String] = []
        var anyEncrypted = false
        for item in paths {
            let text = try String(contentsOfFile: item.full, encoding: .utf8)
            let (rewritten, count) = try ObfuscationSupport.rewriteStrings(
                in: text,
                language: .swift,
                objcARC: false,
                filePath: item.relative
            )
            if count > 0 {
                let target = stageRoot.appendingPathComponent(item.relative)
                try makeDirectory(target.deletingLastPathComponent().path)
                try Data(rewritten.utf8).write(to: target, options: .atomic)
                out.append(target.path)
                anyEncrypted = true
            } else {
                out.append(item.relative)
            }
        }
        return (out, anyEncrypted, nil)
    }

    private func autoObjCMap(
        for product: ProjectDocument.Product,
        plan: ProductSourcePlan,
        swiftHeaderPath: String?,
        bridgingHeaderPath: String?,
        headerSearchPaths: [String],
        supportIncludes: [String]
    ) throws -> ObfuscationSupport.AutoObjCMap? {
        guard obfuscation?.autoObjCRename == true, plan.usesObjC else { return nil }
        if let existing = autoObjCMaps[product.id] {
            return existing
        }
        let objcFiles = try plan.clang
            .filter { $0.language.isObjC }
            .map { (full: try ProjectFiles.resolve($0.path, in: inputs.projectRoot), relative: $0.path) }
        var resourcePlists = (try? ProjectGlob.expand(product.resources ?? [], in: inputs.projectRoot))?
            .filter { $0.relative.hasSuffix(".plist") }
            .map(\.path) ?? []
        for entry in project.package.layout {
            if let file = entry.file, file.hasSuffix(".plist"),
               let resolved = try? ProjectFiles.resolve(file, in: inputs.projectRoot)
            {
                resourcePlists.append(resolved)
            }
        }
        let sdkSymbolCache = buildsRoot.appendingPathComponent(
            ".sdk-symbols/\(inputs.sdk.digest.replacingOccurrences(of: ":", with: "-"))"
        )
        let outDir = work.appendingPathComponent("obfuscation")
        let generated = try ObfuscationSupport.generateObjCMap(
            product: product,
            objcFiles: objcFiles,
            projectRoot: inputs.projectRoot,
            tweakFilter: project.package.tweakFilter,
            swiftHeaderPath: swiftHeaderPath,
            excludes: obfuscation?.objcExclude ?? [],
            outputDirectory: outDir,
            sdkPath: inputs.sdk.path,
            frameworks: (product.frameworks ?? []) + (product.weakFrameworks ?? []),
            supportIncludes: supportIncludes,
            resourcePlistPaths: resourcePlists,
            symbolCacheDirectory: sdkSymbolCache,
            bridgingHeaderPath: bridgingHeaderPath,
            headerSearchPaths: headerSearchPaths
        )
        autoObjCMaps[product.id] = generated
        log("auto ObjC rename (\(product.id)): \(generated.count) symbol(s) -> obfuscation/\(product.id)-objc-map.json")
        return generated
    }

    // MARK: Swift modules a project carries

    /// A module the project's sources make, built for one architecture: the
    /// folder its `.swiftmodule` sits in, which a product imports it with
    /// (`-I`), and the object the product links.
    private struct BuiltModule {
        var include: String
        var object: String
    }

    /// Every declared module, each after the modules it depends on and in the
    /// project's order otherwise. A cycle is refused here too, so a project
    /// that reached a build without a check still stops with a reason.
    private func orderedModules() throws -> [ProjectDocument.SwiftModule] {
        let declared = project.swiftModules ?? []
        var byName: [String: ProjectDocument.SwiftModule] = [:]
        for module in declared where byName[module.name] == nil {
            byName[module.name] = module
        }
        var ordered: [ProjectDocument.SwiftModule] = []
        var done: Set<String> = []
        var visiting: Set<String> = []
        func add(_ module: ProjectDocument.SwiftModule, after dependents: [String]) throws {
            if done.contains(module.name) {
                return
            }
            guard visiting.insert(module.name).inserted else {
                let cycle = (dependents + [module.name]).joined(separator: " → ")
                throw BuildFailure("swift modules depend on each other in a cycle: \(cycle)")
            }
            for dependency in module.dependencies ?? [] {
                guard let found = byName[dependency] else {
                    throw BuildFailure("swift module \(module.name) depends on \(dependency), which the project does not declare")
                }
                try add(found, after: dependents + [module.name])
            }
            visiting.remove(module.name)
            done.insert(module.name)
            ordered.append(module)
        }
        for module in declared {
            try add(module, after: [])
        }
        return ordered
    }

    /// The modules a product compiles against and links, in the order they are
    /// built, built for `arch` the first time one asks: each is compiled from
    /// the project's own files with `swiftc`, into one `.swiftmodule` and one
    /// object. Nothing is resolved, fetched or downloaded — a vendored package
    /// is a folder of the project like any other, and its own `Package.swift`
    /// is never read.
    private func builtModules(of product: ProjectDocument.Product, for arch: Architecture) throws -> [BuiltModule] {
        guard !(product.swiftModules ?? []).isEmpty else { return [] }
        let built = try buildModules(for: arch)
        return try moduleClosure(of: product).map { name in
            guard let module = built[name] else {
                throw BuildFailure("\(product.id): swift module \(name) was not built")
            }
            return module
        }
    }

    /// The names a product links, each once and a module before the modules
    /// that depend on it: a module a module imports is linked although the
    /// product never names it.
    private func moduleClosure(of product: ProjectDocument.Product) throws -> [String] {
        var byName: [String: ProjectDocument.SwiftModule] = [:]
        for module in project.swiftModules ?? [] where byName[module.name] == nil {
            byName[module.name] = module
        }
        var reached: Set<String> = []
        var order: [String] = []
        func add(_ name: String) throws {
            guard reached.insert(name).inserted else { return }
            guard let module = byName[name] else {
                throw BuildFailure("\(product.id): the project declares no swift module \(name)")
            }
            for dependency in module.dependencies ?? [] {
                try add(dependency)
            }
            order.append(name)
        }
        for name in product.swiftModules ?? [] {
            try add(name)
        }
        return order
    }

    /// Builds each declared module for `arch`, once per build. Plain Swift
    /// modules keep their own configuration. A C++ interop module also imports
    /// the project's native defines so macro-selected C++ layouts agree.
    private func buildModules(for arch: Architecture) throws -> [String: BuiltModule] {
        if let built = moduleCache[arch] {
            return built
        }
        var built: [String: BuiltModule] = [:]
        var keys: [String: String] = [:]
        for module in try orderedModules() {
            let directory = work.appendingPathComponent("modules/\(arch.rawValue)/\(module.name)").path
            try makeDirectory(directory)
            let sources = try ProjectGlob.expand(module.sources, in: inputs.projectRoot)
            guard !sources.isEmpty else {
                throw BuildFailure("swift module \(module.name): the sources match no file")
            }
            let object = directory + "/\(module.name).o"
            let irFile = directory + "/\(module.name).ll"
            let moduleFile = directory + "/\(module.name).swiftmodule"

            var argv = [
                "-sdk", inputs.sdk.path, "-target", swiftTarget(arch), "-wmo",
                rewritesIR ? "-emit-ir" : "-c", "-parse-as-library",
                "-module-name", module.name,
            ] + swiftToolFlags
            argv.append(configuration.optimization == "0" ? "-Onone" : "-O")
            argv += ["-debug-prefix-map", "\(root)=."]
            if configuration.debugInfo {
                argv.append("-g")
            }
            for dependency in module.dependencies ?? [] {
                guard let found = built[dependency] else {
                    throw BuildFailure("swift module \(module.name) is built before \(dependency)")
                }
                argv += ["-I", found.include]
            }
            let interop = try project.cxxInteropSettings(for: module)
            argv += try cxxImportFlags(interop)
            if interop.enabled {
                // A C++ declaration must have the same macro-selected layout
                // when imported here and when compiled in a native product.
                argv += importerDefines.flatMap { ["-Xcc", "-D\($0.0)=\($0.1)"] }
            }
            argv += try swiftObfuscationFlags()
            argv += ["-emit-module", "-emit-module-path", moduleFile]
            let staged = try stageSwiftSources(
                sources.map { (full: $0.path, relative: $0.relative) },
                into: "modules/\(arch.rawValue)/\(module.name)"
            )
            if staged.encrypted {
                argv += ["-debug-prefix-map", "\(work.path)=."]
            }
            argv += staged.paths
            argv += ["-o", rewritesIR ? irFile : object]

            let unit = BuildCache.Unit(kind: .swiftModule, name: module.name, arch: arch.rawValue)
            let outputs = [
                BuildCache.Output(name: "\(module.name).o", destination: object),
                BuildCache.Output(name: "\(module.name).swiftmodule", destination: moduleFile),
            ]
            let members = try keyMembers(
                module,
                arch: arch,
                sources: sources,
                interop: interop,
                dependencies: keys
            )
            let key = cache.key(unit, members)
            let canReuseModule = !staged.encrypted && !rewritesIR
            if canReuseModule, cache.restore(unit, key: key, outputs: outputs) {
                log("swift module \(module.name): \(sources.count) source(s), \(arch.rawValue) — reused")
            } else {
                let started = Date()
                try execute(tool("swiftc"), argv, label: "swiftc")
                if rewritesIR {
                    let report = try ObfuscationSupport.rewriteLLVMIR(
                        at: irFile,
                        encryptStrings: obfuscation?.stringEncryption == true,
                        options: irControlFlow
                    )
                    let irLevel = ["0", "1", "2", "3", "s", "z"].contains(configuration.optimization) ? configuration.optimization : "2"
                    try execute(
                        tool("clang"),
                        targetFlags(arch) + ["-O\(irLevel)", "-Wno-override-module"] + irRecompileFlags + ["-c", irFile, "-o", object],
                        label: "clang"
                    )
                    log("swift module \(module.name): \(sources.count) source(s), \(arch.rawValue) (\(irSummary(report))) in \(seconds(started))")
                } else {
                    log("swift module \(module.name): \(sources.count) source(s), \(arch.rawValue) in \(seconds(started))")
                }
                if canReuseModule {
                    cache.store(unit, key: key, outputs: outputs, members: members)
                }
            }
            keys[module.name] = key
            built[module.name] = BuiltModule(include: directory, object: object)
        }
        moduleKeys[arch] = keys
        moduleCache[arch] = built
        return built
    }

    // MARK: What a compile is a function of

    /// The members every compile's key shares: the tools, the platform and
    /// the optimisation, all of which change the bytes an object holds. The
    /// configuration's obfuscation settings are here too: turning one on or
    /// off changes what the compiler was given.
    private func commonKeyMembers(arch: Architecture) -> [(String, JSONDocument)] {
        var members: [(String, JSONDocument)] = [
            ("toolchain", .string(inputs.toolchain.digest)),
            ("sdk", .string(inputs.sdk.digest)),
            ("target", .string(swiftTarget(arch))),
            ("optimization", .string(configuration.optimization)),
            ("debugInfo", .bool(configuration.debugInfo)),
        ]
        if let obfuscation {
            let clangPluginDigests = (obfuscation.clangPassPlugins ?? []).map { plugin in
                let digest = (try? BuildCache.fileDigest(ProjectFiles.resolve(plugin, in: inputs.projectRoot))) ?? ""
                return "\(plugin)=\(digest)"
            }
            let swiftPluginDigests = (obfuscation.swiftPassPlugins ?? []).map { plugin in
                let digest = (try? BuildCache.fileDigest(ProjectFiles.resolve(plugin, in: inputs.projectRoot))) ?? ""
                return "\(plugin)=\(digest)"
            }
            members.append(("obfuscation", .array([
                .string("deadStrip=\(obfuscation.deadStrip == true)"),
                .string("hideInlines=\(obfuscation.hideInlines == true)"),
                .string("swiftReflection=\(obfuscation.swiftReflection?.rawValue ?? "full")"),
                .string("stripAll=\(obfuscation.stripAll == true)"),
                .string("cxxObfusheader=\(obfuscation.cxxObfusheader == true)"),
                .string("stringEncryption=\(obfuscation.stringEncryption == true)"),
                .string("bogusControlFlow=\(obfuscation.bogusControlFlow == true)"),
                .string("instructionSubstitution=\(obfuscation.instructionSubstitution == true)"),
                .string("objcHeaderMap=\(obfuscation.objcHeaderMap ?? "")"),
                .string("autoObjCRename=\(obfuscation.autoObjCRename == true)"),
                .string("objcExclude=\((obfuscation.objcExclude ?? []).joined(separator: ","))"),
                .string("clangPassPlugins=\(clangPluginDigests.joined(separator: ","))"),
                .string("swiftPassPlugins=\(swiftPluginDigests.joined(separator: ","))"),
            ])))
        }
        return members
    }

    /// Obfuscation that draws fresh randomness on every build
    /// (`stringEncryption`, `autoObjCRename`, the IR control flow) cannot be
    /// reused from the compile cache: the key would be the same while the
    /// bytes it stands for differ.
    private var obfuscationRandomizes: Bool {
        guard let obfuscation else { return false }
        return obfuscation.stringEncryption == true
            || obfuscation.autoObjCRename == true
            || obfuscation.bogusControlFlow == true
            || obfuscation.instructionSubstitution == true
    }

    /// What Swift's C++ importer is given: the standard, the headers it
    /// imports (their bytes, which no member of the project names one by
    /// one) and the flags both sides see.
    private func interopKeyMembers(_ interop: CXXInteropSettings) throws -> [(String, JSONDocument)] {
        guard interop.enabled else { return [("interop", .bool(false))] }
        let directories = try interop.headerSearchPaths.map {
            try ProjectFiles.resolve($0, in: inputs.projectRoot)
        }
        return [
            ("interop", .bool(true)),
            ("interop.standard", .string(interop.standard ?? CXXInteropSettings.defaultStandard)),
            ("interop.headers", try cache.headerDigests(directories)),
            ("cFlags", .array((configuration.cFlags ?? []).map { .string($0) })),
            ("cxxFlags", .array((configuration.cxxFlags ?? []).map { .string($0) })),
        ]
    }

    /// A Swift module: its own sources, the modules it imports (by the key
    /// they were built with, so a change to one rebuilds what depends on it)
    /// and the interop flags the import sees.
    private func keyMembers(
        _ module: ProjectDocument.SwiftModule,
        arch: Architecture,
        sources: [ProjectGlob.Match],
        interop: CXXInteropSettings,
        dependencies: [String: String]
    ) throws -> [(String, JSONDocument)] {
        var members = commonKeyMembers(arch: arch)
        members.append(("module", .string(module.name)))
        let digests = try cache.sourceDigests(sources)
        members.append(("sources", digests))
        members.append((
            "dependencies",
            .array((module.dependencies ?? []).map { .string(dependencies[$0] ?? "") })
        ))
        if interop.enabled {
            members += try interopKeyMembers(interop)
            // The module gets these as -Xcc only; the identity macros are not
            // among them, which is what keeps a module reusable between builds.
            members.append(("importerDefines", .array(importerDefines.map { .string("\($0.0)=\($0.1)") })))
        }
        return members
    }

    /// A product's own Swift sources: what `compile` passes swiftc, plus the
    /// keys of every module it imports and the Swift header its ObjC sources
    /// will read.
    private func productKeyMembers(
        _ product: ProjectDocument.Product,
        arch: Architecture,
        plan: ProductSourcePlan,
        includes: [String],
        frameworks: [String],
        interop: CXXInteropSettings,
        bridge: String?,
        flags: [String]
    ) throws -> [(String, JSONDocument)] {
        var members = commonKeyMembers(arch: arch)
        let closure = try moduleClosureKeys(of: product, arch: arch)
        // The product's own sources are what this compile reads: without their
        // bytes in the key, a build after an edit reused the object compiled
        // before it and linked the old code (or failed on symbols the new
        // source no longer had).
        let digests: [JSONDocument] = try plan.swift.map { source in
            let file = try ProjectFiles.resolve(source.path, in: inputs.projectRoot)
            return .array([.string(source.path), .string(try BuildCache.fileDigest(file))])
        }
        members += [
            ("product", .string(product.id)),
            ("name", .string(product.name)),
            ("type", .string(product.type.rawValue)),
            ("parseAsLibrary", .bool(plan.parsesSwiftAsLibrary(type: product.type))),
            ("sources", .array(digests)),
            ("objc", .bool(plan.usesObjC)),
            ("bootstrap", .string(bootstrapDefine)),
            ("configuration", .string(configurationDefine)),
            ("swiftFlags", .array((configuration.swiftFlags ?? []).map { .string($0) })),
            ("includes", .array(includes.map { .string(cache.stablePath($0)) })),
            ("frameworks", .array(frameworks.map { .string(cache.stablePath($0)) })),
            ("modules", .array(closure.map { .string($0) })),
            ("flags", .array(flags.map { .string($0) })),
        ]
        if let bridge {
            let digest = try BuildCache.fileDigest(bridge)
            members.append(("bridge", .string(digest)))
            // Without interop the importer is handed the whole define list,
            // the build ID among it, so this product is compiled every build.
            members.append(("defines", .array(defines.map { .string("\($0.0)=\($0.1)") })))
        }
        if interop.enabled {
            members += try interopKeyMembers(interop)
            members.append(("importerDefines", .array(importerDefines.map { .string("\($0.0)=\($0.1)") })))
        }
        return members
    }

    /// One C-family source file, compiled on its own: the bytes of the file,
    /// the language and every flag, define and header clang reads — the build
    /// ID included, which is a documented define and so makes these objects
    /// miss on every build.
    private func clangKeyMembers(
        _ product: ProjectDocument.Product,
        source: ProductSourcePlan.Source,
        arch: Architecture,
        interop: CXXInteropSettings,
        includes: [String],
        frameworks: [String],
        swiftHeader: String?,
        flags: [String]
    ) throws -> [(String, JSONDocument)] {
        var members = commonKeyMembers(arch: arch)
        let file = try ProjectFiles.resolve(source.path, in: inputs.projectRoot)
        let bytes = try BuildCache.fileDigest(file)
        members += [
            ("product", .string(product.id)),
            ("name", .string(product.name)),
            ("source", .string(source.path)),
            ("bytes", .string(bytes)),
            ("language", .string(ProductSourcePlan.clangLanguage(source.language))),
            ("defines", .array(defines.map { .string("\($0.0)=\($0.1)") })),
            ("cFlags", .array((configuration.cFlags ?? []).map { .string($0) })),
            ("arc", .bool(product.objcARC == true && source.language.isObjC)),
            ("includes", .array(includes.map { .string(cache.stablePath($0)) })),
            ("frameworks", .array(frameworks.map { .string(cache.stablePath($0)) })),
            ("flags", .array(flags.map { .string($0) })),
        ]
        if source.language.isCXX {
            members.append(("cxxFlags", .array((configuration.cxxFlags ?? []).map { .string($0) })))
            if let standard = interop.enabled ? interop.standard : product.cxxStandard {
                members.append(("standard", .string(standard)))
            }
            if interop.enabled {
                members += try interopKeyMembers(interop)
            }
        }
        if let swiftHeader {
            let header = try BuildCache.fileDigest(swiftHeader)
            members.append(("swiftHeader", .string(header)))
        }
        return members
    }

    /// The key of each module a product imports, in the order they are built:
    /// what makes a product that links them miss when one of them changed.
    private func moduleClosureKeys(of product: ProjectDocument.Product, arch: Architecture) throws -> [String] {
        let keys = moduleKeys[arch] ?? [:]
        return try moduleClosure(of: product).map { keys[$0] ?? "" }
    }

    private func seconds(_ started: Date) -> String {
        String(format: "%.1f s", Date().timeIntervalSince(started))
    }

    // MARK: Steps

    private func sources(of product: ProjectDocument.Product) throws -> [ProjectGlob.Match] {
        let found = try ProjectGlob.expand(product.sources, in: inputs.projectRoot)
        guard !found.isEmpty else { throw BuildFailure("\(product.id): the sources match no file") }
        return found
    }

    private func compile(_ product: ProjectDocument.Product, flags: [String]) throws {
        let plan = try ProductSourcePlan(paths: sources(of: product).map(\.relative))
        let interop = try project.cxxInteropSettings(for: product)
        let support = try support(for: product)
        let includes = try (product.headerSearchPaths ?? [])
            .map { try ProjectFiles.resolve($0, in: inputs.projectRoot) } + support.includes
        let frameworks = try (product.frameworkSearchPaths ?? [])
            .map { try ProjectFiles.resolve($0, in: inputs.projectRoot) }
        let bridge: String?
        if let path = product.bridgingHeader {
            guard plan.usesSwift else {
                throw BuildFailure("\(product.id): bridgingHeader requires Swift sources in this product")
            }
            // Swift's C++ importer and a bridging header do not coexist here:
            // with -cxx-interoperability-mode on, the bridging header is not
            // imported at all and every declaration in it disappears silently
            // (measured on CLT 15.3 / Swift 5.10, with and without -Xcc -std).
            // Refuse rather than hand back a Swift file that cannot see it.
            if interop.enabled {
                throw BuildFailure(
                    "\(product.id): bridgingHeader cannot be combined with C++ interop: Swift's importer drops the "
                        + "bridging header when -cxx-interoperability-mode is on, so its declarations would vanish. "
                        + "Declare those C declarations in a module of a module.modulemap under headerSearchPaths "
                        + "and import that module instead",
                )
            }
            _ = try ProjectFiles.read(path, in: inputs.projectRoot)
            bridge = try ProjectFiles.resolve(path, in: inputs.projectRoot)
        } else {
            bridge = nil
        }
        var produced: [Architecture: [String]] = [:]
        for arch in architectures {
            let directory = work.appendingPathComponent("obj/\(product.id)/\(arch.rawValue)").path
            let swiftDirectory = directory + "/swift"
            try makeDirectory(directory)
            var list: [String] = []
            var productSwiftHeader: String?
            // Swift emits its Objective-C interface before native compilation,
            // so .m/.mm may import <ProductName-Swift.h> without a script step.
            if plan.usesSwift {
                try makeDirectory(swiftDirectory)
                let object = swiftDirectory + "/\(product.name).o"
                let irFile = swiftDirectory + "/\(product.name).ll"
                let swiftHeader = swiftDirectory + "/\(product.name)-Swift.h"
                productSwiftHeader = swiftHeader
                var argv = [
                    "-sdk", inputs.sdk.path, "-target", swiftTarget(arch), "-wmo",
                    rewritesIR ? "-emit-ir" : "-c", "-module-name", product.name,
                ] + swiftToolFlags
                if plan.parsesSwiftAsLibrary(type: product.type) {
                    argv.append("-parse-as-library")
                }
                argv.append(configuration.optimization == "0" ? "-Onone" : "-O")
                argv += ["-debug-prefix-map", "\(root)=."]
                if configuration.debugInfo {
                    argv.append("-g")
                }
                argv += ["-D", bootstrapDefine, "-D", configurationDefine]
                argv += includes.flatMap { ["-I", $0, "-Xcc", "-I" + $0] }
                argv += frameworks.flatMap { ["-F", $0] }
                argv += try cxxImportFlags(interop)
                if let bridge {
                    argv += ["-import-objc-header", bridge]
                }
                if bridge != nil || interop.enabled {
                    let seen = interop.enabled ? importerDefines : defines
                    argv += seen.flatMap { ["-Xcc", "-D\($0.0)=\($0.1)"] }
                    argv += ["-Xcc", "-DLUROS_PRODUCT_NAME=\"\(product.name)\""]
                }
                if plan.usesObjC {
                    argv += ["-emit-objc-header", "-emit-objc-header-path", swiftHeader]
                }
                argv += try builtModules(of: product, for: arch).flatMap { ["-I", $0.include] }
                argv += configuration.swiftFlags ?? []
                argv += try swiftObfuscationFlags()
                argv += flags
                let stagedSwift = try stageSwiftSources(
                    try plan.swift.map { source in
                        (full: try ProjectFiles.resolve(source.path, in: inputs.projectRoot), relative: source.path)
                    },
                    into: "\(product.id)/\(arch.rawValue)"
                )
                if stagedSwift.encrypted {
                    argv += ["-debug-prefix-map", "\(work.path)=."]
                }
                argv += stagedSwift.paths
                argv += ["-o", rewritesIR ? irFile : object]

                let unit = BuildCache.Unit(kind: .swiftProduct, name: product.id, arch: arch.rawValue)
                var outputs = [BuildCache.Output(name: "\(product.name).o", destination: object)]
                if plan.usesObjC {
                    outputs.append(BuildCache.Output(name: "\(product.name)-Swift.h", destination: swiftHeader))
                }
                let members = try productKeyMembers(
                    product,
                    arch: arch,
                    plan: plan,
                    includes: includes,
                    frameworks: frameworks,
                    interop: interop,
                    bridge: bridge,
                    flags: flags
                )
                let key = cache.key(unit, members)
                let canReuseSwift = !stagedSwift.encrypted && !rewritesIR
                if canReuseSwift, cache.restore(unit, key: key, outputs: outputs) {
                    log("swift \(product.name): \(plan.swift.count) source(s), \(arch.rawValue) — reused")
                } else {
                    let started = Date()
                    try execute(tool("swiftc"), argv, label: "swiftc")
                    if rewritesIR {
                        let report = try ObfuscationSupport.rewriteLLVMIR(
                        at: irFile,
                        encryptStrings: obfuscation?.stringEncryption == true,
                        options: irControlFlow
                    )
                        let irLevel = ["0", "1", "2", "3", "s", "z"].contains(configuration.optimization) ? configuration.optimization : "2"
                        try execute(
                            tool("clang"),
                            targetFlags(arch) + ["-O\(irLevel)", "-Wno-override-module"] + irRecompileFlags + ["-c", irFile, "-o", object],
                            label: "clang"
                        )
                        log("swift \(product.name): \(plan.swift.count) source(s), \(arch.rawValue) (\(irSummary(report))) in \(seconds(started))")
                    } else {
                        log("swift \(product.name): \(plan.swift.count) source(s), \(arch.rawValue) in \(seconds(started))")
                    }
                    if canReuseSwift {
                        cache.store(unit, key: key, outputs: outputs, members: members)
                    }
                }
                list.append(object)
            }
            _ = try autoObjCMap(
                for: product,
                plan: plan,
                swiftHeaderPath: productSwiftHeader,
                bridgingHeaderPath: bridge,
                headerSearchPaths: includes,
                supportIncludes: support.includes
            )
            for source in plan.clang {
                // Preserve the relative directory: a/b.c and a__b.c must not
                // overwrite each other, nor collide with the Swift object.
                let object = directory + "/clang/" + source.path + ".o"
                let irFile = directory + "/clang/" + source.path + ".ll"
                try makeDirectory(URL(fileURLWithPath: object).deletingLastPathComponent().path)
                var argv = targetFlags(arch)
                argv += [
                    "-O\(configuration.optimization)", "-Wall", "-Wextra", "-Werror=unguarded-availability-new",
                    "-fvisibility=hidden", "-ffile-prefix-map=\(root)=.", "-fno-color-diagnostics",
                ]
                if configuration.debugInfo {
                    argv.append("-g")
                }
                if product.objcARC == true, source.language.isObjC {
                    argv.append("-fobjc-arc")
                }
                argv += defines.map { "-D\($0.0)=\($0.1)" }
                argv.append("-DLUROS_PRODUCT_NAME=\"\(product.name)\"")
                argv += includes.map { "-I" + $0 }
                argv += frameworks.map { "-F" + $0 }
                if plan.usesSwift, source.language.isObjC {
                    argv += ["-I" + swiftDirectory]
                }
                argv += configuration.cFlags ?? []
                if source.language.isCXX {
                    if let standard = interop.enabled ? interop.standard : product.cxxStandard {
                        argv.append("-std=" + standard)
                    } else if obfuscation?.cxxObfusheader == true,
                              !(configuration.cxxFlags ?? []).contains(where: { $0.hasPrefix("-std=") })
                    {
                        // obfusheader.h needs C++14 or newer; Apple Clang defaults older when -std= is omitted.
                        argv.append("-std=c++17")
                    }
                    if interop.enabled {
                        argv += try interop.headerSearchPaths.map {
                            "-I" + (try ProjectFiles.resolve($0, in: inputs.projectRoot))
                        }
                    }
                    argv += configuration.cxxFlags ?? []
                }
                argv += flags
                argv += try clangObfuscationFlags(for: product, source: source)
                let stagedClang = try stageClangSource(source, product: product, arch: arch)
                if stagedClang.staged {
                    let originalDirectory = (source.path as NSString).deletingLastPathComponent
                    if !originalDirectory.isEmpty {
                        let resolvedDir = (try? ProjectFiles.resolve(originalDirectory, in: inputs.projectRoot)) ?? originalDirectory
                        argv += ["-iquote", resolvedDir]
                    }
                    argv += ["-iquote", stagedRoot(for: product, arch: arch)]
                    argv += ["-ffile-prefix-map=\(work.path)=."]
                }
                if rewritesIR {
                    argv += [
                        "-x", ProductSourcePlan.clangLanguage(source.language),
                        "-S", "-emit-llvm", stagedClang.path, "-o", irFile,
                    ]
                } else {
                    argv += [
                        "-x", ProductSourcePlan.clangLanguage(source.language),
                        "-c", stagedClang.path, "-o", object,
                    ]
                }

                let unit = BuildCache.Unit(
                    kind: .clangObject,
                    name: "\(product.id):\(source.path)",
                    arch: arch.rawValue
                )
                let outputs = [BuildCache.Output(name: "object.o", destination: object)]
                let swiftHeader: String?
                if plan.usesSwift, source.language.isObjC {
                    swiftHeader = swiftDirectory + "/\(product.name)-Swift.h"
                } else {
                    swiftHeader = nil
                }
                let members = try clangKeyMembers(
                    product,
                    source: source,
                    arch: arch,
                    interop: interop,
                    includes: includes,
                    frameworks: frameworks,
                    swiftHeader: swiftHeader,
                    flags: flags
                )
                let key = cache.key(unit, members)
                let canReuse = !stagedClang.staged && !obfuscationRandomizes
                if canReuse, cache.restore(unit, key: key, outputs: outputs) {
                    log("clang \(source.path): \(arch.rawValue) — reused")
                } else {
                    let started = Date()
                    try execute(tool("clang"), argv, label: "clang")
                    if rewritesIR {
                        let report = try ObfuscationSupport.rewriteLLVMIR(
                        at: irFile,
                        encryptStrings: obfuscation?.stringEncryption == true,
                        options: irControlFlow
                    )
                        try execute(
                            tool("clang"),
                            targetFlags(arch) + ["-O\(configuration.optimization)", "-Wno-override-module"] + irRecompileFlags + ["-c", irFile, "-o", object],
                            label: "clang"
                        )
                        log("clang \(source.path): \(arch.rawValue) (\(irSummary(report))) in \(seconds(started))")
                    } else {
                        log("clang \(source.path): \(arch.rawValue) in \(seconds(started))")
                    }
                    if canReuse {
                        cache.store(unit, key: key, outputs: outputs, members: members)
                    }
                }
                list.append(object)
            }
            produced[arch] = list
        }
        sourcePlans[product.id] = plan
        objects[product.id] = produced
    }

    private func stagedRoot(for product: ProjectDocument.Product, arch: Architecture) -> String {
        work.appendingPathComponent("staged/\(product.id)/\(arch.rawValue)").path
    }

    /// The flags one clang source gets from the configuration's obfuscation
    /// settings. C++-only flags never reach a C or Objective-C file.
    private func clangObfuscationFlags(
        for product: ProjectDocument.Product,
        source: ProductSourcePlan.Source
    ) throws -> [String] {
        var out: [String] = []
        if let obfuscation {
            if source.language.isCXX {
                if obfuscation.cxxObfusheader == true {
                    out += ["-I", try ensureObfusheaderInclude()]
                }
                if obfuscation.hideInlines == true {
                    out.append("-fvisibility-inlines-hidden")
                }
            }
            for plugin in obfuscation.clangPassPlugins ?? [] {
                out.append("-fpass-plugin=" + (try ProjectFiles.resolve(plugin, in: inputs.projectRoot)))
            }
            if source.language.isObjC {
                if let map = obfuscation.objcHeaderMap {
                    out += ["-include", try ProjectFiles.resolve(map, in: inputs.projectRoot)]
                }
                if let automatic = autoObjCMaps[product.id] {
                    out += ["-include", automatic.headerPath]
                }
            }
        }
        if obfuscation?.stringEncryption != true {
            out.append("-DLUROS_OBF_STR(s)=s")
            if source.language.isObjC {
                out.append("-DLUROS_OBF_NSSTR(s)=@s")
            }
        }
        return out
    }

    /// Copies one C-family source into the build's staging folder with its
    /// `LUROS_OBF_*` literals encrypted. The original file is never touched.
    private func stageClangSource(
        _ source: ProductSourcePlan.Source,
        product: ProjectDocument.Product,
        arch: Architecture
    ) throws -> (path: String, staged: Bool) {
        guard obfuscation?.stringEncryption == true else { return (source.path, false) }
        let full = try ProjectFiles.resolve(source.path, in: inputs.projectRoot)
        guard let text = try? String(contentsOfFile: full, encoding: .utf8),
              text.contains("LUROS_OBF_STR(") || text.contains("LUROS_OBF_NSSTR(")
        else {
            return (source.path, false)
        }
        let (rewritten, count) = try ObfuscationSupport.rewriteStrings(
            in: text,
            language: source.language,
            objcARC: product.objcARC == true && source.language.isObjC,
            filePath: source.path
        )
        guard count > 0 else { return (source.path, false) }
        let target = URL(fileURLWithPath: stagedRoot(for: product, arch: arch))
            .appendingPathComponent(source.path)
        try makeDirectory(target.deletingLastPathComponent().path)
        try Data(rewritten.utf8).write(to: target, options: .atomic)
        return (target.path, true)
    }

    private func link(_ product: ProjectDocument.Product, flags: [String]) throws {
        guard let produced = objects[product.id], let plan = sourcePlans[product.id] else {
            throw BuildFailure("\(product.id): link before compile")
        }
        let support = try support(for: product)
        let interop = try project.cxxInteropSettings(for: product)
        let usesSwift = plan.usesSwift || !(product.swiftModules ?? []).isEmpty
        let libraries = try (product.librarySearchPaths ?? [])
            .map { try ProjectFiles.resolve($0, in: inputs.projectRoot) } + support.libraryDirectories
        let frameworks = try (product.frameworkSearchPaths ?? [])
            .map { try ProjectFiles.resolve($0, in: inputs.projectRoot) } + support.libraryDirectories
        var out: [Architecture: String] = [:]
        for arch in architectures {
            let directory = work.appendingPathComponent("link/\(product.id)/\(arch.rawValue)").path
            try makeDirectory(directory)
            let binary = directory + "/" + fileName(of: product)
            var argv: [String]
            let executable: String
            if usesSwift {
                executable = try tool("swiftc")
                argv = ["-sdk", inputs.sdk.path, "-target", swiftTarget(arch)] + swiftToolFlags
                switch product.type {
                case .dylib:
                    argv += ["-emit-library", "-Xlinker", "-install_name", "-Xlinker", product.effectiveInstallName]
                case .bundle: argv += ["-Xlinker", "-bundle"]
                case .appex: argv += extensionEntryPoint
                case .app, .executable: break
                }
            } else {
                executable = try tool("clang")
                argv = targetFlags(arch)
                switch product.type {
                case .dylib: argv += ["-dynamiclib", "-install_name", product.effectiveInstallName]
                case .bundle: argv += ["-bundle"]
                case .appex: argv += extensionEntryPoint
                case .app, .executable: break
                }
                if product.objcARC == true, plan.usesObjC {
                    argv.append("-fobjc-arc")
                }
            }
            // Both drivers receive the same search paths and link inputs.
            argv += libraries.flatMap { ["-L", $0] }
            argv += frameworks.flatMap { ["-F", $0] }
            argv += support.rpaths.flatMap { ["-Xlinker", "-rpath", "-Xlinker", $0] }
            argv += (product.frameworks ?? []).flatMap { ["-framework", $0] }
            argv += (product.weakFrameworks ?? []).flatMap { ["-Xlinker", "-weak_framework", "-Xlinker", $0] }
            argv += (product.libraries ?? []).map { "-l" + $0 }
            if plan.usesCXX || interop.enabled, !(product.libraries ?? []).contains("c++") {
                argv.append("-lc++")
            }
            argv += configuration.linkFlags ?? []
            if obfuscation?.deadStrip == true {
                argv += usesSwift ? ["-Xlinker", "-dead_strip"] : ["-Wl,-dead_strip"]
            }
            argv += flags
            argv += produced[arch] ?? []
            argv += try builtModules(of: product, for: arch).map(\.object)
            argv += ["-o", binary]
            try execute(executable, argv, label: "ld")
            if arch == .arm64e {
                try requirePointerSignatures(binary, product: product)
            }
            out[arch] = binary
        }
        slices[product.id] = out
    }

    /// An arm64e slice linked with plain dyld opcodes — CLT 15.0's linker
    /// writes one under `-undefined dynamic_lookup` or `suppress` — has every
    /// signed pointer bound unsigned and dies on the first it uses, a
    /// constant string's class or an imported call. Refused at its link
    /// rather than found on the device.
    private func requirePointerSignatures(_ binary: String, product: ProjectDocument.Product) throws {
        let image = try MachOImage(contentsOfFile: binary)
        for slice in image.slices {
            guard try image.inspect(slice).dyldInfo?.dropsPointerSignatures == true else { continue }
            throw BuildFailure(
                "\(product.id): the linker bound the \(slice.architecture) slice without pointer authentication, "
                    + "so it would crash when it runs. CLT 15.0's linker does this with -undefined dynamic_lookup "
                    + "or suppress: name each symbol left to load time with -Wl,-U,_symbol instead, or link with "
                    + "another toolchain.",
            )
        }
    }

    /// What an `.appex` is linked with: an extension is MH_EXECUTE whose entry
    /// point is Foundation's `NSExtensionMain` — the host's own way in, which
    /// is what Xcode's `LD_ENTRY_POINT` sets — with Foundation linked so the
    /// entry has somewhere to resolve from. The product's own `main` stays in
    /// the image; `NSExtensionMain` is what starts it.
    private var extensionEntryPoint: [String] {
        ["-Xlinker", "-e", "-Xlinker", "_NSExtensionMain", "-framework", "Foundation"]
    }

    /// The directory a product's resources are assembled in: `<name>.app`,
    /// `<name>.appex` or `<name>.bundle`.
    private func bundleSuffix(of product: ProjectDocument.Product) -> String {
        switch product.type {
        case .app: ".app"
        case .appex: ".appex"
        default: ".bundle"
        }
    }

    /// The product's file: `<name>.dylib` for a library, `<name>` otherwise.
    private func fileName(of product: ProjectDocument.Product) -> String {
        product.type == .dylib && !product.name.hasSuffix(".dylib") ? product.name + ".dylib" : product.name
    }

    private func bundleResources(_ product: ProjectDocument.Product) throws {
        guard let infoPlist = product.infoPlist else { throw BuildFailure("\(product.id) has no infoPlist") }
        let suffix = bundleSuffix(of: product)
        let bundle = work.appendingPathComponent("products/\(product.name)\(suffix)").path
        try? FileManager.default.removeItem(atPath: bundle)
        try makeDirectory(bundle)
        let source = try ProjectFiles.read(infoPlist, in: inputs.projectRoot)
        guard var info = try PropertyListSerialization.propertyList(from: source, format: nil) as? [String: Any] else {
            throw BuildFailure("\(infoPlist) is not a dictionary property list")
        }
        if product.type == .appex {
            // What makes the directory an extension and not a bundle: the
            // point it plugs into, and an identifier an app can host.
            guard let identifier = info["CFBundleIdentifier"] as? String, !identifier.isEmpty else {
                throw BuildFailure("\(infoPlist) has no CFBundleIdentifier, which an .appex needs")
            }
            guard let point = (info["NSExtension"] as? [String: Any])?["NSExtensionPointIdentifier"] as? String,
                  !point.isEmpty
            else {
                throw BuildFailure("\(infoPlist) has no NSExtension.NSExtensionPointIdentifier, which an .appex needs")
            }
            info["CFBundlePackageType"] = info["CFBundlePackageType"] ?? "XPC!"
            info["CFBundleSupportedPlatforms"] = info["CFBundleSupportedPlatforms"] ?? ["iPhoneOS"]
        }
        info["CFBundleExecutable"] = product.name
        info["CFBundleShortVersionString"] = project.package.version
        info["CFBundleVersion"] = project.package.version
        info["MinimumOSVersion"] = project.deploymentTarget
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: URL(fileURLWithPath: bundle + "/Info.plist"))
        var names: Set<String> = ["Info.plist", product.name]
        for resource in try ProjectGlob.expand(product.resources ?? [], in: inputs.projectRoot) {
            let name = (resource.relative as NSString).lastPathComponent
            guard names.insert(name).inserted else {
                throw BuildFailure("two resources of \(product.id) are named \(name)")
            }
            let target = bundle + "/" + name
            if name.hasSuffix(".plist") {
                let data = try Data(contentsOf: URL(fileURLWithPath: resource.path))
                guard let value = try? PropertyListSerialization.propertyList(from: data, format: nil) else {
                    throw BuildFailure(
                        "\(resource.relative) is not a property list",
                        diagnostics: [
                            ProjectDiagnostic(
                                code: "plist.invalid",
                                severity: .error,
                                message: "not a property list",
                                file: resource.relative,
                            ),
                        ],
                    )
                }
                try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0)
                    .write(to: URL(fileURLWithPath: target))
            } else {
                try FileManager.default.copyItem(atPath: resource.path, toPath: target)
            }
        }
        log("bundled \(product.name)\(suffix) with \(names.count - 2) resource(s)")
        bundles[product.id] = bundle
    }

    private func lipo(_ product: ProjectDocument.Product) throws {
        guard let built = slices[product.id] else { throw BuildFailure("\(product.id): lipo before link") }
        let destination: String
        if let bundle = bundles[product.id] {
            destination = bundle + "/" + product.name
        } else {
            try makeDirectory(work.appendingPathComponent("products").path)
            destination = work.appendingPathComponent("products/\(fileName(of: product))").path
        }
        try? FileManager.default.removeItem(atPath: destination)
        let inputsInOrder = architectures.compactMap { built[$0] }
        if inputsInOrder.count == 1 {
            try FileManager.default.copyItem(atPath: inputsInOrder[0], toPath: destination)
            log("one architecture: \(fileName(of: product)) is its slice")
        } else {
            try execute(tool("lipo"), ["-create"] + inputsInOrder + ["-output", destination], label: "lipo")
        }
        merged[product.id] = destination
    }

    private func dsym(_ product: ProjectDocument.Product) throws {
        guard let binary = merged[product.id] else { throw BuildFailure("\(product.id): dsym before lipo") }
        let output = work.appendingPathComponent("products/\((binary as NSString).lastPathComponent).dSYM").path
        try? FileManager.default.removeItem(atPath: output)
        let result = try execute(tool("dsymutil"), [binary, "-o", output], label: "dsymutil")
        if result.output.contains("warning:") || result.output.contains("error:") {
            throw BuildFailure("dsymutil warned; the dSYM would not symbolicate: \(result.output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        let dwarfDirectory = output + "/Contents/Resources/DWARF"
        guard let dwarfName = try FileManager.default.contentsOfDirectory(atPath: dwarfDirectory).first else {
            throw BuildFailure("dsymutil made no DWARF file")
        }
        let dwarf = dwarfDirectory + "/" + dwarfName
        let image = try MachOImage(contentsOfFile: dwarf)
        for slice in image.slices {
            let inspection = try image.inspect(slice)
            guard inspection.segments.contains(where: { $0.name == "__DWARF" && $0.sections.contains("__debug_info") }) else {
                throw BuildFailure(
                    "the dSYM of \(product.id) has no __debug_info for \(slice.architecture): build with debugInfo",
                )
            }
        }
        let productUUIDs = try uuids(of: binary)
        let dsymUUIDs = try uuids(of: dwarf)
        guard productUUIDs == dsymUUIDs, !productUUIDs.isEmpty else {
            throw BuildFailure("the dSYM's UUIDs \(dsymUUIDs) differ from the product's \(productUUIDs)")
        }
        log(
            "dSYM \((output as NSString).lastPathComponent): "
                + productUUIDs.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "),
        )
        dsyms.append(BuildProducts.DSYM(product: product.id, path: output, uuids: dsymUUIDs))
    }

    private func strip(_ product: ProjectDocument.Product, style: ProjectDocument.StripStyle) throws {
        guard let binary = merged[product.id] else { throw BuildFailure("\(product.id): strip before lipo") }
        // `stripAll` is only for a stand-alone app or executable: a dylib, a
        // bundle or an appex is loaded by another process, which resolves its
        // symbols through the dynamic table plain `strip` leaves alone.
        let stripsEverything = obfuscation?.stripAll == true
            && (product.type == .app || product.type == .executable)
            && style != .debug
        var arguments: [String] = []
        if style == .debug {
            arguments.append("-S")
        } else if !stripsEverything {
            arguments.append("-x")
        }
        arguments.append(binary)
        try execute(tool("strip"), arguments, label: "strip")
    }

    private func sign(_ product: ProjectDocument.Product) throws {
        guard let binary = merged[product.id] else { throw BuildFailure("\(product.id): sign before lipo") }
        let entitlements = try product.entitlements.map { try inputs.readChecked($0) }
        let identifier = (binary as NSString).lastPathComponent
        do {
            try CodeSigner.sign(
                fileAt: URL(fileURLWithPath: binary),
                options: .init(identifier: identifier, entitlements: entitlements),
            )
        } catch {
            throw BuildFailure("signing \(identifier) failed: \(error)")
        }
        log("signed \(identifier) ad hoc (SHA-256)" + (entitlements == nil ? "" : " with \(product.entitlements!)"))
    }

    private func script(
        id: String,
        interpreter: ProjectDocument.ScriptInterpreter,
        file: String,
        arguments: [String],
    ) throws {
        let base = inputs.installRoot == "/" ? "" : inputs.installRoot
        let candidates = [base + "/usr/bin/" + interpreter.rawValue, base + "/bin/" + interpreter.rawValue]
        guard let executable = candidates.first(where: { access($0, X_OK) == 0 }) else {
            throw BuildFailure("script \(id): no \(interpreter.rawValue) in the bootstrap")
        }
        // The script the build digest approved, checked just before it runs.
        // The interpreter opens `file` again by path, as the step's argv
        // promises, so a replacement landing in between is not caught.
        _ = try inputs.readChecked(file)
        try execute(executable, [file] + arguments, label: "script.\(id)")
    }

    // MARK: Results

    @objc private dynamic func uuids(of path: String) throws -> [String: String] {
        let image = try MachOImage(contentsOfFile: path)
        var out: [String: String] = [:]
        for slice in image.slices {
            if let uuid = slice.uuid {
                out[slice.architecture] = uuid.uuidString
            }
        }
        return out
    }

    private func collect() throws -> BuildProducts {
        var products: [BuildProducts.Product] = []
        for product in project.products {
            guard let binary = merged[product.id] else { continue }
            let image = try MachOImage(contentsOfFile: binary)
            let built = Set(image.slices.map(\.architecture))
            let expected = Set(architectures.map(\.rawValue))
            guard built == expected else {
                throw BuildFailure("\(product.id) has slices \(built.sorted()), not \(expected.sorted())")
            }
            guard image.slices.allSatisfy(\.isCodeSigned) else { throw BuildFailure("\(product.id) is not signed") }
            try products.append(BuildProducts.Product(
                id: product.id,
                type: product.type,
                path: bundles[product.id] ?? binary,
                executable: binary,
                digest: CanonicalJSON.sha256Tag(Data(contentsOf: URL(fileURLWithPath: binary))),
                uuids: uuids(of: binary),
            ))
        }
        return BuildProducts(products: products, dsyms: dsyms, log: logURL.path)
    }
}
