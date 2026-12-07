import Foundation
import MailCredentials
import MailModel
import NIOCore
import NIOPosix
import Synchronization
import Testing

@testable import MailProviderIMAP

extension Trait where Self == TimeLimitTrait {
  /// The time limit of suites that talk to a scripted server: it is there to end a hang, not to
  /// measure speed. Swift Testing starts every test at once and counts each limit from the
  /// test's start, so on a busy runner a test can wait for a thread for most of the run while
  /// its limit counts. Five minutes stays far above such a wait (a whole test run takes about a
  /// minute) and still ends a hang. The same as `MailIMAPTests`' own.
  static var hangTimeLimit: Self { .timeLimit(.minutes(5)) }
}

/// A scripted IMAP server on 127.0.0.1 that serves one connection, so the provider can be tested
/// against exact server behaviour (a connection dropped halfway through a batch, a LOGOUT left
/// unanswered). A trimmed copy of `Tests/MailIMAPTests/ScriptedServer.swift`, which this test
/// target cannot import.
final class ScriptedIMAPServer: Sendable {
  let port: Int
  private let task = Mutex<Task<Void, any Error>?>(nil)

  private init(port: Int) {
    self.port = port
  }

  /// Starts listening and runs `script` for the first connection; the connection is closed when
  /// the script returns.
  static func start(_ script: @escaping @Sendable (ScriptedConnection) async throws -> Void)
    async throws -> ScriptedIMAPServer
  {
    try await start(connections: [script])
  }

  /// Starts listening and runs one script per connection, in the order the connections arrive;
  /// each connection is closed when its script returns.
  static func start(
    connections scripts: [@Sendable (ScriptedConnection) async throws -> Void]
  ) async throws -> ScriptedIMAPServer {
    let accepted = AcceptedConnections()
    let listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
      .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
      .bind(host: "127.0.0.1", port: 0) { channel in
        channel.eventLoop.makeCompletedFuture { try accepted.add(channel) }
      }
    let server = ScriptedIMAPServer(port: listener.channel.localAddress!.port!)
    let task = Task {
      do {
        try await listener.executeThenClose { connections in
          var remaining = scripts[...]
          for try await connection in connections {
            guard let connection, accepted.take(connection) else { continue }
            let script = remaining.popFirst()
            try await connection.executeThenClose { inbound, outbound in
              try await script?(ScriptedConnection(inbound: inbound, outbound: outbound))
            }
            if remaining.isEmpty { break }
          }
        }
      } catch {
        await accepted.closeTheRest()
        throw error
      }
      await accepted.closeTheRest()
    }
    server.task.withLock { $0 = task }
    return server
  }

  /// Waits for the script to end and rethrows its error. Cancelling the caller (as a test's time
  /// limit does) stops the script, so a script that waits forever fails its test at the time
  /// limit instead of hanging the whole test run.
  func result() async throws {
    let task = self.task.withLock { $0 }
    try await withTaskCancellationHandler {
      try await task?.value
    } onCancel: {
      task?.cancel()
    }
  }

  /// A provider for alice/secret on this server, over plaintext loopback.
  ///
  /// - Parameter maximumResponseSize: The IMAP layer's limit; 0 gives its smallest, 128 KiB.
  func provider(maximumResponseSize: Int = 1024 * 1024) async throws -> IMAPProvider {
    let account = AccountID()
    let store = InMemoryCredentialStore([account: .password("secret")])
    return IMAPProvider(
      accountID: account,
      server: ServerSettings(host: "127.0.0.1", port: port, security: .none, username: "alice"),
      credentialStore: store,
      options: IMAPProvider.Options(
        connectTimeout: .seconds(60), commandInactivityTimeout: .seconds(60),
        maximumResponseSize: maximumResponseSize))
  }
}

/// The connections the server accepted and no script has taken yet; a copy of the type in
/// `Tests/MailIMAPTests/ScriptedServer.swift`, which explains it. Unfinished connections that the
/// listener drops when the server stops would stop the process; these are finished and closed.
final class AcceptedConnections: Sendable {
  private let state = Mutex(State())

