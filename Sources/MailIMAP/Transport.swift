import Foundation
import MailTransport
import NIOCore
import NIOIMAP

/// The seam between the connection and the network stack.
///
/// A transport opens a byte stream to the server, puts TLS on it when the configuration asks for
/// it, then calls `installPipeline`, which adds the IMAP codec and the bridge to async code on top.
/// Everything above works on a NIO `Channel`, so a Network.framework transport (through
/// swift-nio-transport-services, for iOS) only needs to provide another implementation of this
/// protocol. STARTTLS would also live here: connect in plaintext, read the greeting, send STARTTLS
/// and insert the TLS handler below the codec before continuing.
protocol IMAPTransport: Sendable {
  func connect(
    _ configuration: IMAPConfiguration,
    installPipeline: @escaping @Sendable (any Channel) throws -> PipelineHandles
  ) async throws -> PipelineHandles
}

/// SwiftNIO sockets (NIOPosix) with TLS from swift-nio-ssl (BoringSSL), through the shared
/// transport's ``PosixConnector``. Used on every platform for now.
struct PosixTransport: IMAPTransport {
  func connect(
    _ configuration: IMAPConfiguration,
    installPipeline: @escaping @Sendable (any Channel) throws -> PipelineHandles
  ) async throws -> PipelineHandles {
    let tls = try Self.makeTLS(configuration)
    return try await PosixConnector().connect(
      host: configuration.host, port: configuration.port, tls: tls,
      connectTimeout: configuration.connectTimeout, initialize: installPipeline)
  }

  private static func makeTLS(_ configuration: IMAPConfiguration) throws(IMAPError)
    -> TLSClientSetup?
  {
    guard case .tls(let options) = configuration.security else { return nil }
    do {
      return try TLSClientSetup(options: options, host: configuration.host)
    } catch {
      throw .invalidConfiguration(error.detail)
    }
  }
}

/// What the pipeline installation hands back to the connection.
struct PipelineHandles: Sendable {
  var channel: any Channel
  var responses: ResponseSequence
  var control: BridgeControl
  var statistics: TransportStatistics
  var answers: SnifferControl
}

typealias ResponseSequence = NIOThrowingAsyncSequenceProducer<
  Response, any Error, NIOAsyncSequenceProducerBackPressureStrategies.HighLowWatermark,
  ResponseBridge.Delegate
>

extension IMAPTransport {
  /// Connects and installs the IMAP pipeline: an activity tracker on the decrypted bytes, the
  /// sniffer that keeps an early answer to APPEND (``EarlyAnswerSniffer``), the swift-nio-imap
  /// codec with the configured size limit, and the bridge to async code.
  ///
  /// ``IMAPConfiguration/connectTimeout`` is one deadline, taken here: the transport bounds the
  /// TCP connect by it, and the bridge fails with ``IMAPError/connectTimeout`` when the TLS
  /// handshake and the greeting are not done by the same deadline.
  func open(_ configuration: IMAPConfiguration, clock: TimeoutClock) async throws
    -> PipelineHandles
  {
    let limit = configuration.effectiveResponseSizeLimit
    let deadline = clock.deadline(after: configuration.connectTimeout)
    return try await connect(configuration) { channel in
      let statistics = TransportStatistics()
      let tracker = ActivityTracker(statistics: statistics, clock: clock)
      let bridge = ResponseBridge(
        tracker: tracker,
        watch: .init(deadline: deadline, error: IMAPError.connectTimeout),
        clock: clock)
      let operations = channel.pipeline.syncOperations
      let sniffer = EarlyAnswerSniffer()
      try operations.addHandler(tracker)
      try operations.addHandler(sniffer)
      try operations.addHandler(
        IMAPClientHandler(
          parserOptions: ResponseParser.Options(bufferLimit: limit, literalSizeLimit: limit),
          maximumBufferSize: limit))
      try operations.addHandler(bridge)
      let bound = NIOLoopBound(bridge, eventLoop: channel.eventLoop)
      let delegate = ResponseBridge.Delegate(eventLoop: channel.eventLoop, bridge: bound)
      let made = ResponseSequence.makeSequence(
        backPressureStrategy: .init(lowWatermark: 4, highWatermark: 16),
        finishOnDeinit: true, delegate: delegate)
      bridge.source = made.source
      return PipelineHandles(
        channel: channel, responses: made.sequence,
        control: BridgeControl(eventLoop: channel.eventLoop, bridge: bound),
        statistics: statistics,
        answers: SnifferControl(
          eventLoop: channel.eventLoop,
          sniffer: NIOLoopBound(sniffer, eventLoop: channel.eventLoop)))
    }
  }
}
