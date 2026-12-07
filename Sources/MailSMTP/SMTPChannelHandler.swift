import MailTransport
import NIOCore
import NIOTLS
import Synchronization

/// Why the channel handler failed the session.
enum SMTPChannelError: Error, Hashable {
  /// The running watch expired.
  case timedOut
  /// The connection ended.
  case closed
  /// The server sent bytes that are not a valid reply.
  case malformed(String)
  /// A whole reply arrived while the client was not waiting for one.
  case unsolicitedReply(SMTPReply)
  /// The client asked for a reply while it was already waiting for one (a bug of this module).
  case busy
  /// The client waited for a STARTTLS handshake that was never started (the reply to STARTTLS
  /// was not 220; a bug of this module, as the session checks that first).
  case noUpgrade
}

/// Counters for tests and diagnostics.
final class SMTPStatistics: Sendable {
  /// The most bytes the channel held unwritten to the socket at any moment, as the channel itself
  /// counts them right after each write was handed to it: the client's buffer high-water mark
  /// while it streams. (Not the bytes whose write promise is pending: the channel completes a
  /// write's promise only once all of it is on the socket, but becomes writable again as soon as
  /// what it holds falls under the low water mark, possibly in the middle of a write.)
  let maximumBufferedBytes = Atomic<Int>(0)
  /// Bytes handed to the channel in total.
  let bytesWritten = Atomic<Int>(0)
}

/// The last handler of the pipeline, confined to the channel's event loop: assembles replies
/// within bounds, hands each to the one waiting request, writes commands and the message, upgrades
/// the connection after the 220 to STARTTLS, and enforces the timeouts.
///
/// One request at a time (no pipelining, 0025): a reply that arrives while nothing waits for one
/// is a protocol violation, which also covers a server that answers the message before its end.
///
/// Timeouts go through a ``TimeoutWatcher``: the first watch is the connect deadline (TCP, TLS,
/// greeting); each request begins its own. Reads are never paused (replies are bounded and only
/// one may be outstanding), so the handler calls ``TimeoutWatcher/readRequested()`` and
/// ``TimeoutWatcher/readCompleted()`` and never ``TimeoutWatcher/readingPaused()``.
///
/// Any failure — a timeout, a malformed reply, an error from TLS or the socket, the end of the
/// connection — is kept, fails what is waiting and every later request, and closes the channel.
final class SMTPChannelHandler: ChannelDuplexHandler {
  typealias InboundIn = ByteBuffer
  typealias OutboundIn = ByteBuffer
  typealias OutboundOut = ByteBuffer

  /// An upgrade to TLS once the reply to STARTTLS is 220.
  /// The failure of a request that wrote nothing: the channel had already failed, or was gone.
  struct Unsent: Error {
    var error: any Error
  }

  struct Upgrade: Sendable {
    var setup: TLSClientSetup
    /// The watch over the handshake.
    var watch: TimeoutWatcher.Watch
  }

  private let eventLoop: any EventLoop
  private let timeouts: TimeoutWatcher
  private let statistics: SMTPStatistics
  private var parser: ReplyParser
  private var context: ChannelHandlerContext?
  private var waiting: EventLoopPromise<SMTPReply>?
  private var upgrade: Upgrade?
  private var handshakeWaiter: EventLoopPromise<Void>?
  /// TLS was put on the connection after STARTTLS and its handshake is not done yet.
  private var upgrading = false
  private var handshakeDone = false
  private var writableWaiter: EventLoopPromise<Void>?
  private var failure: (any Error)?

  /// The reply that greets the client, waited for from the start.
  let greeting: EventLoopFuture<SMTPReply>

  init(
    eventLoop: any EventLoop, tracker: ActivityTracker, connectWatch: TimeoutWatcher.Watch,
    clock: TimeoutClock, parser: ReplyParser, statistics: SMTPStatistics
  ) {
    self.eventLoop = eventLoop
    self.timeouts = TimeoutWatcher(watch: connectWatch, activity: tracker, clock: clock)
    self.parser = parser
    self.statistics = statistics
    let promise = eventLoop.makePromise(of: SMTPReply.self)
    self.waiting = promise
    self.greeting = promise.futureResult
    timeouts.onExpiry = { [weak self] error in self?.fail(error) }
  }

  // MARK: Pipeline events

  func handlerAdded(context: ChannelHandlerContext) {
    self.context = context
    timeouts.attach(to: context.eventLoop)
  }

