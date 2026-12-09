import Foundation
import zlib

enum PluginZipError: LocalizedError {
    case invalidArchive
    case unsupportedCompression(UInt16)
    case decompressionFailed
    case unsafeEntryPath(String)
    case archiveTooLarge

    var errorDescription: String? {
        switch self {
        case .invalidArchive:
            String(localized: "The plugin archive is not a valid ZIP file.")
        case let .unsupportedCompression(method):
            String(localized: "Unsupported ZIP compression method (\(method)).")
        case .decompressionFailed:
            String(localized: "Failed to decompress plugin archive entry.")
        case let .unsafeEntryPath(path):
            String(localized: "Blocked unsafe archive path: \(path)")
        case .archiveTooLarge:
            String(localized: "The plugin archive exceeds the safety size limit.")
        }
    }
}

/// Zero-dependency ZIP reader & writer built on system `zlib` with strict
/// path traversal and size guards for plugin installation and export.
enum PluginZipArchive {
    private static let maxUncompressedTotalBytes = 64 * 1024 * 1024
    private static let maxEntryCount = 2048

    private struct CentralEntry {
        var name: String
        var compressionMethod: UInt16
        var compressedSize: UInt32
        var uncompressedSize: UInt32
        var localHeaderOffset: UInt32
        var externalAttributes: UInt32
    }

    static func extract(data: Data, to destination: URL) throws {
        guard data.count >= 22 else { throw PluginZipError.invalidArchive }
        let bytes = [UInt8](data)

        // Locate End of Central Directory (EOCD: 0x06054b50).
        let minOffset = max(0, bytes.count - 65557)
        var eocdOffset: Int?
        var idx = bytes.count - 22
        while idx >= minOffset {
            if bytes[idx] == 0x50, bytes[idx + 1] == 0x4b, bytes[idx + 2] == 0x05, bytes[idx + 3] == 0x06 {
                eocdOffset = idx
                break
            }
            idx -= 1
        }
        guard let eocd = eocdOffset else { throw PluginZipError.invalidArchive }

        let totalEntries = Int(readUInt16(bytes, eocd + 10))
        let cdSize = Int(readUInt32(bytes, eocd + 12))
        let cdOffset = Int(readUInt32(bytes, eocd + 16))
        guard totalEntries <= maxEntryCount,
              cdOffset >= 0,
              cdSize >= 0,
              cdOffset + cdSize <= bytes.count
        else {
            throw PluginZipError.invalidArchive
        }

        var entries: [CentralEntry] = []
        entries.reserveCapacity(totalEntries)
        var cursor = cdOffset
        for _ in 0 ..< totalEntries {
            guard cursor + 46 <= cdOffset + cdSize,
                  bytes[cursor] == 0x50, bytes[cursor + 1] == 0x4b,
                  bytes[cursor + 2] == 0x01, bytes[cursor + 3] == 0x02
            else {
                throw PluginZipError.invalidArchive
            }
            let method = readUInt16(bytes, cursor + 10)
            let compSize = readUInt32(bytes, cursor + 20)
            let uncompSize = readUInt32(bytes, cursor + 24)
            let nameLen = Int(readUInt16(bytes, cursor + 28))
            let extraLen = Int(readUInt16(bytes, cursor + 30))
            let commentLen = Int(readUInt16(bytes, cursor + 32))
            let extAttr = readUInt32(bytes, cursor + 38)
            let localOffset = readUInt32(bytes, cursor + 42)

            let nameStart = cursor + 46
            let nameEnd = nameStart + nameLen
            guard nameEnd + extraLen + commentLen <= cdOffset + cdSize else {
                throw PluginZipError.invalidArchive
            }
            let name = String(decoding: bytes[nameStart ..< nameEnd], as: UTF8.self)
            entries.append(CentralEntry(
                name: name,
                compressionMethod: method,
                compressedSize: compSize,
                uncompressedSize: uncompSize,
                localHeaderOffset: localOffset,
                externalAttributes: extAttr
            ))
            cursor = nameEnd + extraLen + commentLen
        }

        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        guard let destReal = realpathString(destination.path) else {
            throw PluginZipError.invalidArchive
        }

        var totalWritten = 0
        for entry in entries {
            // Skip macOS metadata artifacts.
            if entry.name.hasPrefix("__MACOSX/") || entry.name == ".DS_Store" || entry.name.hasSuffix("/.DS_Store") {
                continue
            }
            // Reject symlinks stored in UNIX external attributes (0120000).
            let unixMode = (entry.externalAttributes >> 16) & 0o170000
            if unixMode == 0o120000 {
                throw PluginZipError.unsafeEntryPath(entry.name)
            }

            let sanitized = try sanitizeRelativePath(entry.name)
            guard !sanitized.isEmpty else { continue }

            let targetURL = destination.appendingPathComponent(sanitized)
            if entry.name.hasSuffix("/") {
                try fm.createDirectory(at: targetURL, withIntermediateDirectories: true)
                continue
            }

            let parentURL = targetURL.deletingLastPathComponent()
            try fm.createDirectory(at: parentURL, withIntermediateDirectories: true)
            guard let parentReal = realpathString(parentURL.path),
                  parentReal == destReal || parentReal.hasPrefix(destReal + "/")
            else {
                throw PluginZipError.unsafeEntryPath(entry.name)
            }

            let local = Int(entry.localHeaderOffset)
            guard local + 30 <= bytes.count,
                  bytes[local] == 0x50, bytes[local + 1] == 0x4b,
                  bytes[local + 2] == 0x03, bytes[local + 3] == 0x04
            else {
                throw PluginZipError.invalidArchive
            }
            let localNameLen = Int(readUInt16(bytes, local + 26))
            let localExtraLen = Int(readUInt16(bytes, local + 28))
            let payloadStart = local + 30 + localNameLen + localExtraLen
            let payloadEnd = payloadStart + Int(entry.compressedSize)
            guard payloadEnd <= bytes.count else {
                throw PluginZipError.invalidArchive
            }

            let payload = Data(bytes[payloadStart ..< payloadEnd])
            let output: Data
            switch entry.compressionMethod {
            case 0:
                output = payload
            case 8:
                output = try inflateRaw(payload, expectedSize: Int(entry.uncompressedSize))
            default:
                throw PluginZipError.unsupportedCompression(entry.compressionMethod)
            }

            totalWritten += output.count
            if totalWritten > maxUncompressedTotalBytes {
                throw PluginZipError.archiveTooLarge
            }

            try output.write(to: targetURL, options: .atomic)
        }
    }

