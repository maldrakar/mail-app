import Foundation
import MailTransportTestSupport
import Synchronization
import Testing

@testable import MailSMTP

/// The sample message's content as sent before the terminator: all of it but its last line end,
/// which the terminator CRLF "." CRLF carries.
private let contentBeforeTerminator = Array(sampleText.utf8.dropLast(2))

extension SMTPServerSession {
  /// Greeting, EHLO, AUTH, MAIL, RCPT and DATA up to the 354, for the sample message.
  fileprivate func upToSampleData() async throws {
    try await open()
    try await expect("MAIL FROM:<alice@example.test> SIZE=\(sampleSize)")
    try await send(lines: "250 2.1.0 Ok")
    try await expect("RCPT TO:<bob@example.test>")
    try await send(lines: "250 2.1.5 Ok")
    try await expect("DATA")
    try await send(lines: "354 Go ahead")
  }
}

/// How often the caller's moment was called, and what a test saw at that moment.
private final class MomentLog: Sendable {
  private let state = Mutex<(calls: Int, seen: [UInt8]?)>((0, nil))

  func called() { state.withLock { $0.calls += 1 } }
  var calls: Int { state.withLock { $0.calls } }

  func see(_ bytes: [UInt8]) { state.withLock { $0.seen = bytes } }
  var seen: [UInt8]? { state.withLock { $0.seen } }
}

private struct Stop: Error, CustomStringConvertible {
  var description: String { "the progress could not be saved" }
}

@Suite("The moment before the end of data", .hangTimeLimit)
struct SMTPEndOfDataMomentTests {
  @Test("while the moment runs, the server has the whole content and not the terminator")
  func serverHasTheContentAndNotTheTerminator() async throws {
    let entered = Gate()
    let checked = Gate()
    let log = MomentLog()
    let probe = SMTPProbe()
    let server = try await SMTPScriptedServer.start { session in
      try await session.upToSampleData()
      await entered.wait()
      // Everything the client has handed to its channel so far must arrive; then nothing more
      // may come until the moment returns.
      let written = probe.control?.statistics.bytesWritten.load(ordering: .relaxed) ?? 0
      var raw = try await session.rawReceived()
      while raw.count < written {
        await Task.yield()
        raw = try await session.rawReceived()
      }
      log.see(raw)
      checked.open()
      let data = try await session.readData()
      #expect(data == Array(sampleText.utf8))
      try await session.send(lines: "250 2.0.0 Ok: queued as 12345")
      try await session.quit()
    }
    defer { server.stop() }
    let file = try MessageFile()
    let report = await server.client(probe: probe).send(
      file.message(), envelope: sampleEnvelope, credentials: alice
    ) {
      log.called()
      entered.open()
      await checked.wait()
    }
    try await server.result()
    #expect(report.outcome == .sent(reply("250 2.0.0 Ok: queued as 12345")))
    #expect(log.calls == 1)
    let seen = try #require(log.seen)
    #expect(seen.suffix(contentBeforeTerminator.count).elementsEqual(contentBeforeTerminator))
    #expect(!seen.contains(ascii: "\r\n.\r\n"))
  }

