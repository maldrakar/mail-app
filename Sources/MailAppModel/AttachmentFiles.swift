import Dispatch
import Foundation
import MailContent
import MailEngine

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// File names for attachments, which come from the sender.
public enum AttachmentNames {
  /// The longest file name, in UTF-8 bytes, that file systems take.
  static let maximumBytes = 255

  /// A file name made from the sender's `name` that names one file in a folder, visible, and
  /// that shows what it is:
  /// - control characters, Unicode format characters (bidirectional controls, zero-width
  ///   characters) and line or paragraph separators become spaces, so the name cannot hide or
  ///   reorder its extension; runs of white space become one space;
  /// - path separators (`/`, `\` and `:`, which Finder shows as `/`) become `_`;
  /// - leading dots (a hidden file, `.` and `..`) and white space, and trailing dots and white
  ///   space, are removed;
  /// - an empty result becomes "Attachment";
  /// - a name without an extension gets the one of its media type, for a few common types
  ///   (``extensions``);
  /// - a name longer than 255 bytes is shortened, keeping its extension.
  public static func safeFileName(_ name: String?, mediaType: String) -> String {
    var text = ReadingMessage.displayText(name ?? "")
    text = String(
      text.unicodeScalars.map { "/\\:".unicodeScalars.contains($0) ? "_" : Character($0) })
    while let first = text.first, first == "." || first == " " { text.removeFirst() }
    while let last = text.last, last == "." || last == " " { text.removeLast() }
    if text.isEmpty { text = "Attachment" }
    if pathExtension(text) == nil, let known = extensions[mediaType] { text += "." + known }
    return shortened(text)
  }

  /// The extensions given to a name that has none, by media type.
  static let extensions: [String: String] = [
    "application/pdf": "pdf", "image/png": "png", "image/jpeg": "jpg", "image/gif": "gif",
    "image/heic": "heic", "image/webp": "webp", "text/plain": "txt", "text/calendar": "ics",
    "message/rfc822": "eml", "message/global": "eml",
  ]

  /// The extension of `name` in lower case, `nil` when it has none.
  static func pathExtension(_ name: String) -> String? {
    guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return nil }
    let found = name[name.index(after: dot)...].lowercased()
    return found.isEmpty ? nil : found
  }

  /// `name` cut to ``maximumBytes`` bytes of UTF-8 on a character boundary, its extension
  /// (up to 16 bytes) kept.
  private static func shortened(_ name: String) -> String {
    guard name.utf8.count > maximumBytes else { return name }
    var stem = name
    var suffix = ""
    if let dot = name.lastIndex(of: "."), dot != name.startIndex {
      let candidate = String(name[dot...])
      if candidate.utf8.count <= 16 {
        suffix = candidate
        stem = String(name[..<dot])
      }
    }
    while stem.utf8.count + suffix.utf8.count > maximumBytes { stem.removeLast() }
    while let last = stem.last, last == "." || last == " " { stem.removeLast() }
    return stem + suffix
  }

  /// The extensions of files that run programs or install or change something when opened,
  /// by the default app or by the system, rather than showing a document: applications and
  /// their parts, scripts and shell commands, installers, disk images, configuration profiles,
  /// and the location files that point at programs.
  public static let runningExtensions: Set<String> = [
    // Applications, their parts and system extensions.
    "app", "appex", "action", "bundle", "component", "definition", "framework", "kext",
    "mdimporter", "osax", "plugin", "prefpane", "qlgenerator", "saver", "service",
    "systemextension",
    "widget", "wdgt", "xpc", "dylib", "so", "jar", "class", "exe", "msi", "bat", "cmd", "com",
    // Shell commands and scripts, which Terminal or an interpreter runs.
    "command", "tool", "terminal", "sh", "bash", "zsh", "csh", "ksh", "tcsh", "fish", "py",
    "pyc", "pl", "pm", "rb", "php", "js", "mjs", "jxa", "lua", "tcl", "scpt", "scptd",
    "applescript", "workflow", "shortcut", "automator",
    // Installers, disk images, archives that the system opens into place, and settings.
    "pkg", "mpkg", "dmg", "sparseimage", "sparsebundle", "iso", "img", "mobileconfig",
    "configprofile", "provisionprofile", "keychain", "cer", "crt", "p12", "pfx",
    "safariextz", "xip",
    // Location files: they open whatever they name, a program included.
    "fileloc", "inetloc", "webloc", "url", "afploc", "ftploc", "mailloc", "newsloc",
    "desktop",
  ]

  /// Whether a file named `name` runs a program or installs something when opened (its
  /// extension, in any case, is on ``runningExtensions``), or has no extension, which leaves
  /// the system to guess what opens it.
  public static func runsOrInstalls(_ name: String) -> Bool {
    guard let found = pathExtension(name) else { return true }
    return runningExtensions.contains(found)
  }
}

/// A file's identity on its device, to tell whether a path still names the file it named.
public struct FileIdentity: Hashable, Sendable {
  let device: UInt64
  let inode: UInt64