    static func archiveDirectory(at directory: URL) throws -> Data {
        let fm = FileManager.default
        guard let rootReal = realpathString(directory.path) else {
            throw PluginZipError.invalidArchive
        }
        let rootURL = URL(fileURLWithPath: rootReal, isDirectory: true)
        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
            options: [.skipsPackageDescendants]
        ) else {
            throw PluginZipError.invalidArchive
        }

        struct Record {
            var name: Data
            var crc: UInt32
            var compressed: Data
            var uncompressedSize: UInt32
            var method: UInt16
            var localOffset: UInt32
        }

        var body = Data()
        var records: [Record] = []

        while let item = enumerator.nextObject() as? URL {
            let values = try item.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if values.isSymbolicLink == true { continue }
            guard values.isRegularFile == true else { continue }
            let baseName = item.lastPathComponent
            if baseName == ".storage.json" || baseName == ".plugin.log" || baseName == ".DS_Store" {
                continue
            }
            guard let itemReal = realpathString(item.path),
                  itemReal.hasPrefix(rootReal + "/")
            else { continue }

            let relPath = String(itemReal.dropFirst(rootReal.count + 1))
            let fileData = try Data(contentsOf: item)
            let crcValue = fileData.withUnsafeBytes { ptr -> UInt32 in
                guard let base = ptr.baseAddress?.assumingMemoryBound(to: Bytef.self) else { return 0 }
                return UInt32(zlib.crc32(0, base, uInt(fileData.count)))
            }
            let deflated = try? deflateRaw(fileData)
            let useDeflate = (deflated != nil && (deflated!.count < fileData.count))
            let payload = useDeflate ? deflated! : fileData
            let method: UInt16 = useDeflate ? 8 : 0
            let nameData = Data(relPath.utf8)
            let localOffset = UInt32(body.count)

            // Local file header
            appendUInt32(&body, 0x04034b50)
            appendUInt16(&body, 20)
            appendUInt16(&body, 0x0800) // UTF-8
            appendUInt16(&body, method)
            appendUInt16(&body, 0)
            appendUInt16(&body, 0)
            appendUInt32(&body, crcValue)
            appendUInt32(&body, UInt32(payload.count))
            appendUInt32(&body, UInt32(fileData.count))
            appendUInt16(&body, UInt16(nameData.count))
            appendUInt16(&body, 0)
            body.append(nameData)
            body.append(payload)

            records.append(Record(
                name: nameData,
                crc: crcValue,
                compressed: payload,
                uncompressedSize: UInt32(fileData.count),
                method: method,
                localOffset: localOffset
            ))
        }

