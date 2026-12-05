import ArgumentParser
import Foundation
import MailEngine
import MailModel
import MailStore
import MailSync
import Synchronization

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

struct ShowCommand: RunnableCommand {
  static let configuration = CommandConfiguration(
    commandName: "show",
    abstract: "Show a message (its text, its sanitised HTML or its raw content), fetching it when "
      + "it is not on this device.",
    discussion: """
      The message is named by its id, as `messages --json` prints it (and the ID column of \
      `messages`). A message that is not stored on this device is fetched from the server and \
      stored. Showing a message changes nothing on it (it is not marked read).

      By default (--text) its headers, its text and its list of attachments are written, with \
      every control character and escape sequence of the sender removed: the plain-text body, \
      or the text of the HTML when it has none. --html writes the HTML sanitised as for the \
      app, with remote images removed unless --remote-images is given. --raw writes the raw \
      content (RFC 5322, exactly as the server sent it, not decoded). Either goes to standard \
      output, or to a file with --output (`--output -` is standard output).

      HTML and raw mail can hold escape sequences from the sender, so they are not written to \
      a terminal unless --force is given: pipe them (`show ID --raw | less`) or use --output. \
      With --json, --text and --html print a document with the message's headers, its text \
      or HTML and its attachments; --raw prints only facts about the stored message, never \
      its content.

      Works while another process syncs (for example a sync with --watch).
      """)

  /// What `show` writes.
  enum Format: String, EnumerableFlag {
    case text, html, raw

    static func help(for value: Format) -> ArgumentHelp? {
      switch value {
      case .text: "Write the headers, the text and the attachments, safe for a terminal (default)."
      case .html: "Write the HTML, sanitised (a whole document)."
      case .raw: "Write the raw message, exactly as stored."
      }
    }
  }

  @OptionGroup var global: GlobalOptions

  @Argument(help: "The message's id, as `messages --json` prints it.")
  var message: String

  @Flag var format: Format = .text

  @Flag(
    help: ArgumentHelp(
      "Keep the HTML's remote images (http and https) for this call; off by default. "
        + "Nothing is loaded: the HTML only keeps their addresses."))
  var remoteImages = false

  @Option(
    help: ArgumentHelp(
      "Write the message to this file (created owner-only) instead of standard output; - is "
        + "standard output.",
      valueName: "file"))
  var output: String?

  @Flag(help: "Write HTML or a raw message to a terminal; with --output, replace an existing file.")
  var force = false

  mutating func validate() throws {
    guard Self.reference(message) != nil else {
      throw ValidationError("\"\(message)\" is not a message id printed by `messages`.")
    }
    if remoteImages, format == .raw {
      throw ValidationError("--remote-images applies to the text and the HTML, not to --raw.")
    }
  }

  /// The message an id names: a positive integer, the store's own identifier.
  static func reference(_ text: String) -> MessageID? {
    guard let value = Int64(text), value > 0 else { return nil }
    return MessageID(rawValue: value)
  }

  struct Document: Encodable {
    /// The message's id (as given).
    var message: String
    var account: String
    var mailbox: String
    var uid: UInt32
    /// The size of the raw message in bytes.
    var size: Int64
    /// Where the body is stored (the store may delete it later, see docs/cli.md).
    var file: String
    /// Whether this command fetched it from the server.
    var fetched: Bool
    /// The file written with --output.
    var output: String?
  }

  private enum Outcome: Sendable {
    case done(Document)
    case interrupted
  }

