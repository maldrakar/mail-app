import ArgumentParser
import Foundation
import MailEngine
import MailModel
import Synchronization

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

struct AttachmentCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "attachment",
    abstract: "List and save a message's attachments.",
    subcommands: [AttachmentListCommand.self, AttachmentSaveCommand.self])
}

/// An attachment as the client shows it: numbered from 1 in the order of the message.
struct AttachmentInfo: Encodable, Sendable {
  /// Its number, from 1.
  var index: Int
  /// Its file name as the sender gave it, exact; absent when it has none.
  var name: String?
  /// The name `attachment save` gives its file (``AttachmentName``).
  var saveAs: String
  /// Its media type, in lower case.
  var type: String
  /// Its decoded size in bytes, estimated from the encoded size.
  var size: Int

  /// The attachments of `message`, in its order.
  static func list(_ message: OpenedMessage) -> [AttachmentInfo] {
    let attachments = message.attachments
    let names = AttachmentName.names(attachments.map { ($0.fileName, $0.mediaType) })
    return attachments.enumerated().map { offset, part in
      AttachmentInfo(
        index: offset + 1, name: part.fileName, saveAs: names[offset], type: part.mediaType,
        size: part.estimatedSize)
    }
  }
}

// MARK: - list

struct AttachmentListCommand: RunnableCommand {
  static let configuration = CommandConfiguration(
    commandName: "list",
    abstract: "List a message's attachments, fetching the message when it is not on this device.",
    discussion: """
      The message is named by its id, as `messages --json` prints it. Each attachment is shown \
      with its number (for `attachment save`), the name it is saved under, its type and its \
      size (estimated before decoding). Parts that the HTML shows in place (images with a \
      Content-ID) are not listed.
      """)

  @OptionGroup var global: GlobalOptions

  @Argument(help: "The message's id, as `messages --json` prints it.")
  var message: String

  mutating func validate() throws {
    guard ShowCommand.reference(message) != nil else {
      throw ValidationError("\"\(message)\" is not a message id printed by `messages`.")
    }
  }

  struct Document: Encodable {
    var message: String
    var fetched: Bool
    var attachments: [AttachmentInfo]
  }

  func execute(_ context: CommandContext) async throws -> Int32 {
    guard let id = ShowCommand.reference(message) else { throw CLIError.usage("Not a message id.") }
    let found = try await NamedMessage.find(id, context)
    // Reading and writing are both interruptible (see ``Interruptible``).
    return try await Interruptible.run(context) {
      let read = try await found.read(context, remoteImages: .blocked)
      let attachments = AttachmentInfo.list(read.message)
      if context.json {
        context.printDocument(
          Document(
            message: id.description, fetched: read.progress.fetched, attachments: attachments))
        return ExitStatus.success
      }
      guard !attachments.isEmpty else {
        context.note("Message \(id) has no attachments.")
        return ExitStatus.success
      }
      var table = Table(columns: [
        .init(header: "#", alignRight: true), .init(header: "NAME", flexible: true, minimum: 12),
        .init(header: "TYPE", flexible: true, minimum: 10),
        .init(header: "SIZE", alignRight: true),
      ])
      for attachment in attachments {
        table.append([
          Cell(String(attachment.index)), Cell(attachment.saveAs), Cell(attachment.type),
          Cell(BodyText.size(Int64(attachment.size))),
        ])
      }
      context.printTable(table)
      return ExitStatus.success
    }
  }
}

// MARK: - save

struct AttachmentSaveCommand: RunnableCommand {
  static let configuration = CommandConfiguration(
    commandName: "save",
    abstract: "Save a message's attachments as files, fetching the message when it is not on this "
      + "device.",
    discussion: """
      Saves the attachment numbered INDEX (as `attachment list` shows it), or every one with \
      --all, into --directory (default: the current directory). Each file is owner-only \
      (0600), named after the attachment but made safe: never a path, never hidden, never \
      empty or reserved (see docs/cli.md); attachments of one message that would share a name \
      are numbered ("name (2).pdf"), and one without a name is called attachment-INDEX.

      An existing file is never replaced without --force, and then never through a symbolic \
      link: the link itself is replaced. Without --force, when any file to save exists, \
      nothing is saved.
      """)

  @OptionGroup var global: GlobalOptions

  @Argument(help: "The message's id, as `messages --json` prints it.")
  var message: String

  @Argument(help: "The attachment's number, as `attachment list` prints it.")
  var index: Int?

  @Flag(help: "Save every attachment of the message.")
  var all = false

  @Option(
    help: ArgumentHelp(
      "The directory to save into (default: the current directory).", valueName: "path"))
  var directory: String?

  @Flag(help: "Replace existing files (a symbolic link is replaced, never followed).")
  var force = false