  func handlerRemoved(context: ChannelHandlerContext) {
    fail(SMTPChannelError.closed)
    timeouts.detach()
    self.context = nil
  }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    guard failure == nil else { return }
    let buffer = unwrapInboundIn(data)
    buffer.withUnsafeReadableBytes { bytes in
      var index = 0
      while failure == nil, index < bytes.count {
        let next: (reply: SMTPReply, end: Int)?
        do {
          next = try parser.next(in: bytes, from: index)
        } catch {
          fail(SMTPChannelError.malformed(String(describing: error)))
          return
        }
        guard let next else { return }
        index = next.end
        if deliver(next.reply, context: context) {
          // TLS is now below: the rest of this plaintext read is never read as a reply.
          return
        }
      }
    }
  }

  func channelReadComplete(context: ChannelHandlerContext) {
    timeouts.readCompleted()
    context.fireChannelReadComplete()
  }

  func channelInactive(context: ChannelHandlerContext) {
    fail(SMTPChannelError.closed)
    context.fireChannelInactive()
  }

  func errorCaught(context: ChannelHandlerContext, error: any Error) {
    fail(error)
  }

  func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
    // Only the STARTTLS handshake ends its watch. The implicit-TLS handshake is under the
    // connect watch, which also covers the greeting and ends when the greeting arrives.
    if upgrading, let event = event as? TLSUserEvent, case .handshakeCompleted = event {
      upgrading = false
      handshakeDone = true
      timeouts.end()
      if let waiter = handshakeWaiter {
        handshakeWaiter = nil
        waiter.succeed()
      }
    }
    context.fireUserInboundEventTriggered(event)
  }

  func channelWritabilityChanged(context: ChannelHandlerContext) {
    if context.channel.isWritable, let waiter = writableWaiter {
      writableWaiter = nil
      timeouts.end()
      waiter.succeed()
    }
    context.fireChannelWritabilityChanged()
  }

  func read(context: ChannelHandlerContext) {
    timeouts.readRequested()
    context.read()
  }

  // MARK: Requests (on the event loop)

  /// Writes `bytes` (a command, or the end of the message), when given, and returns the next
  /// reply, watched by `watch`. With `upgrade`, a 220 reply puts TLS on the connection before
  /// anything else is read.
  ///
  /// When it fails with ``Unsent``, nothing was written; otherwise the bytes were handed to the
  /// channel before the future was returned.
  func request(_ bytes: ByteBuffer?, watch: TimeoutWatcher.Watch, upgrade: Upgrade? = nil)
    -> EventLoopFuture<SMTPReply>
  {
    // The first failure explains the end better than the removed context.
    if let failure { return failed(Unsent(error: failure)) }
    guard let context else { return failed(Unsent(error: SMTPChannelError.closed)) }
    guard waiting == nil else { return failed(Unsent(error: SMTPChannelError.busy)) }
    let promise = context.eventLoop.makePromise(of: SMTPReply.self)
    waiting = promise
    self.upgrade = upgrade
    timeouts.begin(watch)
    if let bytes { write(bytes, context: context) }
    return promise.futureResult
  }

  /// Succeeds once the TLS handshake after STARTTLS is done (watched by the upgrade's watch).
  /// Fails at once when no upgrade was put on the connection, so it never waits unwatched.
  func handshake() -> EventLoopFuture<Void> {
    if let failure { return failed(failure) }
    guard let context else { return failed(SMTPChannelError.closed) }
    if handshakeDone { return context.eventLoop.makeSucceededVoidFuture() }
    guard upgrading else { return failed(SMTPChannelError.noUpgrade) }
    let promise = context.eventLoop.makePromise(of: Void.self)
    handshakeWaiter = promise
    return promise.futureResult
  }

  /// Writes a chunk of the message and succeeds once the channel takes more: at once while it is
  /// writable, else when it becomes writable again, watched by `watch`.
  func writeData(_ bytes: ByteBuffer, watch: TimeoutWatcher.Watch) -> EventLoopFuture<Void> {
    // The first failure explains the end better than the removed context.
    if let failure { return failed(Unsent(error: failure)) }
    guard let context else { return failed(Unsent(error: SMTPChannelError.closed)) }
    write(bytes, context: context)
    if context.channel.isWritable { return context.eventLoop.makeSucceededVoidFuture() }
    let promise = context.eventLoop.makePromise(of: Void.self)
    writableWaiter = promise
    timeouts.begin(watch)
    return promise.futureResult
  }

  /// Succeeds while the session has not failed; otherwise fails with the recorded failure.
  func ready() -> EventLoopFuture<Void> {
    if let failure { return failed(failure) }
    guard context != nil else { return failed(SMTPChannelError.closed) }
    return eventLoop.makeSucceededVoidFuture()
  }

  /// Checks the running watch now (tests advance their clock, then call this).
  func checkTimeout() {
    timeouts.check()
  }

  /// Whether the session has failed (for tests: a watch expired, the connection ended, ...).
  var hasFailed: Bool { failure != nil }

  /// What a test sees of the message's flow at one moment on the event loop.
  struct DataFlow: Sendable {
    /// A chunk of the message waits for the channel to take more (``writeData(_:watch:)``).
    var waitingForChannel: Bool
    /// Whether the channel takes writes.
    var channelWritable: Bool
    /// The bytes the channel holds unwritten to the socket.
    var channelBuffered: Int
    /// Bytes handed to the channel in total.
    var written: Int
    /// Whether the session has failed.
    var failed: Bool
  }

  /// The message's flow now (for tests).
  var dataFlow: DataFlow {
    DataFlow(
      waitingForChannel: writableWaiter != nil,
      channelWritable: context?.channel.isWritable ?? false,
      channelBuffered: context.map(channelBufferedBytes) ?? 0,
      written: statistics.bytesWritten.load(ordering: .relaxed), failed: failure != nil)
  }

  // MARK: Internals

  /// The bytes the channel holds unwritten to the socket (0 for a channel that does not say).
  private func channelBufferedBytes(_ context: ChannelHandlerContext) -> Int {
    (try? context.channel.syncOptions?.getOption(.bufferedWritableBytes)) ?? 0
  }

  private func failed<T>(_ error: any Error) -> EventLoopFuture<T> {
    eventLoop.makeFailedFuture(error)
  }

  private func write(_ bytes: ByteBuffer, context: ChannelHandlerContext) {
    let count = bytes.readableBytes
    statistics.bytesWritten.add(count, ordering: .relaxed)
    statistics.maximumBufferedBytes.raise(to: channelBufferedBytes(context) + count)
    let promise = context.eventLoop.makePromise(of: Void.self)
    promise.futureResult.assumeIsolated().whenComplete { result in
      if case .failure(let error) = result { self.fail(error) }
    }
    context.writeAndFlush(wrapOutboundOut(bytes), promise: promise)
  }

  /// Hands a complete reply to the waiting request; returns whether TLS was put below.
  private func deliver(_ reply: SMTPReply, context: ChannelHandlerContext) -> Bool {
    guard let promise = waiting else {
      fail(SMTPChannelError.unsolicitedReply(reply))
      return false
    }
    waiting = nil
    timeouts.end()
    let upgrade = self.upgrade
    self.upgrade = nil
    var upgraded = false
    if let upgrade, reply.code == 220 {
      // RFC 3207 4.2 and 0025: nothing received before TLS beyond this reply is used. The rest
      // of the current read is dropped by the caller; a partial line is forgotten here; later
      // reads go through TLS, where plaintext fails the handshake.
      parser.reset()
      do {
        try context.pipeline.syncOperations.addHandlers(
          try upgrade.setup.makeHandlers(), position: .first)
      } catch {
        promise.succeed(reply)
        fail(error)
        return true
      }
      timeouts.begin(upgrade.watch)
      upgrading = true
      upgraded = true
    }
    promise.succeed(reply)
    return upgraded
  }

  private func fail(_ error: any Error) {
    guard failure == nil else { return }
    failure = error
    timeouts.cancelTimer()
    waiting?.fail(error)
    waiting = nil
    handshakeWaiter?.fail(error)
    handshakeWaiter = nil
    writableWaiter?.fail(error)
    writableWaiter = nil
    context?.close(promise: nil)
  }
}

