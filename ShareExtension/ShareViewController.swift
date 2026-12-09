import Darwin
import Foundation
import UIKit
import UniformTypeIdentifiers

/// This extension only persists a batch. Opening Luros and sending are reader actions.
final class ShareViewController: UIViewController {
    private let status = UILabel()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let cancelButton = UIButton(type: .system)
    private var receiver: ShareReceiver?
    private var started = false
    private var failure: Error?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        status.text = String(localized: "Saving to Luros…")
        status.numberOfLines = 0
        status.textAlignment = .center
        cancelButton.setTitle(String(localized: "Cancel"), for: .normal)
        cancelButton.addTarget(self, action: #selector(cancelShare), for: .touchUpInside)
        let stack = UIStackView(arrangedSubviews: [spinner, status, cancelButton])
        stack.axis = .vertical
        stack.spacing = 20
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -24),
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !started else { return }
        started = true
        spinner.startAnimating()
        let receiver = ShareReceiver()
        self.receiver = receiver
        receiver.start(extensionContext?.inputItems ?? []) { [weak self] error in
            guard let self else { return }
            self.spinner.stopAnimating()
            self.cancelButton.isEnabled = true
            if let error {
                self.failure = error
                self.status.text = error.localizedDescription
                self.cancelButton.setTitle(String(localized: "Close"), for: .normal)
            } else {
                self.status.text = String(localized: "Saved. Open Luros to review your attachments.")
                self.cancelButton.setTitle(String(localized: "Done"), for: .normal)
                self.extensionContext?.completeRequest(returningItems: nil)
            }
            self.receiver = nil
        }
    }

    @objc private dynamic func cancelShare() {
        if let receiver {
            cancelButton.isEnabled = false
            receiver.cancel()
        } else if let failure {
            extensionContext?.cancelRequest(withError: failure)
        } else {
            extensionContext?.completeRequest(returningItems: nil)
        }
    }
}

private enum ShareFailure: LocalizedError {
    case empty, count, size, unavailable, unsupported, expired, cancelled, invalid

    var errorDescription: String? {
        switch self {
        case .empty: return String(localized: "No attachments were provided.")
        case .count: return String(localized: "Share at most 8 attachments at a time.")
        case .size: return String(localized: "Each attachment must be at most 32 MB, and the batch at most 64 MB.")
        case .unavailable: return String(localized: "The shared Luros inbox is unavailable.")
        case .unsupported: return String(localized: "This attachment type is not supported.")
        case .expired: return String(localized: "Sharing timed out. Please try again.")
        case .cancelled: return String(localized: "Sharing was cancelled. Nothing was added.")
        case .invalid: return String(localized: "The attachment could not be read as a regular file.")
        }
    }
}

/// A single provider at a time bounds memory, open files and provider concurrency.
/// Provider-owned URLs are copied inside their completion callback, never retained.
private final class ShareReceiver {
    private let queue = DispatchQueue(label: "com.fluoxetine.luros.share.receive", qos: .userInitiated)
    private let state = NSLock()
    private let storage = NSLock()
    private var cancelled = false
    private var progress: Progress?
    private var committed = false
    private var bytes = 0
    private let deadline = ProcessInfo.processInfo.systemUptime + 60
    private let maximumFile = 32 * 1024 * 1024
    private let maximumBatch = 64 * 1024 * 1024

    func cancel() {
        state.lock()
        if !committed { cancelled = true }
        let progress = progress
        state.unlock()
        progress?.cancel()
    }

    private func check() throws {
        state.lock()
        let cancelled = cancelled
        state.unlock()
        if cancelled { throw ShareFailure.cancelled }
        if ProcessInfo.processInfo.systemUptime >= deadline { throw ShareFailure.expired }
    }