  private struct State {
    var waiting: [ObjectIdentifier: NIOAsyncChannel<ByteBuffer, ByteBuffer>] = [:]
    var closed = false
  }

  /// Wraps a new connection (on its event loop), or closes it and returns `nil` when the server
  /// has stopped.
  func add(_ channel: any Channel) throws -> NIOAsyncChannel<ByteBuffer, ByteBuffer>? {
    try state.withLock { state in
      guard !state.closed else {
        channel.close(promise: nil)
        return nil
      }
      let connection = try NIOAsyncChannel<ByteBuffer, ByteBuffer>(
        wrappingChannelSynchronously: channel)
      state.waiting[ObjectIdentifier(channel)] = connection
      return connection
    }
  }

  /// Hands a connection to a script; `false` when it was already closed.
  func take(_ connection: NIOAsyncChannel<ByteBuffer, ByteBuffer>) -> Bool {
    state.withLock { $0.waiting.removeValue(forKey: ObjectIdentifier(connection.channel)) != nil }
  }

  /// Finishes and closes every connection no script took, and those accepted from now on.
  func closeTheRest() async {
    let rest = state.withLock { state in
      state.closed = true
      defer { state.waiting.removeAll() }
      return Array(state.waiting.values)
    }
    for connection in rest {
      try? await connection.executeThenClose { _, _ in }
    }
  }
}

struct ScriptFailure: Error, CustomStringConvertible {
  var description: String
}

/// A one-shot signal between a test and a server script.
final class Signal: Sendable {
  private let stream: AsyncStream<Void>
  private let continuation: AsyncStream<Void>.Continuation

  init() {
    (stream, continuation) = AsyncStream.makeStream(of: Void.self)
  }

  func fire() {
    continuation.yield()
    continuation.finish()
  }

  func wait() async {
    for await _ in stream { return }
  }
}

/// The server side of one connection.
final class ScriptedConnection {
  private var inbound: NIOAsyncChannelInboundStream<ByteBuffer>.AsyncIterator
  private let outbound: NIOAsyncChannelOutboundWriter<ByteBuffer>
  private var buffer: [UInt8] = []

  init(
    inbound: NIOAsyncChannelInboundStream<ByteBuffer>,
    outbound: NIOAsyncChannelOutboundWriter<ByteBuffer>
  ) {
    self.inbound = inbound.makeAsyncIterator()
    self.outbound = outbound
  }

  /// Sends each line followed by CRLF.
  func send(_ lines: String...) async throws {
    try await outbound.write(ByteBuffer(string: lines.map { $0 + "\r\n" }.joined()))
  }

  /// Reads a command, checks that it (without its tag) starts with `expected`, and returns the
  /// tag.
  @discardableResult
  func expect(_ expected: String) async throws -> String {
    guard let line = try await readLine() else {
      throw ScriptFailure(description: "connection ended, expected \(expected)")
    }
    guard let space = line.firstIndex(of: " ") else {
      throw ScriptFailure(description: "not a command: \(line)")
    }
    guard line[line.index(after: space)...].hasPrefix(expected) else {
      throw ScriptFailure(description: "expected \(expected), got \(line)")
    }
    return String(line[..<space])
  }

  private func readLine() async throws -> String? {
    while true {
      if let end = buffer.firstIndex(of: UInt8(ascii: "\n")) {
        var line = Array(buffer[..<end])
        buffer.removeSubrange(...end)
        if line.last == UInt8(ascii: "\r") { line.removeLast() }
        return String(decoding: line, as: UTF8.self)
      }
      guard let chunk = try await inbound.next() else { return nil }
      buffer.append(contentsOf: chunk.readableBytesView)
    }
  }

  /// Reads a literal of `count` bytes made of whole lines, and the CRLF that ends its command;
  /// returns the literal.
  func readLiteral(_ count: Int) async throws -> [UInt8] {
    var received: [UInt8] = []
    while received.count < count {
      guard let line = try await readLine() else {
        throw ScriptFailure(description: "connection ended inside a literal")
      }
      received += Array(line.utf8) + [13, 10]
    }
    guard try await readLine() == "" else {
      throw ScriptFailure(description: "no CRLF after the literal")
    }
    return received
  }