  mutating func validate() throws {
    guard ShowCommand.reference(message) != nil else {
      throw ValidationError("\"\(message)\" is not a message id printed by `messages`.")
    }
    guard (index == nil) == all else {
      throw ValidationError("Give the number of one attachment, or --all (not both).")
    }
    if let index, index < 1 {
      throw ValidationError("Attachments are numbered from 1, as `attachment list` shows.")
    }
  }

  struct Saved: Encodable, Sendable {
    var index: Int
    var name: String?
    var saveAs: String
    var type: String
    /// The size of the file written, in bytes.
    var size: Int64
    var file: String
  }

  struct Document: Encodable {
    var message: String
    var directory: String
    var fetched: Bool
    var saved: [Saved]
  }

  /// The files one run saved so far, kept outside its interruptible work so that a failure can
  /// still report them.
  final class SavedFiles: Sendable {
    private let files = Mutex<[Saved]>([])

    var all: [Saved] { files.withLock { $0 } }

    func append(_ saved: Saved) {
      files.withLock { $0.append(saved) }
    }
  }

  /// The JSON error of a run that failed: the error, and the files saved before it (they stay).
  struct FailureDocument: Encodable {
    var error: JSONOutput.ErrorInfo
    var exitCode: Int32
    var saved: [Saved]
  }

  func execute(_ context: CommandContext) async throws -> Int32 {
    let saved = SavedFiles()
    do {
      return try await save(context, recording: saved)
    } catch {
      guard context.json else { throw error }
      let failure = CLIError.from(error)
      context.environment.errorOutput.write(
        JSONOutput.line(
          FailureDocument(
            error: JSONOutput.ErrorInfo(code: failure.code.rawValue, message: failure.message.raw),
            exitCode: failure.exitStatus, saved: saved.all)))
      return failure.exitStatus
    }
  }

  private func save(_ context: CommandContext, recording saved: SavedFiles) async throws -> Int32 {
    guard let id = ShowCommand.reference(message) else { throw CLIError.usage("Not a message id.") }
    let folder =
      directory.map { ShowCommand.resolve($0, context) }
      ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory),
      isDirectory.boolValue
    else {
      throw CLIError(.notFound, "\(folder.path) is not a directory.")
    }

    let found = try await NamedMessage.find(id, context)
    let (index, replacing) = (index, force)
    // Reading, saving and reporting are all interruptible (see ``Interruptible``).
    return try await Interruptible.run(context) {
      let read = try await found.read(context, remoteImages: .blocked)
      let attachments = read.message.attachments
      let infos = AttachmentInfo.list(read.message)
      let selected: [Int]
      if let index {
        guard index <= infos.count else {
          let count: HumanText =
            infos.count == 1 ? "1 attachment" : "\(infos.count) attachments"
          throw CLIError(
            .notFound,
            "Message \(id) has \(count); list them with `\(AppIdentity.name) attachment list "
              + "\(id)`.")
        }
        selected = [index - 1]
      } else {
        selected = Array(infos.indices)
      }
      if !replacing,
        let existing = selected.lazy.map({ folder.appendingPathComponent(infos[$0].saveAs) })
          .first(where: OutputFile.exists)
      {
        throw OutputFile.alreadyExists(existing)
      }

      let engine = read.engine
      let jobs = selected.map { offset in
        let part = attachments[offset]
        return SaveJob(info: infos[offset]) { try await engine.saveAttachment(part, to: $0) }
      }
      try await Self.saveAll(jobs, in: folder, replacing: replacing) { file in
        saved.append(file)
        if !context.json {
          context.printLine(
            "Saved attachment \(file.index) (\(BodyText.size(file.size))) to \(file.file).")
        }
      }
      let all = saved.all
      if context.json {
        context.printDocument(
          Document(
            message: id.description, directory: folder.path, fetched: read.progress.fetched,
            saved: all))
      } else if all.isEmpty {
        context.note("Message \(id) has no attachments.")
      }
      return ExitStatus.success
    }
  }

  /// An attachment to save.
  struct SaveJob: Sendable {
    var info: AttachmentInfo
    /// Writes the attachment to a new file at the URL, refusing an existing one.
    var write: @Sendable (URL) async throws -> Void
  }

  /// Saves each job into `folder` under its name (``AttachmentInfo/saveAs``), in order, and
  /// passes each file saved to `saved`.
  ///
  /// One call never replaces a file it saved itself: when a name leads to a file this call
  /// saved already (two names that the file system takes for one, by rules the names'
  /// comparison in ``AttachmentName`` does not know), the attachment is saved under the first
  /// numbered name, `name (2).pdf`, that leads to nothing.
  static func saveAll(
    _ jobs: [SaveJob], in folder: URL, replacing: Bool, saved: (Saved) -> Void
  ) async throws {
    var ours: Set<FileIdentity> = []
    for job in jobs {
      try Task.checkCancellation()
      var name = job.info.saveAs
      var number = 1
      if let found = FileIdentity.of(folder.appendingPathComponent(name)),
        ours.contains(found.identity)
      {
        repeat {
          number += 1
          name = AttachmentName.numbered(job.info.saveAs, number)
        } while OutputFile.exists(folder.appendingPathComponent(name))
      }
      let target = folder.appendingPathComponent(name)
      try await save(to: target, replacing: replacing && number == 1, job.write)
      let written = FileIdentity.of(target)
      if let written { ours.insert(written.identity) }
      let info = job.info
      saved(
        Saved(
          index: info.index, name: info.name, saveAs: name, type: info.type,
          size: written?.size ?? 0, file: target.path))
    }
  }

  /// Saves through `write` (which creates a new file, refusing an existing one) at `target`;
  /// when `replacing`, at a new hidden name in the same directory first, then renamed over
  /// `target`: `rename` replaces the directory entry, so a symbolic link at `target` is
  /// replaced, never followed, and a directory there is left alone.
  private static func save(
    to target: URL, replacing: Bool, _ write: (URL) async throws -> Void
  ) async throws {
    let file =
      replacing
      ? target.deletingLastPathComponent().appendingPathComponent(
        ".\(AppIdentity.name)-save-\(UUID().uuidString).tmp")
      : target
    do {
      try await write(file)
    } catch let error as AttachmentSaveError {
      switch error.kind {
      case .alreadyExists:
        throw OutputFile.alreadyExists(file)
      case .failed where error.code == ENOSPC:
        throw CLIError(.outOfSpace, "Cannot save \(target.path): the disk is full.")
      case .failed:
        throw CLIError(
          .failed, "Cannot save \(target.path): \(RawFile.Failure(code: error.code)).")
      }
    }
    guard replacing else { return }
    if rename(file.path, target.path) != 0 {
      let code = errno
      unlink(file.path)
      throw CLIError(.failed, "Cannot replace \(target.path): \(RawFile.Failure(code: code)).")
    }
  }
}

