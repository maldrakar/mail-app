import NIOCore
import NIOIMAP
import Synchronization

/// The time source of the timeouts. Production uses the system's monotonic clock; tests use a
/// clock they advance by hand, so no timeout depends on how fast a loaded machine runs.
struct TimeoutClock: Sendable {
  let now: @Sendable () -> NIODeadline

  static let system = TimeoutClock(now: { .now() })
}

/// Records when decrypted bytes last arrived, below the IMAP codec, so the inactivity timeout sees
/// progress even while one long response element is still incomplete.
final class ActivityTracker: ChannelInboundHandler {
  typealias InboundIn = ByteBuffer
  typealias InboundOut = ByteBuffer

  private let statistics: TransportStatistics
  private let clock: TimeoutClock
  private(set) var lastRead: NIODeadline

  init(statistics: TransportStatistics, clock: TimeoutClock) {
    self.statistics = statistics
    self.clock = clock
    self.lastRead = clock.now()
  }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    lastRead = clock.now()
    statistics.bytesReceived.add(unwrapInboundIn(data).readableBytes, ordering: .relaxed)
    context.fireChannelRead(data)
  }
}

/// The last handler of the pipeline: hands responses to async code with back-pressure, and
/// enforces the timeouts.
///
/// Back-pressure: responses go into a `NIOThrowingAsyncSequenceProducer` with a high/low
/// watermark. When the consumer falls behind and the buffer passes the high watermark, this
/// handler stops passing `read()` down the pipeline, so the socket is not read, the kernel buffers
/// fill and TCP flow control slows the server. Reading resumes when the consumer drains the buffer
/// below the low watermark. Memory is therefore bounded by the watermark times the largest
/// element (a network read of at most 64 KiB, or one response element within the size limit),
/// plus the kernel's socket buffers.
///
/// Timeouts: while a command is running (see ``BridgeControl``) and a read is outstanding, the
/// handler checks that bytes keep arriving; when none arrived for the configured time it fails the
/// stream with the configured error and closes the channel. Time while reading is paused by
/// back-pressure does not count. Connecting is watched differently: one absolute deadline, taken
/// before the TCP connect, covers the TLS handshake and the greeting, whatever arrives meanwhile.
///
/// All state is confined to the channel's event loop.
final class ResponseBridge: ChannelDuplexHandler {
  typealias InboundIn = Response
  typealias OutboundIn = IMAPClientHandler.Message
  typealias OutboundOut = IMAPClientHandler.Message

  struct Watch {
    var timeout: TimeAmount
    var error: IMAPError
    /// When set, the watch fails at this time whether or not bytes arrive (the connect deadline).
    var deadline: NIODeadline?
  }

  /// Wakes the handler on its event loop when the consumer wants more or has gone away.
  struct Delegate: NIOAsyncSequenceProducerDelegate {
    let eventLoop: any EventLoop
    let bridge: NIOLoopBound<ResponseBridge>

    func produceMore() {
      eventLoop.execute { bridge.value.produceMore() }
    }

    func didTerminate() {
      eventLoop.execute { bridge.value.consumerTerminated() }
    }
  }

  var source: ResponseSequence.Source?
  private let tracker: ActivityTracker
  private let clock: TimeoutClock
  private var context: ChannelHandlerContext?
  private var pending: [Response] = []
  private var producing = true
  private var deferredRead = false
  private var watch: Watch?
  private var watchStarted: NIODeadline
  /// Since when the bridge waits for bytes (a read is outstanding, or NIO is about to ask for
  /// one); `nil` while back-pressure stops reading.
  private var readOutstandingSince: NIODeadline?
  private var timer: Scheduled<Void>?

  init(tracker: ActivityTracker, watch: Watch, clock: TimeoutClock) {
    self.tracker = tracker
    self.watch = watch
    self.clock = clock
    self.watchStarted = clock.now()
  }

  // MARK: Inbound

  func handlerAdded(context: ChannelHandlerContext) {
    self.context = context
    armTimer()
  }

