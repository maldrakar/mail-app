import Foundation
import MailTransportTestSupport
import NIOCore
import Testing

@testable import MailSMTP

/// About 1 MB of text: far more than the small socket buffers and water marks below hold, so a
/// server that stops reading holds the client back on every platform.
private let bigText = String(
  repeating: "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ-.0123456789-\r\n",
  count: 13_000)
private let bigMail = "MAIL FROM:<alice@example.test> SIZE=\(bigText.utf8.count)"

/// The socket buffers of both ends and the client channel's water marks in the back-pressure
/// tests: set explicitly, so the point where the client must stop does not depend on the
/// platform's defaults (Linux and macOS size and grow them differently).
private let smallBuffer = 8 * 1024
private let waterMark = ChannelOptions.Types.WriteBufferWaterMark(low: 8 * 1024, high: 16 * 1024)
/// The most the client's channel may hold at any moment: the client writes a chunk only while the
/// channel is writable, that is while it holds at most the high water mark, so at most that plus
/// one chunk (64 KiB, a little more after dot-stuffing).
private let channelLimit = Int(waterMark.high) + 64 * 1024 + 8 * 1024

extension SMTPProbe {
  /// Returns once the client's channel is connected.
  fileprivate func untilActive() async {
    while !(await isActive()) { await Task.yield() }
  }

  /// Returns once the client has stopped writing the message because the channel takes no more:
  /// a chunk waits for the channel, which is not writable, so nothing more is written until the
  /// channel drains. Decided on the event loop, without waiting for time. Returns the flow at that
  /// moment, or `nil` when the client handed over at least `total` bytes without being held back,
  /// or the session failed first.
  fileprivate func untilHeldBack(total: Int) async -> SMTPChannelHandler.DataFlow? {
    while true {
      if let flow = await control?.dataFlow() {
        if flow.waitingForChannel, !flow.channelWritable { return flow }
        if flow.failed || flow.written >= total { return nil }
      }
      await Task.yield()
    }
  }
}

extension SMTPServerSession {
  /// Greeting, EHLO, AUTH, MAIL, RCPT and DATA up to the 354. With `pausingReads`, stops reading
  /// before the 354, so none of the data is read until ``resumeReading()``, however late the
  /// script runs again.
  fileprivate func upToData(
    mail: String = "MAIL FROM:<alice@example.test> SIZE=\(sampleSize)", pausingReads: Bool = false
  ) async throws {
    try await open()
    try await expect(mail)
    try await send(lines: "250 2.1.0 Ok")
    try await expect("RCPT TO:<bob@example.test>")
    try await send(lines: "250 2.1.5 Ok")
    try await expect("DATA")
    if pausingReads { try await pauseReading() }
    try await send(lines: "354 Go ahead")
  }
}

/// A send running in its own task, with the clock and the probe the test drives it by.
private struct RunningSend {
  let clock = ManualClock()
  let probe: SMTPProbe
  let task: Task<SMTPSendReport, Never>
  let file: MessageFile

  init(
    _ server: SMTPScriptedServer, file: MessageFile,
    security: SMTPConfiguration.Security = .plaintextLoopbackOnlyForTesting,
    smallBuffers: Bool = false
  ) {
    probe =
      smallBuffers
      ? SMTPProbe(sendBufferSize: smallBuffer, writeBufferWaterMark: waterMark) : SMTPProbe()
    let client = server.client(clock: clock, probe: probe, security: security)
    self.file = file
    task = Task { [file] in
      await client.send(file.message(), envelope: sampleEnvelope, credentials: alice)
    }
  }

  /// Advances the clock by `duration` and checks the client's watch.
  func advance(by duration: Duration) async {
    clock.advance(by: duration)
    await probe.checkTimeout()
  }

  /// Advances the clock by `duration`, expects that to end the session (a watch expired), and
  /// returns the outcome. When nothing expired, records an issue and closes the connection, so
  /// the test fails at once instead of waiting for the hang limit.
  func outcome(
    afterExpiryIn duration: Duration, sourceLocation: SourceLocation = #_sourceLocation
  ) async -> SMTPSendReport {
    await advance(by: duration)
    if !(await probe.hasFailed()) {
      Issue.record("no watch expired after \(duration)", sourceLocation: sourceLocation)
      try? await probe.control?.channel.close()
    }
    return await task.value
  }