/// Which file a directory entry is (its device and inode), without following a link.
struct FileIdentity: Hashable, Sendable {
  var device: UInt64
  var inode: UInt64

  /// The file at `url` and its size; `nil` when there is none.
  static func of(_ url: URL) -> (identity: FileIdentity, size: Int64)? {
    var status = stat()
    guard lstat(url.path, &status) == 0 else { return nil }
    return (
      FileIdentity(
        device: UInt64(truncatingIfNeeded: status.st_dev),
        inode: UInt64(truncatingIfNeeded: status.st_ino)),
      Int64(status.st_size)
    )
  }
}

// MARK: - Names

/// The name an attachment is saved under. The sender chooses an attachment's name, so it is
/// made safe for any directory it is saved into: a single file name (never a path), never
/// hidden, never empty, `.` or `..`, never a name Windows reserves, at most ``maximumBytes``
/// bytes, without control characters, invisible characters or direction marks, and with the
/// characters other systems forbid replaced.
enum AttachmentName {
  /// The longest name, in UTF-8 bytes (file systems allow 255), numbered ones included.
  static let maximumBytes = 200

  /// The names of the attachments of one message, each made safe (``safe(_:index:mediaType:)``)
  /// and distinct: a name another attachment took already (as ``key(_:)`` compares them) gets
  /// a number, `name (2).pdf`.
  static func names(_ attachments: [(fileName: String?, mediaType: String)]) -> [String] {
    var taken: Set<String> = []
    return attachments.enumerated().map { offset, attachment in
      let base = safe(attachment.fileName, index: offset + 1, mediaType: attachment.mediaType)
      var name = base
      var number = 2
      while !taken.insert(key(name)).inserted {
        name = numbered(base, number)
        number += 1
      }
      return name
    }
  }

  /// `name` with a number before its extension, `name (2).pdf`, cut to stay within
  /// ``maximumBytes``.
  static func numbered(_ name: String, _ number: Int) -> String {
    let (stem, suffix) = split(name)
    let ending = " (\(number))" + suffix
    let cut = prefix(stem, bytes: maximumBytes - ending.utf8.count)
    return (cut.isEmpty ? "attachment" : cut) + ending
  }

