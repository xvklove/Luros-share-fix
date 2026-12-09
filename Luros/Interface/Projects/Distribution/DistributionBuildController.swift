import LurosCore
import LurosProtocol
import Then
import UIKit

/// One release build for one distribution target, started as the page
/// opens: its stages while it runs, then Distribute for the one `.deb` it
/// made, or Retry. Distribute is the page's prominent action, and its menu
/// keeps the ways out apart: Share Package hands the file to the share
/// sheet, Publish to Repository adds it to the linked package repository
/// and pushes it, or, with none linked, opens Settings ▸ Git, where
/// Publishing creates or links one, and Publish to GitHub Release puts it
/// on the release of its version on the project's GitHub repository. A
/// workspace's build runs its own script, and what the build finds in the
/// package it wrote (a placeholder identifier, a version packaged before,
/// another package for the other target) is listed under the outcome. The
/// `…` menu holds the build's whole log and, once the package is ready,
/// the same choices.
@MainActor
final class DistributionBuildController: TableController {
    private enum Stage: Int {
        case preparing, compiling, running, packaging, verifying, readyToDistribute

        /// luros-build's own stages, or a workspace's script's
        /// (`ExternalBuild`: `script`, then `verify`).
        static func stages(for method: ProjectBuildMethod) -> [Stage] {
            method == .script ? [.preparing, .running, .verifying, .readyToDistribute] : [.preparing, .compiling, .packaging, .verifying, .readyToDistribute]
        }

        var title: String {
            switch self {
            case .preparing: String(localized: "Preparing")
            case .compiling: String(localized: "Compiling")
            case .running: String(localized: "Running Build Script")
            case .packaging: String(localized: "Packaging")
            case .verifying: String(localized: "Verifying Package")
            case .readyToDistribute: String(localized: "Ready to Distribute")
            }
        }

        init(event: String) {
            switch event {
            case "check": self = .preparing
            case "script": self = .running
            case "package": self = .packaging
            case "verify": self = .verifying
            default: self = .compiling
            }
        }
    }

    private enum Section: Hashable {
        case progress, outcome
    }

    private enum Row: Hashable {
        case stage(Stage), outcome, finding(Int), install
    }

    private struct RowContent: Equatable {
        var row: Row
        var text: String?
        var secondaryText: String?
    }

    private let projectName: String
    private let target: BuildBootstrap
    private let method: ProjectBuildMethod
    /// What the build is made for: an `.ipa` has no bootstrap to choose
    /// between, so it is chosen in Debug or Release.
    private let configuration: BuildConfiguration
    /// Whether the build makes one app as an `.ipa`, which this page can
    /// put on the device; a package is the installer's business.
    private let isIPA: Bool
    @objc private dynamic var installStatus: String?
    private var installWork: Task<Void, Never>?
    private var stage = Stage.preparing
    private var artifact: BuildArtifact?
    /// The build's `distribution.*` warnings about the package it wrote.
    private var findings: [ProjectDiagnostic] = []
    private var work: Task<Void, Never>?
    @objc private dynamic var outcome: String?
    private var finishedState: TaskState?
    private lazy var stepCells = Dictionary(uniqueKeysWithValues: Stage.stages(for: method).map { ($0, TaskStepCell(stage: String($0.rawValue))) })
    private var logLines: [String] = []
    @objc private dynamic weak var logPage: TaskLogController?
    private var dataSource: TableDataSource<Section, Row, RowContent>!
    /// While the package is read back for Share Package or Publish to
    /// Repository: neither starts again until it is done.
    @objc private dynamic var isPreparingPackage = false {
        didSet { distributeButton.isEnabled = !isPreparingPackage }
    }

