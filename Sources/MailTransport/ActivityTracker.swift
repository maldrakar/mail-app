import NIOCore
import Synchronization

/// Records when decrypted bytes last arrived. Added to the pipeline above TLS and below the
/// protocol's decoder, so a ``TimeoutWatcher`` sees progress even while one long protocol element
/// (a response, a reply) is still incomplete. Passes every buffer on unchanged.
///
/// Confined to its channel's event loop, like every channel handler.
public final class ActivityTracker: ChannelInboundHandler {
  public typealias InboundIn = ByteBuffer
  public typealias InboundOut = ByteBuffer

  private let statistics: TransportStatistics
  private let clock: TimeoutClock

  /// When bytes last arrived, on the tracker's clock; when it was created until the first read.
  public private(set) var lastRead: NIODeadline

  /// Creates a tracker that counts the bytes it sees in `statistics` and times them on `clock`.
  public init(statistics: TransportStatistics, clock: TimeoutClock) {
    self.statistics = statistics
    self.clock = clock
    self.lastRead = clock.now()
  }

  public func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    lastRead = clock.now()
    statistics.bytesReceived.add(unwrapInboundIn(data).readableBytes, ordering: .relaxed)
    context.fireChannelRead(data)
  }
}

/// Counters for tests and diagnostics.
public final class TransportStatistics: Sendable {
  /// Bytes of decrypted protocol data received from the server.
  public let bytesReceived = Atomic<Int>(0)

  /// Creates counters at zero.
  public init() {}
}