  /// A safe name for an attachment called `fileName` (`nil` when it has none), number `index`.
  static func safe(_ fileName: String?, index: Int, mediaType: String) -> String {
    var scalars = String.UnicodeScalarView()
    for scalar in (fileName ?? "").unicodeScalars {
      switch scalar.value {
      case 0x2F, 0x5C:  // A path separator: only what follows the last one is kept.
        scalars.removeAll()
      case 0x00...0x1F, 0x7F...0x9F, 0x061C, 0x115F, 0x1160, 0x180E, 0x200B...0x200F,
        0x2028...0x202E, 0x2060...0x206F, 0x3164, 0xFEFF, 0xFFA0, 0xE0000...0xE0FFF:
        continue
      case _ where scalar.properties.isDefaultIgnorableCodePoint:
        // Invisible: soft hyphens, variation selectors, fillers and the like.
        continue
      case 0x22, 0x2A, 0x3A, 0x3C, 0x3E, 0x3F, 0x7C:  // " * : < > ? |
        scalars.append("_")
      default:
        scalars.append(scalar)
      }
    }
    var name = trimmed(String(scalars))
    guard !name.isEmpty else { return fallback(index: index, mediaType: mediaType) }
    if isReserved(name) { name = "_" + name }
    return shortened(name)
  }

  /// `name` without white space and dots at either end (no hidden file, no `.` or `..`).
  private static func trimmed(_ name: String) -> String {
    let scalars = Array(name.unicodeScalars)
    func trimmable(_ scalar: Unicode.Scalar) -> Bool {
      scalar == "." || scalar.properties.isWhitespace
    }
    guard let first = scalars.firstIndex(where: { !trimmable($0) }),
      let last = scalars.lastIndex(where: { !trimmable($0) })
    else { return "" }
    return String(String.UnicodeScalarView(scalars[first...last]))
  }

  /// Device names Windows reserves, with or without an extension.
  private static func isReserved(_ name: String) -> Bool {
    let stem = name.split(separator: ".", maxSplits: 1).first.map(String.init) ?? name
    let upper = stem.trimmingCharacters(in: .whitespaces).uppercased()
    if ["CON", "PRN", "AUX", "NUL"].contains(upper) { return true }
    guard upper.count == 4, upper.hasPrefix("COM") || upper.hasPrefix("LPT"),
      let digit = upper.last, ("1"..."9").contains(digit)
    else { return false }
    return true
  }

  /// `name` cut to ``maximumBytes``, its extension kept.
  private static func shortened(_ name: String) -> String {
    guard name.utf8.count > maximumBytes else { return name }
    let (stem, suffix) = split(name)
    let cut = prefix(stem, bytes: maximumBytes - suffix.utf8.count)
    return (cut.isEmpty ? "attachment" : cut) + suffix
  }

  /// The longest start of `text` of at most `bytes` UTF-8 bytes (whole scalars), without white
  /// space or dots at either end.
  private static func prefix(_ text: String, bytes limit: Int) -> String {
    var kept = String.UnicodeScalarView()
    var bytes = 0
    for scalar in text.unicodeScalars {
      bytes += UTF8.width(scalar)
      if bytes > limit { break }
      kept.append(scalar)
    }
    return trimmed(String(kept))
  }

  /// A name's stem and its extension with the dot (`""` when it has none, or one over 16
  /// bytes).
  private static func split(_ name: String) -> (stem: String, suffix: String) {
    guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return (name, "") }
    let suffix = String(name[dot...])
    guard suffix.utf8.count <= 17 else { return (name, "") }
    return (String(name[..<dot]), suffix)
  }

  /// What two names have in common when a file system may take them for one file.
  ///
  /// File systems that ignore case and Unicode form (APFS and HFS+ as macOS formats them by
  /// default, and those of Windows) compare names after folding case (APFS with full case
  /// folding: `ß` and `ss` are one name) and after canonical normalisation. This key is
  /// coarser: compatibility normalisation (NFKC, which also makes ligatures such as `ﬁ`,
  /// full-width and other compatibility forms their plain letters), then full case folding,
  /// approximated by upper-casing and lower-casing again (`ß` to `ss`, `ς` to `σ`, `ſ` to `s`,
  /// `µ` to `μ`, `ﬁ` to `fi`; dotless `ı` and `i` become one too), then NFKC again. Two names
  /// with different keys are thereby different on these file systems as far as their rules
  /// are known; ``AttachmentSaveCommand/saveAll(_:in:replacing:saved:)`` still never replaces a
  /// file it saved, whatever the file system's rules.
  static func key(_ name: String) -> String {
    name.precomposedStringWithCompatibilityMapping.uppercased().lowercased()
      .precomposedStringWithCompatibilityMapping
  }

  /// The name of an attachment without one: `attachment-INDEX`, with an extension for common
  /// types.
  private static func fallback(index: Int, mediaType: String) -> String {
    let extensions = [
      "application/pdf": ".pdf", "application/zip": ".zip", "image/png": ".png",
      "image/jpeg": ".jpg", "image/gif": ".gif", "text/plain": ".txt", "text/html": ".html",
      "text/calendar": ".ics", "message/rfc822": ".eml", "message/global": ".eml",
    ]
    return "attachment-\(index)\(extensions[mediaType] ?? "")"
  }
}
