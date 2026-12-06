import Foundation
import MailTransport
import MailTransportTestSupport
import NIOCore
import NIOPosix
import NIOSSL
import NIOTLS
import Synchronization
import Testing

@testable import MailSMTP

extension Trait where Self == TimeLimitTrait {
  /// The time limit of suites that talk to a scripted server: it ends a hang, it does not
  /// measure speed (see the IMAP tests' `hangTimeLimit` for why it is this long).
  static var hangTimeLimit: Self { .timeLimit(.minutes(5)) }
}

/// A scripted SMTP server on 127.0.0.1 that serves one connection, for unit tests of the client
/// against exact server bytes. The script runs in its own task; ``result()`` rethrows its error,
/// so a failed expectation in the script fails the test.
///
/// Unlike the IMAP tests' server, it does not wrap connections in `NIOAsyncChannel`: it must put
/// TLS into a connection in place (STARTTLS), pause reading (so the client meets back-pressure),
/// and record what arrived before TLS.
final class SMTPScriptedServer: Sendable {
  let port: Int
  private let listener: any Channel
  private let task = Mutex<Task<Void, any Error>?>(nil)

  private init(port: Int, listener: any Channel) {
    self.port = port
    self.listener = listener
  }

  /// Starts listening and runs `script` for the first connection, over implicit TLS when `tls`
  /// is given.
  ///
  /// `receiveBufferSize` sets SO_RCVBUF on the listening and the accepted socket, so a script
  /// that stops reading holds the client back after a known, small number of bytes on every
  /// platform.
  ///
  /// `readSize` makes the server read at most that many bytes from the socket per read event, so
  /// the client's channel drains in small pieces while the script reads.
  static func start(
    tls: NIOSSLContext? = nil, receiveBufferSize: Int? = nil, readSize: Int? = nil,
    _ script: @escaping @Sendable (SMTPServerSession) async throws -> Void
  ) async throws -> SMTPScriptedServer {
    let (connections, continuation) = AsyncStream.makeStream(of: AcceptedConnection.self)
    var bootstrap = ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
      .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
    if let readSize {
      bootstrap = bootstrap.childChannelOption(
        ChannelOptions.recvAllocator, value: FixedSizeRecvByteBufferAllocator(capacity: readSize)
      ).childChannelOption(ChannelOptions.maxMessagesPerRead, value: 1)
    }
    if let receiveBufferSize {
      // Set before listening, so the window the accepted socket announces is small from the
      // start.
      bootstrap = bootstrap.serverChannelOption(
        ChannelOptions.socketOption(.so_rcvbuf), value: .init(receiveBufferSize))
    }
    let listener =
      try await bootstrap
      .childChannelInitializer { channel in
        channel.eventLoop.makeCompletedFuture {
          let recorder = RawRecorder()
          let handler = ServerConnectionHandler()
          if let receiveBufferSize {
            try channel.syncOptions?.setOption(
              ChannelOptions.socketOption(.so_rcvbuf), value: .init(receiveBufferSize))
          }
          let operations = channel.pipeline.syncOperations
          try operations.addHandler(recorder)
          if let tls {
            try operations.addHandler(NIOSSLServerHandler(context: tls))
            handler.tlsActive = true
          }
          try operations.addHandler(handler)
          continuation.yield(
            AcceptedConnection(
              channel: channel,
              recorder: NIOLoopBound(recorder, eventLoop: channel.eventLoop),
              handler: NIOLoopBound(handler, eventLoop: channel.eventLoop),
              inbound: handler.inbound, handshake: handler.handshake))
        }
      }
      .bind(host: "127.0.0.1", port: 0).get()
    let server = SMTPScriptedServer(port: listener.localAddress!.port!, listener: listener)
    let task = Task {
      defer { listener.close(promise: nil) }
      var iterator = connections.makeAsyncIterator()
      guard let connection = await iterator.next() else { return }
      defer { connection.channel.close(promise: nil) }
      let session = SMTPServerSession(connection)
      do {
        try await script(session)
      } catch let error as ScriptError {
        Issue.record("scripted server: \(error)")
        throw error
      }
    }
    server.task.withLock { $0 = task }
    return server
  }