extension Atomic where Value == Int {
  /// Raises the value to `candidate` when that is larger.
  fileprivate func raise(to candidate: Int) {
    var current = load(ordering: .relaxed)
    while candidate > current {
      let (exchanged, original) = compareExchange(
        expected: current, desired: candidate, ordering: .relaxed)
      if exchanged { return }
      current = original
    }
  }
}

/// The handle the async side uses to reach the handler on its event loop.
struct SMTPChannelControl: Sendable {
  let channel: any Channel
  let handler: NIOLoopBound<SMTPChannelHandler>
  let greeting: EventLoopFuture<SMTPReply>
  let statistics: SMTPStatistics

  func request(
    _ bytes: ByteBuffer?, watch: TimeoutWatcher.Watch, upgrade: SMTPChannelHandler.Upgrade? = nil
  ) -> EventLoopFuture<SMTPReply> {
    channel.eventLoop.flatSubmit {
      handler.value.request(bytes, watch: watch, upgrade: upgrade)
    }
  }

  func handshake() -> EventLoopFuture<Void> {
    channel.eventLoop.flatSubmit { handler.value.handshake() }
  }

  func writeData(_ bytes: ByteBuffer, watch: TimeoutWatcher.Watch) -> EventLoopFuture<Void> {
    channel.eventLoop.flatSubmit { handler.value.writeData(bytes, watch: watch) }
  }

  func ready() -> EventLoopFuture<Void> {
    channel.eventLoop.flatSubmit { handler.value.ready() }
  }

  /// Checks the running watch against the clock now (for tests with a hand-advanced clock).
  func checkTimeout() async {
    try? await channel.eventLoop.submit { handler.value.checkTimeout() }.get()
  }

  /// Whether the handler has failed the session (for tests).
  func hasFailed() async -> Bool {
    (try? await channel.eventLoop.submit { handler.value.hasFailed }.get()) ?? true
  }

  /// The message's flow now, `nil` once the event loop is gone (for tests).
  func dataFlow() async -> SMTPChannelHandler.DataFlow? {
    try? await channel.eventLoop.submit { handler.value.dataFlow }.get()
  }
}