  func execute(_ context: CommandContext) async throws -> Int32 {
    guard let id = Self.reference(message) else { throw CLIError.usage("Not a message id.") }
    if context.json, output == "-" {
      throw CLIError.usage(
        "--output - writes the message to standard output, where --json writes its document; "
          + "leave one of them out.")
    }
    let destination = output.flatMap { $0 == "-" ? nil : Self.resolve($0, context) }
    if format != .text, !context.json, destination == nil, context.terminal.outputIsTerminal,
      !force
    {
      let what: HumanText =
        format == .raw
        ? "a raw message can hold escape sequences from its sender"
        : "HTML holds the sender's characters as they are, escape sequences included"
      let flag = format == .raw ? " --raw" : " --html"
      throw CLIError(
        .usage,
        "Standard output is a terminal, and \(what), so it is not written there. Pipe it "
          + "(`\(AppIdentity.name) show \(id)\(flag) | less`), write it to a file with --output, "
          + "or pass --force.")
    }
    if let destination, !force, OutputFile.exists(destination) {
      throw OutputFile.alreadyExists(destination)
    }

    // No lock: a process that does not sync may read bodies and fetch them on demand while
    // another one syncs (see docs/cli.md).
    let found = try await NamedMessage.find(id, context)
    if format != .raw {
      return try await show(found, as: format, to: destination, context)
    }
    let (database, stored, account, mailbox) =
      (found.database, found.stored, found.account, found.mailbox)
    let store = try context.credentialStore()
    let engine = context.engine(database: database, store: store)
    let progress = FetchProgress(
      context: context, server: "\(account.incoming.host):\(account.incoming.port)",
      declared: stored.header.size)

    let interrupts = context.environment.interrupts()
    let outcome = try await withThrowingTaskGroup(of: Outcome?.self) { group in
      group.addTask {
        let (body, file) = try await Self.fetch(
          id, engine: engine, account: account, store: store, progress: progress,
          context: context)
        defer { try? file.close() }
        let source = RawFile.reader(file.fileDescriptor)
        if let destination {
          try OutputFile.write(to: destination, replacing: force, from: source)
        } else if !context.json {
          try RawFile.copy(from: source) { chunk in
            do {
              try context.environment.rawOutput.write(bytes: chunk)
            } catch {
              throw CLIError(.failed, "Could not write the message: \(error).")
            }
          }
        }
        progress.finish(size: body.size)
        return .done(
          Document(
            message: id.description, account: account.id.description, mailbox: mailbox,
            uid: stored.header.uid, size: body.size, file: body.fileURL.path,
            fetched: progress.fetched, output: destination?.path))
      }
      group.addTask {
        for await _ in interrupts { return .interrupted }
        return nil
      }
      while let next = try await group.next() {
        if let next {
          group.cancelAll()
          return next
        }
      }
      return Outcome.interrupted
    }
    switch outcome {
    case .interrupted:
      throw CLIError(.interrupted, "Interrupted.")
    case .done(let document):
      if context.json {
        context.printDocument(document)
      } else if let destination = document.output {
        context.printLine(
          "Wrote message \(id) (\(BodyText.size(document.size))) to \(destination).")
      }
      return ExitStatus.success
    }
  }

  /// The message's body, opened: from the store, or fetched now. A body the store deleted
  /// between returning it and its opening (another process evicted it) is asked for again.
  ///
  /// The store records an opened or fetched body in the database. While another process (a
  /// sync) writes, that write waits for it (SQLite's busy timeout,
  /// ``MailStore/MailDatabase/busyTimeout``); only a write still waiting after that fails.
  private static func fetch(
    _ id: MessageID, engine: MailEngine, account: Account, store: ObservedCredentialStore,
    progress: FetchProgress, context: CommandContext
  ) async throws -> (MessageBody, FileHandle) {
    var askedAgain = false
    while true {
      let body: MessageBody
      do {
        body = try await engine.body(of: id) { progress.report($0) }
      } catch let error as BodyFetchError where error.storeBusy {
        if progress.fetched {
          throw CLIError.storeBusy(
            "The message was fetched from \(account.incoming.host):\(account.incoming.port) "
              + "but could not be stored")
        }
        throw CLIError.storeBusy("The message could not be read")
      } catch let error as BodyFetchError {
        throw CLIError.body(error, account: account, store: store)
      }
      do {
        return (body, try body.openForReading())
      } catch let error as BodyReadError where error.kind == .gone && !askedAgain {
        askedAgain = true
      } catch {
        throw CLIError(.store, "The stored message could not be read: \(error).")
      }
    }
  }