  /// Waits for the script to end and rethrows its error; cancelling the caller stops the script.
  func result() async throws {
    let task = self.task.withLock { $0 }
    try await withTaskCancellationHandler {
      try await task?.value
    } onCancel: {
      task?.cancel()
    }
  }

  /// Stops the script and the listener.
  func stop() {
    task.withLock { $0?.cancel() }
    listener.close(promise: nil)
  }

  /// A plaintext client configuration for this server.
  func configuration(
    security: SMTPConfiguration.Security = .plaintextLoopbackOnlyForTesting
  ) -> SMTPConfiguration {
    SMTPConfiguration(host: "127.0.0.1", port: port, security: security)
  }

  /// A client for this server on `clock`.
  func client(
    clock: ManualClock = ManualClock(), probe: SMTPProbe? = nil,
    security: SMTPConfiguration.Security = .plaintextLoopbackOnlyForTesting,
    chunkSize: Int = 64 * 1024
  ) -> SMTPClient {
    SMTPClient(
      configuration: configuration(security: security), clock: clock.timeoutClock, probe: probe,
      chunkSize: chunkSize)
  }
}

struct AcceptedConnection: Sendable {
  var channel: any Channel
  var recorder: NIOLoopBound<RawRecorder>
  var handler: NIOLoopBound<ServerConnectionHandler>
  var inbound: AsyncThrowingStream<ByteBuffer, any Error>
  var handshake: Gate
}

struct ScriptError: Error, CustomStringConvertible {
  var description: String
}

/// Records every byte from the socket (ciphertext once TLS is on). At the front of the pipeline.
final class RawRecorder: ChannelInboundHandler {
  typealias InboundIn = ByteBuffer
  typealias InboundOut = ByteBuffer
  var received: [UInt8] = []

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    received += unwrapInboundIn(data).readableBytesView
    context.fireChannelRead(data)
  }
}

/// Hands the bytes of a connection to the script, records what arrived before TLS, and holds back
/// reads while the script pauses reading.
final class ServerConnectionHandler: ChannelDuplexHandler {
  typealias InboundIn = ByteBuffer
  typealias OutboundIn = ByteBuffer

  let inbound: AsyncThrowingStream<ByteBuffer, any Error>
  private let continuation: AsyncThrowingStream<ByteBuffer, any Error>.Continuation
  var tlsActive = false
  var plaintextBeforeTLS: [UInt8] = []
  private var paused = false
  private var heldRead = false
  private var context: ChannelHandlerContext?
  /// Opened when a TLS handshake completes on the server's side (with TLS 1.3, after the
  /// client's side completed).
  let handshake = Gate()

  init() {
    (inbound, continuation) = AsyncThrowingStream.makeStream(of: ByteBuffer.self)
  }

  func handlerAdded(context: ChannelHandlerContext) {
    self.context = context
  }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    let buffer = unwrapInboundIn(data)
    if !tlsActive { plaintextBeforeTLS += buffer.readableBytesView }
    continuation.yield(buffer)
  }

  func channelInactive(context: ChannelHandlerContext) {
    continuation.finish()
    context.fireChannelInactive()
  }

  func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
    if let event = event as? TLSUserEvent, case .handshakeCompleted = event { handshake.open() }
    context.fireUserInboundEventTriggered(event)
  }

  func errorCaught(context: ChannelHandlerContext, error: any Error) {
    // A failed handshake or a reset ends the stream like a close.
    continuation.finish()
    context.close(promise: nil)
  }

  func read(context: ChannelHandlerContext) {
    if paused {
      heldRead = true
    } else {
      context.read()
    }
  }

  func pause() { paused = true }

  func resume() {
    paused = false
    if heldRead, let context {
      heldRead = false
      context.read()
    }
  }
}

/// A one-shot signal between a test and a server script.
final class Gate: Sendable {
  private let stream: AsyncStream<Void>
  private let continuation: AsyncStream<Void>.Continuation

  init() {
    (stream, continuation) = AsyncStream.makeStream(of: Void.self)
  }

  func open() {
    continuation.yield()
    continuation.finish()
  }

  func wait() async {
    for await _ in stream { return }
  }
}

