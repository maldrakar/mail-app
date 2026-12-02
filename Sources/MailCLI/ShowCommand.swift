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
    abstract: "Write a message's raw content, fetching it when it is not on this device.",
    discussion: """
      The message is named by its id, as `messages --json` prints it (and the ID column of \
      `messages`). Its raw content (RFC 5322, exactly as the server sent it, not decoded) is \
      written to standard output, or to a file with --output (`--output -` is standard \
      output). A message that is not stored on this device is fetched from the server and \
      stored.

      Raw mail can hold escape sequences from its sender, so it is not written to a terminal \
      unless --force is given: pipe it (`show ID | less`) or use --output. With --json, only \
      facts about the stored message are printed, never its content.

      Works while another process syncs (for example a sync with --watch).
      """)

  @OptionGroup var global: GlobalOptions

  @Argument(help: "The message's id, as `messages --json` prints it.")
  var message: String

  @Flag(help: "Write the raw message (the default, and the only format for now).")
  var raw = false

  @Option(
    help: ArgumentHelp(
      "Write the message to this file (created owner-only) instead of standard output; - is "
        + "standard output.",
      valueName: "file"))
  var output: String?

  @Flag(help: "Write the raw message to a terminal; with --output, replace an existing file.")
  var force = false

  mutating func validate() throws {
    guard Self.reference(message) != nil else {
      throw ValidationError("\"\(message)\" is not a message id printed by `messages`.")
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
    if !context.json, destination == nil, context.terminal.outputIsTerminal, !force {
      throw CLIError(
        .usage,
        "Standard output is a terminal, and a raw message can hold escape sequences from its "
          + "sender, so it is not written there. Pipe it (`\(AppIdentity.name) show \(id) | "
          + "less`), write it to a file with --output, or pass --force.")
    }
    if let destination, !force, OutputFile.exists(destination) {
      throw OutputFile.alreadyExists(destination)
    }

    // No lock: a process that does not sync may read bodies and fetch them on demand while
    // another one syncs (see docs/cli.md).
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
  private static func resolve(_ path: String, _ context: CommandContext) -> URL {
    let home = context.environment.homeDirectory.path
    let expanded = path.hasPrefix("~/") ? home + path.dropFirst() : path
    let base = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    return URL(fileURLWithPath: expanded, relativeTo: base).standardizedFileURL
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

/// A file written with `--output`: created owner-only (0600); an existing file is replaced
/// only when asked, and then atomically (a temporary file renamed over it).
enum OutputFile {
  /// Whether something exists at `url` (a link counts, whatever it points to).
  static func exists(_ url: URL) -> Bool {
    var info = stat()
    return lstat(url.path, &info) == 0
  }

  static func alreadyExists(_ url: URL) -> CLIError {
    CLIError(.alreadyExists, "\(url.path) already exists; pass --force to replace it.")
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
