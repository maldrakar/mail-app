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
/// <directory>/                          the caller's; created 0700 only when missing, never
///                                       changed otherwise
///   MailBodies.noindex/                 0700  the store's own, created by the store (made as
///                                             .MailBodies.noindex.<32 hex>.tmp, marked, then
///                                             renamed, so it is never seen without its marker)
///     .mail-bodies-store                0600  marker: fixed name and content, written when
///                                             the store created the directory
///     <account UUID, lower case>/       0700
///       <message id>.eml                0600  a stored body: the raw message as the server sent it
///       <message id>.<32 hex>.tmp       0600  a body being written
///       <32 hex>.outgoing               0600  an outgoing file: a message written for sending,
///                                             a Sent copy, a draft's attachment (see
///                                             `BodyStore+Outgoing.swift`)
/// ```
/// Every name is made of the store's own identifiers (the account's UUID and the message's
/// database identifier, which is never reused), never of anything a server sent, so no server
/// text can reach a path. A message stored again after its mailbox was reset (UIDs reused) gets
/// a new identifier, so a body file can never be taken for another message's.
///
/// ## Not indexed by system search
/// The `.noindex` suffix keeps Spotlight out of the store's directory on macOS (0022): it reads
/// `.eml` files as mail and indexes their text otherwise. Elsewhere it is only a name. Earlier
/// versions named the directory `MailBodies`; see ``legacyStoreDirectoryName`` for how such a
/// directory is taken over.
///
/// ## Touching only what is ours
/// The store deletes, and changes the mode of, nothing it did not create:
/// - everything lives in `MailBodies.noindex`, which the store creates itself and marks (or
///   renames from its former name, marked); clean-up (``reconcile(account:)``,
///   ``collectGarbage(account:)``, ``removeAccount(_:)``, ``removeAccounts(notIn:)``) works only
///   inside a `MailBodies.noindex` that carries the marker, and otherwise does nothing and throws
///   ``BodyFileError`` (``BodyFileError/Problem/notOurs``);
/// - inside it, only entries named exactly as above are touched, anything else is left alone;
/// - symbolic links are never followed: a link where the store expects its directory or an
///   account's is refused (``BodyFileError/Problem/unsafePath``), and a link with a body's name
///   is deleted itself, never what it points to.
///
/// ## Writing a body
/// 1. The temporary file is created owner-only from its first byte and locked (`flock`): on
///    Apple platforms in the same call (`O_EXLOCK`); on Linux right after, then checked to still
///    be the file its name names (clean-up may have taken it for a stray one in between; it is
///    then made again under a new name). The chunks are written to it as they arrive (never
///    collected in memory).
/// 2. It is flushed to disk (`fsync`), and its size is checked against the bytes received.
/// 3. It is renamed to its final name (atomic in one directory), and the directory is flushed.
/// 4. The database records the body as stored, with its size.
/// 5. The file is closed, which unlocks it.
///
/// A crash before step 4 leaves a temporary file or a final file that the database does not
/// record; ``reconcile(account:)`` deletes both. So there is always either no body or a complete
/// one, and the database never records a body that is not complete on disk.
///
/// ## Deleting
/// The database lists the files to delete (`bodyGarbage`) in the same transaction as the change
/// that invalidates them (a message or mailbox deleted, a body evicted); ``collectGarbage(account:)``
/// deletes the files, then the list entries. Before deleting a file, clean-up opens it (never
/// following a link), locks it without waiting, and, for a body file, reads its record again:
/// a file locked by a write in flight (in this process or another), or recorded as stored with
/// its size meanwhile, is kept. It then deletes the name only if it still names the file it
/// locked.
///
/// ## Several processes
/// One process syncs a store: the one whose engine was started. Only it reconciles, evicts,
/// collects garbage, sweeps the directories of deleted accounts, and downloads in the
/// background. A process whose engine is not started may read stored bodies and fetch bodies on
/// demand; it deletes nothing but its own temporary file, or its own body file when recording
/// it failed. Removing an account deletes that account's directory in the process that removes
/// it (its rows are gone first, so nothing in it is anyone's body any more).
///
/// The locks are `flock` locks: they belong to an open file, so they exclude each other between
/// processes and between two opens in one process, and the system releases them when the file
/// is closed, also when the process dies (a crash never leaves a file locked). They work on
/// the local file systems of macOS and Linux; on network file systems they may be emulated or
/// ignored, so the bodies directory belongs on a local disk.
///
/// What this guarantees: a write in flight in another process is never deleted, a body recorded
/// meanwhile is never deleted, nothing is ever served damaged (a body is served only when its
/// file has exactly the recorded size), and nothing outside the store's directory is touched.
/// What remains:
/// - Between clean-up checking that a name still names the file it locked and deleting it
///   (microseconds), another process can rename a new body into place under that name. That
///   body is then lost: its record says stored, its file is missing, so it is not served; an
///   on-demand request fetches it again, and the next start's reconciliation records it as not
///   stored. Within one `BodyStore` instance, renames and deletions are serialised (the lock
///   belongs to the instance), so this cannot happen between them. Two instances on one
///   directory in one process (two engines, say) are not serialised: they have the same window
///   as two processes.
/// - Two started engines on one store are not supported: each would tidy as if it were alone.
///   Nothing prevents it; the outcome is the case above, more often, and duplicate downloads.
/// - A body returned to a reader may be deleted by the syncing process at any time (evicted,
///   its message deleted): see ``MessageBody`` (map or open it once).
package final class BodyStore: Sendable {
  /// What happens at a step of writing a body; a test hook can fail there.
  package enum WritePoint: Hashable, Sendable, CaseIterable {
    case temporaryCreated
    /// Before each chunk is written.
    case writing
    case beforeFlush
    case beforeRename
    case afterRename
    /// After the database recorded the body, before the write returns.
    case afterRecord
  }

  /// The name of the store's own directory inside the caller's. The `.noindex` suffix keeps
  /// Spotlight out of it (0022).
  package static let storeDirectoryName = "MailBodies.noindex"
  /// The name of the store's directory in earlier versions. When the store's directory does not
  /// exist and a directory of this name does, a real directory (not a symbolic link) carrying
  /// the marker, the store renames it to ``storeDirectoryName`` (one `rename` in the caller's
  /// directory, never replacing anything) before anything else, so its bodies are kept. Anything
  /// else of this name (no marker, a link, a file), or any of it once the store's directory
  /// exists, is not the store's: it is left as it is and never looked into. When its marker
  /// cannot be read (no permission, an I/O error) or the rename fails, the operation fails
  /// (``BodyFileError``), nothing is created in its place and nothing is recorded as missing.
  package static let legacyStoreDirectoryName = "MailBodies"
  /// The name and content of the marker that makes a directory the store's own.
  package static let markerName = ".mail-bodies-store"
  static let markerContent = Data("mail-app message bodies\nformat 1\n".utf8)

  typealias Hook = @Sendable (WritePoint, URL) throws -> Void

  /// The caller's directory, holding the store's own.
  package let directory: URL
  /// The store's own directory (``storeDirectoryName``).
  package let root: URL
  let database: MailDatabase
  /// Serialises renames into place with deletions in this process.
  let fileOperations = Mutex(())
  private let hook = Mutex<Hook?>(nil)
  private let cleanupHook = Mutex<(@Sendable (MessageID) async -> Void)?>(nil)
  private let lockHook = Mutex<(@Sendable (URL) -> Void)?>(nil)
  let outgoingCollectionHook = Mutex<(@Sendable (String) async -> Void)?>(nil)

  /// A store of bodies in `directory`, recorded in `database`. Nothing is created until the
  /// first body is written.
  package init(directory: URL, database: MailDatabase) {
    self.directory = directory.standardizedFileURL
    self.root = self.directory.appendingPathComponent(Self.storeDirectoryName, isDirectory: true)
    self.database = database
  }

  /// Installs a hook called at each step of every write, with the temporary file's URL. Errors
  /// it throws fail the write there; a ``SimulatedCrash`` also skips every clean-up, as if the
  /// process had died. For tests.
  package func setTestHook(_ hook: (@Sendable (WritePoint, URL) throws -> Void)?) {
    self.hook.withLock { $0 = hook }
  }

  /// Installs a hook called by clean-up before it looks at a message's file, after it decided
  /// to. For tests.
  package func setCleanupHook(_ hook: (@Sendable (MessageID) async -> Void)?) {
    cleanupHook.withLock { $0 = hook }
  }

  /// Installs a hook called with a new temporary file's URL after it is created and before the
  /// store locks it (on Apple platforms it is locked already). For tests.
  package func setLockHook(_ hook: (@Sendable (URL) -> Void)?) {
    lockHook.withLock { $0 = hook }
  }

  /// Sets a hook that ``collectOutgoingFiles(account:)`` runs for each file it found no row
  /// naming, after opening it and before locking it, with the file's name: tests write rows
  /// there to check what the collector reads again under the lock. `nil` removes it.
  package func setOutgoingCollectionHook(_ hook: (@Sendable (String) async -> Void)?) {
    outgoingCollectionHook.withLock { $0 = hook }
  }

  // MARK: Paths

  /// The directory of an account's bodies.
  package func accountDirectory(_ account: AccountID) -> URL {
    root.appendingPathComponent(account.rawValue.uuidString.lowercased(), isDirectory: true)
  }

  /// The file of a message's stored body.
  package func fileURL(for message: MessageID, of account: AccountID) -> URL {
    accountDirectory(account).appendingPathComponent(
      "\(message.rawValue).eml", isDirectory: false)
  }

  enum Entry: Equatable {
    case body(MessageID)
    case temporary(MessageID)
    /// An outgoing file (see `BodyStore+Outgoing.swift`), by its name without the extension.
    case outgoing(String)
    case unknown
  }

  /// What an entry of an account's directory is, by its name; only names exactly as the store
  /// makes them count.
  static func entry(_ name: String) -> Entry {
    let parts = name.split(separator: ".", omittingEmptySubsequences: false)
    if parts.count == 2, parts[1] == Self.outgoingExtension, isOutgoingName(String(parts[0])) {
      return .outgoing(String(parts[0]))
    }
    guard parts.count == 2 || parts.count == 3, let id = Int64(parts[0]), id > 0,
      String(id) == parts[0]
    else { return .unknown }
    if parts.count == 2, parts[1] == "eml" { return .body(MessageID(rawValue: id)) }
    let hex = "0123456789abcdef"
    if parts.count == 3, parts[2] == "tmp", parts[1].count == 32,
      parts[1].allSatisfy({ hex.contains($0) })
    {
      return .temporary(MessageID(rawValue: id))
    }
    return .unknown
  }

  private static func isAccountDirectoryName(_ name: String) -> Bool {
    guard let uuid = UUID(uuidString: name) else { return false }
    return uuid.uuidString.lowercased() == name
  }

  // MARK: The store's directory

  /// The store's own directory, checked: a real directory (not a symbolic link) carrying the
  /// marker. When missing, it is first renamed from its former name if that is the store's
  /// (``legacyStoreDirectoryName``); with `create`, it is made when still missing (and the
  /// caller's directory too, when missing).
  ///
  /// - Returns: `nil` when it does not exist and `create` is false.
  /// - Throws: ``BodyFileError``: the directory is not the store's (no marker), is not a
  ///   directory, or cannot be made or renamed from its former name.
  func checkedRoot(create: Bool) throws -> URL? {
    try checkedDirectory(create: create)
    if case .failure(ENOENT) = Self.status(root) { try moveLegacyRoot() }
    switch Self.status(root) {
    case .failure(let code):
      guard code == ENOENT else { throw BodyFileError("reading the bodies store", code) }
      guard create else { return nil }
      try makeRoot()
      return try checkedRoot(create: false)
    case .success(let info):
      guard Self.isDirectory(info) else {
        throw BodyFileError("the bodies store is not a directory", .unsafePath)
      }
      guard Self.hasMarker(in: root) else {
        throw BodyFileError("the bodies store has no marker", .notOurs)
      }
      return root
    }
  }

  /// Checks the caller's directory; with `create`, makes it when missing. Returns without
  /// doing anything when it is missing and `create` is false.
  private func checkedDirectory(create: Bool) throws {
    switch Self.status(directory, following: true) {
    case .success(let info):
      guard Self.isDirectory(info) else {
        throw BodyFileError("the bodies directory is not a directory", ENOTDIR)
      }
    case .failure(let code):
      guard code == ENOENT else { throw BodyFileError("reading the bodies directory", code) }
      guard create else { return }
      let parent = directory.deletingLastPathComponent()
      try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
      // Created by the store: owner-only. An existing one is the caller's and stays as it is.
      let made = Self.call(directory) { mkdir($0, 0o700) }
      guard made == 0 || made == EEXIST else {
        throw BodyFileError("creating the bodies directory", made)
      }
    }
  }

  /// Renames the store's directory from its former name (``legacyStoreDirectoryName``), when
  /// that is a real directory carrying the marker; the caller found ``root`` missing. Another
  /// store (in this process or another) doing the same at the same moment, or making the
  /// store's directory, wins or loses the rename; either way the caller then checks ``root``.
  ///
  /// Only a former directory that is missing, is not a real directory, or has no marker (none
  /// of that name, or something that is not the marker) is not the store's.
  ///
  /// - Throws: ``BodyFileError`` when the former directory or its marker cannot be read (no
  ///   permission, an I/O error), or the rename fails otherwise (a read-only directory, say):
  ///   the former directory is left as it is, and no new one is made beside it, which would
  ///   leave its bodies behind; the next use tries again.
  private func moveLegacyRoot() throws {
    let legacy = directory.appendingPathComponent(
      Self.legacyStoreDirectoryName, isDirectory: true)
    switch Self.status(legacy) {
    case .failure(ENOENT): return
    case .failure(let code): throw BodyFileError("reading the earlier bodies store", code)
    case .success(let info): guard Self.isDirectory(info) else { return }
    }
    switch Self.marker(in: legacy) {
    case .present: break
    case .absent: return
    case .unreadable(let code):
      throw BodyFileError("reading the earlier bodies store's marker", code)
    }
    let moved = Self.renameWithoutReplacing(legacy, to: root)
    switch moved {
    case 0: Self.flushDirectory(directory)
    // Renamed by another store meanwhile (gone), or the name taken meanwhile.
    case ENOENT, EEXIST, ENOTEMPTY: return
    default: throw BodyFileError("moving the bodies store", moved)
    }
  }

  /// Makes the store's directory already marked, so that no other store (in this process or
  /// another) ever sees it without its marker: it is made under a temporary name
  /// (`.MailBodies.noindex.<32 hex>.tmp`, owner-only), marked, then renamed to its name, without
  /// replacing anything (on Linux, the name is checked to be free just before; a rename can
  /// replace only an empty directory). When another store made it meanwhile, the temporary one
  /// is deleted and the other's is used.
  private func makeRoot() throws {
    let staging = directory.appendingPathComponent(
      ".\(Self.storeDirectoryName).\(Self.randomName()).tmp", isDirectory: true)
    let made = Self.call(staging) { mkdir($0, 0o700) }
    guard made == 0 else { throw BodyFileError("creating the bodies store", made) }
    let marker = staging.appendingPathComponent(Self.markerName)
    defer {
      // Only what was made here: the marker and the temporary directory, when still there.
      Self.unlinkFile(marker)
      _ = Self.call(staging) { rmdir($0) }
    }
    // Made just now by the store: its mode is exact, whatever the umask.
    _ = Self.call(staging) { chmod($0, 0o700) }
    try Self.writeMarker(marker)
    let moved = Self.renameWithoutReplacing(staging, to: root)
    // Made by another store meanwhile: the caller checks it.
    guard moved == 0 || moved == EEXIST || moved == ENOTEMPTY else {
      throw BodyFileError("creating the bodies store", moved)
    }
    if moved == 0 { Self.flushDirectory(directory) }
  }

  /// Renames a directory without replacing anything at `destination`: on Apple platforms in
  /// one call (`RENAME_EXCL`); on Linux, the name is checked to be free just before (a rename
  /// can then replace only an empty directory, and the store's is never empty).
  ///
  /// - Returns: 0, or the `errno` of the failure (`EEXIST` or `ENOTEMPTY` when the name is
  ///   taken).
  private static func renameWithoutReplacing(_ source: URL, to destination: URL) -> Int32 {
    #if !canImport(Darwin)
      if case .success = status(destination) { return EEXIST }
    #endif
    return source.withUnsafeFileSystemRepresentation { from in
      destination.withUnsafeFileSystemRepresentation { to -> Int32 in
        guard let from, let to else { return EINVAL }
        #if canImport(Darwin)
          return renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
        #else
          return rename(from, to) == 0 ? 0 : errno
        #endif
      }
    }
  }

  /// What a directory holds under the marker's name.
  private enum Marker: Equatable {
    /// The marker, with its exact content.
    case present
    /// No marker: nothing of that name (or the directory itself is gone or no longer a
    /// directory), or something that is not the marker (a symbolic link, a directory, a file
    /// with other content).
    case absent
    /// It could not be read (`errno`: no permission, no descriptor left, an I/O error), so
    /// whether the directory is the store's is not known.
    case unreadable(Int32)
  }

  private static func marker(in folder: URL) -> Marker {
    let marker = folder.appendingPathComponent(markerName)
    var failure = EINVAL
    let descriptor = call(marker, returning: -1) { path in
      let opened = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
      if opened < 0 { failure = errno }
      return opened
    }
    guard descriptor >= 0 else {
      // ELOOP: a symbolic link with the marker's name (never followed).
      return [ENOENT, ENOTDIR, ELOOP].contains(failure) ? .absent : .unreadable(failure)
    }
    defer { _ = close(descriptor) }
    var buffer = [UInt8](repeating: 0, count: 256)
    let count = read(descriptor, &buffer, buffer.count)
    guard count >= 0 else {
      let code = errno
      return code == EISDIR ? .absent : .unreadable(code)
    }
    return Data(buffer[0..<count]) == markerContent ? .present : .absent
  }

  /// Whether `folder` carries the marker; a marker that cannot be read counts as missing, so
  /// the caller refuses the directory.
  private static func hasMarker(in folder: URL) -> Bool {
    marker(in: folder) == .present
  }

  /// Writes the marker, flushed, as a new file.
  private static func writeMarker(_ marker: URL) throws {
    let descriptor = call(marker, returning: -1) {
      open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    }
    guard descriptor >= 0 else { throw BodyFileError("marking the bodies store", errno) }
    defer { _ = close(descriptor) }
    _ = fchmod(descriptor, 0o600)
    let written = markerContent.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
    guard written == markerContent.count else {
      throw BodyFileError("marking the bodies store", written < 0 ? errno : EIO)
    }
    guard fsync(descriptor) == 0 else { throw BodyFileError("marking the bodies store", errno) }
  }

  /// An account's directory inside the store's: a real directory (a symbolic link is refused).
  ///
  /// - Returns: `nil` when it does not exist and `create` is false.
  func checkedAccountDirectory(_ account: AccountID, create: Bool) throws -> URL? {
    let folder = accountDirectory(account)
    switch Self.status(folder) {
    case .success(let info):
      guard Self.isDirectory(info) else {
        throw BodyFileError("an account's bodies directory is not a directory", .unsafePath)
      }
      return folder
    case .failure(let code):
      guard code == ENOENT else { throw BodyFileError("reading an account's bodies", code) }
      guard create else { return nil }
      let made = Self.call(folder) { mkdir($0, 0o700) }
      if made == 0 {
        _ = Self.call(folder) { chmod($0, 0o700) }
        return folder
      }
      guard made == EEXIST else { throw BodyFileError("creating an account's bodies", made) }
      return try checkedAccountDirectory(account, create: false)
    }
  }

  // MARK: Writing

  /// Starts writing a message's body: creates its temporary file, owner-only and locked.
  package func beginWrite(_ message: MessageID, of account: AccountID) throws -> BodyWriter {
    _ = try checkedRoot(create: true)
    guard let folder = try checkedAccountDirectory(account, create: true) else {
      throw BodyFileError("creating an account's bodies", ENOENT)
    }
    var created: (url: URL, descriptor: Int32)?
    // Where the file cannot be created already locked (Linux), clean-up in the syncing process
    // can take it for a stray one and delete it between its creation and its lock: it is then
    // made again under a new name.
    for _ in 0..<3 where created == nil {
      created = try createLockedTemporary(message, in: folder)
    }
    guard let created else { throw BodyFileError("creating a body file", EAGAIN) }
    let (temporary, descriptor) = created
    // The mode is final already (the umask can only remove bits); make it exact.
    _ = fchmod(descriptor, 0o600)
    let writer = BodyWriter(
      account: account, message: message, temporaryURL: temporary,
      finalURL: fileURL(for: message, of: account), descriptor: descriptor,
      hook: hook.withLock { $0 })
    do {
      try runHook(.temporaryCreated, temporary)
    } catch {
      discard(writer, crashed: error is SimulatedCrash)
      throw error
    }
    return writer
  }

  /// Creates a temporary file for a body, owner-only, and locks it (`flock`, held until the
  /// body is recorded or abandoned: clean-up, in this process or another, leaves a locked file
  /// alone; the system releases it when the process ends, however it ends).
  ///
  /// - Returns: `nil` when the file was deleted before it was locked (the caller tries again).
  private func createLockedTemporary(_ message: MessageID, in folder: URL) throws -> (
    URL, Int32
  )? {
    let temporary = folder.appendingPathComponent("\(message.rawValue).\(Self.randomName()).tmp")
    var flags = O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC
    #if canImport(Darwin)
      // Locked from the moment it exists.
      flags |= O_EXLOCK
    #endif
    let descriptor = Self.call(temporary, returning: -1) { open($0, flags, 0o600) }
    guard descriptor >= 0 else { throw BodyFileError("creating a body file", errno) }
    var info = stat()
    guard fstat(descriptor, &info) == 0 else {
      let code = errno
      Self.unlinkFile(temporary)
      _ = close(descriptor)
      throw BodyFileError("creating a body file", code)
    }
    if let hook = lockHook.withLock({ $0 }) { hook(temporary) }
    guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
      let code = errno
      // Only clean-up can hold the lock of a file this new: it is deleting it.
      fileOperations.withLock { _ in Self.unlinkIfSame(temporary, as: info) }
      _ = close(descriptor)
      if code == EWOULDBLOCK { return nil }
      throw BodyFileError("locking a body file", code)
    }
    // Still the file its name names, now that it is locked: nothing deletes it any more.
    guard case .success(let current) = Self.status(temporary), current.st_dev == info.st_dev,
      current.st_ino == info.st_ino
    else {
      _ = close(descriptor)
      return nil
    }
    return (temporary, descriptor)
  }

  /// Abandons a write: deletes its temporary file. After a simulated crash (`crashed`), only
  /// closes it, as the end of the process would.
  package func discard(_ writer: BodyWriter, crashed: Bool = false) {
    if !crashed { Self.unlinkFile(writer.temporaryURL) }
    _ = close(writer.descriptor)
  }

  /// Completes a write (steps 2 to 5 above).
  ///
  /// - Parameters:
  ///   - date: When the body was downloaded.
  ///   - opened: Whether it is being opened now (an on-demand fetch).
  /// - Returns: The stored body, or `nil` when the message is no longer stored (its file is
  ///   then deleted).
  /// - Throws: ``BodyFileError``, or the database's errors; nothing of the write is left then.
  package func commit(_ writer: BodyWriter, at date: Date, opened: Bool) async throws
    -> MessageBody?
  {
    do {
      try runHook(.beforeFlush, writer.temporaryURL)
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
      try runHook(.beforeRename, writer.temporaryURL)
      let renamed = fileOperations.withLock { _ in
        writer.temporaryURL.withUnsafeFileSystemRepresentation { from in
          writer.finalURL.withUnsafeFileSystemRepresentation { to -> Int32 in
            guard let from, let to else { return EINVAL }
            return rename(from, to) == 0 ? 0 : errno
          }
        }
      }
      guard renamed == 0 else { throw BodyFileError("renaming a body file", renamed) }
    } catch {
      discard(writer, crashed: error is SimulatedCrash)
      throw error
    }
    Self.flushDirectory(writer.finalURL.deletingLastPathComponent())
    var recorded = false
    do {
      try runHook(.afterRename, writer.temporaryURL)
      recorded = try await database.recordBodyStored(
        writer.message, size: writer.byteCount, downloadedAt: date, openedAt: opened ? date : nil)
      if recorded { try runHook(.afterRecord, writer.temporaryURL) }
    } catch {
      if !(error is SimulatedCrash) && !recorded { deleteOwnFile(writer) }
      _ = close(writer.descriptor)
      throw error
    }
    guard recorded else {
      deleteOwnFile(writer)
      _ = close(writer.descriptor)
      return nil
    }
    _ = close(writer.descriptor)
    return MessageBody(messageID: writer.message, fileURL: writer.finalURL, size: writer.byteCount)
  }

  /// Deletes a write's renamed file, if its name still names that file.
  private func deleteOwnFile(_ writer: BodyWriter) {
    var info = stat()
    guard fstat(writer.descriptor, &info) == 0 else { return }
    fileOperations.withLock { _ in Self.unlinkIfSame(writer.finalURL, as: info) }
  }

  private func runHook(_ point: WritePoint, _ url: URL) throws {
    guard let hook = hook.withLock({ $0 }) else { return }
    try hook(point, url)
  }

  // MARK: Reading

  /// The stored body of a message, when the database records it and its file is complete
  /// (`nil` otherwise). With `openedAt`, records that the body was opened then. Changes no
  /// file.
  package func storedBody(_ message: MessageID, openedAt: Date?) async throws -> MessageBody? {
    guard let record = try await database.bodyRecord(of: message), record.state == .downloaded,
      let size = record.size
    else { return try await storedSentCopy(message) }
    guard try checkedRoot(create: false) != nil,
      try checkedAccountDirectory(record.target.accountID, create: false) != nil
    else { return nil }
    let url = fileURL(for: message, of: record.target.accountID)
    // Exactly the recorded size: a damaged or replaced file is never served.
    guard Self.regularFileSize(url) == size else { return nil }
    if let openedAt { try await database.recordBodyOpened(message, at: openedAt) }
    return MessageBody(messageID: message, fileURL: url, size: size)
  }

  // MARK: Cleaning up (the syncing process only)

  /// Deletes the body files of an account that the database listed for deletion.
  package func collectGarbage(account: AccountID) async throws {
    let garbage = try await database.bodyGarbage(of: account)
    guard !garbage.isEmpty else { return }
    let folder = try checkedRoot(create: false).flatMap { _ in
      try checkedAccountDirectory(account, create: false)
    }
    var done: [Int64] = []
    for entry in garbage {
      guard let folder else {
        // No directory: no file to delete.
        done.append(entry.sequence)
        continue
      }
      let url = folder.appendingPathComponent("\(entry.messageID.rawValue).eml")
      if try await deleteUnlessInUse(url, entry.messageID, keepingRecorded: true) {
        done.append(entry.sequence)
      }
      // Otherwise a write of the message holds the file: looked at again next time.
    }
    try await database.removeBodyGarbage(done)
  }

  /// Makes an account's body files and its database records agree, after a crash or anything
  /// else that left them apart:
  /// - temporary files no write holds any more are deleted;
  /// - body files the database does not record as stored, or whose size differs from the
  ///   recorded one, are deleted;
  /// - bodies recorded as stored whose file is missing or damaged are recorded as not stored
  ///   (to be downloaded again);
  /// - outgoing files no row names any more are deleted (``collectOutgoingFiles(account:)``);
  /// - entries not named as the store names them are left alone.
  package func reconcile(account: AccountID) async throws {
    let folder = try checkedRoot(create: false).flatMap { _ in
      try checkedAccountDirectory(account, create: false)
    }
    let names = folder.flatMap { try? FileManager.default.contentsOfDirectory(atPath: $0.path) }
    var files: [MessageID: Int64?] = [:]
    if let folder {
      for name in names ?? [] {
        let url = folder.appendingPathComponent(name, isDirectory: false)
        switch Self.entry(name) {
        case .body(let message):
          files[message] = Self.regularFileSize(url)
        case .temporary(let message):
          _ = try await deleteUnlessInUse(url, message, keepingRecorded: false)
        case .outgoing, .unknown:
          continue
        }
      }
    }
    let recorded = try await database.storedBodies(of: account)
    for (message, size) in files {
      let expected: Int64? = recorded[message] ?? nil
      if size == nil || expected == nil || size != expected {
        _ = try await deleteUnlessInUse(
          fileURL(for: message, of: account), message, keepingRecorded: true)
      }
    }
    var missing: [MessageID] = []
    for (message, expected) in recorded {
      let size: Int64? = files[message] ?? nil
      guard size == nil || expected == nil || size != expected else { continue }
      // Looked at again: a body recorded after the listing was renamed into place before.
      let now = folder == nil ? nil : Self.regularFileSize(fileURL(for: message, of: account))
      if now == nil || now != expected { missing.append(message) }
    }
    if !missing.isEmpty { try await database.forgetStoredBodies(missing) }
    try await collectGarbage(account: account)
    try await collectOutgoingFiles(account: account)
  }

  /// Deletes an account's body files and directory (the account was deleted from the store).
  /// Entries not named as the store names them are left, with the directory holding them.
  package func removeAccount(_ account: AccountID) throws {
    guard try checkedRoot(create: false) != nil,
      let folder = try checkedAccountDirectory(account, create: false)
    else { return }
    removeAccountDirectory(folder)
  }

  /// Deletes the body directories of accounts that are not stored any more (a crash between
  /// deleting an account and its bodies). Only directories named as the store names them are
  /// touched.
  package func removeAccounts(notIn accounts: Set<AccountID>) throws {
    guard let root = try checkedRoot(create: false) else { return }
    let kept = Set(accounts.map { $0.rawValue.uuidString.lowercased() })
    let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
    for name in names where Self.isAccountDirectoryName(name) && !kept.contains(name) {
      let folder = root.appendingPathComponent(name, isDirectory: true)
      guard case .success(let info) = Self.status(folder), Self.isDirectory(info) else { continue }
      removeAccountDirectory(folder)
    }
  }

  private func removeAccountDirectory(_ folder: URL) {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    for name in names where Self.entry(name) != .unknown {
      let url = folder.appendingPathComponent(name, isDirectory: false)
      // A file or a link is deleted itself; anything else is not the store's.
      guard case .success(let info) = Self.status(url), !Self.isDirectory(info) else { continue }
      fileOperations.withLock { _ in Self.unlinkFile(url) }
    }
    _ = Self.call(folder) { rmdir($0) }
  }

  /// Deletes one of the store's files for `message` unless a write holds it (it is locked), or,
  /// with `keepingRecorded`, the database records it as stored with its size (read again after
  /// locking it). Never follows a symbolic link: a link is deleted itself.
  ///
  /// - Returns: Whether nothing is left to do for the file (it is gone, kept as recorded, or not
  ///   a file of the store's).
  private func deleteUnlessInUse(_ url: URL, _ message: MessageID, keepingRecorded: Bool)
    async throws -> Bool
  {
    if let hook = cleanupHook.withLock({ $0 }) { await hook(message) }
    let descriptor = Self.call(url, returning: -1) {
      open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    }
    guard descriptor >= 0 else {
      switch errno {
      case ENOENT: return true
      case ELOOP:
        fileOperations.withLock { _ in Self.unlinkFile(url) }
        return true
      default: return false
      }
    }
    defer { _ = close(descriptor) }
    var info = stat()
    guard fstat(descriptor, &info) == 0 else { return false }
    guard Self.isRegular(info) else { return true }
    // A write in flight holds the lock until its body is recorded or abandoned.
    guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { return false }
    if keepingRecorded, let record = try await database.bodyRecord(of: message),
      record.state == .downloaded, record.size == Int64(info.st_size)
    {
      return true
    }
    fileOperations.withLock { _ in Self.unlinkIfSame(url, as: info) }
    return true
  }

  // MARK: File system

  enum Status {
    case success(stat)
    case failure(Int32)
  }

  /// The status of a path, not following a final symbolic link unless `following`.
  static func status(_ url: URL, following: Bool = false) -> Status {
    var info = stat()
    let code = call(url) { path in following ? stat(path, &info) : lstat(path, &info) }
    return code == 0 ? .success(info) : .failure(code)
  }

  static func isDirectory(_ info: stat) -> Bool {
    info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR)
  }

  static func isRegular(_ info: stat) -> Bool {
    info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG)
  }

  /// Runs a system call on a path; returns its result, or `EINVAL` for a path that cannot be
  /// represented.
  static func call(_ url: URL, _ body: (UnsafePointer<CChar>) -> Int32) -> Int32 {
    url.withUnsafeFileSystemRepresentation { path in
      guard let path else { return EINVAL }
      return body(path) == 0 ? 0 : errno
    }
  }

  /// Runs a system call on a path and returns its result as is (`fallback` for a path that
  /// cannot be represented).
  static func call(
    _ url: URL, returning fallback: Int32, _ body: (UnsafePointer<CChar>) -> Int32
  ) -> Int32 {
    url.withUnsafeFileSystemRepresentation { path in
      guard let path else { return fallback }
      return body(path)
    }
  }

  /// The size of a regular file (not following a symbolic link), or `nil`.
  static func regularFileSize(_ url: URL) -> Int64? {
    guard case .success(let info) = status(url), isRegular(info) else { return nil }
    return Int64(info.st_size)
  }

  static func unlinkFile(_ url: URL) {
    _ = call(url) { unlink($0) }
  }

  /// Deletes `url` only if it still names the file `info` describes.
  static func unlinkIfSame(_ url: URL, as info: stat) {
    guard case .success(let current) = status(url), current.st_dev == info.st_dev,
      current.st_ino == info.st_ino
    else { return }
    unlinkFile(url)
  }

  /// Flushes a directory's entries to disk, so a rename survives a power loss. Best effort.
  static func flushDirectory(_ url: URL) {
    let descriptor = call(url, returning: -1) { open($0, O_RDONLY | O_CLOEXEC) }
    guard descriptor >= 0 else { return }
    _ = fsync(descriptor)
    _ = close(descriptor)
  }

  static func randomName() -> String {
    UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
  }
}