/// The server side of one connection.
final class SMTPServerSession {
  let channel: any Channel
  private let recorder: NIOLoopBound<RawRecorder>
  private let handler: NIOLoopBound<ServerConnectionHandler>
  private var inbound: AsyncThrowingStream<ByteBuffer, any Error>.AsyncIterator
  private let handshake: Gate
  private var buffer: [UInt8] = []
  private var ended = false

  init(_ connection: AcceptedConnection) {
    channel = connection.channel
    recorder = connection.recorder
    handler = connection.handler
    inbound = connection.inbound.makeAsyncIterator()
    handshake = connection.handshake
  }

  // MARK: Writing

  /// Sends text as is.
  func send(_ text: String) async throws {
    try await channel.writeAndFlush(ByteBuffer(string: text)).get()
  }

  /// Sends each line followed by CRLF, in one write.
  func send(lines: String...) async throws {
    try await send(lines.map { $0 + "\r\n" }.joined())
  }

  /// Sends `reply` (STARTTLS's 220, and anything after it in the same write), then puts TLS with
  /// `tls` on the connection before anything else is read.
  func startTLS(_ tls: NIOSSLContext, reply: String = "220 2.0.0 Ready to start TLS\r\n")
    async throws
  {
    let channel = self.channel
    let recorder = self.recorder
    let handler = self.handler
    try await channel.eventLoop.submit {
      channel.writeAndFlush(ByteBuffer(string: reply), promise: nil)
      try channel.pipeline.syncOperations.addHandler(
        NIOSSLServerHandler(context: tls), position: .after(recorder.value))
      handler.value.tlsActive = true
    }.get()
  }

  /// Closes the connection.
  func close() async {
    try? await channel.close()
  }

  // MARK: Reading

  /// Stops reading from the socket, so the client's writes back up.
  func pauseReading() async throws {
    let handler = self.handler
    try await channel.eventLoop.submit { handler.value.pause() }.get()
  }

  /// Reads again.
  func resumeReading() async throws {
    let handler = self.handler
    try await channel.eventLoop.submit { handler.value.resume() }.get()
  }

  /// From now on reads as much as the socket holds per read event, as SwiftNIO does by default
  /// (after `start(readSize:)`).
  func readInLargePieces() async throws {
    try await channel.setOption(
      ChannelOptions.recvAllocator, value: AdaptiveRecvByteBufferAllocator()
    ).get()
    try await channel.setOption(ChannelOptions.maxMessagesPerRead, value: 16).get()
  }

  /// Bytes that arrived before TLS was put on the connection.
  func plaintextBeforeTLS() async throws -> [UInt8] {
    let handler = self.handler
    return try await channel.eventLoop.submit { handler.value.plaintextBeforeTLS }.get()
  }

  /// Every byte that arrived from the socket (ciphertext after TLS).
  func rawReceived() async throws -> [UInt8] {
    let recorder = self.recorder
    return try await channel.eventLoop.submit { recorder.value.received }.get()
  }

  private func fill() async throws -> Bool {
    if ended { return false }
    guard let chunk = try? await inbound.next() else {
      ended = true
      return false
    }
    buffer += chunk.readableBytesView
    return true
  }

  /// The next line without its CRLF, or `nil` at the end of the connection.
  func readLine() async throws -> String? {
    var searched = 0
    while true {
      if let end = buffer[searched...].firstIndex(of: UInt8(ascii: "\n")) {
        var line = Array(buffer[..<end])
        buffer.removeSubrange(...end)
        if line.last == UInt8(ascii: "\r") { line.removeLast() }
        return String(decoding: line, as: UTF8.self)
      }
      searched = buffer.count
      guard try await fill() else { return nil }
    }
  }

  /// Reads a line and checks that it equals `expected`.
  func expect(_ expected: String) async throws {
    guard let line = try await readLine() else {
      throw ScriptError(description: "connection ended, expected \(expected)")
    }
    guard line == expected else {
      throw ScriptError(description: "expected \(expected), got \(line)")
    }
  }

  /// Reads a line and returns it.
  func line() async throws -> String {
    guard let line = try await readLine() else {
      throw ScriptError(description: "connection ended, expected a line")
    }
    return line
  }