    /// The menus read the page as they open, so neither is rebuilt when the
    /// build ends or a package is being read back.
    @objc private dynamic lazy var distributeButton: UIBarButtonItem = .init(
        title: String(localized: "Distribute"),
        menu: UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            guard let self else { completion([]); return }
            completion(distributionActions(anchor: distributeButton))
        }]),
    ).then {
        // iOS 26's prominent style (the same value), a bold title before it
        $0.style = .done
    }

    @objc private dynamic lazy var moreButton = UIBarButtonItem(
        image: UIImage(systemName: "ellipsis"),
        menu: UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            completion(self?.moreMenuElements() ?? [])
        }]),
    ).then { $0.accessibilityLabel = String(localized: "More") }

    /// Distribute's choices once there is a package, then the log.
    @objc private dynamic func moreMenuElements() -> [UIMenuElement] {
        var elements: [UIMenuElement] = []
        if artifact != nil, work == nil {
            elements.append(UIMenu(options: .displayInline, children: distributionActions(anchor: moreButton)))
        }
        elements.append(UIAction(title: String(localized: "Build Log"), image: UIImage(systemName: "doc.plaintext")) { [weak self] _ in
            self?.openLog()
        })
        return elements
    }

    /// Share Package and Publish to Repository; an `.ipa` is only shared,
    /// since a package repository takes no app. The share sheet points at
    /// `anchor`, the item whose menu they were chosen from.
    @objc private dynamic func distributionActions(anchor: UIBarButtonItem) -> [UIMenuElement] {
        let attributes: UIMenuElement.Attributes = isPreparingPackage ? .disabled : []
        let share = UIAction(
            title: artifact?.isIPA == true
                ? String(localized: "Share .ipa")
                : String(localized: "Share Package"),
            image: UIImage(systemName: "square.and.arrow.up"),
            attributes: attributes,
        ) { [weak self, weak anchor] _ in
            guard let anchor else { return }
            self?.sharePackage(from: anchor)
        }
        guard artifact?.isIPA != true else { return [share] }
        return [
            share,
            UIAction(
                title: String(localized: "Publish to Repository"),
                image: UIImage(systemName: "shippingbox"),
                attributes: attributes,
            ) { [weak self] _ in
                self?.publish()
            },
            UIAction(
                title: String(localized: "Publish to GitHub Release"),
                image: UIImage(systemName: "tag"),
                attributes: attributes,
            ) { [weak self] _ in
                self?.publishRelease()
            },
        ]
    }

    init(
        projectName: String,
        target: BuildBootstrap,
        method: ProjectBuildMethod,
        configuration: BuildConfiguration = .release,
        isIPA: Bool = false,
    ) {
        self.projectName = projectName
        self.target = target
        self.method = method
        self.configuration = configuration
        self.isIPA = isIPA
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(projectName:target:method:configuration:isIPA:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = isIPA
            ? (configuration == .debug ? String(localized: "Debug") : String(localized: "Release"))
            : target.rawValue
        navigationItem.largeTitleDisplayMode = .never
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "Build")
        dataSource = TableDataSource(
            tableView: tableView,
            identifier: { $0.row },
        ) { [weak self] tableView, indexPath, content in
            if case let .stage(stage) = content.row {
                return self?.stepCells[stage]
            }
            let cell = tableView.dequeueReusableCell(withIdentifier: "Build", for: indexPath)
            self?.configure(cell, value: content)
            return cell
        }
        dataSource.headerTitle = { section in
            section == .progress ? String(localized: "Steps") : nil
        }
        start()
    }

    // MARK: - Rows

    private func configure(_ cell: UITableViewCell, value: RowContent) {
        var content: UIListContentConfiguration = switch value.row {
        case .finding: .explanatoryCell()
        default: .stackedValueCell()
        }
        content.text = value.text
        content.secondaryText = value.secondaryText
        content.secondaryTextProperties.color = .secondaryLabel
        cell.accessoryView = nil
        cell.selectionStyle = .none
        cell.isAccessibilityElement = true
        cell.accessibilityTraits = .staticText
        cell.accessibilityValue = nil
        switch value.row {
        case .stage:
            break
        case .outcome:
            content.textProperties.numberOfLines = 0
            content.secondaryTextProperties.numberOfLines = 0
            if finishedState == .failed || finishedState == .cancelled {
                content.image = UIImage(systemName: finishedState == .cancelled ? "stop.circle.fill" : "exclamationmark.triangle.fill")
                content.imageProperties.tintColor = finishedState == .cancelled ? .secondaryLabel : .systemRed
            }
        case .finding:
            content.image = UIImage(systemName: "exclamationmark.triangle.fill")
            content.imageProperties.tintColor = .systemOrange
            content.textProperties.numberOfLines = 0
            content.secondaryTextProperties.numberOfLines = 0
        case .install:
            content.textProperties.numberOfLines = 0
            content.textProperties.color = .secondaryLabel
        }
        cell.contentConfiguration = content
        cell.accessibilityLabel = [value.text, value.secondaryText].compactMap { $0 }.joined(separator: ", ")
    }

    @objc private dynamic func updateRows() {
        for item in Stage.stages(for: method) {
            let state: EnvironmentTaskProgress.StageState = if finishedState == .succeeded || item.rawValue < stage.rawValue {
                .done
            } else if item == stage {
                finishedState == nil ? .running(nil) : .failed
            } else {
                .pending
            }
            let status: String = switch state {
            case .done: String(localized: "Completed")
            case .running: String(localized: "In Progress")
            case .failed: finishedState == .cancelled ? String(localized: "Stopped") : String(localized: "Failed")
            default: finishedState == nil ? String(localized: "Waiting") : String(localized: "Not Started")
            }
            stepCells[item]?.show(state, status: status, animated: tableView.window != nil && !UIAccessibility.isReduceMotionEnabled, title: item.title)
        }
        var sections: [(Section, [RowContent])] = [
            (.progress, Stage.stages(for: method).map { item in
                RowContent(
                    row: .stage(item),
                    text: item.title,
                )
            }),
        ]
        if let outcome {
            let title = switch finishedState {
            case .succeeded: String(localized: "Completed")
            case .cancelled: String(localized: "Stopped")
            default: String(localized: "Failed")
            }
            var rows: [RowContent] = finishedState == .succeeded ? [] : [RowContent(row: .outcome, text: title, secondaryText: EnvironmentTaskProgress.readableDetail(outcome))]
            rows += findings.indices.map { index in
                RowContent(
                    row: .finding(index),
                    text: DistributionAdvice.title(of: findings[index]),
                    secondaryText: DistributionAdvice.advice(for: findings[index]),
                )
            }
            if let installStatus {
                rows.append(RowContent(row: .install, text: installStatus))
            }
            if !rows.isEmpty {
                sections.append((.outcome, rows))
            }
        }
        dataSource.update(sections, reconfigure: true)
    }

    @objc private dynamic func updateNavigation() {
        let running = work != nil
        navigationController?.isModalInPresentation = running
        navigationItem.hidesBackButton = running
        let primary: UIBarButtonItem = if running {
            UIBarButtonItem(
                title: String(localized: "Stop"),
                primaryAction: UIAction { [weak self] _ in self?.work?.cancel() },
            )
        } else if artifact != nil {
            distributeButton
        } else {
            UIBarButtonItem(
                title: String(localized: "Retry"),
                primaryAction: UIAction { [weak self] _ in self?.start() },
            )
        }
        // the right bar's items run from the trailing edge in
        navigationItem.rightBarButtonItems = [primary, moreButton]
    }

    // MARK: - The build

    @objc private dynamic func start() {
        guard work == nil else { return }
        artifact = nil
        outcome = nil
        finishedState = nil
        findings = []
        installStatus = nil
        stage = .preparing
        logLines = []
        logPage?.update(logLines)
        work = Task { [weak self] in
            guard let self else { return }
            do {
                let id = try await DistributionProject.id(named: projectName)
                try Task.checkCancellation()
                artifact = try await build(projectID: id)
                finishedState = .succeeded
                outcome = artifact?.isIPA == true
                    ? String(localized: "The .ipa is ready to share and sign for a device.")
                    : String(localized: "The package is ready to export.")
                StarPrompt.buildsCompleted(1, from: self)
            } catch is CancellationError {
                finishedState = .cancelled
                outcome = String(localized: "Distribution stopped. You can try again.")
            } catch {
                finishedState = .failed
                outcome = error.readableMessage
            }
            work = nil
            updateNavigation()
            updateRows()
            if finishedState == .succeeded, isIPA, artifact != nil, presentedViewController == nil {
                askToInstall()
            }
        }
        updateNavigation()
        updateRows()
    }

    private func build(projectID: String) async throws -> BuildArtifact {
        let handle = try await LurosService.app.buildStart(
            projectID: projectID,
            configuration: configuration,
            bootstrap: target,
        )
        return try await withTaskCancellationHandler {
            var artifact: BuildArtifact?
            var succeeded = false
            var failure: String?
            for try await event in LurosService.app.events(of: handle) {
                try Task.checkCancellation()
                record(event)
                if event.kind == "stage", let name = event.payload?["stage"]?.stringValue {
                    let next = Stage(event: name)
                    if next != stage {
                        stage = next
                        updateRows()
                    }
                } else if event.kind == "artifact" {
                    // persisted-read: a live task event, not saved data
                    artifact = try event.payload?.decode(BuildArtifact.self)
                } else if event.kind == "diagnostic",
                          let finding = try? event.payload?.decode(ProjectDiagnostic.self),
                          finding.code.hasPrefix("distribution.")
                {
                    findings.append(finding)
                } else if event.kind == TaskEvent.stateKind {
                    succeeded = event.payload?["state"]?.stringValue == TaskState.succeeded.rawValue
                    failure = event.payload?["message"]?.stringValue
                }
            }
            try Task.checkCancellation()
            guard succeeded, let artifact, artifact.bootstrap == target.rawValue else {
                throw LurosError(
                    .internal,
                    failure ?? (method == .script
                        ? String(localized: "The package could not be built. Check the build script’s log and try again.")
                        : String(localized: "The package could not be built. Check the project’s build description and try again.")),
                )
            }
            return artifact
        } onCancel: {
            Task { try? await LurosService.app.buildCancel(taskID: handle.taskID) }
        }
    }

    // MARK: - Installing the app

    /// Asked once the build has made an `.ipa`: the app can go on this
    /// device from here, the file being signed by the host as it installs.
    private func askToInstall() {
        guard installWork == nil, presentedViewController == nil else { return }
        let alert = UIAlertController(
            title: String(localized: "Install on This Device?"),
            message: nil,
            preferredStyle: .alert,
        )
        alert.addAction(UIAlertAction(title: String(localized: "Not Now"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Install"), style: .default) { [weak self] _ in
            self?.install()
        })
        present(alert, animated: true)
    }

    /// The host unpacks the `.ipa`, signs it with the bootstrap's `ldid`
    /// and registers it through the bundled icli registrar, so the app appears on the Home
    /// Screen; its task's own outcome is what the row below says.
    @objc private dynamic func install() {
        guard installWork == nil, let artifact else { return }
        installStatus = String(localized: "Installing…")
        updateRows()
        installWork = Task { [weak self] in
            guard let self else { return }
            var failure: String?
            var succeeded = false
            do {
                let handle = try await LurosService.app.installPackage(
                    artifactID: artifact.artifactID,
                    digest: artifact.digest,
                )
                for try await event in LurosService.app.events(of: handle) {
                    if event.kind == TaskEvent.stateKind {
                        succeeded = event.payload?["state"]?.stringValue == TaskState.succeeded.rawValue
                        failure = event.payload?["message"]?.stringValue
                    }
                }
            } catch {
                failure = error.readableMessage
            }
            installStatus = succeeded
                ? String(localized: "Installed. Open it from the Home Screen.")
                : failure ?? String(localized: "The app could not be installed.")
            installWork = nil
            updateRows()
        }
    }

    /// The build's own words for the log: its stages, log lines and
    /// diagnostics, and how it ended.
    private func record(_ event: TaskEvent) {
        let line: String? = switch event.kind {
        case "stage": event.payload?["stage"]?.stringValue.map { "▸ " + $0 }
        case "log": event.payload?["line"]?.stringValue
        case "diagnostic": event.payload?["message"]?.stringValue
        case TaskEvent.stateKind:
            [event.payload?["state"]?.stringValue, event.payload?["message"]?.stringValue]
                .compactMap { $0 }.joined(separator: ": ")
        default: nil
        }
        guard let line else { return }
        logLines.append(line)
        logPage?.update(logLines)
    }

    @objc private dynamic func openLog() {
        let page = TaskLogController(lines: logLines)
        logPage = page
        navigationController?.pushViewController(page, animated: true)
    }

    /// The package this build made, as sharing and publishing take it.
    private var item: DistributionPublishing.Item? {
        guard let artifact, artifact.bootstrap == target.rawValue else { return nil }
        return DistributionPublishing.Item(
            path: artifact.path,
            digest: artifact.digest,
            packageID: artifact.packageID,
            version: artifact.version,
            bootstrap: target,
            isIPA: artifact.isIPA,
        )
    }

    @objc private dynamic func sharePackage(from anchor: UIBarButtonItem) {
        guard let item, work == nil, !isPreparingPackage else { return }
        isPreparingPackage = true
        Task { [weak self] in
            guard let self else { return }
            await DistributionPublishing.share(item, from: self, anchor: anchor)
            isPreparingPackage = false
        }
    }

    @objc private dynamic func publish() {
        guard let item, work == nil, !isPreparingPackage else { return }
        isPreparingPackage = true
        Task { [weak self] in
            guard let self else { return }
            await DistributionPublishing.publish([item], from: self)
            isPreparingPackage = false
        }
    }

    /// This build's one package as a GitHub Release; the other target's
    /// joins the release when it is published from its own build page, or
    /// both from the distribution page.
    @objc private dynamic func publishRelease() {
        guard let item, work == nil, !isPreparingPackage else { return }
        isPreparingPackage = true
        Task { [weak self] in
            guard let self else { return }
            await DistributionPublishing.release([item], projectName: projectName, from: self)
            isPreparingPackage = false
        }
    }
}