  /// Advances the clock by `duration` and expects the session to go on.
  func stillWaiting(
    after duration: Duration, sourceLocation: SourceLocation = #_sourceLocation
  ) async {
    await advance(by: duration)
    #expect(!(await probe.hasFailed()), sourceLocation: sourceLocation)
  }
}

@Suite("Timeouts", .hangTimeLimit)
struct SMTPTimeoutTests {
  @Test("no greeting before the connect deadline: timed out at the greeting, no QUIT")
  func greetingTimeout() async throws {
    let server = try await SMTPScriptedServer.start { session in
      try await session.expectEnd("no QUIT after a timeout")
    }
    defer { server.stop() }
    let running = RunningSend(server, file: try MessageFile())
    await running.probe.untilActive()
    await running.stillWaiting(after: .seconds(59))
    let report = await running.outcome(afterExpiryIn: .seconds(2))
    try await server.result()
    #expect(
      report.outcome
        == .notSent(SMTPFailure(step: .greeting, reason: .noAnswer(.timedOut))))
  }

  @Test("implicit TLS, silent after the handshake: the connect deadline still covers the greeting")
  func implicitTLSGreetingTimeout() async throws {
    let handshook = Gate()
    let server = try await SMTPScriptedServer.start(tls: try serverTLS()) { session in
      await session.handshakeCompleted()
      handshook.open()
      try await session.expectEnd("no QUIT after a timeout")
    }
    defer { server.stop() }
    let running = RunningSend(server, file: try MessageFile(), security: .tls(testTLS))
    await handshook.wait()
    await running.stillWaiting(after: .seconds(59))
    let report = await running.outcome(afterExpiryIn: .seconds(2))
    try await server.result()
    #expect(
      report.outcome
        == .notSent(SMTPFailure(step: .greeting, reason: .noAnswer(.timedOut))))
  }

  @Test("no reply to MAIL within the reply timeout: timed out at MAIL, no QUIT")
  func replyTimeout() async throws {
    let read = Gate()
    let server = try await SMTPScriptedServer.start { session in
      try await session.open()
      _ = try await session.line()
      read.open()
      try await session.expectEnd("no QUIT after a timeout")
    }
    defer { server.stop() }
    let running = RunningSend(server, file: try MessageFile())
    await read.wait()
    await running.stillWaiting(after: .seconds(119))
    let report = await running.outcome(afterExpiryIn: .seconds(2))
    try await server.result()
    #expect(
      report.outcome
        == .notSent(SMTPFailure(step: .mailFrom, reason: .noAnswer(.timedOut))))
    #expect(report.outcome.failure?.serverAnswered == false)
  }

  @Test("the reply to the end of data gets the longer wait, then may have been accepted")
  func finalReplyTimeout() async throws {
    let read = Gate()
    let server = try await SMTPScriptedServer.start { session in
      try await session.upToData()
      _ = try await session.readData()
      read.open()
      try await session.expectEnd("no QUIT after a timeout")
    }
    defer { server.stop() }
    let running = RunningSend(server, file: try MessageFile())
    await read.wait()
    await running.stillWaiting(after: .seconds(150))
    let report = await running.outcome(afterExpiryIn: .seconds(500))
    try await server.result()
    #expect(
      report.outcome
        == .mayHaveBeenAccepted(SMTPFailure(step: .endOfData, reason: .noAnswer(.timedOut))))
  }

  @Test("a server that stops reading during the data times out the data block: not sent")
  func dataBlockTimeout() async throws {
    let server = try await SMTPScriptedServer.start(receiveBufferSize: smallBuffer) { session in
      try await session.upToData(mail: bigMail, pausingReads: true)
      _ = try? await session.readToEnd()
    }
    defer { server.stop() }
    let running = RunningSend(server, file: try MessageFile(bigText), smallBuffers: true)
    #expect(await running.probe.untilHeldBack(total: bigText.utf8.count) != nil)
    await running.stillWaiting(after: .seconds(179))
    let report = await running.outcome(afterExpiryIn: .seconds(2))
    server.stop()
    #expect(
      report.outcome
        == .notSent(SMTPFailure(step: .messageContent, reason: .noAnswer(.timedOut))))
  }

  @Test("QUIT never hangs: a server that does not answer it cannot hold the send")
  func quitWithoutAnswer() async throws {
    let read = Gate()
    let server = try await SMTPScriptedServer.start { session in
      try await session.open()
      try await session.acceptMessage()
      try await session.expect("QUIT")
      read.open()
      _ = try await session.readToEnd()
    }
    defer { server.stop() }
    let running = RunningSend(server, file: try MessageFile())
    await read.wait()
    await running.stillWaiting(after: .seconds(9))
    let report = await running.outcome(afterExpiryIn: .seconds(2))
    try await server.result()
    #expect(report.outcome == .sent(reply("250 2.0.0 Ok: queued as 12345")))
  }
}

