import MailTransport
import MailTransportTestSupport
import NIOCore
import NIOEmbedded
import NIOTLS
import Testing

@testable import MailSMTP

/// The handler on an embedded channel: no sockets, no time, everything on the test's thread.
@Suite("Channel handler")
struct SMTPChannelHandlerTests {
  private func makeHandler() throws -> (EmbeddedChannel, SMTPChannelHandler) {
    let channel = EmbeddedChannel()
    let clock = ManualClock().timeoutClock
    let handler = SMTPChannelHandler(
      eventLoop: channel.eventLoop,
      tracker: ActivityTracker(statistics: TransportStatistics(), clock: clock),
      connectWatch: .init(
        deadline: clock.deadline(after: .seconds(60)), error: SMTPChannelError.timedOut),
      clock: clock, parser: ReplyParser(maximumLineLength: 512, maximumLines: 16),
      statistics: SMTPStatistics())
    try channel.pipeline.syncOperations.addHandler(handler)
    return (channel, handler)
  }

  /// Runs the channel's loop and returns the future's result. A future still pending fails the
  /// test (``Testing/Issue``) instead of blocking it, as `wait()` on the embedded loop would.
  private func completed<T>(
    _ future: EventLoopFuture<T>, on channel: EmbeddedChannel,
    sourceLocation: SourceLocation = #_sourceLocation
  ) throws -> Result<T, any Error> {
    var result: Result<T, any Error>?
    future.assumeIsolated().whenComplete { result = $0 }
    channel.embeddedEventLoop.run()
    return try #require(result, "the future is still pending", sourceLocation: sourceLocation)
  }

  @Test("waiting for a handshake that was never started fails at once: no unwatched wait")
  func handshakeWithoutUpgrade() throws {
    let (channel, handler) = try makeHandler()
    defer { _ = try? channel.finish() }
    try channel.writeInbound(ByteBuffer(string: "220 ready\r\n"))
    #expect(try completed(handler.greeting, on: channel).get().code == 220)
    // STARTTLS answered with 250: the handler puts no TLS on the connection.
    let upgrade = SMTPChannelHandler.Upgrade(
      setup: try TLSClientSetup(options: .init(), host: "127.0.0.1"),
      watch: .init(error: SMTPChannelError.timedOut))
    let reply = handler.request(
      ByteBuffer(string: "STARTTLS\r\n"), watch: .init(error: SMTPChannelError.timedOut),
      upgrade: upgrade)
    try channel.writeInbound(ByteBuffer(string: "250 2.0.0 sure\r\n"))
    #expect(try completed(reply, on: channel).get().code == 250)
    let handshake = try completed(handler.handshake(), on: channel)
    #expect(throws: SMTPChannelError.noUpgrade) { try handshake.get() }
  }

  @Test("the implicit-TLS handshake event does not end the connect watch")
  func implicitHandshakeKeepsConnectWatch() throws {
    let (channel, handler) = try makeHandler()
    defer { _ = try? channel.finish() }
    channel.pipeline.fireUserInboundEventTriggered(
      TLSUserEvent.handshakeCompleted(negotiatedProtocol: nil))
    #expect(!handler.hasFailed)
    // With no upgrade in progress, a handshake event is not a STARTTLS handshake either.
    let handshake = try completed(handler.handshake(), on: channel)
    #expect(throws: SMTPChannelError.noUpgrade) { try handshake.get() }
  }
}
