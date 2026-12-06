import MailTransport
import NIOCore
import NIOIMAP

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
/// Timeouts: the bridge tells a ``TimeoutWatcher`` when reads are requested, completed and paused,
/// and fails the stream with the watch's error and closes the channel when the watch expires.
/// While a command is running (see ``BridgeControl``) and a read is outstanding, the watch checks
/// that bytes keep arriving; time while reading is paused by back-pressure does not count.
/// Connecting is watched differently: one absolute deadline, taken before the TCP connect, covers
/// the TLS handshake and the greeting, whatever arrives meanwhile.
///
/// All state is confined to the channel's event loop.
final class ResponseBridge: ChannelDuplexHandler {
  typealias InboundIn = Response
  typealias OutboundIn = IMAPClientHandler.Message
  typealias OutboundOut = IMAPClientHandler.Message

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
  private let timeouts: TimeoutWatcher
  private var context: ChannelHandlerContext?
  private var pending: [Response] = []
  private var producing = true
  private var deferredRead = false

  init(tracker: ActivityTracker, watch: TimeoutWatcher.Watch, clock: TimeoutClock) {
    self.timeouts = TimeoutWatcher(watch: watch, activity: tracker, clock: clock)
    timeouts.onExpiry = { [weak self] error in self?.fail(error) }
  }

  // MARK: Inbound

  func handlerAdded(context: ChannelHandlerContext) {
    self.context = context
    timeouts.attach(to: context.eventLoop)
  }

  func handlerRemoved(context: ChannelHandlerContext) {
    finish(nil)
    timeouts.detach()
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
    timeouts.readCompleted()
    deliver()
    if !producing { timeouts.readingPaused() }
    context.fireChannelReadComplete()
  }

  func channelInactive(context: ChannelHandlerContext) {
    finish(nil)
    timeouts.cancelTimer()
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
    timeouts.readRequested()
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

  func beginWatch(_ watch: TimeoutWatcher.Watch) {
    timeouts.begin(watch)
  }

  func endWatch() {
    timeouts.end()
  }

  /// Whether reading is paused by back-pressure, with no read outstanding (for tests).
  var isPaused: Bool { !producing && !timeouts.isReadOutstanding }

  /// Checks the watch now instead of when its timer fires (tests advance their clock, then call
  /// this).
  func checkTimeout() {
    timeouts.check()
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
    timeouts.cancelTimer()
    context?.close(promise: nil)
  }
}

/// Thread-safe handle the connection uses to tell the bridge when a command starts and ends.
struct BridgeControl: Sendable {
  let eventLoop: any EventLoop
  let bridge: NIOLoopBound<ResponseBridge>

  func beginWatch(timeout: TimeAmount, error: IMAPError) {
    eventLoop.execute {
      bridge.value.beginWatch(.init(inactivityTimeout: timeout, error: error))
    }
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
