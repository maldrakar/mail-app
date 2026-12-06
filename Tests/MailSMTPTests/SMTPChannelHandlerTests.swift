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

  @Test("waiting for a handshake that was never started fails at once: no unwatched wait")
  func handshakeWithoutUpgrade() throws {
    let (channel, handler) = try makeHandler()
    defer { _ = try? channel.finish() }
    try channel.writeInbound(ByteBuffer(string: "220 ready\r\n"))
    #expect(try handler.greeting.wait().code == 220)
    // STARTTLS answered with 250: the handler puts no TLS on the connection.
    let upgrade = SMTPChannelHandler.Upgrade(
      setup: try TLSClientSetup(options: .init(), host: "127.0.0.1"),
      watch: .init(error: SMTPChannelError.timedOut))
    let reply = handler.request(
      ByteBuffer(string: "STARTTLS\r\n"), watch: .init(error: SMTPChannelError.timedOut),
      upgrade: upgrade)
    try channel.writeInbound(ByteBuffer(string: "250 2.0.0 sure\r\n"))
    #expect(try reply.wait().code == 250)
    #expect(throws: SMTPChannelError.noUpgrade) { try handler.handshake().wait() }
  }

  @Test("the implicit-TLS handshake event does not end the connect watch")
  func implicitHandshakeKeepsConnectWatch() throws {
    let (channel, handler) = try makeHandler()
    defer { _ = try? channel.finish() }
    channel.pipeline.fireUserInboundEventTriggered(
      TLSUserEvent.handshakeCompleted(negotiatedProtocol: nil))
    #expect(!handler.hasFailed)
    // With no upgrade in progress, a handshake event is not a STARTTLS handshake either.
    #expect(throws: SMTPChannelError.noUpgrade) { try handler.handshake().wait() }
  }
}
