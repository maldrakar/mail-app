import NIOCore
import NIOIMAP
import Synchronization

/// Records when decrypted bytes last arrived, below the IMAP codec, so the inactivity timeout sees
/// progress even while one long response element is still incomplete.
final class ActivityTracker: ChannelInboundHandler {
  typealias InboundIn = ByteBuffer
  typealias InboundOut = ByteBuffer

  private let statistics: TransportStatistics
  private(set) var lastRead = NIODeadline.now()

  init(statistics: TransportStatistics) {
    self.statistics = statistics
  }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    lastRead = .now()
    statistics.bytesReceived.add(unwrapInboundIn(data).readableBytes, ordering: .relaxed)
    context.fireChannelRead(data)
  }
}

/// The last handler of the pipeline: hands responses to async code with back-pressure, and
/// enforces the inactivity timeout.
///
/// Back-pressure: responses go into a `NIOThrowingAsyncSequenceProducer` with a high/low
/// watermark. When the consumer falls behind and the buffer passes the high watermark, this
/// handler stops passing `read()` down the pipeline, so the socket is not read, the kernel buffers
/// fill and TCP flow control slows the server. Reading resumes when the consumer drains the buffer
/// below the low watermark. Memory is therefore bounded by the watermark times the largest
/// element (a network read of at most 64 KiB, or one response element within the size limit),
/// plus the kernel's socket buffers.
///
/// Timeout: while a command is running (see ``BridgeControl``) and a read is outstanding, the
/// handler checks that bytes keep arriving; when none arrived for the configured time it fails the
/// stream with the configured error and closes the channel. Time while reading is paused by
/// back-pressure does not count.
///
/// All state is confined to the channel's event loop.
final class ResponseBridge: ChannelDuplexHandler {
  typealias InboundIn = Response
  typealias OutboundIn = IMAPClientHandler.Message
  typealias OutboundOut = IMAPClientHandler.Message

  struct Watch {
    var timeout: TimeAmount
    var error: IMAPError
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
  private var context: ChannelHandlerContext?
  private var pending: [Response] = []
  private var producing = true
  private var deferredRead = false
  private var watch: Watch?
  private var watchStarted = NIODeadline.now()
  private var readOutstandingSince: NIODeadline?
  private var timer: Scheduled<Void>?

  init(tracker: ActivityTracker, watch: Watch) {
    self.tracker = tracker
    self.watch = watch
  }

  // MARK: Inbound

  func handlerAdded(context: ChannelHandlerContext) {
    self.context = context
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
    readOutstandingSince = nil
    deliver()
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
    if readOutstandingSince == nil { readOutstandingSince = .now() }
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
    watchStarted = .now()
    cancelTimer()
    armTimer()
  }

  func endWatch() {
    watch = nil
    cancelTimer()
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

  // MARK: Inactivity timer

  private func armTimer() {
    guard timer == nil, let watch, let since = readOutstandingSince else { return }
    schedule(at: quietSince(since) + watch.timeout)
  }

  private func quietSince(_ readSince: NIODeadline) -> NIODeadline {
    max(readSince, tracker.lastRead, watchStarted)
  }

  private func schedule(at deadline: NIODeadline) {
    guard let context else { return }
    timer = context.eventLoop.assumeIsolated().scheduleTask(deadline: deadline) {
      self.timerFired()
    }
  }

  private func timerFired() {
    timer = nil
    guard let watch, let since = readOutstandingSince else { return }
    let deadline = quietSince(since) + watch.timeout
    if deadline <= .now() {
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
}
