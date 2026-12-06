import Foundation
import MailTransport
import NIOCore
import NIOPosix
import NIOSSL
import Synchronization
import Testing

@testable import MailIMAP

extension Trait where Self == TimeLimitTrait {
  /// The time limit of suites that talk to a scripted server: it is there to end a hang, not to
  /// measure speed. Swift Testing starts every test at once and counts each limit from the
  /// test's start, so on a busy runner a test can wait for a thread for most of the run while
  /// its limit counts. Five minutes stays far above such a wait (a whole test run takes about a
  /// minute) and still ends a hang. Suites that only compute keep a one-minute limit, which
  /// there also stands for "no quadratic blow-up".
  static var hangTimeLimit: Self { .timeLimit(.minutes(5)) }
}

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

  /// Starts listening and runs `script` for the first connection, over TLS when `tls` is given.
  static func start(
    tls: NIOSSLContext? = nil,
    _ script: @escaping @Sendable (ServerSession) async throws -> Void
  ) async throws -> ScriptedServer {
    let accepted = AcceptedConnections()
    let listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
      .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
      .bind(host: "127.0.0.1", port: 0) { channel in
        channel.eventLoop.makeCompletedFuture {
          if let tls {
            try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: tls))
          }
          return try accepted.add(channel)
        }
      }
    let server = ScriptedServer(port: listener.channel.localAddress!.port!)
    let task = Task {
      do {
        try await listener.executeThenClose { connections in
          for try await connection in connections {
            guard let connection, accepted.take(connection) else { continue }
            try await connection.executeThenClose { inbound, outbound in
              let session = ServerSession(inbound: inbound, outbound: outbound, server: server)
              do {
                try await script(session)
              } catch let error as ScriptError {
                // Reported here as well: the client usually fails first, with a closed
                // connection.
                Issue.record("scripted server: \(error)")
                throw error
              }
            }
            break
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
  /// limit does) stops the script: waiting for a task's value ignores cancellation, so a script
  /// waiting for a client that never comes would otherwise outlive the time limit and hang the
  /// whole test run instead of failing that one test.
  func result() async throws {
    let task = self.task.withLock { $0 }
    try await withTaskCancellationHandler {
      try await task?.value
    } onCancel: {
      task?.cancel()
    }
  }

  /// Stops the script (for scripts that stall on purpose).
  func stop() {
    task.withLock { $0?.cancel() }
  }

  /// A client configuration for this server. The timeouts are long on purpose: tests that are
  /// not about timeouts must not fail because a loaded machine was slow, and tests about the
  /// inactivity timeout use a ``ManualClock``.
  func configuration(
    inactivity: Duration = .seconds(60), connect: Duration = .seconds(60),
    maximumResponseSize: Int = 1024 * 1024
  ) -> IMAPConfiguration {
    IMAPConfiguration(
      host: "127.0.0.1", port: port, security: .plaintextLoopbackOnlyForTesting,
      connectTimeout: connect, commandInactivityTimeout: inactivity,
      maximumResponseSize: maximumResponseSize)
  }
}

/// The connections a scripted server accepted and no script has taken yet.
///
/// A connection's `NIOAsyncChannel` must be finished before it is released: swift-nio stops the
/// process otherwise. When the server stops (a script ended, or the server was stopped or
/// cancelled), connections that arrived meanwhile are dropped by the listener's sequence; held
/// here, they are finished and closed instead, and so is any connection accepted after that.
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

struct ScriptError: Error, CustomStringConvertible {
  var description: String
}

/// A clock for the client's timeouts that moves only when a test advances it.
final class ManualClock: Sendable {
  private let base = NIODeadline.now().uptimeNanoseconds
  private let offset = Atomic<Int64>(0)

  var timeoutClock: TimeoutClock {
    TimeoutClock(now: { [self] in
      NIODeadline.uptimeNanoseconds(base + UInt64(offset.load(ordering: .relaxed)))
    })
  }

  func advance(by duration: Duration) {
    let (seconds, attoseconds) = duration.components
    offset.add(seconds * 1_000_000_000 + attoseconds / 1_000_000_000, ordering: .relaxed)
  }
}

/// The usual socket transport with an observer added at the end of the client's pipeline, after
/// the bridge: it sees each read request before the bridge does, and each completed read after
/// the bridge has handed its responses over. Tests use it to wait for what the client has done
/// instead of waiting for time, and to hold back a read request as a busy event loop would.
final class ObservedTransport: IMAPTransport {
  /// Opened when a read request is held back (see ``holdRead(afterBytes:)``).
  let readHeld = Gate()
  private let state = Mutex(State())

  private struct State {
    var handles: PipelineHandles?
    var observer: NIOLoopBound<PipelineObserver>?
    var bytesSeen = 0
    var byteGates: [(count: Int, gate: Gate)] = []
    var holdAfter: Int?
  }

  func connect(
    _ configuration: IMAPConfiguration,
    installPipeline: @escaping @Sendable (any Channel) throws -> PipelineHandles
  ) async throws -> PipelineHandles {
    try await PosixTransport().connect(configuration) { [self] channel in
      let handles = try installPipeline(channel)
      let observer = PipelineObserver(transport: self, handles: handles)
      try channel.pipeline.syncOperations.addHandler(observer)
      state.withLock {
        $0.handles = handles
        $0.observer = NIOLoopBound(observer, eventLoop: channel.eventLoop)
      }
      return handles
    }
  }

  /// A gate that opens once the client has read at least `count` bytes and handed over what
  /// they held (the bytes are counted after the bridge, so their responses are delivered).
  func arrival(ofBytes count: Int) -> Gate {
    let gate = Gate()
    let reached = state.withLock { state in
      if state.bytesSeen >= count { return true }
      state.byteGates.append((count, gate))
      return false
    }
    if reached { gate.open() }
    return gate
  }

  /// Holds back the first read request the client makes once it has read `count` bytes, until
  /// ``releaseRead()``.
  func holdRead(afterBytes count: Int) {
    state.withLock { $0.holdAfter = count }
  }

  /// Passes on the held read request, if any, and stops holding.
  func releaseRead() async {
    guard let observer = state.withLock({ $0.observer }) else { return }
    try? await observer.eventLoop.submit { observer.value.releaseRead() }.get()
  }

  /// Returns once the bridge has paused reading because of back-pressure.
  func untilReadingPaused() async {
    guard let observer = state.withLock({ $0.observer }) else { return }
    let gate = Gate()
    try? await observer.eventLoop.submit { observer.value.whenPaused(gate) }.get()
    await gate.wait()
  }

  /// Checks the running watch now, also while the connection is still being opened.
  func checkTimeout() async {
    await state.withLock { $0.handles }?.control.checkTimeout()
  }

  /// Whether the channel is still open.
  func isActive() async -> Bool {
    guard let observer = state.withLock({ $0.observer }) else { return false }
    return (try? await observer.eventLoop.submit { observer.value.isActive }.get()) ?? false
  }

  fileprivate func readCompleted(bytes: Int) {
    let reached = state.withLock { state in
      state.bytesSeen = bytes
      let reached = state.byteGates.filter { $0.count <= bytes }.map(\.gate)
      state.byteGates.removeAll { $0.count <= bytes }
      return reached
    }
    for gate in reached { gate.open() }
  }

  fileprivate func shouldHoldRead(bytes: Int) -> Bool {
    state.withLock { state in
      guard let count = state.holdAfter, bytes >= count else { return false }
      state.holdAfter = nil
      return true
    }
  }
}

/// The handler behind ``ObservedTransport``; confined to the channel's event loop.
final class PipelineObserver: ChannelDuplexHandler {
  typealias InboundIn = NIOAny
  typealias OutboundIn = NIOAny

  private let transport: ObservedTransport
  private let handles: PipelineHandles
  private var context: ChannelHandlerContext?
  private var heldRead = false
  private var pauseGates: [Gate] = []

  fileprivate init(transport: ObservedTransport, handles: PipelineHandles) {
    self.transport = transport
    self.handles = handles
  }

  var isActive: Bool { context?.channel.isActive ?? false }

  func handlerAdded(context: ChannelHandlerContext) {
    self.context = context
  }

  func handlerRemoved(context: ChannelHandlerContext) {
    self.context = nil
  }

  func read(context: ChannelHandlerContext) {
    let bytes = handles.statistics.bytesReceived.load(ordering: .relaxed)
    if !heldRead, transport.shouldHoldRead(bytes: bytes) {
      heldRead = true
      transport.readHeld.open()
      return
    }
    context.read()
  }

  func channelReadComplete(context: ChannelHandlerContext) {
    transport.readCompleted(bytes: handles.statistics.bytesReceived.load(ordering: .relaxed))
    if handles.control.bridge.value.isPaused {
      for gate in pauseGates { gate.open() }
      pauseGates.removeAll()
    }
    context.fireChannelReadComplete()
  }

  fileprivate func releaseRead() {
    guard heldRead else { return }
    heldRead = false
    context?.read()
  }

  fileprivate func whenPaused(_ gate: Gate) {
    if handles.control.bridge.value.isPaused {
      gate.open()
    } else {
      pauseGates.append(gate)
    }
  }
}

/// A one-shot signal between a test and a server script: `wait()` returns once `open()` was
/// called (before or after).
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
