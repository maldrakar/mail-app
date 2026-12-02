import Foundation
import MailModel
import Synchronization

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// Message bodies as files next to the database (0006, 0015), kept consistent with what the
/// database records about them.
///
/// ## Layout
/// ```
/// <directory>/                      0700
///   <account UUID, lower case>/     0700
///     <message id>.eml              0600  a stored body: the raw message, as the server sent it
///     <message id>.<random>.tmp     0600  a body being written
/// ```
/// Every name is made of the store's own identifiers (the account's UUID and the message's
/// database identifier, which is never reused), never of anything a server sent, so no server
/// text can reach a path. A message stored again after its mailbox was reset (UIDs reused) gets
/// a new identifier, so a body file can never be taken for another message's.
///
/// ## Writing a body
/// 1. The temporary file is created owner-only from its first byte, and the chunks are written
///    to it as they arrive (never collected in memory).
/// 2. It is flushed to disk (`fsync`), and its size is checked against the bytes received.
/// 3. It is renamed to its final name (atomic in one directory), and the directory is flushed.
/// 4. The database records the body as stored, with its size.
///
/// A crash before step 4 leaves a temporary file or a final file that the database does not
/// record; ``reconcile(account:)`` deletes both. So there is always either no body or a complete
/// one, and the database never records a body that is not complete on disk.
///
/// ## Deleting
/// The database lists the files to delete (`bodyGarbage`) in the same transaction as the change
/// that invalidates them (a message or mailbox deleted, a body evicted); ``collectGarbage(account:)``
/// deletes the files, then the list entries. Body files are deleted only when no write of the
/// same message is in flight, and never when the database records them as stored.
package final class BodyStore: Sendable {
  /// What happens at a step of writing a body; a test hook can fail there.
  package enum WritePoint: Hashable, Sendable {
    case temporaryCreated
    case beforeRename
    case afterRename
  }

  private struct Registry {
    /// Writes in flight, by message: from before their temporary file is created until after
    /// their database update.
    var writing: [MessageID: Int] = [:]
    /// For each running clean-up, the messages whose body was recorded as stored since it
    /// started: their database state may be newer than what the clean-up read.
    var watchers: [UInt64: Set<MessageID>] = [:]
    var nextWatcher: UInt64 = 0
  }

  /// The directory holding every account's body directory.
  package let directory: URL
  private let database: MailDatabase
  private let registry = Mutex(Registry())
  private let hook = Mutex<(@Sendable (WritePoint, URL) throws -> Void)?>(nil)

  /// A store of bodies in `directory`, recorded in `database`. Nothing is created until the
  /// first body is written.
  package init(directory: URL, database: MailDatabase) {
    self.directory = directory.standardizedFileURL
    self.database = database
  }

  /// Installs a hook called at each step of every write, with the temporary file's URL. Errors
  /// it throws fail the write there; a ``SimulatedCrash`` also skips every clean-up, as if the
  /// process had died. For tests.
  package func setTestHook(_ hook: (@Sendable (WritePoint, URL) throws -> Void)?) {
    self.hook.withLock { $0 = hook }
  }

  // MARK: Paths

  /// The directory of an account's bodies.
  package func accountDirectory(_ account: AccountID) -> URL {
    directory.appendingPathComponent(
      account.rawValue.uuidString.lowercased(), isDirectory: true)
  }

  /// The file of a message's stored body.
  package func fileURL(for message: MessageID, of account: AccountID) -> URL {
    accountDirectory(account).appendingPathComponent(
      "\(message.rawValue).eml", isDirectory: false)
  }

  private enum Entry {
    case body(MessageID)
    case temporary(MessageID)
    case unknown
  }

  private static func entry(_ name: String) -> Entry {
    let parts = name.split(separator: ".", omittingEmptySubsequences: false)
    if parts.count == 2, parts[1] == "eml", let id = Int64(parts[0]), id > 0 {
      return .body(MessageID(rawValue: id))
    }
    if parts.count == 3, parts[2] == "tmp", let id = Int64(parts[0]), id > 0 {
      return .temporary(MessageID(rawValue: id))
    }
    return .unknown
  }

  // MARK: Writing

  /// Starts writing a message's body: creates its temporary file, owner-only.
  package func beginWrite(_ message: MessageID, of account: AccountID) throws -> BodyWriter {
    let folder = accountDirectory(account)
    try Self.makeDirectory(directory, intermediates: true)
    try Self.makeDirectory(folder, intermediates: false)
    let random = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    let temporary = folder.appendingPathComponent("\(message.rawValue).\(random).tmp")
    register(message)
    let descriptor = temporary.withUnsafeFileSystemRepresentation { path -> Int32 in
      guard let path else { return -1 }
      return open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    }
    guard descriptor >= 0 else {
      let error = BodyFileError("creating a body file", errno)
      unregister(message, stored: false)
      throw error
    }
    // The mode is final already (the umask can only remove bits); make it exact.
    _ = fchmod(descriptor, 0o600)
    let writer = BodyWriter(
      account: account, message: message, temporaryURL: temporary,
      finalURL: fileURL(for: message, of: account), descriptor: descriptor)
    do {
      try runHook(.temporaryCreated, temporary)
    } catch {
      if !(error is SimulatedCrash) { discard(writer) }
      throw error
    }
    return writer
  }

  /// Abandons a write: deletes its temporary file.
  package func discard(_ writer: BodyWriter) {
    _ = close(writer.descriptor)
    Self.unlinkFile(writer.temporaryURL)
    unregister(writer.message, stored: false)
  }

  /// Completes a write (steps 2 to 4 above).
  ///
  /// - Parameters:
  ///   - date: When the body was downloaded.
  ///   - opened: Whether it is being opened now (an on-demand fetch).
  /// - Returns: The stored body, or `nil` when the message is no longer stored (its file is
  ///   then deleted).
  package func commit(_ writer: BodyWriter, at date: Date, opened: Bool) async throws
    -> MessageBody?
  {
    var closed = false
    do {
      guard fsync(writer.descriptor) == 0 else {
        throw BodyFileError("flushing a body file", errno)
      }
      var info = stat()
      guard fstat(writer.descriptor, &info) == 0 else {
        throw BodyFileError("reading a body file's size", errno)
      }
      guard Int64(info.st_size) == writer.byteCount else {
        throw BodyFileError(
          "a body file holds \(info.st_size) bytes instead of \(writer.byteCount)", EIO)
      }
      // Closed once whatever the result: a descriptor is never closed twice.
      closed = true
      guard close(writer.descriptor) == 0 else {
        throw BodyFileError("closing a body file", errno)
      }
      try runHook(.beforeRename, writer.temporaryURL)
      let renamed = writer.temporaryURL.withUnsafeFileSystemRepresentation { from in
        writer.finalURL.withUnsafeFileSystemRepresentation { to in
          guard let from, let to else { return Int32(-1) }
          return rename(from, to)
        }
      }
      guard renamed == 0 else { throw BodyFileError("renaming a body file", errno) }
    } catch {
      if !(error is SimulatedCrash) {
        if !closed { _ = close(writer.descriptor) }
        Self.unlinkFile(writer.temporaryURL)
        unregister(writer.message, stored: false)
      }
      throw error
    }
    Self.flushDirectory(writer.finalURL.deletingLastPathComponent())
    let recorded: Bool
    do {
      try runHook(.afterRename, writer.temporaryURL)
      recorded = try await database.recordBodyStored(
        writer.message, size: writer.byteCount, downloadedAt: date, openedAt: opened ? date : nil)
    } catch {
      // The final file may now exist without a record: the next reconciliation deletes it.
      if !(error is SimulatedCrash) { unregister(writer.message, stored: false) }
      throw error
    }
    guard recorded else {
      Self.unlinkFile(writer.finalURL)
      unregister(writer.message, stored: false)
      return nil
    }
    unregister(writer.message, stored: true)
    return MessageBody(messageID: writer.message, fileURL: writer.finalURL, size: writer.byteCount)
  }

  private func runHook(_ point: WritePoint, _ url: URL) throws {
    guard let hook = hook.withLock({ $0 }) else { return }
    try hook(point, url)
  }

  // MARK: Reading

  /// The stored body of a message, when the database records it and its file is complete
  /// (`nil` otherwise). With `openedAt`, records that the body was opened then.
  package func storedBody(_ message: MessageID, openedAt: Date?) async throws -> MessageBody? {
    guard let record = try await database.bodyRecord(of: message), record.state == .downloaded,
      let size = record.size
    else { return nil }
    let url = fileURL(for: message, of: record.target.accountID)
    guard Self.regularFileSize(url) == size else { return nil }
    if let openedAt { try await database.recordBodyOpened(message, at: openedAt) }
    return MessageBody(messageID: message, fileURL: url, size: size)
  }

  // MARK: Cleaning up

  /// Deletes the body files of an account that the database listed for deletion.
  package func collectGarbage(account: AccountID) async throws {
    let watcher = startWatching()
    defer { stopWatching(watcher) }
    let garbage = try await database.bodyGarbage(of: account)
    guard !garbage.isEmpty else { return }
    let stored = try await database.storedBodies(among: garbage.map(\.messageID))
    var done: [Int64] = []
    for entry in garbage {
      // Stored again since (an on-demand fetch after an eviction): the file is valid.
      if stored.contains(entry.messageID) {
        done.append(entry.sequence)
        continue
      }
      if deleteIfIdle(fileURL(for: entry.messageID, of: account), entry.messageID, watcher) {
        done.append(entry.sequence)
      }
      // Otherwise a write of the message is in flight or just ended: the entry is looked at
      // again next time.
    }
    try await database.removeBodyGarbage(done)
  }

  /// Makes an account's body files and its database records agree, after a crash or anything
  /// else that left them apart:
  /// - temporary files of writes no longer in flight are deleted;
  /// - body files the database does not record as stored, or whose size differs from the
  ///   recorded one, are deleted;
  /// - bodies recorded as stored whose file is missing or damaged are recorded as not stored
  ///   (to be downloaded again);
  /// - anything else in the account's directory is deleted.
  package func reconcile(account: AccountID) async throws {
    let watcher = startWatching()
    defer { stopWatching(watcher) }
    let folder = accountDirectory(account)
    let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    var files: [MessageID: Int64?] = [:]
    for name in names {
      let url = folder.appendingPathComponent(name, isDirectory: false)
      switch Self.entry(name) {
      case .body(let message):
        files[message] = Self.regularFileSize(url)
      case .temporary(let message):
        deleteIfIdle(url, message, nil)
      case .unknown:
        if Self.isDirectory(url) {
          try? FileManager.default.removeItem(at: url)
        } else {
          Self.unlinkFile(url)
        }
      }
    }
    let recorded = try await database.storedBodies(of: account)
    for (message, size) in files {
      let expected = recorded[message] ?? nil
      if size == nil || expected == nil || size != expected {
        deleteIfIdle(fileURL(for: message, of: account), message, watcher)
      }
    }
    var missing: [MessageID] = []
    for (message, expected) in recorded {
      let size = files[message] ?? nil
      if size == nil || expected == nil || size != expected { missing.append(message) }
    }
    missing = registry.withLock { registry in
      missing.filter { message in
        registry.writing[message, default: 0] == 0
          && registry.watchers[watcher]?.contains(message) != true
      }
    }
    if !missing.isEmpty { try await database.forgetStoredBodies(missing) }
    if !files.isEmpty || !missing.isEmpty || !names.isEmpty {
      try await collectGarbage(account: account)
    }
  }

  /// Deletes an account's whole body directory (the account was deleted from the store).
  package func removeAccount(_ account: AccountID) throws {
    let folder = accountDirectory(account)
    guard FileManager.default.fileExists(atPath: folder.path) else { return }
    try FileManager.default.removeItem(at: folder)
  }

  /// Deletes the body directories of accounts that are not stored any more (a crash between
  /// deleting an account and its bodies). Only entries named like an account directory are
  /// touched.
  package func removeAccounts(notIn accounts: Set<AccountID>) throws {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    let kept = Set(accounts.map { $0.rawValue.uuidString.lowercased() })
    for name in names where !kept.contains(name) {
      guard let uuid = UUID(uuidString: name), uuid.uuidString.lowercased() == name else {
        continue
      }
      try FileManager.default.removeItem(at: directory.appendingPathComponent(name))
    }
  }

  // MARK: Writes in flight

  private func register(_ message: MessageID) {
    registry.withLock { $0.writing[message, default: 0] += 1 }
  }

  private func unregister(_ message: MessageID, stored: Bool) {
    registry.withLock { registry in
      let count = registry.writing[message, default: 1] - 1
      registry.writing[message] = count > 0 ? count : nil
      if stored {
        for key in registry.watchers.keys { registry.watchers[key]?.insert(message) }
      }
    }
  }

  private func startWatching() -> UInt64 {
    registry.withLock { registry in
      registry.nextWatcher += 1
      registry.watchers[registry.nextWatcher] = []
      return registry.nextWatcher
    }
  }

  private func stopWatching(_ watcher: UInt64) {
    registry.withLock { _ = $0.watchers.removeValue(forKey: watcher) }
  }

  /// Deletes a message's file unless a write of the message is in flight, or (with `watcher`)
  /// one recorded its body as stored since the watcher started. The check and the deletion
  /// happen together, so a write cannot slip in between.
  ///
  /// - Returns: Whether the file is gone.
  @discardableResult
  private func deleteIfIdle(_ url: URL, _ message: MessageID, _ watcher: UInt64?) -> Bool {
    registry.withLock { registry in
      if registry.writing[message, default: 0] > 0 { return false }
      if let watcher, registry.watchers[watcher]?.contains(message) == true { return false }
      Self.unlinkFile(url)
      return true
    }
  }

  // MARK: File system

  /// Creates a directory owner-only (0700), or makes an existing one owner-only. Refuses a
  /// symbolic link in its place.
  private static func makeDirectory(_ url: URL, intermediates: Bool) throws {
    if intermediates {
      let parent = url.deletingLastPathComponent()
      if !FileManager.default.fileExists(atPath: parent.path) {
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
      }
    }
    let result = url.withUnsafeFileSystemRepresentation { path -> Int32 in
      guard let path else { return -1 }
      if mkdir(path, 0o700) == 0 { return 0 }
      let failure = errno
      guard failure == EEXIST else { return failure }
      return 0
    }
    guard result == 0 else { throw BodyFileError("creating the bodies directory", result) }
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    guard attributes[.type] as? FileAttributeType == .typeDirectory else {
      throw BodyFileError("the bodies directory is not a directory", ENOTDIR)
    }
    if (attributes[.posixPermissions] as? NSNumber)?.intValue != 0o700 {
      let changed = url.withUnsafeFileSystemRepresentation { path -> Int32 in
        guard let path else { return -1 }
        return chmod(path, 0o700)
      }
      guard changed == 0 else { throw BodyFileError("protecting the bodies directory", errno) }
    }
  }

  /// The size of a regular file (not following a symbolic link), or `nil`.
  private static func regularFileSize(_ url: URL) -> Int64? {
    guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
      attributes[.type] as? FileAttributeType == .typeRegular
    else { return nil }
    return (attributes[.size] as? NSNumber)?.int64Value
  }

  private static func isDirectory(_ url: URL) -> Bool {
    let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
    return attributes?[.type] as? FileAttributeType == .typeDirectory
  }

  private static func unlinkFile(_ url: URL) {
    url.withUnsafeFileSystemRepresentation { path in
      guard let path else { return }
      _ = unlink(path)
    }
  }

  /// Flushes a directory's entries to disk, so a rename survives a power loss. Best effort.
  private static func flushDirectory(_ url: URL) {
    url.withUnsafeFileSystemRepresentation { path in
      guard let path else { return }
      let descriptor = open(path, O_RDONLY | O_CLOEXEC)
      guard descriptor >= 0 else { return }
      _ = fsync(descriptor)
      _ = close(descriptor)
    }
  }
}