@Suite("Streaming", .hangTimeLimit)
struct SMTPStreamingTests {
  @Test("back-pressure: the client stops at the channel's limit and memory stays bounded")
  func backPressure() async throws {
    let resume = Gate()
    // Small reads once the server reads: the client's channel drains in pieces, so the client
    // often hands over a chunk while the channel still holds the end of the previous one.
    let server = try await SMTPScriptedServer.start(
      receiveBufferSize: smallBuffer, readSize: 256
    ) { session in
      try await session.upToData(mail: bigMail, pausingReads: true)
      await resume.wait()
      try await session.resumeReading()
      let data = try await session.readData()
      #expect(data == Array(bigText.utf8))
      try await session.send(lines: "250 2.0.0 Ok")
      try await session.quit()
    }
    defer { server.stop() }
    let running = RunningSend(server, file: try MessageFile(bigText), smallBuffers: true)
    // The server reads none of the data until the client has stopped.
    let stopped = await running.probe.untilHeldBack(total: bigText.utf8.count)
    resume.open()
    if let stopped {
      // Well short of the message (the kernel's buffers take more than SO_SNDBUF and SO_RCVBUF
      // say: about 230 KB on macOS), and the channel holds no more than its limit.
      #expect(stopped.written <= bigText.utf8.count / 2)
      #expect(stopped.channelBuffered <= channelLimit)
    } else {
      Issue.record("the client handed over the whole message without being held back")
    }
    let report = await running.task.value
    try await server.result()
    #expect(report.outcome == .sent(reply("250 2.0.0 Ok")))
    // The channel never held more than its limit, also while the server read.
    #expect(running.probe.maximumBufferedBytes <= channelLimit)
  }

  @Test("the connection closing during the data: not sent, no answer")
  func closedDuringData() async throws {
    let close = Gate()
    let server = try await SMTPScriptedServer.start(receiveBufferSize: smallBuffer) { session in
      try await session.upToData(mail: bigMail, pausingReads: true)
      await close.wait()
      await session.close()
    }
    defer { server.stop() }
    let running = RunningSend(server, file: try MessageFile(bigText), smallBuffers: true)
    #expect(await running.probe.untilHeldBack(total: bigText.utf8.count) != nil)
    close.open()
    let report = await running.task.value
    try await server.result()
    guard case .notSent(let failure) = report.outcome,
      case .noAnswer(.connectionClosed) = failure.reason
    else {
      Issue.record("expected notSent with connectionClosed, got \(report.outcome)")
      return
    }
    #expect(failure.step == .messageContent)
    #expect(!failure.serverAnswered)
  }

  @Test("the connection closing after the end of data, before a reply: may have been accepted")
  func closedAfterEndOfData() async throws {
    let server = try await SMTPScriptedServer.start { session in
      try await session.upToData()
      _ = try await session.readData()
      await session.close()
    }
    defer { server.stop() }
    let running = RunningSend(server, file: try MessageFile())
    let report = await running.task.value
    try await server.result()
    guard case .mayHaveBeenAccepted(let failure) = report.outcome,
      case .noAnswer(.connectionClosed) = failure.reason
    else {
      Issue.record("expected mayHaveBeenAccepted, got \(report.outcome)")
      return
    }
    #expect(failure.step == .endOfData)
    #expect(!failure.serverAnswered)
  }

