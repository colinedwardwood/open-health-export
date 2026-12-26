// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import Foundation
import WireFormat

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// #303: removes the `batch.hae.json` an earlier build wrote beside batches that are
/// already settled. Those are never sent again, so the per-batch cleanup in
/// `NativeSidecars.write` never reaches them.
///
/// A file goes only when it is provably the app's: `<name>.encodings/batch.hae.json`
/// beside a regular `<name>.ndjson` whose name is a batch ID (optionally with the demo
/// prefix) and whose first line is that batch's header, naming this app as producer. Every step after the chosen
/// folder is opened is relative to a descriptor and refuses symbolic links, so a folder
/// swapped for a link mid-sweep can't send the delete outside the chosen folder.
///
/// A candidate that isn't the app's is skipped. One that can't be read or removed is
/// counted; the sweep finishes the rest and then throws, so the caller can retry.
public enum LegacyHAESweep {
    public struct Incomplete: Error, Equatable {
        public var removed: Int
        public var failed: Int

        public init(removed: Int, failed: Int) {
            self.removed = removed
            self.failed = failed
        }
    }

    private static let haeName = "batch.hae.json"

    @discardableResult
    public static func run(in directory: URL) throws -> Int {
        let root = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard root >= 0 else { throw POSIXError(errnoCode()) }
        defer { close(root) }
        // An error partway through reading the folder can skip entries; count it as a
        // failure so the sweep throws and the caller retries instead of caching success.
        let readErrors = ReadErrors()
        guard let entries = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [],
            options: [.skipsSubdirectoryDescendants, .skipsPackageDescendants],
            errorHandler: { _, _ in readErrors.count += 1; return true }
        ) else {
            throw CocoaError(.fileReadUnknown)
        }
        var removed = 0
        var failed = 0
        for case let entry as URL in entries where entry.pathExtension == "encodings" {
            switch sweep(base: entry.deletingPathExtension().lastPathComponent, root: root) {
            case .removed: removed += 1
            case .notOurs: break
            case .failed: failed += 1
            }
        }
        failed += readErrors.count
        if failed > 0 { throw Incomplete(removed: removed, failed: failed) }
        return removed
    }

    /// The same checks and delete for one batch, such as the one just sent again.
    /// Returns whether a file was removed.
    @discardableResult
    public static func remove(batchNamed base: String, in directory: URL) throws -> Bool {
        let root = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard root >= 0 else { throw POSIXError(errnoCode()) }
        defer { close(root) }
        switch sweep(base: base, root: root) {
        case .removed: return true
        case .notOurs: return false
        case .failed: throw Incomplete(removed: 0, failed: 1)
        }
    }

    private enum Outcome { case removed, notOurs, failed }

    /// The enumerator calls its error handler synchronously, on this thread, while
    /// `run` iterates; nothing else holds this box.
    private final class ReadErrors { var count = 0 }

    /// Missing, a link, or not a directory: not the app's. Anything else: a failure.
    private static func classify(_ code: Int32) -> Outcome {
        switch code {
        case ENOENT, ELOOP, ENOTDIR, EISDIR: return .notOurs
        default: return .failed
        }
    }

    private static func sweep(base: String, root: Int32) -> Outcome {
        let id = base.hasPrefix(NativeWire.demoFilePrefix)
            ? String(base.dropFirst(NativeWire.demoFilePrefix.count))
            : base
        guard UUID(uuidString: id) != nil else { return .notOurs }

        let encodings = openat(root, "\(base).encodings", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard encodings >= 0 else { return classify(errnoCode()) }
        defer { close(encodings) }
        var info = stat()
        guard fstatat(encodings, haeName, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            return classify(errnoCode())
        }
        guard (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else { return .notOurs }

        switch archiveHeaderNames(id, archive: "\(base).ndjson", root: root) {
        case .removed: break
        case let other: return other
        }
        // `unlinkat` never follows the last component, and `encodings` is the very
        // directory checked above, whatever its path now points to.
        guard unlinkat(encodings, haeName, 0) == 0 else {
            let code = errnoCode()
            return code == ENOENT ? .notOurs : .failed
        }
        return .removed
    }

    /// `.removed` here means "the archive is this batch's".
    private static func archiveHeaderNames(_ id: String, archive: String, root: Int32) -> Outcome {
        // O_NONBLOCK: a FIFO named like an archive must not wait for a writer; fstat rejects it.
        let fd = openat(root, archive, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return classify(errnoCode()) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0 else { return .failed }
        guard (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else { return .notOurs }
        var reader = NDJSONLineReader(handle: handle)
        let line: Data?
        do {
            line = try reader.next()
        } catch NDJSONLineReaderError.lineTooLong {
            return .notOurs
        } catch {
            return .failed
        }
        guard let line,
              let header = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              header["kind"] as? String == "batch.header",
              header["batchId"] as? String == id,
              header["spec"] as? String == WireEnvelope.wireSpec,
              (header["producer"] as? [String: Any])?["name"] as? String == WireEnvelope.appProducerName
        else { return .notOurs }
        return .removed
    }

    private static func errnoCode() -> Int32 { errno }
}

private extension POSIXError {
    init(_ code: Int32) {
        self.init(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}