  /// A path given on the command line, relative to the current directory.
  static func resolve(_ path: String, _ context: CommandContext) -> URL {
    let home = context.environment.homeDirectory.path
    let expanded = path.hasPrefix("~/") ? home + path.dropFirst() : path
    let base = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    return URL(fileURLWithPath: expanded, relativeTo: base).standardizedFileURL
  }
}

// MARK: - Text and HTML

extension ShowCommand {
  /// The document of `show --json` with --text or --html: the facts of the raw document, the
  /// message's headers, its text or HTML, and its attachments.
  struct ReadingDocument: Encodable {
    var message: String
    var account: String
    var mailbox: String
    var uid: UInt32
    var size: Int64
    var file: String
    var fetched: Bool
    var output: String?
    /// `text` or `html`.
    var format: String
    var subject: String?
    var from: [JSONOutput.Address]
    var to: [JSONOutput.Address]
    var cc: [JSONOutput.Address]
    /// The Date header; `null` when absent or unreadable.
    var date: Date?
    /// With --text: the message's text, exact; absent when it has none.
    var text: String?
    /// With --html: the sanitised HTML document.
    var html: String?
    /// `blocked` or `allowed`.
    var remoteImages: String
    /// How many remote images the sanitiser removed.
    var blockedRemoteImages: Int
    var attachments: [AttachmentInfo]
  }

  /// Shows `found` as text or HTML.
  fileprivate func show(
    _ found: NamedMessage, as format: Format, to destination: URL?, _ context: CommandContext
  ) async throws -> Int32 {
    let (remoteImages, force) = (remoteImages, force)
    // Reading and writing are both interruptible (see ``Interruptible``).
    return try await Interruptible.run(context) {
      let read = try await found.read(context, remoteImages: remoteImages ? .allowed : .blocked)
      let (opened, progress) = (read.message, read.progress)
      let text = format == .text ? ReadableText.text(of: opened) : nil
      let html = format == .html ? ReadableText.html(of: opened) : nil
      let blocked: Int =
        if case .html(let sanitized) = opened.display { sanitized.blockedRemoteImages } else { 0 }
      let view = format == .text ? Self.view(of: opened, text: text, context) : ""
      let bytes = Array(html?.utf8 ?? (view.shown + "\n").utf8)
      if let destination {
        try OutputFile.write(to: destination, replacing: force, bytes: bytes)
      } else if !context.json {
        if format == .text {
          context.printLine(view)
        } else {
          do {
            try bytes.withUnsafeBytes { try context.environment.rawOutput.write(bytes: $0) }
          } catch {
            throw CLIError(.failed, "Could not write the message: \(error).")
          }
        }
      }

      let content = opened.content
      if context.json {
        context.printDocument(
          ReadingDocument(
            message: found.id.description, account: found.account.id.description,
            mailbox: found.mailbox, uid: found.stored.header.uid, size: opened.body.size,
            file: opened.body.fileURL.path, fetched: progress.fetched,
            output: destination?.path, format: format.rawValue, subject: content.subject,
            from: content.from.map(JSONOutput.Address.init),
            to: content.to.map(JSONOutput.Address.init),
            cc: content.cc.map(JSONOutput.Address.init), date: content.date, text: text,
            html: html, remoteImages: remoteImages ? "allowed" : "blocked",
            blockedRemoteImages: blocked, attachments: AttachmentInfo.list(opened)))
        return ExitStatus.success
      }
      if let destination {
        let what = format == .text ? "text" : "HTML"
        context.printLine(
          "Wrote the \(what) of message \(found.id) (\(BodyText.size(Int64(bytes.count)))) to "
            + "\(destination.path).")
      }
      if format == .html, blocked > 0 {
        context.note(
          "\(blocked) remote \(blocked == 1 ? "image was" : "images were") removed; pass "
            + "--remote-images to keep \(blocked == 1 ? "it" : "them").")
      }
      return ExitStatus.success
    }
  }

