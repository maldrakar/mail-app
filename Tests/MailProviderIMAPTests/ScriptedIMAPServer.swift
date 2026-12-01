import Foundation
import MailCredentials
import MailModel
import NIOCore
import NIOPosix
import Synchronization
import Testing

@testable import MailProviderIMAP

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
    let listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
      .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
      .bind(host: "127.0.0.1", port: 0) { channel in
        channel.eventLoop.makeCompletedFuture {
          try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel)
        }
      }
    let server = ScriptedIMAPServer(port: listener.channel.localAddress!.port!)
    let task = Task {
      try await listener.executeThenClose { connections in
        for try await connection in connections {
          try await connection.executeThenClose { inbound, outbound in
            try await script(ScriptedConnection(inbound: inbound, outbound: outbound))
          }
          break
        }
      }
    }
    server.task.withLock { $0 = task }
    return server
  }

  /// Waits for the script to end and rethrows its error.
  func result() async throws {
    let task = self.task.withLock { $0 }
    try await task?.value
  }

  /// A provider for alice/secret on this server, over plaintext loopback.
  func provider() async throws -> IMAPProvider {
    let account = AccountID()
    let store = InMemoryCredentialStore([account: .password("secret")])
    return IMAPProvider(
      accountID: account,
      server: ServerSettings(host: "127.0.0.1", port: port, security: .none, username: "alice"),
      credentialStore: store,
      options: IMAPProvider.Options(
        connectTimeout: .seconds(60), commandInactivityTimeout: .seconds(60)))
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

  // MARK: Common exchanges

  /// Greets, accepts LOGIN alice/secret and EXAMINE of INBOX with UIDs 1 to `count`.
  func openInbox(count: Int) async throws {
    try await send("* OK [CAPABILITY IMAP4rev1] scripted server ready")
    let login = try await expect("LOGIN \"alice\" \"secret\"")
    try await send("\(login) OK [CAPABILITY IMAP4rev1] Logged in")
    try await answerExamine(count: count)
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
    try await send(
      "* \(uid) FETCH (UID \(uid) FLAGS (\\Seen) INTERNALDATE \"28-May-2026 12:00:00 +0000\" "
        + "RFC822.SIZE 100)")
  }
}