  /// The DATA content as sent (dot-stuffed), up to and without the terminator CRLF "." CRLF
  /// (the CRLF before the dot is kept as the last line's end); `nil` when the connection ends
  /// first.
  func readData() async throws -> [UInt8]? {
    var searched = 0
    while true {
      if buffer.starts(with: Array(".\r\n".utf8)) {
        buffer.removeFirst(3)
        return []
      }
      let terminator = Array("\r\n.\r\n".utf8)
      if buffer.count >= 5 {
        var index = max(searched - 4, 0)
        while index + 5 <= buffer.count {
          if buffer[index] == 13, buffer[index + 1] == 10, buffer[index + 2] == 46,
            buffer[index + 3] == 13, buffer[index + 4] == 10
          {
            let data = Array(buffer[..<(index + 2)])
            buffer.removeSubrange(..<(index + terminator.count))
            return data
          }
          index += 1
        }
      }
      searched = buffer.count
      guard try await fill() else { return nil }
    }
  }

  /// Reads the DATA content and its terminator, comparing them with `expected` and its
  /// terminator as they arrive, without keeping them: for messages too large to collect. Returns
  /// whether exactly that arrived; `expected` must end with CRLF and need no dot-stuffing.
  func readData(matching expected: [UInt8]) async throws -> Bool {
    let wire = expected + Array(".\r\n".utf8)
    var offset = 0
    while true {
      let count = min(buffer.count, wire.count - offset)
      if count > 0 {
        let equal = buffer.withUnsafeBytes { received in
          wire.withUnsafeBytes { wire in
            memcmp(received.baseAddress!, wire.baseAddress! + offset, count) == 0
          }
        }
        guard equal else { return false }
        buffer.removeFirst(count)
        offset += count
      }
      if offset == wire.count { return true }
      guard try await fill() else { return false }
    }
  }

  /// Reads until at least `count` bytes beyond what was read are buffered.
  func readBytes(atLeast count: Int) async throws {
    while buffer.count < count {
      guard try await fill() else {
        throw ScriptError(description: "connection ended after \(buffer.count) bytes")
      }
    }
  }

  /// Reads until the connection ends and returns what arrived.
  func readToEnd() async throws -> [UInt8] {
    while try await fill() {}
    defer { buffer.removeAll() }
    return buffer
  }

  /// Returns once the TLS handshake is complete.
  func handshakeCompleted() async {
    await handshake.wait()
  }

  /// Expects the client to close without sending another line. When it sends one, records it,
  /// closes the connection (so a client that then waits for an answer is not left hanging) and
  /// throws.
  func expectEnd(_ what: String = "the client to close") async throws {
    guard let line = try await readLine() else { return }
    await close()
    throw ScriptError(description: "expected \(what), got \(line)")
  }

  // MARK: Conversations

  /// The greeting.
  func greet() async throws {
    try await send(lines: "220 scripted.test ESMTP ready")
  }

  /// Reads EHLO and answers with `extensions`.
  func ehlo(_ extensions: [String] = standardExtensions) async throws {
    try await expect("EHLO [127.0.0.1]")
    try await send(ehloReply(extensions))
  }

  /// Reads AUTH PLAIN for alice/secret and accepts it.
  func acceptPlain() async throws {
    try await expect("AUTH PLAIN \(alicePlain)")
    try await send(lines: "235 2.7.0 Authentication successful")
  }

  /// Greeting, EHLO and AUTH PLAIN.
  func open(_ extensions: [String] = standardExtensions) async throws {
    try await greet()
    try await ehlo(extensions)
    try await acceptPlain()
  }

  /// Reads QUIT and answers it.
  func quit() async throws {
    try await expect("QUIT")
    try await send(lines: "221 2.0.0 Bye")
  }

  /// MAIL, RCPT, DATA, the data and its acceptance; returns the data as sent.
  @discardableResult
  func acceptMessage(
    mail: String = "MAIL FROM:<alice@example.test> SIZE=\(sampleSize)",
    recipients: [String] = ["bob@example.test"]
  ) async throws -> [UInt8] {
    try await expect(mail)
    try await send(lines: "250 2.1.0 Ok")
    for recipient in recipients {
      try await expect("RCPT TO:<\(recipient)>")
      try await send(lines: "250 2.1.5 Ok")
    }
    try await expect("DATA")
    try await send(lines: "354 End data with <CR><LF>.<CR><LF>")
    guard let data = try await readData() else {
      throw ScriptError(description: "connection ended during data")
    }
    try await send(lines: "250 2.0.0 Ok: queued as 12345")
    return data
  }
}

