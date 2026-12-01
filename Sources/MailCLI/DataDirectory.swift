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
  static func openDatabase(in directory: URL) throws -> MailDatabase {
    let manager = FileManager.default
    do {
      if !manager.fileExists(atPath: directory.path) {
        try manager.createDirectory(
          at: directory, withIntermediateDirectories: true,
          attributes: [.posixPermissions: 0o700])
        // The requested mode is reduced by the umask; set it exactly.
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
      }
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
      return try MailDatabase.open(at: file)
    } catch let error as CLIError {
      throw error
    } catch {
      throw CLIError(
        .store, "Cannot open the database in \(directory.path): \(error.localizedDescription)")
    }
  }
}