  @Test("a moment that throws: not sent, the terminator never arrives, the connection is closed")
  func throwingStopsTheSend() async throws {
    let rest = MomentLog()
    let server = try await SMTPScriptedServer.start { session in
      try await session.upToSampleData()
      // The client closes without the terminator and without QUIT.
      rest.see(try await session.readToEnd())
    }
    defer { server.stop() }
    let file = try MessageFile()
    let log = MomentLog()
    let report = await server.client().send(
      file.message(), envelope: sampleEnvelope, credentials: alice
    ) {
      log.called()
      throw Stop()
    }
    try await server.result()
    #expect(log.calls == 1)
    #expect(
      report.outcome
        == .notSent(
          SMTPFailure(
            step: .messageContent, reason: .stoppedByCaller("the progress could not be saved"))))
    #expect(rest.seen == contentBeforeTerminator)
    #expect(report.outcome.failure?.serverAnswered == false)
  }

  @Test("the connection lost while the moment runs: not sent")
  func lostDuringTheMoment() async throws {
    let entered = Gate()
    let probe = SMTPProbe()
    let server = try await SMTPScriptedServer.start { session in
      try await session.upToSampleData()
      try await session.readBytes(atLeast: contentBeforeTerminator.count)
      await entered.wait()
      await session.close()
    }
    defer { server.stop() }
    let file = try MessageFile()
    let log = MomentLog()
    let report = await server.client(probe: probe).send(
      file.message(), envelope: sampleEnvelope, credentials: alice
    ) {
      log.called()
      entered.open()
      // Returns once the client's connection has seen the end.
      while !(await probe.hasFailed()) { await Task.yield() }
    }
    try await server.result()
    #expect(log.calls == 1)
    guard case .notSent(let failure) = report.outcome, case .noAnswer = failure.reason else {
      Issue.record("expected notSent without an answer, got \(report.outcome)")
      return
    }
    #expect(failure.step == .messageContent)
  }

  @Test(
    "the connection lost after the moment returned and the terminator went: may have been accepted")
  func lostAfterTheMoment() async throws {
    let server = try await SMTPScriptedServer.start { session in
      try await session.upToSampleData()
      _ = try await session.readData()
      await session.close()
    }
    defer { server.stop() }
    let file = try MessageFile()
    let log = MomentLog()
    let report = await server.client().send(
      file.message(), envelope: sampleEnvelope, credentials: alice
    ) { log.called() }
    try await server.result()
    #expect(log.calls == 1)
    guard case .mayHaveBeenAccepted(let failure) = report.outcome,
      case .noAnswer(.connectionClosed) = failure.reason
    else {
      Issue.record("expected mayHaveBeenAccepted, got \(report.outcome)")
      return
    }
    #expect(failure.step == .endOfData)
  }

  @Test("a refusal of the end of data comes after the moment: not sent")
  func refusedAtTheEnd() async throws {
    let server = try await SMTPScriptedServer.start { session in
      try await session.upToSampleData()
      _ = try await session.readData()
      try await session.send(lines: "554 5.7.1 Rejected as spam")
      try await session.quit()
    }
    defer { server.stop() }
    let file = try MessageFile()
    let log = MomentLog()
    let report = await server.client().send(
      file.message(), envelope: sampleEnvelope, credentials: alice
    ) { log.called() }
    try await server.result()
    #expect(log.calls == 1)
    #expect(
      report.outcome
        == .notSent(
          SMTPFailure(step: .endOfData, reason: .refused(reply("554 5.7.1 Rejected as spam")))))
  }

  /// A failure before the data ends, at each step, and the step it is reported at.
  enum EarlyFailure: String, CaseIterable, Sendable {
    case greetingLost, greetingRefused, authenticationRejected, tooLarge, mailRefused
    case recipientRefused, dataRefused, replyDuringData

    var step: SMTPStep {
      switch self {
      case .greetingLost, .greetingRefused: .greeting
      case .authenticationRejected: .authentication
      case .tooLarge: .preparation
      case .mailRefused: .mailFrom
      case .recipientRefused: .recipient
      case .dataRefused: .data
      case .replyDuringData: .messageContent
      }
    }

    func script(_ session: SMTPServerSession) async throws {
      let mail = "MAIL FROM:<alice@example.test> SIZE=\(sampleSize)"
      switch self {
      case .greetingLost:
        await session.close()
      case .greetingRefused:
        try await session.send(lines: "554 5.3.2 No service")
        try await session.quit()
      case .authenticationRejected:
        try await session.greet()
        try await session.ehlo()
        try await session.expect("AUTH PLAIN \(alicePlain)")
        try await session.send(lines: "535 5.7.8 Authentication credentials invalid")
        try await session.quit()
      case .tooLarge:
        try await session.open(["SIZE 10", "AUTH PLAIN"])
        try await session.quit()
      case .mailRefused:
        try await session.open()
        try await session.expect(mail)
        try await session.send(lines: "550 5.7.1 Sender refused")
        try await session.quit()
      case .recipientRefused:
        try await session.open()
        try await session.expect(mail)
        try await session.send(lines: "250 2.1.0 Ok")
        try await session.expect("RCPT TO:<bob@example.test>")
        try await session.send(lines: "550 5.1.1 No such user")
        try await session.quit()
      case .dataRefused:
        try await session.open()
        try await session.expect(mail)
        try await session.send(lines: "250 2.1.0 Ok")
        try await session.expect("RCPT TO:<bob@example.test>")
        try await session.send(lines: "250 2.1.5 Ok")
        try await session.expect("DATA")
        try await session.send(lines: "554 5.5.1 No valid recipients")
        try await session.quit()
      case .replyDuringData:
        try await session.open()
        try await session.expect(mail)
        try await session.send(lines: "250 2.1.0 Ok")
        try await session.expect("RCPT TO:<bob@example.test>")
        try await session.send(lines: "250 2.1.5 Ok")
        try await session.expect("DATA")
        // The 354 and a reply nothing asked for in one write: the client records the protocol
        // violation before it hands over the content.
        try await session.send(lines: "354 Go ahead", "250 unasked")
        try await session.expectEnd("nothing after a recorded failure")
      }
    }
  }

  @Test(
    "the moment is not called when the send fails before the data ends",
    arguments: EarlyFailure.allCases)
  func notCalledForEarlyFailures(_ failure: EarlyFailure) async throws {
    let server = try await SMTPScriptedServer.start { session in
      try await failure.script(session)
    }
    defer { server.stop() }
    let file = try MessageFile()
    let log = MomentLog()
    let report = await server.client().send(
      file.message(), envelope: sampleEnvelope, credentials: alice
    ) { log.called() }
    try await server.result()
    #expect(log.calls == 0)
    guard case .notSent(let found) = report.outcome else {
      Issue.record("expected notSent, got \(report.outcome)")
      return
    }
    #expect(found.step == failure.step)
  }
}