/// A body being written to its temporary file (see ``BodyStore/beginWrite(_:of:)``). Complete
/// it with ``BodyStore/commit(_:at:opened:)`` or abandon it with ``BodyStore/discard(_:crashed:)``.
package struct BodyWriter: Sendable {
  package let account: AccountID
  package let message: MessageID
  let temporaryURL: URL
  let finalURL: URL
  let descriptor: Int32
  let hook: BodyStore.Hook?
  /// The bytes written so far.
  package private(set) var byteCount: Int64 = 0

  init(
    account: AccountID, message: MessageID, temporaryURL: URL, finalURL: URL, descriptor: Int32,
    hook: BodyStore.Hook?
  ) {
    self.account = account
    self.message = message
    self.temporaryURL = temporaryURL
    self.finalURL = finalURL
    self.descriptor = descriptor
    self.hook = hook
  }

  /// Appends bytes to the file.
  package mutating func append(_ data: Data) throws {
    try hook?(.writing, temporaryURL)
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
  /// What went wrong.
  package enum Problem: Hashable, Sendable {
    /// A system call failed with this `errno`.
    case system(Int32)
    /// The store's directory exists but does not carry the store's marker: it is not the
    /// store's, so nothing in it is touched.
    case notOurs
    /// A symbolic link, or something other than a directory, where the store expects its
    /// own directory.
    case unsafePath
  }

  package var operation: String
  package var problem: Problem

  package init(_ operation: String, _ problem: Problem) {
    self.operation = operation
    self.problem = problem
  }

  package init(_ operation: String, _ code: Int32) {
    self.init(operation, .system(code))
  }

  /// Whether the device (or the user's quota) is full.
  package var isOutOfSpace: Bool {
    guard case .system(let code) = problem else { return false }
    return code == ENOSPC || code == EDQUOT
  }

  package var description: String {
    switch problem {
    case .system(let code): "\(operation) failed (error \(code))"
    case .notOurs: "\(operation): the directory is not the store's"
    case .unsafePath: "\(operation): refused"
    }
  }
}

/// Thrown by a test hook of ``BodyStore`` to stop a write as if the process had died there:
/// nothing is cleaned up.
package struct SimulatedCrash: Error, Hashable, Sendable {
  package init() {}
}
