import Foundation
import MailModel

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// Outgoing files (0026, 0027): the messages of the outbox as they are sent and as their Sent
/// copies are filed, the Sent copies stored on this device, the messages returned as drafts,
/// and the drafts' attachments. They live beside the bodies, in their account's directory, as
/// `<32 hex>.outgoing` (owner-only): the name is the store's own, random, never reused, and is
/// what the rows store (``MailModel/OutgoingFile/name``).
///
/// ## A file and its rows
/// A file is the store's while a row names it (an outbox entry, a draft, a draft's attachment
/// or a Sent copy), and is deleted once none does:
/// 1. ``storeOutgoingFiles(_:of:record:)`` creates each file at its final name, owner-only and
///    locked (`flock`; on Linux right after it is created, then checked to still be the file
///    its name names), writes it, flushes it to disk and reads its size; then flushes the
///    directory.
/// 2. The caller's `record` writes the rows that name the files, in one transaction, while the
///    files are still locked.
/// 3. The files are closed, which unlocks them.
///
/// No row without its file: a row names a file only once it is complete on disk (step 2 comes
/// after step 1), and a file is deleted only when no row names it, read again after locking it.
/// No file without a row, for long: a file no row names (a crash before step 2, a failed
/// `record`, or rows deleted since: the message was sent, discarded or returned, a draft was
/// deleted, an account removed) is deleted by ``collectOutgoingFiles(account:)``, which the
/// syncing process runs with ``reconcile(account:)`` at its start, and which the caller of a
/// transition that lets go of a file runs after it. A write in flight holds its files locked;
/// clean-up leaves a locked file alone. Removing an account deletes its directory with every
/// outgoing file in it (``removeAccount(_:)``).
extension BodyStore {
  /// The extension of an outgoing file's name.
  static let outgoingExtension = "outgoing"

  /// What an outgoing file is made of.
  package enum OutgoingContent: Sendable {
    /// These bytes.
    case data(Data)
    /// A copy of this file (an attachment the user picked): read in chunks, never collected in
    /// memory. Moving or deleting the original afterwards changes nothing.
    case copy(of: URL)
  }

  /// Whether `name` is an outgoing file's name, without its extension: 32 lower-case
  /// hexadecimal digits.
  static func isOutgoingName(_ name: String) -> Bool {
    name.utf8.count == 32
      && name.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
  }

  /// Where an outgoing file is. Read it, never change, move or delete it.
  package func outgoingFileURL(_ file: OutgoingFile) -> URL {
    outgoingFileURL(named: file.name, of: file.account)
  }

  func outgoingFileURL(named name: String, of account: AccountID) -> URL {
    accountDirectory(account).appendingPathComponent(
      "\(name).\(Self.outgoingExtension)", isDirectory: false)
  }

  /// Writes new outgoing files for an account, then runs `record`, which stores the rows that
  /// name them, while the files are locked (see the type's notes).
  ///
  /// When writing fails, the files written so far are deleted. When `record` fails, the files
  /// no row names are deleted (the transaction may have committed before the failure); the
  /// others are kept. After a ``SimulatedCrash`` nothing is deleted, as if the process had died:
  /// ``collectOutgoingFiles(account:)`` deletes what no row names.
  ///
  /// - Returns: What `record` returns.
  /// - Throws: ``BodyFileError``, or what `record` throws.
  @discardableResult
  package func storeOutgoingFiles<T: Sendable>(
    _ contents: [OutgoingContent], of account: AccountID,
    record: @Sendable ([OutgoingFile]) async throws -> T
  ) async throws -> T {
    _ = try checkedRoot(create: true)
    guard let folder = try checkedAccountDirectory(account, create: true) else {
      throw BodyFileError("creating an account's bodies", ENOENT)
    }
    var written: [(url: URL, descriptor: Int32, file: OutgoingFile)] = []
    do {
      for content in contents {
        let (url, descriptor, name) = try createLockedOutgoing(in: folder)
        written.append((url, descriptor, OutgoingFile(name: name, size: 0, account: account)))
        let size = try Self.writeContent(content, to: descriptor)
        written[written.count - 1].file = OutgoingFile(name: name, size: size, account: account)
      }
      if !written.isEmpty { Self.flushDirectory(folder) }
    } catch {
      for file in written {
        if !(error is SimulatedCrash) { deleteOwnOutgoing(file.url, file.descriptor) }
        _ = close(file.descriptor)
      }
      throw error
    }
    do {
      let result = try await record(written.map(\.file))
      for file in written { _ = close(file.descriptor) }
      return result
    } catch {
      if !(error is SimulatedCrash) {
        // A failure reading this keeps every file; clean-up deletes the unnamed ones later.
        let named =
          (try? await database.referencedOutgoingFiles(written.map(\.file.name)))
          ?? Set(written.map(\.file.name))
        for file in written where !named.contains(file.file.name) {
          deleteOwnOutgoing(file.url, file.descriptor)
        }
      }
      for file in written { _ = close(file.descriptor) }
      throw error
    }
  }