  /// The next command's tag and text, or `nil` when the client closed the connection.
  func nextCommand() async -> (tag: String, text: String)? {
    guard let line = try? await readLine(), let space = line.firstIndex(of: " ") else {
      return nil
    }
    return (String(line[..<space]), String(line[line.index(after: space)...]))
  }

  // MARK: Common exchanges

  /// Greets, accepts LOGIN alice/secret and EXAMINE of INBOX with UIDs 1 to `count`.
  func openInbox(count: Int) async throws {
    try await signIn()
    try await answerExamine(count: count)
  }

  /// Greets and accepts LOGIN alice/secret, announcing `capabilities`.
  func signIn(capabilities: String = "IMAP4rev1") async throws {
    try await send("* OK [CAPABILITY \(capabilities)] scripted server ready")
    let login = try await expect("LOGIN \"alice\" \"secret\"")
    try await send("\(login) OK [CAPABILITY \(capabilities)] Logged in")
  }

  /// Answers EXAMINE INBOX with UIDs 1 to `count`.
  func answerExamine(count: Int) async throws {
    let tag = try await expect("EXAMINE \"INBOX\"")
    try await send(
      "* \(count) EXISTS", "* OK [UIDVALIDITY 42] UIDs valid",
      "* OK [UIDNEXT \(count + 1)] next", "\(tag) OK [READ-ONLY] done")
  }

  /// Answers the UID listing (`UID FETCH 1:* (UID)`, the server has no ESEARCH).
  func answerUIDListing(count: Int) async throws {
    let tag = try await expect("UID FETCH 1:* (UID)")
    for uid in 1...count { try await send("* \(uid) FETCH (UID \(uid))") }
    try await send("\(tag) OK done")
  }

  /// One FETCH response of a minimal header fetch.
  func sendMinimal(_ uid: Int) async throws {
    try await send(Self.minimalResponse(uid, flags: "\\Seen"))
  }

  static func minimalResponse(_ uid: Int, flags: String) -> String {
    "* \(uid) FETCH (UID \(uid) FLAGS (\(flags)) INTERNALDATE \"28-May-2026 12:00:00 +0000\" "
      + "RFC822.SIZE 100)"
  }

  /// One FETCH response of a full header fetch: subject "Message `uid`" and one To address.
  /// With `envelopeFirst`, ENVELOPE and BODYSTRUCTURE precede UID, as RFC 9051 allows: the IMAP
  /// layer then cannot name a message whose ENVELOPE or BODYSTRUCTURE it cannot take.
  /// `envelope` replaces the ENVELOPE (``oversizedEnvelope``, ``unreadableEnvelope``), and
  /// `structure` the one-part BODYSTRUCTURE.
  static func fullResponse(
    _ uid: Int, envelopeFirst: Bool = false, envelope: String? = nil, structure: String? = nil
  ) -> String {
    let envelope =
      "ENVELOPE "
      + (envelope
        ?? "(\"Thu, 28 May 2026 12:00:00 +0000\" \"Message \(uid)\" ((NIL NIL \"a\" \"x.test\")) "
        + "NIL NIL ((\"Recipient 0\" NIL \"r0\" \"example.test\")) NIL NIL NIL \"<m\(uid)@x.test>\")")
    let attributes =
      "UID \(uid) FLAGS () INTERNALDATE \"28-May-2026 12:00:00 +0000\" RFC822.SIZE 100"
    let body =
      "BODYSTRUCTURE "
      + (structure ?? "(\"TEXT\" \"PLAIN\" NIL NIL NIL \"7BIT\" 1 1 NIL NIL NIL NIL)")
    let tail = "BODY[HEADER.FIELDS (REFERENCES)] {2}\r\n\r\n)"
    let items =
      envelopeFirst
      ? "\(envelope) \(body) \(attributes)" : "\(attributes) \(envelope) \(body)"
    return "* \(uid) FETCH (\(items) \(tail)"
  }