  /// The identity of the regular file at `url` (a symbolic link is not followed), or `nil`
  /// when there is none or it is something else (a folder, a link).
  public init?(of url: URL) {
    var status = stat()
    let found = url.withUnsafeFileSystemRepresentation { path in
      guard let path else { return false }
      return lstat(path, &status) == 0
    }
    guard found, status.st_mode & S_IFMT == S_IFREG else { return nil }
    device = UInt64(truncatingIfNeeded: status.st_dev)
    inode = UInt64(truncatingIfNeeded: status.st_ino)
  }
}

/// Why an attachment could not be opened or saved.
public struct AttachmentFailure: Error, Hashable, Sendable {
  /// What to show people.
  public let message: String

  /// Creates a failure with the text to show.
  public init(_ message: String) {
    self.message = message
  }

  init(_ error: any Error, saving name: String) {
    switch error {
    case let error as AttachmentSaveError where error.kind == .alreadyExists:
      self.init(
        "\(name) was not saved: something with that name appeared in the folder after it was "
          + "chosen, and it was left as it is. Save again to choose another name.")
    case let error as AttachmentSaveError:
      self.init("\(name) could not be saved: \(error.description).")
    case is CancellationError:
      self.init("Saving \(name) was cancelled.")
    default:
      self.init("\(name) could not be saved: \(error).")
    }
  }
}

/// Runs blocking file work (writing an attachment) on threads of its own, so that it never
/// holds a thread of the concurrency pool, whose few threads the store's reads, sync and the
/// main actor's work share.
final class FileWorkExecutor: TaskExecutor {
  static let shared = FileWorkExecutor()

  private let queue = DispatchQueue(
    label: "mail-app.attachment-files", qos: .userInitiated, attributes: .concurrent)

  func enqueue(_ job: consuming ExecutorJob) {
    let job = UnownedJob(job)
    let executor = asUnownedTaskExecutor()
    queue.async { job.runSynchronously(on: executor) }
  }

  /// Runs `work` (nonisolated code, such as the engine's `saveAttachment`) on this executor.
  static func run<T: Sendable>(_ work: @Sendable () async throws -> T) async throws -> T {
    try await withTaskExecutorPreference(shared) { try await work() }
  }
}

/// The temporary copies of attachments opened in their default app: each in a folder of its
/// own (mode 0700) under one folder in the app's container, written owner-only (0600) under
/// its safe name; all removed when the app quits and when it starts next.
final class AttachmentCopies: Sendable {
  /// The folder holding every copy; `nil` when this app opens no attachments.
  let root: URL?

  init(root: URL?) {
    self.root = root
  }

  /// Writes a new copy of `item` and returns its file.
  func copy(_ item: AttachmentItem, with engine: MailEngine) async throws -> URL {
    guard let root else {
      throw AttachmentFailure("Attachments cannot be opened here: the app has no folder for them.")
    }
    return try await FileWorkExecutor.run {
      let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
      try Self.makeOwnerOnlyFolder(root)
      try Self.makeOwnerOnlyFolder(folder)
      let file = folder.appendingPathComponent(item.name, isDirectory: false)
      try await engine.saveAttachment(item.part, to: file)
      return file
    }
  }

  /// Removes every copy. Safe to call at any time; a copy still open in another app is gone
  /// for it too.
  func removeAll() {
    guard let root else { return }
    try? FileManager.default.removeItem(at: root)
  }

  /// ``removeAll()``, away from the caller's actor.
  @concurrent func removeAllAwayFromCaller() async {
    removeAll()
  }

  /// Creates `folder` owner-only, or makes an existing one owner-only.
  private static func makeOwnerOnlyFolder(_ folder: URL) throws {
    let manager = FileManager.default
    try manager.createDirectory(
      at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    // The requested mode is reduced by the umask, and an existing folder keeps its own.
    try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
  }
}

/// Saving an attachment where the user chose, in a save panel.
enum AttachmentSaving {
  /// Saves `item` at `file`. With `replacing`, the file the user chose to replace (the identity
  /// of the file that was at `file` when the save panel returned it): it is removed first, but
  /// only while `file` still names that very file. Anything else at `file` is never replaced
  /// (the engine's save fails then).
  ///
  /// The engine writes the file under a temporary name and links it into place where the folder
  /// allows it; in the sandboxed app, where the save panel gives access to the chosen file only,
  /// it creates the file exclusively at its name. A replaced file is removed before the new one
  /// is written, so a failed write leaves neither.
  static func save(
    _ item: AttachmentItem, to file: URL, replacing: FileIdentity?, with engine: MailEngine
  ) async throws(AttachmentFailure) {
    do {
      try await FileWorkExecutor.run {
        if let replacing {
          let current = FileIdentity(of: file)
          if current == replacing {
            try removeFile(file)
          } else if current != nil {
            throw AttachmentFailure(
              "\(item.name) was not saved: the file chosen to be replaced was changed or "
                + "replaced in the meantime, and it was left as it is.")
          }
        }
        try await engine.saveAttachment(item.part, to: file)
      }
    } catch let failure as AttachmentFailure {
      throw failure
    } catch {
      throw AttachmentFailure(error, saving: item.name)
    }
  }

  private static func removeFile(_ file: URL) throws {
    let code = file.withUnsafeFileSystemRepresentation { path -> Int32 in
      guard let path else { return EINVAL }
      return unlink(path) == 0 ? 0 : errno
    }
    guard code == 0 || code == ENOENT else {
      throw AttachmentSaveError(.failed, code: code)
    }
  }
}
