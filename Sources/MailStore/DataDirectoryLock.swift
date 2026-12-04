import Foundation
import Synchronization

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// The lock that makes one process at a time the one that syncs a data directory (0018): the
/// directory that holds the database and the message bodies.
///
/// Whoever syncs a data directory holds it: the mail engine's `start()` takes it, and so does a
/// process that changes the store outside sync (the command-line client's account commands).
/// A process that does not sync (it reads, or fetches a body on demand) does not take it and
/// works while another process holds it.
///
/// It is an advisory lock (`flock`, on Darwin and Linux alike) on the file ``fileName`` in the
/// directory. It is released by ``release()``, when the lock is deinitialised, or when the
/// process ends, however it ends: the system drops the lock with the process's last open
/// descriptor of the file, so a process that was killed leaves no stale lock behind (the file
/// itself stays and is reused). The lock belongs to one opened file, not to the process: two
/// locks on one directory exclude each other within one process too. `flock` is not reliable on
/// network filesystems (NFS, for example), so the lock holds only for a data directory on a
/// local disk.
public final class DataDirectoryLock: Sendable {
  /// The lock file's name inside the data directory. The same for every app on the core, so
  /// that all of them honour one lock; it is the name the command-line client has always used.
  public static let fileName = "mail-app.lock"

  /// The data directory.
  public let directory: URL
  /// The open lock file, or `nil` once released.
  private let descriptor: Mutex<Int32?>

  /// Takes the lock, or fails at once when it is held (by another process, or another lock in
  /// this one). Never waits. A missing directory is created, owner-only (0700); an existing one
  /// is left as it is. The lock file is created owner-only (0600).
  ///
  /// - Throws: ``DataDirectoryLockError/busy(directory:)`` when the lock is held;
  ///   ``DataDirectoryLockError/unusable(directory:code:)`` when the directory or the lock file
  ///   cannot be made or opened.
  public init(directory: URL) throws(DataDirectoryLockError) {
    self.directory = directory
    let path = directory.path(percentEncoded: false)
    if !FileManager.default.fileExists(atPath: path) {
      do {
        try FileManager.default.createDirectory(
          at: directory, withIntermediateDirectories: true,
          attributes: [.posixPermissions: 0o700])
        // The requested mode is reduced by the umask; set it exactly.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
      } catch {
        throw .unusable(directory: directory, code: EACCES)
      }
    }
    let file = directory.appendingPathComponent(Self.fileName).path(percentEncoded: false)
    let opened = open(file, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    guard opened >= 0 else { throw .unusable(directory: directory, code: errno) }
    guard flock(opened, LOCK_EX | LOCK_NB) == 0 else {
      let code = errno
      close(opened)
      if code == EWOULDBLOCK { throw .busy(directory: directory) }
      throw .unusable(directory: directory, code: code)
    }
    descriptor = Mutex(opened)
  }

  /// Releases the lock now. Does nothing when it is already released.
  public func release() {
    let opened = descriptor.withLock { value -> Int32? in
      defer { value = nil }
      return value
    }
    if let opened { close(opened) }
  }

  deinit {
    release()
  }
}

/// Why a ``DataDirectoryLock`` could not be taken.
public enum DataDirectoryLockError: Error, Hashable, Sendable, CustomStringConvertible {
  /// Another process syncs the data directory (or changes it), or, in this process, another
  /// engine syncs it. Trying again once it has finished works.
  case busy(directory: URL)
  /// The data directory or its lock file cannot be made or opened (`code` is the system's
  /// error number).
  case unusable(directory: URL, code: Int32)

  public var description: String {
    switch self {
    case .busy(let directory):
      "another process is using the data directory \(directory.path(percentEncoded: false))"
    case .unusable(let directory, let code):
      "the lock file in \(directory.path(percentEncoded: false)) cannot be used (error \(code))"
    }
  }
}