  func handlerRemoved(context: ChannelHandlerContext) {
    finish(nil)
    cancelTimer()
    self.context = nil
  }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    pending.append(unwrapInboundIn(data))
  }

  func channelReadComplete(context: ChannelHandlerContext) {
    // The silence after these bytes starts now, before the responses are handed over. NIO asks
    // for the next read only after this returns, and by then the consumer may already have acted
    // on them (and a test may have moved its clock): timed from that read, the timeout would
    // depend on how the event loop is scheduled. When back-pressure stops reading, nothing is
    // timed until reading resumes.
    let completed = clock.now()
    deliver()
    readOutstandingSince = producing ? completed : nil
    context.fireChannelReadComplete()
  }

  func channelInactive(context: ChannelHandlerContext) {
    finish(nil)
    cancelTimer()
    context.fireChannelInactive()
  }

  func errorCaught(context: ChannelHandlerContext, error: any Error) {
    fail(error)
  }

  // MARK: Outbound

  func read(context: ChannelHandlerContext) {
    if producing {
      forwardRead(context)
    } else {
      deferredRead = true
    }
  }

  private func forwardRead(_ context: ChannelHandlerContext) {
    if readOutstandingSince == nil { readOutstandingSince = clock.now() }
    armTimer()
    context.read()
  }

  // MARK: Control (on the event loop)

  func produceMore() {
    producing = true
    if deferredRead, let context {
      deferredRead = false
      forwardRead(context)
    }
  }

  /// The consumer is gone (its task was cancelled or it dropped the iterator): nothing will read
  /// the rest, so the connection cannot continue.
  func consumerTerminated() {
    source = nil
    context?.close(promise: nil)
  }

  func beginWatch(_ watch: Watch) {
    self.watch = watch
    watchStarted = clock.now()
    cancelTimer()
    armTimer()
  }

  func endWatch() {
    watch = nil
    cancelTimer()
  }

  /// Whether reading is paused by back-pressure, with no read outstanding (for tests).
  var isPaused: Bool { !producing && readOutstandingSince == nil }

  /// Checks the watch now instead of when its timer fires (tests advance their clock, then call
  /// this).
  func checkTimeout() {
    if let deadline = currentDeadline(), deadline <= clock.now(), let watch {
      fail(watch.error)
    }
  }

  // MARK: Delivery

  private func deliver() {
    guard !pending.isEmpty else { return }
    let batch = pending
    pending.removeAll(keepingCapacity: true)
    guard let source else { return }
    if case .stopProducing = source.yield(contentsOf: batch) {
      producing = false
    }
  }

  private func finish(_ error: (any Error)?) {
    deliver()
    guard let source else { return }
    self.source = nil
    if let error {
      source.finish(error)
    } else {
      source.finish()
    }
  }

  private func fail(_ error: any Error) {
    finish(error)
    cancelTimer()
    context?.close(promise: nil)
  }

  // MARK: Timer

  private func armTimer() {
    guard timer == nil, let deadline = currentDeadline() else { return }
    schedule(at: deadline)
  }

  /// When the current watch fails if nothing changes, or `nil` when nothing is being timed (no
  /// watch, or an inactivity watch while no read is outstanding).
  private func currentDeadline() -> NIODeadline? {
    guard let watch else { return nil }
    if let deadline = watch.deadline { return deadline }
    guard let since = readOutstandingSince else { return nil }
    return max(since, tracker.lastRead, watchStarted) + watch.timeout
  }

  /// Schedules a check at `deadline` of the timeout clock. The delay is measured on that clock,
  /// so a test clock that is not advanced never lets a timer expire on its own.
  private func schedule(at deadline: NIODeadline) {
    guard let context else { return }
    let delay = max(deadline - clock.now(), .milliseconds(1))
    timer = context.eventLoop.assumeIsolated().scheduleTask(in: delay) {
      self.timerFired()
    }
  }

  private func timerFired() {
    timer = nil
    guard let deadline = currentDeadline(), let watch else { return }
    if deadline <= clock.now() {
      fail(watch.error)
    } else {
      schedule(at: deadline)
    }
  }

  private func cancelTimer() {
    timer?.cancel()
    timer = nil
  }
}

/// Thread-safe handle the connection uses to tell the bridge when a command starts and ends.
struct BridgeControl: Sendable {
  let eventLoop: any EventLoop
  let bridge: NIOLoopBound<ResponseBridge>

  func beginWatch(timeout: TimeAmount, error: IMAPError) {
    eventLoop.execute { bridge.value.beginWatch(.init(timeout: timeout, error: error)) }
  }

  func endWatch() {
    eventLoop.execute { bridge.value.endWatch() }
  }

  /// Whether reading is paused by back-pressure (for tests).
  func isPaused() async -> Bool {
    (try? await eventLoop.submit { bridge.value.isPaused }.get()) ?? false
  }

  /// Checks the running watch against the clock now (for tests with a hand-advanced clock).
  func checkTimeout() async {
    try? await eventLoop.submit { bridge.value.checkTimeout() }.get()
  }
}