  /// The message for people: its headers, a blank line, its text, and its attachments.
  static func view(of message: OpenedMessage, text: String?, _ context: CommandContext)
    -> HumanText
  {
    let content = message.content
    func addresses(_ list: [EmailAddress]) -> String {
      list.map { address in
        guard let name = address.name, !name.isEmpty else { return address.address }
        return "\(name) <\(address.address)>"
      }.joined(separator: ", ")
    }
    var view: HumanText = ""
    for (label, list): (HumanText, [EmailAddress]) in [
      ("From", content.from), ("To", content.to), ("Cc", content.cc),
    ] where !list.isEmpty {
      view = view + "\(label): \(addresses(list))\n"
    }
    if let date = content.date { view = view + "Date: \(context.formatDate(date))\n" }
    view = view + "Subject: \(content.subject ?? "(no subject)")\n\n"
    if let text, !text.isEmpty {
      view = view + "\(lines: text)"
    } else {
      view = view + "(This message has no text.)"
    }
    let attachments = AttachmentInfo.list(message)
    if !attachments.isEmpty {
      view =
        view + "\n\nAttachments (save them with `\(AppIdentity.name) attachment save "
        + "\(message.id) INDEX` or `--all`):"
      for attachment in attachments {
        view =
          view
          + "\n  \(attachment.index). \(attachment.saveAs) (\(attachment.type), "
          + "\(BodyText.size(Int64(attachment.size))))"
      }
    }
    return view
  }
}

/// A stored message named on the command line, with its account and the path of its mailbox.
struct NamedMessage: Sendable {
  let id: MessageID
  let database: MailDatabase
  let stored: Message
  let account: Account
  let mailbox: String

  /// The message with `id`; fails with `notFound` when the store has none.
  static func find(_ id: MessageID, _ context: CommandContext) async throws -> NamedMessage {
    let database = try await context.openDatabase()
    guard let stored = try await database.message(id),
      let account = try await database.accounts().first(where: { $0.id == stored.accountID })
    else {
      throw CLIError(
        .notFound,
        "No message has the id \(id). List messages with `\(AppIdentity.name) messages` (the ID "
          + "column) or `\(AppIdentity.name) messages --json` (id).")
    }
    let mailbox =
      try await database.mailboxes(of: account.id).first { $0.id == stored.mailboxID }?.mailbox
      .path ?? ""
    return NamedMessage(
      id: id, database: database, stored: stored, account: account, mailbox: mailbox)
  }

  /// Reads the message through the engine (``MailEngine/readMessage(_:remoteImages:options:progress:)``),
  /// fetching its body when it is not stored; a fetch is reported on standard error. Call it
  /// inside ``Interruptible/run(_:_:)``, with everything the command writes after it.
  func read(_ context: CommandContext, remoteImages: RemoteImageChoice) async throws
    -> ReadMessage
  {
    let store = try context.credentialStore()
    let engine = context.engine(database: database, store: store)
    let progress = FetchProgress(
      context: context, server: "\(account.incoming.host):\(account.incoming.port)",
      declared: stored.header.size)
    let (id, account) = (id, account)
    let opened: OpenedMessage
    do {
      opened = try await engine.readMessage(
        id, remoteImages: remoteImages,
        options: MessageReadingOptions(additionalCharsets: context.environment.additionalCharsets)
      ) {
        progress.report($0)
      }
    } catch let error as BodyFetchError where error.storeBusy {
      if progress.fetched {
        throw CLIError.storeBusy(
          "The message was fetched from \(account.incoming.host):\(account.incoming.port) "
            + "but could not be stored")
      }
      throw CLIError.storeBusy("The message could not be read")
    } catch let error as BodyFetchError {
      throw CLIError.body(error, account: account, store: store)
    } catch let error as BodyReadError {
      throw CLIError(.store, "The stored message could not be read: \(error).")
    }
    progress.finish(size: opened.body.size)
    return ReadMessage(message: opened, progress: progress, engine: engine)
  }
}

/// A message read through the engine, with how it was read.
struct ReadMessage: Sendable {
  let message: OpenedMessage
  /// Whether it was fetched.
  let progress: FetchProgress
  /// The engine that read it (to save its attachments).
  let engine: MailEngine
}