  /// Creates a new outgoing file, owner-only, and locks it. Where it cannot be created already
  /// locked (Linux), clean-up can delete it between its creation and its lock: it is then made
  /// again under a new name.
  private func createLockedOutgoing(in folder: URL) throws -> (URL, Int32, String) {
    for _ in 0..<3 {
      let name = Self.randomName()
      let url = folder.appendingPathComponent(
        "\(name).\(Self.outgoingExtension)", isDirectory: false)
      var flags = O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC
      #if canImport(Darwin)
        flags |= O_EXLOCK
      #endif
      let descriptor = Self.call(url, returning: -1) { open($0, flags, 0o600) }
      guard descriptor >= 0 else { throw BodyFileError("creating an outgoing file", errno) }
      var info = stat()
      guard fstat(descriptor, &info) == 0 else {
        let code = errno
        Self.unlinkFile(url)
        _ = close(descriptor)
        throw BodyFileError("creating an outgoing file", code)
      }
      guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
        let code = errno
        fileOperations.withLock { _ in Self.unlinkIfSame(url, as: info) }
        _ = close(descriptor)
        if code == EWOULDBLOCK { continue }
        throw BodyFileError("locking an outgoing file", code)
      }
      guard case .success(let current) = Self.status(url), current.st_dev == info.st_dev,
        current.st_ino == info.st_ino
      else {
        _ = close(descriptor)
        continue
      }
      _ = fchmod(descriptor, 0o600)
      return (url, descriptor, name)
    }
    throw BodyFileError("creating an outgoing file", EAGAIN)
  }

  /// Writes `content` to a new file, flushes it to disk and checks its size.
  ///
  /// - Returns: The file's size.
  private static func writeContent(_ content: OutgoingContent, to descriptor: Int32) throws -> Int64
  {
    var count: Int64 = 0
    switch content {
    case .data(let data):
      try data.withUnsafeBytes { try writeAll($0, to: descriptor) }
      count = Int64(data.count)
    case .copy(let source):
      let input = call(source, returning: -1) { open($0, O_RDONLY | O_CLOEXEC) }
      guard input >= 0 else { throw BodyFileError("reading a file to attach", errno) }
      defer { _ = close(input) }
      var buffer = [UInt8](repeating: 0, count: 64 * 1024)
      while true {
        let length = buffer.withUnsafeMutableBytes { read(input, $0.baseAddress, $0.count) }
        if length < 0 {
          if errno == EINTR { continue }
          throw BodyFileError("reading a file to attach", errno)
        }
        if length == 0 { break }
        try buffer.withUnsafeBytes {
          try writeAll(UnsafeRawBufferPointer(rebasing: $0[0..<length]), to: descriptor)
        }
        count += Int64(length)
      }
    }
    guard fsync(descriptor) == 0 else { throw BodyFileError("flushing an outgoing file", errno) }
    var info = stat()
    guard fstat(descriptor, &info) == 0 else {
      throw BodyFileError("reading an outgoing file's size", errno)
    }
    guard Int64(info.st_size) == count else {
      throw BodyFileError("an outgoing file holds \(info.st_size) bytes instead of \(count)", EIO)
    }
    return count
  }

  private static func writeAll(_ buffer: UnsafeRawBufferPointer, to descriptor: Int32) throws {
    guard var base = buffer.baseAddress else { return }
    var remaining = buffer.count
    while remaining > 0 {
      let written = write(descriptor, base, remaining)
      if written < 0 {
        if errno == EINTR { continue }
        throw BodyFileError("writing an outgoing file", errno)
      }
      remaining -= written
      base += written
    }
  }

  /// Deletes a file this process created, if its name still names it.
  private func deleteOwnOutgoing(_ url: URL, _ descriptor: Int32) {
    var info = stat()
    guard fstat(descriptor, &info) == 0 else { return }
    fileOperations.withLock { _ in Self.unlinkIfSame(url, as: info) }
  }

  // MARK: Reading

  /// The local Sent copy of a message as its body (``MailDatabase`` records one while the
  /// server does not hold the copy yet), when its file is complete; `nil` otherwise.
  func storedSentCopy(_ message: MessageID) async throws -> MessageBody? {
    guard let file = try await database.sentCopyFile(of: message),
      try checkedRoot(create: false) != nil,
      try checkedAccountDirectory(file.account, create: false) != nil
    else { return nil }
    let url = outgoingFileURL(file)
    guard Self.regularFileSize(url) == file.size else { return nil }
    return MessageBody(messageID: message, fileURL: url, size: file.size)
  }

  // MARK: Cleaning up

  /// Deletes the account's outgoing files that no row names, unless a write holds them (they
  /// are locked). Each file is locked before the rows are read again, so a file named by rows
  /// that were written meanwhile is kept. Symbolic links are deleted themselves, never
  /// followed; entries not named as outgoing files are left alone.
  ///
  /// Runs in any process: it deletes only what no row names.
  package func collectOutgoingFiles(account: AccountID) async throws {
    guard try checkedRoot(create: false) != nil,
      let folder = try checkedAccountDirectory(account, create: false)
    else { return }
    let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    let candidates = names.compactMap { name -> String? in
      guard case .outgoing(let file) = Self.entry(name) else { return nil }
      return file
    }
    guard !candidates.isEmpty else { return }
    let named = try await database.referencedOutgoingFiles(candidates)
    for name in candidates where !named.contains(name) {
      try await deleteOutgoingUnlessInUse(outgoingFileURL(named: name, of: account), name)
    }
  }

  private func deleteOutgoingUnlessInUse(_ url: URL, _ name: String) async throws {
    let descriptor = Self.call(url, returning: -1) {
      open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    }
    guard descriptor >= 0 else {
      if errno == ELOOP { fileOperations.withLock { _ in Self.unlinkFile(url) } }
      return
    }
    defer { _ = close(descriptor) }
    if let hook = outgoingCollectionHook.withLock({ $0 }) { await hook(name) }
    var info = stat()
    guard fstat(descriptor, &info) == 0, Self.isRegular(info),
      flock(descriptor, LOCK_EX | LOCK_NB) == 0
    else { return }
    // A write locks its files until its rows are committed: read them again under the lock.
    guard try await database.referencedOutgoingFiles([name]).isEmpty else { return }
    fileOperations.withLock { _ in Self.unlinkIfSame(url, as: info) }
  }
}
