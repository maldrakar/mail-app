import Foundation
import MailTransportTestSupport
import NIOCore
import Testing

@testable import MailSMTP

/// About 8 MB of text: more than the socket buffers of a loopback connection hold, so a server
/// that stops reading holds the client back.
private let bigText = String(
  repeating: "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ-.0123456789-\r\n",
  count: 100_000)
private let bigMail = "MAIL FROM:<alice@example.test> SIZE=\(bigText.utf8.count)"

extension SMTPProbe {
  /// Returns once the client's channel is connected.
  fileprivate func untilActive() async {
    while !(await isActive()) { await Task.yield() }
  }

  /// Returns once the client's channel stops taking writes (back-pressure).
  fileprivate func untilUnwritable() async {
    while true {
      if let channel = control?.channel,
        (try? await channel.eventLoop.submit { !channel.isWritable }.get()) == true
      {
        return
      }
      await Task.yield()
    }
  }
}

extension SMTPServerSession {
  /// Greeting, EHLO, AUTH, MAIL, RCPT and DATA up to the 354.
  fileprivate func upToData(mail: String = "MAIL FROM:<alice@example.test> SIZE=\(sampleSize)")
    async throws
  {
    try await open()
    try await expect(mail)
    try await send(lines: "250 2.1.0 Ok")
    try await expect("RCPT TO:<bob@example.test>")
    try await send(lines: "250 2.1.5 Ok")
    try await expect("DATA")
    try await send(lines: "354 Go ahead")
  }
}

/// A send running in its own task, with the clock and the probe the test drives it by.
private struct RunningSend {
  let clock = ManualClock()
  let probe = SMTPProbe()
  let task: Task<SMTPSendReport, Never>
  let file: MessageFile

  init(_ server: SMTPScriptedServer, file: MessageFile) {
    let client = server.client(clock: clock, probe: probe)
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
}

@Suite("Timeouts", .hangTimeLimit)
struct SMTPTimeoutTests {
  @Test("no greeting before the connect deadline: timed out at the greeting, no QUIT")
  func greetingTimeout() async throws {
    let server = try await SMTPScriptedServer.start { session in
      let rest = try await session.readToEnd()
      #expect(rest.isEmpty)
    }
    defer { server.stop() }
    let running = RunningSend(server, file: try MessageFile())
    await running.probe.untilActive()
    await running.advance(by: .seconds(59))
    #expect(await running.probe.isActive())
    await running.advance(by: .seconds(2))
    let report = await running.task.value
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
      let rest = try await session.readToEnd()
      #expect(!rest.contains(ascii: "QUIT"))
    }
    defer { server.stop() }
    let running = RunningSend(server, file: try MessageFile())
    await read.wait()
    await running.advance(by: .seconds(119))
    #expect(await running.probe.isActive())
    await running.advance(by: .seconds(2))
    let report = await running.task.value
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
      _ = try await session.readToEnd()
    }
    defer { server.stop() }
    let running = RunningSend(server, file: try MessageFile())
    await read.wait()
    await running.advance(by: .seconds(150))
    #expect(await running.probe.isActive())
    await running.advance(by: .seconds(500))
    let report = await running.task.value
    try await server.result()
    #expect(
      report.outcome
        == .mayHaveBeenAccepted(SMTPFailure(step: .endOfData, reason: .noAnswer(.timedOut))))
  }

  @Test("a server that stops reading during the data times out the data block: not sent")
  func dataBlockTimeout() async throws {
    let server = try await SMTPScriptedServer.start { session in
      try await session.upToData(mail: bigMail)
      try await session.pauseReading()
      _ = try? await session.readToEnd()
    }
    defer { server.stop() }
    let running = RunningSend(server, file: try MessageFile(bigText))
    await running.probe.untilUnwritable()
    await running.advance(by: .seconds(181))
    let report = await running.task.value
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
    await running.advance(by: .seconds(11))
    let report = await running.task.value
    try await server.result()
    #expect(report.outcome == .sent(reply("250 2.0.0 Ok: queued as 12345")))
  }
}

@Suite("Streaming", .hangTimeLimit)
struct SMTPStreamingTests {
  @Test("back-pressure: the client stops at the channel's limit and memory stays bounded")
  func backPressure() async throws {
    let resume = Gate()
    let server = try await SMTPScriptedServer.start { session in
      try await session.upToData(mail: bigMail)
      try await session.pauseReading()
      await resume.wait()
      try await session.resumeReading()
      let data = try await session.readData()
      #expect(data?.count == bigText.utf8.count)
      try await session.send(lines: "250 2.0.0 Ok")
      try await session.quit()
    }
    defer { server.stop() }
    let running = RunningSend(server, file: try MessageFile(bigText))
    await running.probe.untilUnwritable()
    let written = running.probe.control?.statistics.bytesWritten.load(ordering: .relaxed) ?? 0
    #expect(written < bigText.utf8.count)
    resume.open()
    let report = await running.task.value
    try await server.result()
    #expect(report.outcome == .sent(reply("250 2.0.0 Ok")))
    // One chunk (64 KiB, a little more after stuffing) beyond the channel's high-water mark.
    #expect(running.probe.maximumBufferedBytes < 256 * 1024)
  }

  @Test("the connection closing during the data: not sent, no answer")
  func closedDuringData() async throws {
    let close = Gate()
    let server = try await SMTPScriptedServer.start { session in
      try await session.upToData(mail: bigMail)
      try await session.pauseReading()
      await close.wait()
      await session.close()
    }
    defer { server.stop() }
    let running = RunningSend(server, file: try MessageFile(bigText))
    await running.probe.untilUnwritable()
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
      let rest = try await session.readToEnd()
      #expect(!rest.contains(ascii: "QUIT"))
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
    let server = try await SMTPScriptedServer.start { session in
      try await session.upToData(mail: bigMail)
      try await session.pauseReading()
      _ = try? await session.readToEnd()
    }
    defer { server.stop() }
    let running = RunningSend(server, file: try MessageFile(bigText))
    await running.probe.untilUnwritable()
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
      _ = try await session.readToEnd()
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
      _ = try await session.readToEnd()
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
