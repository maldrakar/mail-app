import Foundation
import NIOCore
import NIOIMAP
import NIOPosix
import NIOSSL
import Synchronization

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

/// SwiftNIO sockets (NIOPosix) with TLS from swift-nio-ssl (BoringSSL). Used on every platform
/// for now.
struct PosixTransport: IMAPTransport {
  func connect(
    _ configuration: IMAPConfiguration,
    installPipeline: @escaping @Sendable (any Channel) throws -> PipelineHandles
  ) async throws -> PipelineHandles {
    let tls = try Self.makeTLS(configuration)
    let bootstrap = ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
      .connectTimeout(TimeAmount(configuration.connectTimeout))
      .channelOption(
        ChannelOptions.recvAllocator,
        value: AdaptiveRecvByteBufferAllocator(minimum: 1024, initial: 16_384, maximum: 65_536))
    return try await bootstrap.connect(host: configuration.host, port: configuration.port) {
      channel in
      channel.eventLoop.makeCompletedFuture {
        if let tls {
          let handler = try NIOSSLClientHandler(
            context: tls.context, serverHostname: tls.serverName)
          try channel.pipeline.syncOperations.addHandler(handler)
        }
        return try installPipeline(channel)
      }
    }
  }

  private struct TLSSetup: Sendable {
    var context: NIOSSLContext
    var serverName: String?
  }

  private static func makeTLS(_ configuration: IMAPConfiguration) throws -> TLSSetup? {
    guard case .tls(let options) = configuration.security else { return nil }
    var tls = TLSConfiguration.makeClientConfiguration()
    tls.certificateVerification = .fullVerification
    tls.minimumTLSVersion = .tlsv12
    switch options.trustRoots {
    case .system:
      tls.trustRoots = .default
    case .pemCertificates(let pem):
      let certificates: [NIOSSLCertificate]
      do {
        certificates = try NIOSSLCertificate.fromPEMBytes(Array(pem))
      } catch {
        throw IMAPError.invalidConfiguration("the trust root PEM cannot be read: \(error)")
      }
      guard !certificates.isEmpty else {
        throw IMAPError.invalidConfiguration("the trust root PEM holds no certificate")
      }
      tls.trustRoots = .certificates(certificates)
    }
    let context: NIOSSLContext
    do {
      context = try NIOSSLContext(configuration: tls)
    } catch {
      throw IMAPError.invalidConfiguration("TLS cannot be set up: \(error)")
    }
    // SNI cannot carry an IP address; without a name, NIOSSL checks the certificate against the
    // peer's IP address instead.
    let name =
      options.serverName
      ?? (IMAPConfiguration.isIPAddress(configuration.host) ? nil : configuration.host)
    return TLSSetup(context: context, serverName: name)
  }
}

/// What the pipeline installation hands back to the connection.
struct PipelineHandles: Sendable {
  var channel: any Channel
  var responses: ResponseSequence
  var control: BridgeControl
  var statistics: TransportStatistics
}

/// Counters for tests and diagnostics.
final class TransportStatistics: Sendable {
  /// Bytes of decrypted IMAP data received from the server.
  let bytesReceived = Atomic<Int>(0)
}

typealias ResponseSequence = NIOThrowingAsyncSequenceProducer<
  Response, any Error, NIOAsyncSequenceProducerBackPressureStrategies.HighLowWatermark,
  ResponseBridge.Delegate
>

extension IMAPTransport {
  /// Connects and installs the IMAP pipeline: an activity tracker on the decrypted bytes, the
  /// swift-nio-imap codec with the configured size limit, and the bridge to async code.
  func open(_ configuration: IMAPConfiguration) async throws -> PipelineHandles {
    let limit = configuration.effectiveResponseSizeLimit
    let connectTimeout = TimeAmount(configuration.connectTimeout)
    return try await connect(configuration) { channel in
      let statistics = TransportStatistics()
      let tracker = ActivityTracker(statistics: statistics)
      let bridge = ResponseBridge(
        tracker: tracker, watch: .init(timeout: connectTimeout, error: .connectTimeout))
      let operations = channel.pipeline.syncOperations
      try operations.addHandler(tracker)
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
        statistics: statistics)
    }
  }
}