  // MARK: Oversized and unreadable data
  //
  // The IMAP layer refuses a literal over its response size limit at the literal's `{N}`
  // header, before buffering or parsing any of it, so a literal is the cheapest element over the
  // limit; tests that need only that use one. An element that cannot be a literal (a flag or UID
  // list) is buffered and parsed again after each network read until it crosses the limit, at
  // a cost (in a debug build) that grows with its number of items: tests that need such an
  // element keep it as short as that allows, with few, long items.

  /// The smallest length of an element that is not a literal (a response line, or one
  /// attribute of a FETCH response) and is always over the smallest response size limit,
  /// 128 KiB. The IMAP layer checks the limit after each network read, which brings up to
  /// 64 KiB, so an element up to one read longer than the limit can still arrive whole.
  static let overTheSmallestLimit = 128 * 1024 + 64 * 1024 + 1

  /// A literal one byte over the smallest response size limit (128 KiB), with its content, so
  /// that an IMAP layer that took it would read on rather than wait for it.
  static let oversizedLiteral =
    "{\(128 * 1024 + 1)}\r\n" + String(repeating: "x", count: 128 * 1024 + 1)

  /// An ENVELOPE whose subject is ``oversizedLiteral``: too large for the smallest limit.
  static let oversizedEnvelope = "(NIL \(oversizedLiteral) NIL NIL NIL NIL NIL NIL NIL NIL)"

  /// An ENVELOPE the IMAP parser cannot read: inside a message's FETCH response, it makes the
  /// IMAP layer report that message's data as unreadable, at once and in a few bytes.
  static let unreadableEnvelope = "(garbage)"

  /// Flags with 3,025 keywords of 64 bytes (196,624 bytes): one element over the smallest limit.
  static let oversizedFlags = (0..<(overTheSmallestLimit / 65 + 1))
    .map { "$" + String(repeating: "k", count: 57) + "\(100_000 + $0)" }
    .joined(separator: " ")

  /// The items of a minimal and of a full header fetch, as the provider sends them (the server
  /// has no CONDSTORE, so no MODSEQ).
  static let minimalItems = "(UID FLAGS INTERNALDATE RFC822.SIZE)"
  static let fullItems =
    "(UID FLAGS INTERNALDATE RFC822.SIZE ENVELOPE BODYSTRUCTURE "
    + "BODY.PEEK[HEADER.FIELDS (\"References\")])"

  /// Serves INBOX with UIDs 1 to `count`: ``serveInbox(uids:answer:full:search:log:)``.
  @discardableResult
  func serveInbox(
    count: Int, answer: ([Int]) -> [Int] = { $0 },
    full: (Int) -> String = { ScriptedConnection.fullResponse($0) }
  ) async throws -> [String] {
    try await serveInbox(uids: Array(1...count), answer: answer, full: full)
  }