// MARK: Fixtures

let standardExtensions = [
  "PIPELINING", "SIZE 10240000", "ENHANCEDSTATUSCODES", "8BITMIME", "AUTH PLAIN LOGIN",
]

/// An EHLO reply with the given extensions.
func ehloReply(_ extensions: [String]) -> String {
  let lines = ["scripted.test greets [127.0.0.1]"] + extensions
  return lines.enumerated().map { index, line in
    "250\(index == lines.count - 1 ? " " : "-")\(line)\r\n"
  }.joined()
}

let alice = SMTPCredentials.password(username: "alice", password: "secret")
/// base64("\0alice\0secret")
let alicePlain = "AGFsaWNlAHNlY3JldA=="
let sampleText = "Subject: Test\r\n\r\nHello.\r\n"
let sampleSize = sampleText.utf8.count
let sampleEnvelope = SMTPEnvelope(sender: "alice@example.test", recipients: ["bob@example.test"])

/// A message in a temporary file, removed when the value is released.
final class MessageFile: Sendable {
  let url: URL
  let byteCount: Int

  init(_ bytes: [UInt8]) throws {
    url = FileManager.default.temporaryDirectory.appendingPathComponent(
      "smtp-test-\(UUID().uuidString).eml")
    try Data(bytes).write(to: url)
    byteCount = bytes.count
  }

  convenience init(_ text: String = sampleText) throws {
    try self.init(Array(text.utf8))
  }

  deinit {
    try? FileManager.default.removeItem(at: url)
  }

  func message(needsSMTPUTF8: Bool = false, contains8BitBytes: Bool = false) -> SMTPMessage {
    SMTPMessage(
      file: url, byteCount: byteCount, needsSMTPUTF8: needsSMTPUTF8,
      contains8BitBytes: contains8BitBytes)
  }
}

/// Parses one reply written as the server sends it (CRLF optional at the end).
func reply(_ text: String) -> SMTPReply {
  var parser = ReplyParser(maximumLineLength: 4096, maximumLines: 128)
  let bytes = Array((text.hasSuffix("\r\n") ? text : text + "\r\n").utf8)
  return bytes.withUnsafeBytes { try! parser.next(in: $0, from: 0)!.reply }
}

/// A TLS server context with `certificatePEM` (signed by the test CA, or not).
func serverTLS(_ certificatePEM: String = TestCertificates.dnsAndIP) throws -> NIOSSLContext {
  let configuration = TLSConfiguration.makeServerConfiguration(
    certificateChain: [
      .certificate(try NIOSSLCertificate(bytes: Array(certificatePEM.utf8), format: .pem))
    ],
    privateKey: .privateKey(
      try NIOSSLPrivateKey(bytes: Array(TestCertificates.serverKeyPEM.utf8), format: .pem)))
  return try NIOSSLContext(configuration: configuration)
}

/// Client TLS options trusting the test CA, verifying the name the test certificates carry.
let testTLS = TLSOptions(
  trustRoots: .pemCertificates(Data(TestCertificates.caPEM.utf8)),
  serverName: "mail.example.test")

extension SMTPSendOutcome {
  /// The failure, for `notSent` and `mayHaveBeenAccepted`.
  var failure: SMTPFailure? {
    switch self {
    case .sent: nil
    case .notSent(let failure), .mayHaveBeenAccepted(let failure): failure
    }
  }
}

extension SMTPProbe {
  /// Returns once the client has installed its pipeline.
  func untilAttached() async {
    while control == nil { await Task.yield() }
  }

  /// Whether the client's channel is still open.
  func isActive() async -> Bool {
    guard let channel = control?.channel else { return false }
    return (try? await channel.eventLoop.submit { channel.isActive }.get()) ?? false
  }
}

extension Array where Element == UInt8 {
  /// Whether the bytes contain `text` as ASCII.
  func contains(ascii text: String) -> Bool {
    let needle = Array(text.utf8)
    guard needle.count <= count else { return false }
    return (0...(count - needle.count)).contains { start in
      self[start..<(start + needle.count)].elementsEqual(needle)
    }
  }
}
