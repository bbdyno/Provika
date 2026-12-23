import Compression
import Foundation

/// 외부에서 가져온 Provika `.zip` 증거 아카이브를 격리된 임시 샌드박스에 안전하게 추출(경로 탐색·심볼릭 링크·용량/개수 제한·CRC32 검증)한 뒤,
/// 사진 V2(`PhotoEvidencePackageVerifierV2`), 영상 V2(`VideoEvidencePackageVerifierV2`), 또는 레거시 V1(`EvidencePackageVerifier`)으로 오프라인 검증한다.
struct ExternalEvidenceZIPVerifier {
    enum VerifiedKind: String, Equatable, Sendable {
        case photoV2 = "photo-v2"
        case videoV2 = "video-v2"
        case legacyV1 = "legacy-v1"
    }

    enum FailureReason: String, Error, Equatable, Sendable {
        case unreadableArchive = "unreadable-archive"
        case malformedArchive = "malformed-archive"
        case entryCountExceeded = "entry-count-exceeded"
        case entryTooLarge = "entry-too-large"
        case totalSizeExceeded = "total-size-exceeded"
        case unsafeEntryPath = "unsafe-entry-path"
        case duplicateEntry = "duplicate-entry"
        case symbolicLinkRejected = "symbolic-link-rejected"
        case unsupportedCompression = "unsupported-compression"
        case crcMismatch = "crc-mismatch"
        case missingEvidencePackage = "missing-evidence-package"
        case packageIntegrityFailed = "package-integrity-failed"
    }

    enum Outcome: Equatable, Sendable {
        case valid(VerifiedKind)
        case invalid(FailureReason)
    }

    private struct CentralEntry {
        let name: String
        let compressionMethod: UInt16
        let generalPurposeFlag: UInt16
        let crc32: UInt32
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let localHeaderOffset: UInt64
        let externalAttributes: UInt32
    }

    private static let streamChunkSize = 64 * 1024

    let maximumEntries: Int
    let maximumEntrySize: Int
    let maximumTotalSize: Int
    private let fileManager: FileManager

    init(
        maximumEntries: Int = 32,
        maximumEntrySize: Int = 2 * 1024 * 1024 * 1024,
        maximumTotalSize: Int = 4 * 1024 * 1024 * 1024 - 1,
        fileManager: FileManager = .default
    ) {
        self.maximumEntries = maximumEntries
        self.maximumEntrySize = maximumEntrySize
        self.maximumTotalSize = maximumTotalSize
        self.fileManager = fileManager
    }

    func verifyArchive(at archiveURL: URL) -> Outcome {
        guard fileManager.isReadableFile(atPath: archiveURL.path),
              (try? fileManager.destinationOfSymbolicLink(atPath: archiveURL.path)) == nil else {
            return .invalid(.unreadableArchive)
        }

        let sandboxRoot = fileManager.temporaryDirectory
            .appendingPathComponent("ProvikaExternalVerify-\(UUID().uuidString)", isDirectory: true)
        defer { try? fileManager.removeItem(at: sandboxRoot) }

        do {
            try fileManager.createDirectory(at: sandboxRoot, withIntermediateDirectories: true)
        } catch {
            return .invalid(.unreadableArchive)
        }

        let extractResult = extractSafely(archiveURL: archiveURL, into: sandboxRoot)
        if let failure = extractResult {
            return .invalid(failure)
        }

        guard let packageDirectory = locatePackageDirectory(in: sandboxRoot) else {
            return .invalid(.missingEvidencePackage)
        }

        return verifyExtractedPackage(at: packageDirectory)
    }

    // MARK: - Safe Streaming Extraction

