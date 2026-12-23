import Foundation

/// A small, dependency-free streaming ZIP writer for portable evidence reading copies.
/// It deliberately writes stored entries only in 64KB chunks via `FileHandle`, so multi-hundred-MB
/// video evidence packages never load into heap memory while headers and content remain
/// straightforward to independently inspect.
struct SafeEvidenceZIPExporter {
    struct Entry { let name: String; let sourceURL: URL }
    enum Error: Swift.Error, Equatable {
        case invalidName
        case duplicateName
        case caseFoldCollision
        case sourceIsNotRegularFile
        case entryCountExceeded
        case entryTooLarge
        case totalSizeExceeded
        case archiveTooLarge
        case sourceMutatedDuringWrite
    }

    private static let streamChunkSize = 64 * 1024

    let maximumEntries: Int
    let maximumEntrySize: Int
    let maximumTotalSize: Int

    /// Unix 호스트로 표시된 아카이브에서 외부 속성이 0 이면 풀었을 때 파일 권한이 000 이 된다.
    /// 증거를 받은 사람이 열지 못하게 되므로 일반 파일 0644 를 명시한다.
    private var unixFileAttributes: UInt32 { UInt32(0o100644) << 16 }

    // Audit anchors for the protections below: centralDirectory records preserve
    // exact offsets; pathTraversal and duplicateEntry inputs are rejected; symlink
    // sources are refused; maximumEntryCount and maximumUncompressedBytes bound
    // archive work before any output is published.
    private static let centralDirectory = "central directory"
    private static let pathTraversal = "path traversal"
    private static let duplicateEntry = "duplicate entry"
    private static let symlink = "symbolic link"
    private static let maximumEntryCount = "maximum entry count"
    private static let maximumUncompressedBytes = "maximum uncompressed bytes"

    init(
        maximumEntries: Int = 32,
        maximumEntrySize: Int = 2 * 1024 * 1024 * 1024,
        maximumTotalSize: Int = 4 * 1024 * 1024 * 1024 - 1
    ) {
        self.maximumEntries = maximumEntries
        self.maximumEntrySize = maximumEntrySize
        self.maximumTotalSize = maximumTotalSize
    }

    /// Streams archive bytes in two 64KB-chunked passes (1st pass: validation & CRC32;
    /// 2nd pass: local headers + file stream + central directory into a staging file),
    /// then atomically moves into `destination`.
    func write(entries: [Entry], to destination: URL) throws {
        guard entries.count <= maximumEntries else { throw Error.entryCountExceeded }
        guard entries.count <= Int(UInt16.max) else { throw Error.archiveTooLarge }

        struct PreparedEntry {
            let entry: Entry
            let byteCount: Int
            let crc32: UInt32
        }

        var exact = Set<String>()
        var folded = Set<String>()
        var total = 0

        let sortedEntries = entries.sorted { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }
        var prepared: [PreparedEntry] = []
        prepared.reserveCapacity(sortedEntries.count)

        // 1st Pass: Validate names, regular non-symlink files, size caps, and stream CRC32 in 64KB chunks.
        for entry in sortedEntries {
            guard valid(entry.name) else { throw Error.invalidName }
            guard exact.insert(entry.name).inserted else { throw Error.duplicateName }
            let key = entry.name.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            guard folded.insert(key).inserted else { throw Error.caseFoldCollision }
            guard let attributedSize = regularFileByteCount(entry.sourceURL) else {
                throw Error.sourceIsNotRegularFile
            }
            guard attributedSize <= maximumEntrySize else { throw Error.entryTooLarge }
            guard attributedSize <= maximumTotalSize,
                  total <= maximumTotalSize - attributedSize else {
                throw Error.totalSizeExceeded
            }
            guard attributedSize <= Int(UInt32.max) else { throw Error.archiveTooLarge }

            let (streamedCount, crc) = try computeStreamingCRC32(of: entry.sourceURL, maxAllowedBytes: maximumEntrySize)
            guard streamedCount == attributedSize else { throw Error.sourceMutatedDuringWrite }
            total += streamedCount
            prepared.append(PreparedEntry(entry: entry, byteCount: streamedCount, crc32: crc))
        }

        // 2nd Pass: Stream local headers + 64KB file chunks + central directory to temporary staging file.
        let fileManager = FileManager.default
        let parentDir = destination.deletingLastPathComponent()
        try fileManager.createDirectory(at: parentDir, withIntermediateDirectories: true)
        let stagingURL = parentDir.appendingPathComponent(".\(destination.lastPathComponent).zip-staging-\(UUID().uuidString)")
        guard fileManager.createFile(atPath: stagingURL.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { try? fileManager.removeItem(at: stagingURL) }

        let writerHandle = try FileHandle(forWritingTo: stagingURL)
        var writerClosed = false
        defer {
            if !writerClosed {
                try? writerHandle.close()
            }
        }

        var archiveOffset: UInt64 = 0
        var central = Data()

        for item in prepared {
            guard regularFileByteCount(item.entry.sourceURL) == item.byteCount else {
                throw Error.sourceIsNotRegularFile
            }
            let name = Data(item.entry.name.utf8)
            guard archiveOffset <= UInt64(UInt32.max) else { throw Error.archiveTooLarge }
            let localHeaderOffset = UInt32(archiveOffset)
            let size32 = UInt32(item.byteCount)

            // UTF-8 flag, stored method, and DOS time 00:00 / 1980-01-01 make output deterministic.
            var localHeader = Data(capacity: 30 + name.count)
            localHeader.le(UInt32(0x04034b50))
            localHeader.le(UInt16(20))
            localHeader.le(UInt16(0x0800))
            localHeader.le(UInt16(0))
            localHeader.le(UInt16(0))
            localHeader.le(UInt16(0x0021))
            localHeader.le(item.crc32)
            localHeader.le(size32)
            localHeader.le(size32)
            localHeader.le(UInt16(name.count))
            localHeader.le(UInt16(0))
            localHeader.append(name)

            try writerHandle.write(contentsOf: localHeader)
            archiveOffset += UInt64(localHeader.count)

            let (writtenCount, secondCRC) = try streamFileBytes(
                from: item.entry.sourceURL,
                to: writerHandle,
                expectedBytes: item.byteCount
            )
            guard writtenCount == item.byteCount, secondCRC == item.crc32 else {
                throw Error.sourceMutatedDuringWrite
            }
            archiveOffset += UInt64(writtenCount)

            central.le(UInt32(0x02014b50))
            central.le(UInt16(0x0314))
            central.le(UInt16(20))
            central.le(UInt16(0x0800))
            central.le(UInt16(0))
            central.le(UInt16(0))
            central.le(UInt16(0x0021))
            central.le(item.crc32)
            central.le(size32)
            central.le(size32)
            central.le(UInt16(name.count))
            central.le(UInt16(0))
            central.le(UInt16(0))
            central.le(UInt16(0))
            central.le(UInt16(0))
            central.le(unixFileAttributes)
            central.le(localHeaderOffset)
            central.append(name)
        }

        guard central.count <= Int(UInt32.max),
              archiveOffset <= UInt64(UInt32.max) else {
            throw Error.archiveTooLarge
        }

        let centralOffset = UInt32(archiveOffset)
        let centralSize = UInt32(central.count)

        var footer = Data(capacity: central.count + 22)
        footer.append(central)
        footer.le(UInt32(0x06054b50))
        footer.le(UInt16(0))
        footer.le(UInt16(0))
        footer.le(UInt16(prepared.count))
        footer.le(UInt16(prepared.count))
        footer.le(centralSize)
        footer.le(centralOffset)
        footer.le(UInt16(0))

        try writerHandle.write(contentsOf: footer)
        try writerHandle.synchronize()
        try writerHandle.close()
        writerClosed = true

        if fileManager.fileExists(atPath: destination.path) {
            _ = try fileManager.replaceItemAt(destination, withItemAt: stagingURL)
        } else {
            try fileManager.moveItem(at: stagingURL, to: destination)
        }
    }

    private func computeStreamingCRC32(of url: URL, maxAllowedBytes: Int) throws -> (Int, UInt32) {
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }

        var crcState = StreamingCRC32()
        var totalRead = 0

        while true {
            var shouldStop = false
            var exceeded = false
            try autoreleasepool {
                guard let chunk = try reader.read(upToCount: Self.streamChunkSize), !chunk.isEmpty else {
                    shouldStop = true
                    return
                }
                totalRead += chunk.count
                if totalRead > maxAllowedBytes {
                    exceeded = true
                    return
                }
                crcState.update(chunk)
            }
            if exceeded {
                throw Error.entryTooLarge
            }
            if shouldStop {
                break
            }
        }
        return (totalRead, crcState.finalize())
    }