    func start(_ input: [Any], completion: @escaping (Error?) -> Void) {
        queue.async { [self] in
            var staging: URL?
            var failure: Error?
            do {
                let items = input.compactMap { $0 as? NSExtensionItem }
                let providers: [NSItemProvider] = items.flatMap { item in
                    if let attachments = item.attachments, !attachments.isEmpty { return attachments }
                    if let text = item.attributedContentText?.string, !text.isEmpty {
                        return [NSItemProvider(object: text as NSString)]
                    }
                    return []
                }
                guard !providers.isEmpty else { throw ShareFailure.empty }
                guard providers.count <= 8 else { throw ShareFailure.count }
                guard let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.com.fluoxetine.luros") else {
                    throw ShareFailure.unavailable
                }
                let root = group.appendingPathComponent("ShareInbox", isDirectory: true)
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                var info = stat()
                guard lstat(root.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw ShareFailure.unavailable }
                let batch = UUID().uuidString
                let temporary = root.appendingPathComponent(".pending-" + batch, isDirectory: true)
                try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
                staging = temporary
                for provider in providers {
                    try check()
                    let item = temporary.appendingPathComponent(UUID().uuidString, isDirectory: true)
                    try FileManager.default.createDirectory(at: item, withIntermediateDirectories: false)
                    try receive(provider, into: item)
                }
                // Cancellation and publication have one linearization point.
                state.lock()
                if cancelled {
                    state.unlock()
                    throw ShareFailure.cancelled
                }
                if ProcessInfo.processInfo.systemUptime >= deadline {
                    state.unlock()
                    throw ShareFailure.expired
                }
                let destination = root.appendingPathComponent(batch, isDirectory: true)
                let result = renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL))
                if result == 0 { committed = true }
                let code = errno
                state.unlock()
                guard result == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
                staging = nil
            } catch {
                failure = error
                cancel()
            }
            // A callback may still hold its temporary provider URL. Serialize cleanup
            // against its copy; late callbacks observe cancellation before writing.
            storage.lock()
            if let staging { try? FileManager.default.removeItem(at: staging) }
            storage.unlock()
            DispatchQueue.main.async { completion(failure) }
        }
    }

    private func receive(_ provider: NSItemProvider, into item: URL) throws {
        let semaphore = DispatchSemaphore(value: 0)
        let reply = ShareReply()
        let finish: (Error?) -> Void = { error in
            reply.set(error)
            semaphore.signal()
        }
        let loaded: Progress?
        if provider.hasItemConformingToTypeIdentifier(UTType.data.identifier) {
            let type = provider.registeredTypeIdentifiers.first {
                UTType($0)?.conforms(to: .data) == true && $0 != UTType.url.identifier && $0 != UTType.fileURL.identifier && $0 != UTType.plainText.identifier
            }
            if let type {
                loaded = provider.loadFileRepresentation(forTypeIdentifier: type) { [self] url, error in
                    storage.lock()
                    defer { storage.unlock() }
                    do {
                        try check()
                        if let error { throw error }
                        guard let url, url.isFileURL else { throw ShareFailure.invalid }
                        let ext = UTType(type)?.preferredFilenameExtension ?? "bin"
                        var name = Self.safeName(provider.suggestedName ?? url.lastPathComponent, fallback: "Attachment." + ext)
                        if (name as NSString).pathExtension.isEmpty { name += "." + ext }
                        try copy(url, to: item.appendingPathComponent(name))
                        finish(nil)
                    } catch { finish(error) }
                }
            } else {
                loaded = loadText(provider, into: item, finish: finish)
            }
        } else {
            loaded = loadText(provider, into: item, finish: finish)
        }
        state.lock()
        progress = loaded
        let shouldCancel = cancelled
        state.unlock()
        if shouldCancel { loaded?.cancel() }
        while semaphore.wait(timeout: .now() + 0.1) != .success {
            do { try check() } catch {
                loaded?.cancel()
                throw error
            }
        }
        state.lock()
        progress = nil
        state.unlock()
        try check()
        if let error = reply.error() { throw error }
    }

    private func loadText(_ provider: NSItemProvider, into item: URL, finish: @escaping (Error?) -> Void) -> Progress? {
        let type = provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) ? UTType.url.identifier : UTType.plainText.identifier
        guard provider.hasItemConformingToTypeIdentifier(type) else {
            finish(ShareFailure.unsupported)
            return nil
        }
        provider.loadItem(forTypeIdentifier: type, options: nil) { [self] value, error in
            storage.lock()
            defer { storage.unlock() }
            do {
                try check()
                if let error { throw error }
                let text: String
                if let url = value as? URL {
                    if url.isFileURL {
                        try copy(url, to: item.appendingPathComponent(Self.safeName(url.lastPathComponent, fallback: "Attachment.bin")))
                        finish(nil)
                        return
                    }
                    guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { throw ShareFailure.unsupported }
                    text = url.absoluteString
                } else if let string = value as? String {
                    text = string
                } else if let data = value as? Data, data.count <= maximumFile, let string = String(data: data, encoding: .utf8) {
                    text = string
                } else {
                    throw ShareFailure.unsupported
                }
                guard text.utf8.count <= maximumFile, bytes + text.utf8.count <= maximumBatch else { throw ShareFailure.size }
                let data = Data(text.utf8)
                try data.write(to: item.appendingPathComponent("Shared text.txt"), options: .withoutOverwriting)
                bytes += data.count
                finish(nil)
            } catch { finish(error) }
        }
        // This SDK's loadItem(forTypeIdentifier:options:completionHandler:)
        // returns Void, so the caller has no Progress to cancel. Cancellation
        // is still checked inside the completion callback and in the wait loop.
        return Progress(totalUnitCount: 0)
    }

    private func copy(_ source: URL, to destination: URL) throws {
        let access = source.startAccessingSecurityScopedResource()
        defer { if access { source.stopAccessingSecurityScopedResource() } }
        let input = open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard input >= 0 else { throw ShareFailure.invalid }
        defer { close(input) }
        var info = stat()
        guard fstat(input, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw ShareFailure.invalid }
        guard info.st_size >= 0, info.st_size <= maximumFile, Int64(bytes) + info.st_size <= maximumBatch else { throw ShareFailure.size }
        let output = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard output >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(output) }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var count = 0
        while true {
            try check()
            let length = read(input, &buffer, buffer.count)
            if length < 0 {
                if errno == EINTR { continue }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            if length == 0 { break }
            count += length
            guard count <= maximumFile, bytes + count <= maximumBatch else { throw ShareFailure.size }
            try buffer.withUnsafeBytes { raw in
                var offset = 0
                while offset < length {
                    try check()
                    let written = write(output, raw.baseAddress!.advanced(by: offset), length - offset)
                    if written < 0, errno == EINTR { continue }
                    guard written > 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
                    offset += written
                }
            }
        }
        guard fsync(output) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        bytes += count
    }

    private static func safeName(_ name: String, fallback: String) -> String {
        let leaf = (name as NSString).lastPathComponent
        guard !leaf.isEmpty, leaf != ".", leaf != "..", leaf.utf8.count <= 200,
              !leaf.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return fallback }
        return leaf
    }
}

/// Callback results cross queues; a timeout never reads a partially written result.
private final class ShareReply {
    private let lock = NSLock()
    private var failure: Error?

    func set(_ error: Error?) {
        lock.lock()
        failure = error
        lock.unlock()
    }

    func error() -> Error? {
        lock.lock()
        defer { lock.unlock() }
        return failure
    }
}