    private func extractSafely(archiveURL: URL, into sandboxRoot: URL) -> FailureReason? {
        guard let attributes = try? fileManager.attributesOfItem(atPath: archiveURL.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let fileSizeNumber = attributes[.size] as? NSNumber else {
            return .unreadableArchive
        }
        let fileSize = fileSizeNumber.uint64Value
        guard fileSize >= 22 else { return .malformedArchive }

        guard let reader = try? FileHandle(forReadingFrom: archiveURL) else {
            return .unreadableArchive
        }
        defer { try? reader.close() }

        let centralEntries: [CentralEntry]
        switch parseCentralDirectory(reader: reader, fileSize: fileSize) {
        case let .success(entries):
            centralEntries = entries
        case let .failure(reason):
            return reason
        }

        guard !centralEntries.isEmpty else { return .missingEvidencePackage }
        guard centralEntries.count <= maximumEntries else { return .entryCountExceeded }

        var exactNames = Set<String>()
        var foldedNames = Set<String>()
        var totalUncompressed: Int = 0
        let canonicalRoot = sandboxRoot.standardizedFileURL

        for entry in centralEntries {
            // 디렉터리 전용 엔트리는 이름 안전성만 검증하고 건너뛴다.
            if entry.name.hasSuffix("/") {
                let trimmed = String(entry.name.dropLast())
                if !trimmed.isEmpty, !isSafeRelativeEntryPath(trimmed) {
                    return .unsafeEntryPath
                }
                continue
            }

            guard isSafeRelativeEntryPath(entry.name) else { return .unsafeEntryPath }
            guard exactNames.insert(entry.name).inserted else { return .duplicateEntry }
            let folded = entry.name.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            guard foldedNames.insert(folded).inserted else { return .duplicateEntry }

            // Unix 심볼릭 링크 모드(0120000) 거부
            let unixMode = (entry.externalAttributes >> 16) & 0o170000
            if unixMode == 0o120000 {
                return .symbolicLinkRejected
            }

            // 암호화된 ZIP 엔트리 거부
            if (entry.generalPurposeFlag & 0x0001) != 0 {
                return .unsupportedCompression
            }

            guard entry.compressionMethod == 0 || entry.compressionMethod == 8 else {
                return .unsupportedCompression
            }

            guard entry.uncompressedSize <= UInt64(maximumEntrySize) else {
                return .entryTooLarge
            }
            let entryBytes = Int(entry.uncompressedSize)
            guard entryBytes <= maximumTotalSize,
                  totalUncompressed <= maximumTotalSize - entryBytes else {
                return .totalSizeExceeded
            }
            totalUncompressed += entryBytes

            let destination = sandboxRoot.appendingPathComponent(entry.name, isDirectory: false).standardizedFileURL
            guard destination.pathComponents.starts(with: canonicalRoot.pathComponents),
                  destination != canonicalRoot else {
                return .unsafeEntryPath
            }

            if let failure = extractSingleEntry(
                entry,
                from: reader,
                fileSize: fileSize,
                to: destination
            ) {
                return failure
            }
        }

        return nil
    }

    private func parseCentralDirectory(
        reader: FileHandle,
        fileSize: UInt64
    ) -> Result<[CentralEntry], FailureReason> {
        let maxTail = min(fileSize, UInt64(65_557))
        let tailOffset = fileSize - maxTail
        do {
            try reader.seek(toOffset: tailOffset)
            guard let tail = try reader.read(upToCount: Int(maxTail)), tail.count >= 22 else {
                return .failure(.malformedArchive)
            }

            var foundEOCD: Int?
            for idx in stride(from: tail.count - 22, through: 0, by: -1) {
                if readU32(tail, idx) == 0x06054b50 {
                    let commentLen = Int(readU16(tail, idx + 20))
                    if idx + 22 + commentLen == tail.count {
                        foundEOCD = idx
                        break
                    }
                }
            }
            guard let eocdIndex = foundEOCD else { return .failure(.malformedArchive) }

            let diskNumber = readU16(tail, eocdIndex + 4)
            let cdDiskNumber = readU16(tail, eocdIndex + 6)
            guard diskNumber == 0, cdDiskNumber == 0 else { return .failure(.malformedArchive) }

            let entryCount = Int(readU16(tail, eocdIndex + 10))
            guard entryCount <= maximumEntries else { return .failure(.entryCountExceeded) }

            let cdSize = UInt64(readU32(tail, eocdIndex + 12))
            let cdOffset = UInt64(readU32(tail, eocdIndex + 16))
            guard cdOffset <= fileSize, cdSize <= fileSize - cdOffset else {
                return .failure(.malformedArchive)
            }
            guard cdSize <= 4 * 1024 * 1024 else { return .failure(.malformedArchive) }

            try reader.seek(toOffset: cdOffset)
            let cdData = (cdSize == 0) ? Data() : (try reader.read(upToCount: Int(cdSize)) ?? Data())
            guard cdData.count == Int(cdSize) else { return .failure(.malformedArchive) }

            var entries: [CentralEntry] = []
            entries.reserveCapacity(entryCount)
            var cursor = 0

            for _ in 0..<entryCount {
                guard cursor + 46 <= cdData.count,
                      readU32(cdData, cursor) == 0x02014b50 else {
                    return .failure(.malformedArchive)
                }
                let flag = readU16(cdData, cursor + 8)
                let method = readU16(cdData, cursor + 10)
                let crc = readU32(cdData, cursor + 16)
                let compSize = UInt64(readU32(cdData, cursor + 20))
                let uncompSize = UInt64(readU32(cdData, cursor + 24))
                let nameLen = Int(readU16(cdData, cursor + 28))
                let extraLen = Int(readU16(cdData, cursor + 30))
                let commentLen = Int(readU16(cdData, cursor + 32))
                let externalAttr = readU32(cdData, cursor + 38)
                let localOffset = UInt64(readU32(cdData, cursor + 42))

                let nameStart = cursor + 46
                let recordEnd = nameStart + nameLen + extraLen + commentLen
                guard recordEnd <= cdData.count else { return .failure(.malformedArchive) }
                let nameBytes = cdData.subdata(in: nameStart..<(nameStart + nameLen))
                guard let name = String(data: nameBytes, encoding: .utf8) else {
                    return .failure(.unsafeEntryPath)
                }

                entries.append(CentralEntry(
                    name: name,
                    compressionMethod: method,
                    generalPurposeFlag: flag,
                    crc32: crc,
                    compressedSize: compSize,
                    uncompressedSize: uncompSize,
                    localHeaderOffset: localOffset,
                    externalAttributes: externalAttr
                ))
                cursor = recordEnd
            }

            return .success(entries)
        } catch {
            return .failure(.malformedArchive)
        }
    }

    private func extractSingleEntry(
        _ entry: CentralEntry,
        from reader: FileHandle,
        fileSize: UInt64,
        to destination: URL
    ) -> FailureReason? {
        guard entry.localHeaderOffset + 30 <= fileSize else { return .malformedArchive }
        do {
            try reader.seek(toOffset: entry.localHeaderOffset)
            guard let localHeader = try reader.read(upToCount: 30),
                  localHeader.count == 30,
                  readU32(localHeader, 0) == 0x04034b50 else {
                return .malformedArchive
            }
            let localNameLen = UInt64(readU16(localHeader, 26))
            let localExtraLen = UInt64(readU16(localHeader, 28))
            let dataOffset = entry.localHeaderOffset + 30 + localNameLen + localExtraLen
            guard dataOffset <= fileSize,
                  entry.compressedSize <= fileSize - dataOffset else {
                return .malformedArchive
            }

            try fileManager.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            guard fileManager.createFile(atPath: destination.path, contents: nil) else {
                return .unreadableArchive
            }
            let writer = try FileHandle(forWritingTo: destination)
            defer { try? writer.close() }

            try reader.seek(toOffset: dataOffset)

            if entry.compressionMethod == 0 {
                guard entry.compressedSize == entry.uncompressedSize else {
                    return .malformedArchive
                }
                return try streamStoredEntry(
                    reader: reader,
                    writer: writer,
                    byteCount: Int(entry.compressedSize),
                    expectedCRC: entry.crc32
                )
            } else {
                return try streamDeflatedEntry(
                    reader: reader,
                    writer: writer,
                    compressedBytes: Int(entry.compressedSize),
                    expectedUncompressedBytes: Int(entry.uncompressedSize),
                    expectedCRC: entry.crc32
                )
            }
        } catch {
            return .malformedArchive
        }
    }

    private func streamStoredEntry(
        reader: FileHandle,
        writer: FileHandle,
        byteCount: Int,
        expectedCRC: UInt32
    ) throws -> FailureReason? {
        var remaining = byteCount
        var crc = StreamingCRC32()
        while remaining > 0 {
            let toRead = min(remaining, Self.streamChunkSize)
            var readFailure = false
            try autoreleasepool {
                guard let chunk = try reader.read(upToCount: toRead), !chunk.isEmpty else {
                    readFailure = true
                    return
                }
                remaining -= chunk.count
                crc.update(chunk)
                try writer.write(contentsOf: chunk)
            }
            if readFailure { return .malformedArchive }
        }
        guard crc.finalize() == expectedCRC else { return .crcMismatch }
        return nil
    }

    private func streamDeflatedEntry(
        reader: FileHandle,
        writer: FileHandle,
        compressedBytes: Int,
        expectedUncompressedBytes: Int,
        expectedCRC: UInt32
    ) throws -> FailureReason? {
        if compressedBytes == 0 && expectedUncompressedBytes == 0 {
            return expectedCRC == StreamingCRC32().finalize() ? nil : .crcMismatch
        }

        var stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        stream.initialize(to: compression_stream(
            dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!,
            dst_size: 0,
            src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
            src_size: 0,
            state: nil
        ))
        defer {
            stream.deinitialize(count: 1)
            stream.deallocate()
        }

        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            return .unsupportedCompression
        }
        defer { compression_stream_destroy(stream) }

        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: Self.streamChunkSize)
        defer { dstBuffer.deallocate() }