/// Work that SIGINT or SIGTERM stops: it is cancelled, and `interrupted` is thrown.
///
/// Listening for the signals makes the process ignore them until it ends (see
/// ``Signals/interrupts()``), so a command puts everything that may take time or block (reading,
/// fetching, writing its output to a pipe that may be full or to a file) inside one call.
enum Interruptible {
  private enum Outcome<Value: Sendable>: Sendable {
    case done(Value)
    case interrupted
  }

  static func run<Value: Sendable>(
    _ context: CommandContext, _ work: @escaping @Sendable () async throws -> Value
  ) async throws -> Value {
    let interrupts = context.environment.interrupts()
    let outcome = try await withThrowingTaskGroup(of: Outcome<Value>?.self) { group in
      group.addTask { .done(try await work()) }
      group.addTask {
        for await _ in interrupts { return .interrupted }
        return nil
      }
      while let next = try await group.next() {
        if let next {
          group.cancelAll()
          return next
        }
      }
      return Outcome<Value>.interrupted
    }
    switch outcome {
    case .done(let value): return value
    case .interrupted: throw CLIError(.interrupted, "Interrupted.")
    }
  }
}

/// Reports an on-demand fetch on standard error, for people: a line when it starts, then at
/// most one a second.
final class FetchProgress: Sendable {
  private struct State {
    var started = false
    var lastLine: Date?
  }

  private let context: CommandContext
  private let server: String
  private let declared: Int64?
  private let state = Mutex(State())

  init(context: CommandContext, server: String, declared: Int64?) {
    self.context = context
    self.server = server
    self.declared = declared
  }

  /// Whether the body was fetched from the server.
  var fetched: Bool { state.withLock { $0.started } }

  func report(_ progress: BodyProgress) {
    let now = context.environment.clock.now
    let (first, line) = state.withLock { state -> (Bool, Bool) in
      if !state.started {
        state.started = true
        state.lastLine = now
        return (true, false)
      }
      guard let last = state.lastLine, now.timeIntervalSince(last) >= 1 else {
        return (false, false)
      }
      state.lastLine = now
      return (false, true)
    }
    if first {
      let size = declared.map { " (\(BodyText.size($0)))" } ?? ""
      context.note("Fetching the message from \(server)\(size)...")
    } else if line {
      let of = progress.expectedBytes.map { " of \(BodyText.size($0))" } ?? ""
      context.note("  \(BodyText.size(progress.receivedBytes))\(of)")
    }
  }

  func finish(size: Int64) {
    if fetched { context.note("Fetched \(BodyText.size(size)).") }
  }
}

/// A file written with `--output`: created owner-only (0600) and, on macOS, quarantined
/// (``Quarantine``); an existing file is replaced only when asked, and then atomically (a
/// temporary file renamed over it).
enum OutputFile {
  /// Whether something exists at `url` (a link counts, whatever it points to).
  static func exists(_ url: URL) -> Bool {
    var info = stat()
    return lstat(url.path, &info) == 0
  }

  static func alreadyExists(_ url: URL) -> CLIError {
    CLIError(.alreadyExists, "\(url.path) already exists; pass --force to replace it.")
  }

  /// Writes `bytes` to a new file at `url` (see ``write(to:replacing:from:)``).
  static func write(to url: URL, replacing: Bool, bytes: [UInt8]) throws {
    var offset = 0
    try write(to: url, replacing: replacing) { buffer in
      let count = min(buffer.count, bytes.count - offset)
      guard count > 0 else { return 0 }
      bytes.withUnsafeBytes { source in
        buffer.copyMemory(from: UnsafeRawBufferPointer(rebasing: source[offset..<offset + count]))
      }
      offset += count
      return count
    }
  }