  @Test("a failure recorded before the terminator is handed over: nothing written, not sent")
  func failureBeforeTerminator() async throws {
    let server = try await SMTPScriptedServer.start { session in
      try await session.open()
      try await session.expect("MAIL FROM:<alice@example.test> SIZE=0")
      try await session.send(lines: "250 2.1.0 Ok")
      try await session.expect("RCPT TO:<bob@example.test>")
      try await session.send(lines: "250 2.1.5 Ok")
      try await session.expect("DATA")
      // The 354 and, in the same write, a reply nothing asked for: the client records the
      // protocol violation before its task goes on. The message is empty, so the next thing the
      // client would write is the terminator.
      try await session.send(lines: "354 Go ahead", "250 unasked")
      try await session.expectEnd("no terminator after a recorded failure")
    }
    defer { server.stop() }
    let file = try MessageFile("")
    let report = await server.client().send(
      file.message(), envelope: sampleEnvelope, credentials: alice)
    try await server.result()
    guard case .notSent(let failure) = report.outcome, case .protocolViolation = failure.reason
    else {
      Issue.record("expected notSent with a protocol violation, got \(report.outcome)")
      return
    }
    #expect(failure.step == .messageContent)
  }
}

@Suite("Cancellation", .hangTimeLimit)
struct SMTPCancellationTests {
  @Test("cancelled while waiting for the greeting")
  func atGreeting() async throws {
    let server = try await SMTPScriptedServer.start { session in
      _ = try await session.readToEnd()
    }
    defer { server.stop() }
    let running = RunningSend(server, file: try MessageFile())
    await running.probe.untilActive()
    running.task.cancel()
    let report = await running.task.value
    try await server.result()
    guard case .notSent(let failure) = report.outcome else {
      Issue.record("expected notSent, got \(report.outcome)")
      return
    }
    #expect(failure.reason == .noAnswer(.cancelled))
    #expect([.connect, .greeting].contains(failure.step))
  }

  @Test("cancelled while waiting for the reply to MAIL: not sent, no QUIT")
  func atMail() async throws {
    let read = Gate()
    let server = try await SMTPScriptedServer.start { session in
      try await session.open()
      _ = try await session.line()
      read.open()
      try await session.expectEnd("no QUIT after cancellation")
    }
    defer { server.stop() }
    let running = RunningSend(server, file: try MessageFile())
    await read.wait()
    running.task.cancel()
    let report = await running.task.value
    try await server.result()
    #expect(
      report.outcome == .notSent(SMTPFailure(step: .mailFrom, reason: .noAnswer(.cancelled))))
  }

  @Test("cancelled while the data waits for the channel: not sent")
  func duringData() async throws {
    let server = try await SMTPScriptedServer.start(receiveBufferSize: smallBuffer) { session in
      try await session.upToData(mail: bigMail, pausingReads: true)
      _ = try? await session.readToEnd()
    }
    defer { server.stop() }
    let running = RunningSend(server, file: try MessageFile(bigText), smallBuffers: true)
    #expect(await running.probe.untilHeldBack(total: bigText.utf8.count) != nil)
    running.task.cancel()
    let report = await running.task.value
    server.stop()
    #expect(
      report.outcome
        == .notSent(SMTPFailure(step: .messageContent, reason: .noAnswer(.cancelled))))
  }

  @Test("cancelled after the end of data, before the reply: may have been accepted")
  func afterEndOfData() async throws {
    let read = Gate()
    let server = try await SMTPScriptedServer.start { session in
      try await session.upToData()
      _ = try await session.readData()
      read.open()
      try await session.expectEnd("no QUIT after cancellation")
    }
    defer { server.stop() }
    let running = RunningSend(server, file: try MessageFile())
    await read.wait()
    running.task.cancel()
    let report = await running.task.value
    try await server.result()
    #expect(
      report.outcome
        == .mayHaveBeenAccepted(SMTPFailure(step: .endOfData, reason: .noAnswer(.cancelled))))
  }

  @Test("cancelled during the check")
  func check() async throws {
    let read = Gate()
    let server = try await SMTPScriptedServer.start { session in
      try await session.greet()
      try await session.ehlo()
      _ = try await session.line()
      read.open()
      try await session.expectEnd("no QUIT after cancellation")
    }
    defer { server.stop() }
    let client = server.client()
    let task = Task { try await client.check(credentials: alice) }
    await read.wait()
    task.cancel()
    let result = await task.result
    try await server.result()
    #expect(throws: SMTPFailure(step: .authentication, reason: .noAnswer(.cancelled))) {
      try result.get()
    }
  }
}
