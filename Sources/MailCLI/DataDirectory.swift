import Foundation
import MailStore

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
  /// lock (the core's ``MailStore/DataDirectoryLock``, which a syncing engine takes too): a
  /// second such process fails at once with a clear message instead of on its first write
  /// ("database is locked"). Commands that only read do not take the lock; the database is in
  /// WAL mode, so they read while another process writes. Keep the lock until the command
  /// ends.
  static func openDatabaseForWriting(in directory: URL, busyTimeout: TimeInterval) throws -> (
    MailDatabase, DataDirectoryLock
  ) {
    try create(directory)
    let lock = try self.lock(directory)
    return (try open(in: directory, busyTimeout: busyTimeout), lock)
  }

  /// Takes the data directory's lock (see ``openDatabaseForWriting(in:busyTimeout:)``), for a
  /// command that opened the database before; fails at once with code `busy` while another
  /// process holds it.
  static func lock(_ directory: URL) throws -> DataDirectoryLock {
    do {
      return try DataDirectoryLock(directory: directory)
    } catch {
      throw CLIError(error)
    }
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

extension CLIError {
  /// The data directory's lock could not be taken: another process holds it (code `busy`), or
  /// its file cannot be used.
  init(_ error: DataDirectoryLockError) {
    switch error {
    case .busy(let directory):
      self = .busy(directory)
    case .unusable(let directory, _):
      let file = directory.appendingPathComponent(DataDirectoryLock.fileName)
      self.init(.store, "Cannot create the lock file \(file.path).")
    }
  }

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