        var remainingCompressed = compressedBytes
        var totalDecompressed = 0
        var crc = StreamingCRC32()
        var reachedStreamEnd = false

        while remainingCompressed > 0 || !reachedStreamEnd {
            let toRead = min(remainingCompressed, Self.streamChunkSize)
            let inputChunk: Data
            if toRead > 0 {
                guard let chunk = try reader.read(upToCount: toRead), !chunk.isEmpty else {
                    return .malformedArchive
                }
                remainingCompressed -= chunk.count
                inputChunk = chunk
            } else {
                inputChunk = Data()
            }

            let flags: Int32 = (remainingCompressed == 0) ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
            var failureReason: FailureReason?

            try inputChunk.withUnsafeBytes { rawInput in
                let basePtr = rawInput.bindMemory(to: UInt8.self).baseAddress
                stream.pointee.src_ptr = basePtr ?? UnsafePointer<UInt8>(bitPattern: 1)!
                stream.pointee.src_size = rawInput.count

                repeat {
                    stream.pointee.dst_ptr = dstBuffer
                    stream.pointee.dst_size = Self.streamChunkSize

                    let status = compression_stream_process(stream, flags)
                    let produced = Self.streamChunkSize - stream.pointee.dst_size

                    if produced > 0 {
                        totalDecompressed += produced
                        if totalDecompressed > expectedUncompressedBytes || totalDecompressed > maximumEntrySize {
                            failureReason = .entryTooLarge
                            return
                        }
                        let outData = Data(bytes: dstBuffer, count: produced)
                        crc.update(outData)
                        try writer.write(contentsOf: outData)
                    }

                    switch status {
                    case COMPRESSION_STATUS_OK:
                        if stream.pointee.src_size == 0 && produced == 0 && remainingCompressed == 0 {
                            reachedStreamEnd = true
                            return
                        }
                    case COMPRESSION_STATUS_END:
                        reachedStreamEnd = true
                        return
                    default:
                        failureReason = .malformedArchive
                        return
                    }
                } while stream.pointee.src_size > 0 || stream.pointee.dst_size == 0
            }

            if let failureReason {
                return failureReason
            }
            if remainingCompressed == 0 && reachedStreamEnd {
                break
            }
        }