        let cdOffset = UInt32(body.count)
        for rec in records {
            appendUInt32(&body, 0x02014b50)
            appendUInt16(&body, 20)
            appendUInt16(&body, 20)
            appendUInt16(&body, 0x0800)
            appendUInt16(&body, rec.method)
            appendUInt16(&body, 0)
            appendUInt16(&body, 0)
            appendUInt32(&body, rec.crc)
            appendUInt32(&body, UInt32(rec.compressed.count))
            appendUInt32(&body, rec.uncompressedSize)
            appendUInt16(&body, UInt16(rec.name.count))
            appendUInt16(&body, 0)
            appendUInt16(&body, 0)
            appendUInt16(&body, 0)
            appendUInt16(&body, 0)
            appendUInt32(&body, 0)
            appendUInt32(&body, rec.localOffset)
            body.append(rec.name)
        }
        let cdSize = UInt32(body.count) - cdOffset

        appendUInt32(&body, 0x06054b50)
        appendUInt16(&body, 0)
        appendUInt16(&body, 0)
        appendUInt16(&body, UInt16(records.count))
        appendUInt16(&body, UInt16(records.count))
        appendUInt32(&body, cdSize)
        appendUInt32(&body, cdOffset)
        appendUInt16(&body, 0)

        return body
    }

    private static func sanitizeRelativePath(_ raw: String) throws -> String {
        if raw.contains("\0") || raw.hasPrefix("/") || raw.hasPrefix("\\") {
            throw PluginZipError.unsafeEntryPath(raw)
        }
        let parts = raw.split(separator: "/", omittingEmptySubsequences: true)
        var clean: [String] = []
        for part in parts {
            let component = String(part)
            if component == "." { continue }
            if component == ".." || component.contains("\\") {
                throw PluginZipError.unsafeEntryPath(raw)
            }
            clean.append(component)
        }
        return clean.joined(separator: "/")
    }

    private static func realpathString(_ path: String) -> String? {
        guard !path.contains("\0"), let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func inflateRaw(_ data: Data, expectedSize: Int) throws -> Data {
        if data.isEmpty && expectedSize == 0 { return Data() }
        var stream = z_stream()
        let initStatus = inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else { throw PluginZipError.decompressionFailed }
        defer { inflateEnd(&stream) }

        var output = Data()
        output.reserveCapacity(min(max(expectedSize, 4096), maxUncompressedTotalBytes))
        let chunkSize = 32768
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        let result: Int32 = data.withUnsafeBytes { rawPtr in
            guard let base = rawPtr.baseAddress?.assumingMemoryBound(to: Bytef.self) else {
                return Z_DATA_ERROR
            }
            stream.next_in = UnsafeMutablePointer(mutating: base)
            stream.avail_in = uInt(data.count)

            while true {
                let status: Int32 = buffer.withUnsafeMutableBytes { outPtr in
                    stream.next_out = outPtr.baseAddress?.assumingMemoryBound(to: Bytef.self)
                    stream.avail_out = uInt(chunkSize)
                    return zlib.inflate(&stream, Z_NO_FLUSH)
                }
                let produced = chunkSize - Int(stream.avail_out)
                if produced > 0 {
                    output.append(buffer, count: produced)
                    if output.count > maxUncompressedTotalBytes {
                        return Z_BUF_ERROR
                    }
                }
                if status == Z_STREAM_END { return Z_OK }
                if status != Z_OK { return status }
            }
        }
        guard result == Z_OK else { throw PluginZipError.decompressionFailed }
        return output
    }

    private static func deflateRaw(_ data: Data) throws -> Data {
        var stream = z_stream()
        let initStatus = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            -MAX_WBITS,
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else { throw PluginZipError.decompressionFailed }
        defer { deflateEnd(&stream) }

        var output = Data()
        let chunkSize = 32768
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        let result: Int32 = data.withUnsafeBytes { rawPtr in
            stream.next_in = UnsafeMutablePointer(mutating: rawPtr.baseAddress?.assumingMemoryBound(to: Bytef.self))
            stream.avail_in = uInt(data.count)
            while true {
                let status: Int32 = buffer.withUnsafeMutableBytes { outPtr in
                    stream.next_out = outPtr.baseAddress?.assumingMemoryBound(to: Bytef.self)
                    stream.avail_out = uInt(chunkSize)
                    return zlib.deflate(&stream, Z_FINISH)
                }
                let produced = chunkSize - Int(stream.avail_out)
                if produced > 0 {
                    output.append(buffer, count: produced)
                }
                if status == Z_STREAM_END { return Z_OK }
                if status != Z_OK { return status }
            }
        }
        guard result == Z_OK else { throw PluginZipError.decompressionFailed }
        return output
    }

    private static func readUInt16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func readUInt32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    private static func appendUInt16(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8(value & 0xff))
        data.append(UInt8((value >> 8) & 0xff))
    }

    private static func appendUInt32(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8(value & 0xff))
        data.append(UInt8((value >> 8) & 0xff))
        data.append(UInt8((value >> 16) & 0xff))
        data.append(UInt8((value >> 24) & 0xff))
    }
}