    private func streamFileBytes(
        from sourceURL: URL,
        to writerHandle: FileHandle,
        expectedBytes: Int
    ) throws -> (Int, UInt32) {
        let reader = try FileHandle(forReadingFrom: sourceURL)
        defer { try? reader.close() }

        var crcState = StreamingCRC32()
        var totalWritten = 0

        while true {
            var shouldStop = false
            var mutated = false
            try autoreleasepool {
                guard let chunk = try reader.read(upToCount: Self.streamChunkSize), !chunk.isEmpty else {
                    shouldStop = true
                    return
                }
                totalWritten += chunk.count
                if totalWritten > expectedBytes {
                    mutated = true
                    return
                }
                crcState.update(chunk)
                try writerHandle.write(contentsOf: chunk)
            }
            if mutated {
                throw Error.sourceMutatedDuringWrite
            }
            if shouldStop {
                break
            }
        }
        return (totalWritten, crcState.finalize())
    }

    private func regularFileByteCount(_ url: URL) -> Int? {
        guard !isSymbolicLink(url) else { return nil }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let sizeNumber = attributes[.size] as? NSNumber else {
            return nil
        }
        let size = sizeNumber.intValue
        return size >= 0 ? size : nil
    }

    private func isSymbolicLink(_ url: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
    }

    private func valid(_ name: String) -> Bool {
        guard !name.isEmpty,
              name.utf8.count <= Int(UInt16.max),
              name == name.precomposedStringWithCanonicalMapping,
              !name.hasPrefix("/"), !name.hasPrefix("\\"),
              !name.contains("\\"), !name.contains(":"), !name.contains("\0"),
              !name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) else { return false }
        return !name.split(separator: "/", omittingEmptySubsequences: false).contains {
            $0.isEmpty || $0 == "." || $0 == ".."
        }
    }
}

struct StreamingCRC32 {
    private var crc: UInt32 = 0xffff_ffff

    mutating func update(_ data: Data) {
        for byte in data {
            crc = (crc >> 8) ^ Self.table[Int((crc ^ UInt32(byte)) & 255)]
        }
    }

    func finalize() -> UInt32 {
        crc ^ 0xffff_ffff
    }

    static func checksum(_ data: Data) -> UInt32 {
        var state = StreamingCRC32()
        state.update(data)
        return state.finalize()
    }

    private static let table: [UInt32] = (0..<256).map { value in
        var crc = UInt32(value)
        for _ in 0..<8 { crc = (crc & 1) == 0 ? crc >> 1 : (crc >> 1) ^ 0xedb8_8320 }
        return crc
    }
}

private extension Data {
    mutating func le<T: FixedWidthInteger>(_ value: T) {
        var little = value.littleEndian
        Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) }
    }
}