/// A body being written to its temporary file (see ``BodyStore/beginWrite(_:of:)``). Complete
/// it with ``BodyStore/commit(_:at:opened:)`` or abandon it with ``BodyStore/discard(_:)``.
package struct BodyWriter: Sendable {
  package let account: AccountID
  package let message: MessageID
  let temporaryURL: URL
  let finalURL: URL
  let descriptor: Int32
  /// The bytes written so far.
  package private(set) var byteCount: Int64 = 0

  init(
    account: AccountID, message: MessageID, temporaryURL: URL, finalURL: URL, descriptor: Int32
  ) {
    self.account = account
    self.message = message
    self.temporaryURL = temporaryURL
    self.finalURL = finalURL
    self.descriptor = descriptor
  }

  /// Appends bytes to the file.
  package mutating func append(_ data: Data) throws {
    let descriptor = descriptor
    try data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
      guard var base = buffer.baseAddress else { return }
      var remaining = buffer.count
      while remaining > 0 {
        let written = write(descriptor, base, remaining)
        if written < 0 {
          if errno == EINTR { continue }
          throw BodyFileError("writing a body file", errno)
        }
        remaining -= written
        base += written
      }
    }
    byteCount += Int64(data.count)
  }
}

/// A file operation on a body failed. Holds no mail content and no path.
package struct BodyFileError: Error, Hashable, Sendable, CustomStringConvertible {
  package var operation: String
  package var code: Int32

  init(_ operation: String, _ code: Int32) {
    self.operation = operation
    self.code = code
  }

  package var description: String { "\(operation) failed (error \(code))" }
}

/// Thrown by a test hook of ``BodyStore`` to stop a write as if the process had died there:
/// nothing is cleaned up.
package struct SimulatedCrash: Error, Hashable, Sendable {
  package init() {}
}