  /// Copies what `source` reads (see ``RawFile/copy(from:to:)``) into a new file at `url`.
  /// Whatever this created is deleted when it fails or is cancelled, and a file it was to
  /// replace is then left as it was.
  static func write(
    to url: URL, replacing: Bool, from source: (UnsafeMutableRawBufferPointer) throws -> Int
  ) throws {
    let target = url.path
    let written =
      replacing
      ? url.deletingLastPathComponent().appendingPathComponent(
        ".\(url.lastPathComponent).\(UUID().uuidString.prefix(8)).tmp"
      ).path
      : target
    let descriptor = open(written, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else {
      let code = errno
      if code == EEXIST { throw alreadyExists(url) }
      throw CLIError(.failed, "Cannot create \(written): \(RawFile.Failure(code: code)).")
    }
    var isOpen = true
    do {
      // The mode asked for is reduced by the umask; set it exactly.
      guard fchmod(descriptor, 0o600) == 0 else {
        throw CLIError(.failed, "Cannot protect \(written): \(RawFile.Failure(code: errno)).")
      }
      // Whatever the format, it is the sender's content (see ``Quarantine``).
      do {
        try Quarantine.mark(descriptor)
      } catch let failure as Quarantine.Failure {
        throw Quarantine.error(failure, saving: target)
      }
      try RawFile.copy(from: source) { chunk in
        do {
          try RawFile.writeAll(descriptor, chunk)
        } catch {
          throw CLIError(.failed, "Cannot write \(written): \(error).")
        }
      }
      guard fsync(descriptor) == 0 else {
        throw CLIError(.failed, "Cannot write \(written): \(RawFile.Failure(code: errno)).")
      }
      isOpen = false
      guard close(descriptor) == 0 else {
        throw CLIError(.failed, "Cannot write \(written): \(RawFile.Failure(code: errno)).")
      }
      if replacing, rename(written, target) != 0 {
        throw CLIError(.failed, "Cannot replace \(target): \(RawFile.Failure(code: errno)).")
      }
    } catch {
      if isOpen { close(descriptor) }
      unlink(written)
      throw error
    }
  }
}

/// Copying raw bytes between file descriptors, through one buffer that is reused: a message of
/// any size takes the same small memory. (Reading through `FileHandle` would leave every chunk
/// to the autorelease pool on Apple platforms until the copy ends: the whole message.)
enum RawFile {
  /// The size of the buffer, in bytes.
  static let chunkSize = 64 * 1_024

  /// A system call's failure.
  struct Failure: Error, CustomStringConvertible {
    var code: Int32
    var description: String { String(cString: strerror(code)) }
  }

  /// Copies everything `source` reads to `sink`, a chunk at a time, until `source` returns 0.
  /// `source` fills the buffer it is given and returns how many bytes it put there; `sink`
  /// gets those bytes and must not keep the buffer. Stops at cancellation.
  static func copy(
    from source: (UnsafeMutableRawBufferPointer) throws -> Int,
    to sink: (UnsafeRawBufferPointer) throws -> Void
  ) throws {
    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: chunkSize, alignment: 1)
    defer { buffer.deallocate() }
    while true {
      try Task.checkCancellation()
      let count = try source(buffer)
      guard count > 0 else { return }
      try sink(UnsafeRawBufferPointer(rebasing: buffer[0..<count]))
    }
  }

  /// A source for ``copy(from:to:)`` that reads the stored message open as `descriptor`.
  static func reader(_ descriptor: Int32) -> (UnsafeMutableRawBufferPointer) throws -> Int {
    { buffer in
      while true {
        let count = read(descriptor, buffer.baseAddress, buffer.count)
        if count >= 0 { return count }
        let code = errno
        if code == EINTR { continue }
        throw CLIError(.store, "The stored message could not be read: \(Failure(code: code)).")
      }
    }
  }

  /// Writes all of `bytes` to `descriptor`.
  ///
  /// - Throws: ``Failure``.
  static func writeAll(_ descriptor: Int32, _ bytes: UnsafeRawBufferPointer) throws {
    var offset = 0
    while offset < bytes.count {
      let count = write(descriptor, bytes.baseAddress! + offset, bytes.count - offset)
      if count < 0 {
        let code = errno
        if code == EINTR { continue }
        throw Failure(code: code)
      }
      offset += count
    }
  }
}