  /// Serves INBOX holding the messages `existing` (ascending UIDs) until LOGOUT or until the
  /// client closes the connection: answers EXAMINE, UID listings (`UID FETCH <set> (UID)`, and
  /// `UID SEARCH RETURN (ALL) ...`, which a client sends only to a server with ESEARCH), and
  /// minimal and full header fetches. `answer` gives the UIDs to send for the requested existing
  /// ones, in that order; it may reorder, repeat, or add UIDs that were not requested. Within
  /// one command, the first copy of a UID is sent with no flags and later copies with `\Seen`,
  /// so a test can tell which copy won. `full` gives a full fetch's response for a UID, and
  /// `minimal`, when set, a minimal fetch's.
  /// `search` gives the set an ESEARCH answer lists (by default the matching UIDs, compacted).
  /// Any other command fails the script. Returns the commands received, without tags, and adds
  /// them to `log`.
  @discardableResult
  func serveInbox(
    uids existing: [Int], answer: ([Int]) -> [Int] = { $0 },
    full: (Int) -> String = { ScriptedConnection.fullResponse($0) },
    minimal: ((Int) -> String)? = nil,
    search: ([Int]) -> String = { ScriptedConnection.compact($0) },
    log: CommandLog? = nil
  ) async throws -> [String] {
    var received: [String] = []
    let highest = existing.last ?? 0
    let searchPrefix = "UID SEARCH RETURN (ALL) "
    while let command = await nextCommand() {
      let (tag, text) = command
      received.append(text)
      log?.append(text)
      var lines: [String] = []
      if text == "EXAMINE \"INBOX\"" {
        lines = [
          "* \(existing.count) EXISTS", "* OK [UIDVALIDITY 42] UIDs valid",
          "* OK [UIDNEXT \(highest + 1)] next",
        ]
      } else if text == "LOGOUT" {
        try? await send("* BYE logging out", "\(tag) OK done")
        return received
      } else if text.hasPrefix(searchPrefix) {
        let key = text.dropFirst(searchPrefix.count)
        let matched: [Int]
        if key == "ALL" {
          matched = existing
        } else if key.hasPrefix("UID ") {
          matched = Self.uids(in: key.dropFirst(4), of: existing)
        } else {
          throw ScriptFailure(description: "unexpected \(text)")
        }
        let set = search(matched)
        lines = ["* ESEARCH (TAG \"\(tag)\") UID" + (set.isEmpty ? "" : " ALL \(set)")]
      } else if text.hasPrefix("UID FETCH ") {
        let words = text.split(separator: " ", maxSplits: 3)
        guard words.count == 4 else { throw ScriptFailure(description: "unexpected \(text)") }
        var copies: [Int: Int] = [:]
        for uid in answer(Self.uids(in: words[2], of: existing)) {
          let flags = copies[uid, default: 0] == 0 ? "" : "\\Seen"
          copies[uid, default: 0] += 1
          switch String(words[3]) {
          case "(UID)": lines.append("* \(uid) FETCH (UID \(uid))")
          case Self.minimalItems:
            lines.append(minimal?(uid) ?? Self.minimalResponse(uid, flags: flags))
          case Self.fullItems: lines.append(full(uid))
          default: throw ScriptFailure(description: "unexpected \(text)")
          }
        }
      } else {
        throw ScriptFailure(description: "unexpected \(text)")
      }
      lines.append("\(tag) OK done")
      // The client closes the connection when a response is too large; then stop serving.
      do {
        try await outbound.write(ByteBuffer(string: lines.map { $0 + "\r\n" }.joined()))
      } catch {
        return received
      }
    }
    return received
  }

  /// The UIDs of `existing` (ascending) in an IMAP UID set such as `1:3,7,9:*`. As in IMAP,
  /// `*` is the highest UID, so `N:*` holds it even when N is higher.
  static func uids(in set: Substring, of existing: [Int]) -> [Int] {
    let highest = existing.last ?? 0
    let parts = set.split(separator: ",").map { part -> ClosedRange<Int> in
      let bounds = part.split(separator: ":").map { $0 == "*" ? highest : Int($0) ?? 0 }
      return (bounds.min() ?? 0)...(bounds.max() ?? 0)
    }
    return existing.filter { uid in parts.contains { $0.contains(uid) } }
  }

  /// Ascending UIDs as an IMAP set: `1:3,7,9:12`.
  static func compact(_ uids: [Int]) -> String {
    var parts: [String] = []
    var index = 0
    while index < uids.count {
      var end = index
      while end + 1 < uids.count, uids[end + 1] == uids[end] + 1 { end += 1 }
      parts.append(end == index ? "\(uids[index])" : "\(uids[index]):\(uids[end])")
      index = end + 1
    }
    return parts.joined(separator: ",")
  }
}

/// The commands a scripted server received over all its connections, in order.
final class CommandLog: Sendable {
  private let commands = Mutex<[String]>([])

  func append(_ command: String) { commands.withLock { $0.append(command) } }

  var all: [String] { commands.withLock { $0 } }
}
