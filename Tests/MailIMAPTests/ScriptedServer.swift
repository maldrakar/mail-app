import Foundation
import NIOCore
import NIOPosix
import Synchronization
import Testing

@testable import MailIMAP

/// A scripted IMAP server on 127.0.0.1 that serves one connection, for unit tests of the client
/// against exact server bytes. The script runs in its own task; ``result()`` rethrows its error,
/// so a failed expectation in the script fails the test.
final class ScriptedServer: Sendable {
  let port: Int
  /// Bytes the script has handed to the socket so far (written means accepted by NIO, which
  /// stops accepting when the client stops reading).
  let bytesWritten = Atomic<Int>(0)
  private let task = Mutex<Task<Void, any Error>?>(nil)

  private init(port: Int) {
    self.port = port
  }

  /// Starts listening and runs `script` for the first connection.
  static func start(
    _ script: @escaping @Sendable (ServerSession) async throws -> Void
  ) async throws -> ScriptedServer {
    let listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
      .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
      .bind(host: "127.0.0.1", port: 0) { channel in
        channel.eventLoop.makeCompletedFuture {
          try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel)
        }
      }
    let server = ScriptedServer(port: listener.channel.localAddress!.port!)
    let task = Task {
      try await listener.executeThenClose { connections in
        for try await connection in connections {
          try await connection.executeThenClose { inbound, outbound in
            let session = ServerSession(inbound: inbound, outbound: outbound, server: server)
            do {
              try await script(session)
            } catch let error as ScriptError {
              // Reported here as well: the client usually fails first, with a closed connection.
              Issue.record("scripted server: \(error)")
              throw error
            }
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

  /// Stops the script (for scripts that stall on purpose).
  func stop() {
    task.withLock { $0?.cancel() }
  }

  /// A client configuration for this server with short timeouts.
  func configuration(
    inactivity: Duration = .seconds(5), connect: Duration = .seconds(5),
    maximumResponseSize: Int = 1024 * 1024
  ) -> IMAPConfiguration {
    IMAPConfiguration(
      host: "127.0.0.1", port: port, security: .plaintextLoopbackOnlyForTesting,
      connectTimeout: connect, commandInactivityTimeout: inactivity,
      maximumResponseSize: maximumResponseSize)
  }
}

struct ScriptError: Error, CustomStringConvertible {
  var description: String
}

/// The server side of one connection.
final class ServerSession {
  private var inbound: NIOAsyncChannelInboundStream<ByteBuffer>.AsyncIterator
  private let outbound: NIOAsyncChannelOutboundWriter<ByteBuffer>
  private let server: ScriptedServer
  private var buffer: [UInt8] = []

  init(
    inbound: NIOAsyncChannelInboundStream<ByteBuffer>,
    outbound: NIOAsyncChannelOutboundWriter<ByteBuffer>,
    server: ScriptedServer
  ) {
    self.inbound = inbound.makeAsyncIterator()
    self.outbound = outbound
    self.server = server
  }

  /// The port the client connected to.
  var localPort: Int { server.port }

  /// Sends text as is.
  func send(_ text: String) async throws {
    try await send(Array(text.utf8))
  }

  /// Sends bytes as is.
  func send(_ bytes: [UInt8]) async throws {
    try await outbound.write(ByteBuffer(bytes: bytes))
    server.bytesWritten.add(bytes.count, ordering: .relaxed)
  }

  /// Sends each line followed by CRLF.
  func send(lines: String...) async throws {
    try await send(lines.map { $0 + "\r\n" }.joined())
  }

  /// Sends the greeting with the given capabilities.
  func greet(_ capabilities: String = "IMAP4rev1 LITERAL+") async throws {
    try await send(lines: "* OK [CAPABILITY \(capabilities)] scripted server ready")
  }

  /// The next line from the client without its CRLF, or `nil` at the end of the connection.
  func readLine() async throws -> String? {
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

  /// Reads a command, checks that it (without its tag) equals `expected` (or starts with it when
  /// `prefix` is true), and returns the tag.
  @discardableResult
  func expect(_ expected: String, prefix: Bool = false) async throws -> String {
    guard let line = try await readLine() else {
      throw ScriptError(description: "connection ended, expected \(expected)")
    }
    guard let space = line.firstIndex(of: " ") else {
      throw ScriptError(description: "not a command: \(line)")
    }
    let command = String(line[line.index(after: space)...])
    guard prefix ? command.hasPrefix(expected) : command == expected else {
      throw ScriptError(description: "expected \(expected), got \(command)")
    }
    return String(line[..<space])
  }

  /// Reads lines until the connection ends (a reset by the client counts as the end).
  func drain() async throws {
    while (try? await readLine()) != nil {}
  }

  /// Answers LOGIN alice/secret with OK.
  func acceptLogin(capabilities: String = "IMAP4rev1 LITERAL+ ENABLE CONDSTORE QRESYNC")
    async throws
  {
    let tag = try await expect("LOGIN \"alice\" \"secret\"")
    try await send(lines: "\(tag) OK [CAPABILITY \(capabilities)] Logged in")
  }

  /// Answers EXAMINE of `mailbox` with a minimal selected state.
  func acceptExamine(_ mailbox: String = "INBOX", exists: Int = 3) async throws {
    let tag = try await expect("EXAMINE \"\(mailbox)\"", prefix: true)
    try await send(
      lines: "* \(exists) EXISTS", "* OK [UIDVALIDITY 42] UIDs valid", "* OK [UIDNEXT 100] next",
      "* OK [HIGHESTMODSEQ 500] modseq", "\(tag) OK [READ-ONLY] done")
  }
}
