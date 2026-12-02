import Foundation
import MailStore

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// Where the client keeps its data: the database (and, later, message bodies).
enum DataDirectory {
  /// The default directory: `~/Library/Application Support/<name>/` on macOS,
  /// `$XDG_DATA_HOME/<name>/` or `~/.local/share/<name>/` elsewhere.
  static func defaultURL(home: URL, variables: [String: String]) -> URL {
    #if os(macOS)
      return home.appendingPathComponent("Library/Application Support", isDirectory: true)
        .appendingPathComponent(AppIdentity.name, isDirectory: true)
    #else
      if let xdg = variables["XDG_DATA_HOME"], xdg.hasPrefix("/") {
        return URL(fileURLWithPath: xdg, isDirectory: true)
          .appendingPathComponent(AppIdentity.name, isDirectory: true)
      }
      return home.appendingPathComponent(".local/share", isDirectory: true)
        .appendingPathComponent(AppIdentity.name, isDirectory: true)
    #endif
  }

  /// The directory chosen with `--data-dir`, or the default.
  static func resolve(_ option: String?, home: URL, variables: [String: String]) -> URL {
    guard let option, !option.isEmpty else {
      return defaultURL(home: home, variables: variables)
    }
    let expanded = option.hasPrefix("~/") ? home.path + option.dropFirst() : option
    let base = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    return URL(fileURLWithPath: expanded, isDirectory: true, relativeTo: base).standardizedFileURL
  }

  /// Opens the database in `directory`, creating the directory (owner only, 0700) and the
  /// file (owner only, 0600) when they do not exist. An existing database file is made
  /// owner-only; an existing directory is left as it is (it may be one the user chose for
  /// other things too). SQLite gives its journal files the database file's permissions.
  /// While another process is inside a write transaction, opening (and every write later)
  /// waits for it, for up to `busyTimeout` seconds (``MailStore/MailDatabase/busyTimeout``
  /// unless a test shortens it); after that it fails with code `busy`.
  static func openDatabase(in directory: URL, busyTimeout: TimeInterval) throws -> MailDatabase {
    try create(directory)
    return try open(in: directory, busyTimeout: busyTimeout)
  }

  /// Opens the database for a command that changes it, after taking the data directory's
  /// lock: a second such process fails at once with a clear message instead of on its first
  /// write ("database is locked"). Commands that only read do not take the lock; the database
  /// is in WAL mode, so they read while another process writes. Keep the lock until the
  /// command ends.
  static func openDatabaseForWriting(in directory: URL, busyTimeout: TimeInterval) throws -> (
    MailDatabase, DataDirectoryLock
  ) {
    try create(directory)
    let lock = try DataDirectoryLock(directory: directory)
    return (try open(in: directory, busyTimeout: busyTimeout), lock)
  }

  private static func create(_ directory: URL) throws {
    let manager = FileManager.default
    guard !manager.fileExists(atPath: directory.path) else { return }
    do {
      try manager.createDirectory(
        at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      // The requested mode is reduced by the umask; set it exactly.
      try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    } catch {
      throw CLIError(
        .store, "Cannot create the data directory \(directory.path): \(error.localizedDescription)")
    }
  }

  private static func open(in directory: URL, busyTimeout: TimeInterval) throws -> MailDatabase {
    let manager = FileManager.default
    do {
      let file = directory.appendingPathComponent(AppIdentity.databaseFileName)
      if !manager.fileExists(atPath: file.path) {
        guard
          manager.createFile(
            atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
        else {
          throw CLIError(.store, "Cannot create the database file \(file.path).")
        }
      }
      try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
      // Opening checks the schema, which takes SQLite's write lock for a moment: it waits
      // while another process (a sync) is inside a write transaction. Reading afterwards needs
      // no lock (WAL).
      return try MailDatabase.open(at: file, busyTimeout: busyTimeout)
    } catch let error as CLIError {
      throw error
    } catch let error where MailDatabase.isBusy(error) {
      throw CLIError.busy(directory)
    } catch {
      throw CLIError(
        .store, "Cannot open the database in \(directory.path): \(error.localizedDescription)")
    }
  }
}

/// An exclusive lock on a data directory, held by a process that changes its database. It is
/// an advisory lock (`flock`) on a file in the directory, released when the lock is
/// deinitialised or the process ends, however it ends. `flock` is not reliable on network
/// filesystems (NFS, for example), so the lock holds only for a data directory on a local disk.
final class DataDirectoryLock: Sendable {
  private let descriptor: Int32

  /// Takes the lock, or fails at once when another process holds it.
  init(directory: URL) throws {
    let path = directory.appendingPathComponent("\(AppIdentity.name).lock").path
    let descriptor = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else {
      throw CLIError(.store, "Cannot create the lock file \(path).")
    }
    guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
      close(descriptor)
      throw CLIError.busy(directory)
    }
    self.descriptor = descriptor
  }

  deinit {
    close(descriptor)
  }
}

extension CLIError {
  /// Another process is changing the database in `directory`.
  static func busy(_ directory: URL) -> CLIError {
    CLIError(
      .busy,
      "Another \(AppIdentity.name) process is using the data directory \(directory.path) (for "
        + "example a sync with --watch). Try again when it has finished, or stop it first.")
  }

  /// Another process kept the database locked for longer than SQLite's busy timeout
  /// (``MailStore/MailDatabase/busyTimeout``); `what` says what could not be done ("The message
  /// could not be read").
  static func storeBusy(_ what: HumanText) -> CLIError {
    CLIError(
      .busy,
      "\(what): another \(AppIdentity.name) process kept the local database busy for more than "
        + "\(Int(MailDatabase.busyTimeout)) seconds. Try again in a moment.")
  }
}