        guard totalDecompressed == expectedUncompressedBytes else { return .malformedArchive }
        guard crc.finalize() == expectedCRC else { return .crcMismatch }
        return nil
    }

    // MARK: - Package Discovery & Verification

    private func locatePackageDirectory(in sandboxRoot: URL) -> URL? {
        let standardSubdir = sandboxRoot.appendingPathComponent("EvidencePackage", isDirectory: true)
        var isDir: ObjCBool = false
        if fileManager.fileExists(atPath: standardSubdir.path, isDirectory: &isDir), isDir.boolValue {
            return standardSubdir
        }

        if hasPackageArtifacts(in: sandboxRoot) {
            return sandboxRoot
        }

        if let children = try? fileManager.contentsOfDirectory(
            at: sandboxRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            let subdirs = children.filter {
                (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            }
            if subdirs.count == 1, hasPackageArtifacts(in: subdirs[0]) {
                return subdirs[0]
            }
        }

        return nil
    }

    private func hasPackageArtifacts(in directory: URL) -> Bool {
        guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return false }
        if names.contains("claim.json") && names.contains("signature.json") {
            return true
        }
        let hasMov = names.contains { $0.lowercased().hasSuffix(".mov") }
        let hasJson = names.contains { $0.lowercased().hasSuffix(".json") }
        return hasMov && hasJson
    }

    private func verifyExtractedPackage(at packageDirectory: URL) -> Outcome {
        guard let names = try? fileManager.contentsOfDirectory(atPath: packageDirectory.path) else {
            return .invalid(.missingEvidencePackage)
        }
        let nameSet = Set(names)

        if nameSet.contains("manifest.json") && nameSet.contains("claim.json") && nameSet.contains("signature.json") {
            // Video V2 package (4 artifacts) or Photo V2 exported with optional manifest
            if VideoEvidenceMediaContract.supportedFileNames.intersection(nameSet).isEmpty == false {
                let result = VideoEvidencePackageVerifierV2(fileManager: fileManager).verify(packageDirectory: packageDirectory)
                return result == .valid ? .valid(.videoV2) : .invalid(.packageIntegrityFailed)
            } else {
                // Photo V2 verifier requires strictly 3 files {claim.json, signature.json, <media>}
                var photoCopyDir: URL?
                defer { if let photoCopyDir { try? fileManager.removeItem(at: photoCopyDir) } }
                let stripped = packageDirectory.deletingLastPathComponent()
                    .appendingPathComponent("PhotoPackageVerify-\(UUID().uuidString)", isDirectory: true)
                do {
                    try fileManager.createDirectory(at: stripped, withIntermediateDirectories: true)
                    photoCopyDir = stripped
                    for name in nameSet where name != "manifest.json" {
                        try fileManager.copyItem(
                            at: packageDirectory.appendingPathComponent(name),
                            to: stripped.appendingPathComponent(name)
                        )
                    }
                    let result = PhotoEvidencePackageVerifierV2(fileManager: fileManager).verify(packageDirectory: stripped)
                    return result == .valid ? .valid(.photoV2) : .invalid(.packageIntegrityFailed)
                } catch {
                    return .invalid(.packageIntegrityFailed)
                }
            }
        }

        if nameSet.contains("claim.json") && nameSet.contains("signature.json") {
            let result = PhotoEvidencePackageVerifierV2(fileManager: fileManager).verify(packageDirectory: packageDirectory)
            return result == .valid ? .valid(.photoV2) : .invalid(.packageIntegrityFailed)
        }

        if let movName = names.first(where: { $0.lowercased().hasSuffix(".mov") }),
           let jsonName = names.first(where: { $0.lowercased().hasSuffix(".json") }) {
            let result = EvidencePackageVerifier(fileManager: fileManager).verify(
                mediaURL: packageDirectory.appendingPathComponent(movName),
                metadataURL: packageDirectory.appendingPathComponent(jsonName)
            )
            return result == .verified ? .valid(.legacyV1) : .invalid(.packageIntegrityFailed)
        }

        return .invalid(.missingEvidencePackage)
    }

    // MARK: - Helpers

    private func isSafeRelativeEntryPath(_ name: String) -> Bool {
        guard !name.isEmpty,
              name.utf8.count <= Int(UInt16.max),
              !name.hasPrefix("/"), !name.hasPrefix("\\"),
              !name.contains("\\"), !name.contains(":"), !name.contains("\0"),
              !name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) else {
            return false
        }
        return !name.split(separator: "/", omittingEmptySubsequences: false).contains {
            $0.isEmpty || $0 == "." || $0 == ".."
        }
    }

    private func readU16(_ data: Data, _ offset: Int) -> UInt16 {
        UInt16(data[data.startIndex + offset])
            | (UInt16(data[data.startIndex + offset + 1]) << 8)
    }

    private func readU32(_ data: Data, _ offset: Int) -> UInt32 {
        UInt32(data[data.startIndex + offset])
            | (UInt32(data[data.startIndex + offset + 1]) << 8)
            | (UInt32(data[data.startIndex + offset + 2]) << 16)
            | (UInt32(data[data.startIndex + offset + 3]) << 24)
    }
}
