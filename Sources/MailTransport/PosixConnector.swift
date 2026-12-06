import NIOCore
import NIOPosix

/// Opens a connection to a mail server with SwiftNIO sockets (NIOPosix), with TLS from
/// swift-nio-ssl (BoringSSL) from the first byte when asked. Used on every platform for now; a
/// Network.framework connector (through swift-nio-transport-services, for iOS) would be another
/// implementation.
public struct PosixConnector: Sendable {
  /// Creates a connector on NIO's shared event loop group.
  public init() {}

  /// Connects to `host` and `port`, adds `tls`'s handlers when it is given (implicit TLS; `nil`
  /// is plaintext, also the start of a STARTTLS session), then calls `initialize` on the
  /// channel's event loop to add the protocol's handlers above, and returns what it returns.
  ///
  /// `connectTimeout` bounds the TCP connect, which then fails with
  /// `ChannelError.connectTimeout`. A protocol client takes its connect deadline
  /// (``TimeoutClock/deadline(after:)`` with the same timeout) before calling this, and gives it
  /// to the ``TimeoutWatcher`` that `initialize` sets up, whose watch then fails the connection
  /// when the TLS handshake and the server's greeting are not done by that deadline.
  public func connect<Output: Sendable>(
    host: String, port: Int, tls: TLSClientSetup?, connectTimeout: Duration,
    initialize: @escaping @Sendable (any Channel) throws -> Output
  ) async throws -> Output {
    let bootstrap = ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
      .connectTimeout(TimeAmount(connectTimeout))
      .channelOption(
        ChannelOptions.recvAllocator,
        value: AdaptiveRecvByteBufferAllocator(minimum: 1024, initial: 16_384, maximum: 65_536))
    return try await bootstrap.connect(host: host, port: port) { channel in
      channel.eventLoop.makeCompletedFuture {
        if let tls {
          try tls.addHandlers(to: channel.pipeline.syncOperations)
        }
        return try initialize(channel)
      }
    }
  }
}
