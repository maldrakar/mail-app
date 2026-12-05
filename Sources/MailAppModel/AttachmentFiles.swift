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
  /// the location files that point at programs; documents that carry code their app runs
  /// (Office documents with macros, whether or not Office is installed); and web documents,
  /// which a browser opens from `file:` with their scripts and with access to other local files
  /// (HTML, SVG, web archives, MHTML, and XML with its style sheets, which a browser may show).
  public static let runningExtensions: Set<String> = [
    // Office documents, templates and add-ins with macros; Java Web Start.
    "docm", "dotm", "xlsm", "xltm", "xlsb", "xlam", "xla", "xlm", "pptm", "potm", "ppsm",
    "ppam", "sldm", "jnlp",
    // Web documents, opened in a browser.
    "html", "htm", "xhtml", "xht", "shtml", "svg", "svgz", "webarchive", "mht", "mhtml", "xml",
    "xsl", "xslt",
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
    "configprofile", "provisionprofile", "mobileprovision", "keychain", "cer", "crt", "p12",
    "pfx", "safariextz", "xip",
    // Location files: they open whatever they name, a program included.
    "fileloc", "inetloc", "webloc", "webbookmark", "url", "afploc", "ftploc", "mailloc",
    "newsloc", "desktop",
  ]

  /// Whether a file named `name` runs a program or installs something when opened (its
  /// extension, in any case, is on ``runningExtensions``), or has no extension, which leaves
  /// the system to guess what opens it.
  public static func runsOrInstalls(_ name: String) -> Bool {
    guard let found = pathExtension(name) else { return true }
    return runningExtensions.contains(found)
  }
}

/// A regular file as it was when noted, to tell whether a path still names that file, unchanged.
///
/// Device and inode alone do not tell: a file system may give a new file the inode number of
/// one removed just before (Linux file systems do so at once), so a file created at the name
/// after the note would pass for the noted one. The identity therefore also holds the file's
/// size, its status-change time to the nanosecond the file system keeps, and its creation
/// (birth) time where `stat` reports one (Darwin). Two notes of a file nothing touched in
/// between are equal. Any change to the file in between, even to the same inode (a write, a
/// change of mode, owner or extended attributes, another link, a rename), sets its change time
/// and so counts as another file: whatever relies on the identity then refuses, which is the
/// safe side.
///
/// What it cannot promise: a file created at the same name after the noted one was removed,
/// within one tick of the file system's clock, that gets the freed inode number and has the
/// same size is not told apart. Linux keeps change times at the kernel's clock tick (a few
/// milliseconds) on most file systems and `stat` reports no creation time there; file systems
/// with coarse times (FAT and exFAT, whose inode numbers may follow the directory entry) widen
/// that tick.
public struct FileIdentity: Hashable, Sendable {
  /// A time as `stat` reports it: seconds since 1970 and nanoseconds.
  struct Time: Hashable, Sendable {
    let seconds: Int64
    let nanoseconds: Int64

    init(seconds: Int64, nanoseconds: Int64) {
      self.seconds = seconds
      self.nanoseconds = nanoseconds
    }

    fileprivate init(_ time: timespec) {
      seconds = Int64(time.tv_sec)
      nanoseconds = Int64(time.tv_nsec)
    }
  }

  let device: UInt64
  let inode: UInt64
  let size: Int64
  /// When the file's data or status last changed.
  let changed: Time
  /// When the file was created, where `stat` reports it; `nil` elsewhere.
  let born: Time?

  /// The identity of the regular file at `url` (a symbolic link is not followed), or `nil`
  /// when there is none or it is something else (a folder, a link).
  public init?(of url: URL) {
    guard case .file(let identity) = ConfirmedItem(at: url) else { return nil }
    self = identity
  }

  init(device: UInt64, inode: UInt64, size: Int64, changed: Time, born: Time?) {
    self.device = device
    self.inode = inode
    self.size = size
    self.changed = changed
    self.born = born
  }

  fileprivate init(_ status: stat) {
    #if canImport(Darwin)
      let changed = Time(status.st_ctimespec)
      let born: Time? = Time(status.st_birthtimespec)
    #else
      let changed = Time(status.st_ctim)
      let born: Time? = nil
    #endif
    self.init(
      device: UInt64(truncatingIfNeeded: status.st_dev),
      inode: UInt64(truncatingIfNeeded: status.st_ino), size: Int64(status.st_size),
      changed: changed, born: born)
  }
}

/// What was at the place chosen in a save panel when the user confirmed it there: the panel
/// asks whether to replace an existing item, so only an item noted at that moment is one the
/// user chose to replace.
public enum ConfirmedItem: Hashable, Sendable {
  /// Nothing, or nothing the app could see (a sandboxed app may not look into a folder before
  /// the panel returns): nothing is replaced.
  case nothing
  /// A regular file: it is replaced, while the place still names it, unchanged
  /// (``FileIdentity``).
  case file(FileIdentity)
  /// A folder, a symbolic link or another kind of item: it is never replaced.
  case notAFile

  /// What is at `url` now (a symbolic link is not followed).
  public init(at url: URL) {
    var status = stat()
    let found = url.withUnsafeFileSystemRepresentation { path in
      guard let path else { return false }
      return lstat(path, &status) == 0
    }
    if !found {
      self = .nothing
    } else if status.st_mode & S_IFMT == S_IFREG {
      self = .file(FileIdentity(status))
    } else {
      self = .notAFile
    }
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
        "\(name) was not saved: something with that name is in the folder that was not seen "
          + "there when the save was confirmed, and it was left as it is. Save again to choose "
          + "another name or to replace it.")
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
  func copy(
    _ item: AttachmentItem, with save: @escaping @Sendable (MessagePart, URL) async throws -> Void
  ) async throws -> URL {
    guard let root else {
      throw AttachmentFailure("Attachments cannot be opened here: the app has no folder for them.")
    }
    return try await FileWorkExecutor.run {
      let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
      try Self.makeOwnerOnlyFolder(root)
      try Self.makeOwnerOnlyFolder(folder)
      let file = folder.appendingPathComponent(item.name, isDirectory: false)
      try await save(item.part, file)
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
  /// Saves `item` at `file`. `replacing` is what was at `file` when the user confirmed the save
  /// panel: a regular file noted then is removed first, but only while `file` still names that
  /// very file. Anything else at `file` is never replaced: a folder or link confirmed in the
  /// panel is refused, and something that appeared later makes the engine's exclusive create
  /// fail.
  ///
  /// The engine writes the file under a temporary name and links it into place where the folder
  /// allows it; in the sandboxed app, where the save panel gives access to the chosen file only,
  /// it creates the file exclusively at its name. A replaced file is removed before the new one
  /// is written, so a failed write leaves neither.
  static func save(
    _ item: AttachmentItem, to file: URL, replacing: ConfirmedItem,
    with save: @escaping @Sendable (MessagePart, URL) async throws -> Void
  ) async throws(AttachmentFailure) {
    if replacing == .notAFile {
      throw AttachmentFailure(
        "\(item.name) was not saved: the item chosen to be replaced is a folder or a link, "
          + "which cannot be replaced by a file. Save again to choose another name.")
    }
    do {
      try await FileWorkExecutor.run {
        if case .file = replacing {
          switch ConfirmedItem(at: file) {
          case replacing:
            try removeFile(file)
          case .nothing:
            // Gone meanwhile: the new file is created where it was.
            break
          case .file, .notAFile:
            throw AttachmentFailure(
              "\(item.name) was not saved: the file chosen to be replaced was changed or "
                + "replaced in the meantime, and it was left as it is.")
          }
        }
        try await save(item.part, file)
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
