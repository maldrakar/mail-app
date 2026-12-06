import Foundation
import MailTransportTestSupport
import NIOCore
import NIOPosix
import Testing

@testable import MailSMTP

/// Sends through `server` and waits for its script.
private func send(
  _ server: SMTPScriptedServer, _ file: MessageFile, needsSMTPUTF8: Bool = false,
  contains8BitBytes: Bool = false, envelope: SMTPEnvelope = sampleEnvelope,
  credentials: SMTPCredentials? = alice, chunkSize: Int = 64 * 1024
) async throws -> SMTPSendReport {
  let report = await server.client(chunkSize: chunkSize).send(
    file.message(needsSMTPUTF8: needsSMTPUTF8, contains8BitBytes: contains8BitBytes),
    envelope: envelope, credentials: credentials)
  try await server.result()
  return report
}

/// The failure of a `notSent` outcome; records an issue for any other.
private func notSent(_ report: SMTPSendReport, sourceLocation: SourceLocation = #_sourceLocation)
  -> SMTPFailure?
{
  guard case .notSent(let failure) = report.outcome else {
    Issue.record("expected notSent, got \(report.outcome)", sourceLocation: sourceLocation)
    return nil
  }
  return failure
}

@Suite("Sending", .hangTimeLimit)
struct SMTPSendingTests {
  @Test("a message is sent: EHLO literal, AUTH PLAIN, SIZE, the data, the final reply, QUIT")
  func sends() async throws {
    let server = try await SMTPScriptedServer.start { session in
      try await session.open()
      let data = try await session.acceptMessage()
      #expect(data == Array(sampleText.utf8))
      try await session.quit()
    }
    defer { server.stop() }
    let report = try await send(server, MessageFile())
    #expect(report.outcome == .sent(reply("250 2.0.0 Ok: queued as 12345")))
    guard case .sent(let final) = report.outcome else { return }
    #expect(final.enhancedCode?.description == "2.0.0")
    #expect(
      report.server
        == SMTPServerInfo(
          sizeLimit: 10_240_000, supportsSMTPUTF8: false, supports8BitMIME: true,
          authenticationMechanisms: ["LOGIN", "PLAIN"]))
  }

  @Test("several recipients each get a RCPT")
  func severalRecipients() async throws {
    let recipients = ["bob@example.test", "carol@example.test", "dave@example.test"]
    let server = try await SMTPScriptedServer.start { session in
      try await session.open()
      try await session.acceptMessage(recipients: recipients)
      try await session.quit()
    }
    defer { server.stop() }
    let report = try await send(
      server, MessageFile(),
      envelope: SMTPEnvelope(sender: "alice@example.test", recipients: recipients))
    #expect(report.outcome == .sent(reply("250 2.0.0 Ok: queued as 12345")))
  }

  @Test("dot-stuffing and line ends while streaming in small chunks")
  func dotStuffing() async throws {
    let text = ".starts with a dot\r\n..two\nbare LF\r\n.\r\nlast without end"
    let server = try await SMTPScriptedServer.start { session in
      try await session.open()
      let data = try await session.acceptMessage(
        mail: "MAIL FROM:<alice@example.test> SIZE=\(text.utf8.count)")
      #expect(
        String(decoding: data, as: UTF8.self)
          == "..starts with a dot\r\n...two\r\nbare LF\r\n..\r\nlast without end\r\n")
      try await session.quit()
    }
    defer { server.stop() }
    let report = try await send(server, MessageFile(text), chunkSize: 3)
    #expect(report.outcome.failure == nil)
  }

  @Test("no credentials: no AUTH")
  func noCredentials() async throws {
    let server = try await SMTPScriptedServer.start { session in
      try await session.greet()
      try await session.ehlo()
      try await session.acceptMessage()
      try await session.quit()
    }
    defer { server.stop() }
    let report = try await send(server, MessageFile(), credentials: nil)
    #expect(report.outcome.failure == nil)
  }

  @Test("AUTH LOGIN when the server offers only LOGIN")
  func authLogin() async throws {
    let server = try await SMTPScriptedServer.start { session in
      try await session.greet()
      try await session.ehlo(["AUTH LOGIN", "SIZE 1000"])
      try await session.expect("AUTH LOGIN")
      try await session.send(lines: "334 VXNlcm5hbWU6")
      try await session.expect("YWxpY2U=")
      try await session.send(lines: "334 UGFzc3dvcmQ6")
      try await session.expect("c2VjcmV0")
      try await session.send(lines: "235 2.7.0 Accepted")
      try await session.acceptMessage()
      try await session.quit()
    }
    defer { server.stop() }
    let report = try await send(server, MessageFile())
    #expect(report.outcome.failure == nil)
  }

  @Test("a wrong password is authentication rejected; the session ends with QUIT")
  func authenticationRejected() async throws {
    let server = try await SMTPScriptedServer.start { session in
      try await session.greet()
      try await session.ehlo()
      try await session.expect("AUTH PLAIN \(alicePlain)")
      try await session.send(lines: "535 5.7.8 Authentication credentials invalid")
      try await session.quit()
    }
    defer { server.stop() }
    let report = try await send(server, MessageFile())
    let failure = try #require(notSent(report))
    #expect(failure.step == .authentication)
    #expect(
      failure.reason
        == .authenticationRejected(reply("535 5.7.8 Authentication credentials invalid")))
    #expect(failure.serverAnswered)
    #expect(!failure.isTemporary)
    #expect(!failure.description.contains("secret"))
    #expect(!String(reflecting: report).contains("secret"))
    #expect(!String(reflecting: report).contains(alicePlain))
  }

  @Test("a temporary AUTH failure is a refusal for now, not a rejection")
  func authenticationTemporary() async throws {
    let server = try await SMTPScriptedServer.start { session in
      try await session.greet()
      try await session.ehlo()
      try await session.expect("AUTH PLAIN \(alicePlain)")
      try await session.send(lines: "454 4.7.0 Temporary authentication failure")
      try await session.quit()
    }
    defer { server.stop() }
    let failure = try #require(notSent(try await send(server, MessageFile())))
    #expect(failure.reason == .refused(reply("454 4.7.0 Temporary authentication failure")))
    #expect(failure.isTemporary)
  }

  @Test("no usable AUTH mechanism")
  func authenticationNotOffered() async throws {
    let server = try await SMTPScriptedServer.start { session in
      try await session.greet()
      try await session.ehlo(["AUTH CRAM-MD5", "SIZE 1000"])
      try await session.quit()
    }
    defer { server.stop() }
    let failure = try #require(notSent(try await send(server, MessageFile())))
    #expect(failure.step == .authentication)
    #expect(failure.reason == .notOffered(.authentication(offered: ["CRAM-MD5"])))
  }

  @Test("XOAUTH2 is sent with its initial response")
  func xoauth2() async throws {
    let token = SMTPCredentials.oauth2(username: "alice", accessToken: "ya29.token")
    let initial = SASL.xoauth2(username: "alice", accessToken: "ya29.token")
    let server = try await SMTPScriptedServer.start { session in
      try await session.greet()
      try await session.ehlo(["AUTH XOAUTH2 PLAIN"])
      try await session.expect("AUTH XOAUTH2 \(initial)")
      try await session.send(lines: "235 2.7.0 Accepted")
      try await session.quit()
    }
    defer { server.stop() }
    _ = try await server.client().check(credentials: token)
    try await server.result()
  }

  @Test("XOAUTH2 refused after the error challenge is authentication rejected")
  func xoauth2Rejected() async throws {
    let token = SMTPCredentials.oauth2(username: "alice", accessToken: "ya29.token")
    let server = try await SMTPScriptedServer.start { session in
      try await session.greet()
      try await session.ehlo(["AUTH XOAUTH2"])
      _ = try await session.line()
      try await session.send(lines: "334 eyJzdGF0dXMiOiI0MDEifQ==")
      try await session.expect("")
      try await session.send(lines: "535 5.7.8 Username and Password not accepted")
      try await session.quit()
    }
    defer { server.stop() }
    do {
      _ = try await server.client().check(credentials: token)
      Issue.record("expected a failure")
    } catch {
      #expect(
        error.reason
          == .authenticationRejected(reply("535 5.7.8 Username and Password not accepted")))
      #expect(!error.description.contains("ya29"))
    }
    try await server.result()
  }
}

@Suite("Extensions", .hangTimeLimit)
struct SMTPExtensionTests {
  @Test("a message over SIZE is refused before any data; the limit is reported")
  func oversized() async throws {
    let server = try await SMTPScriptedServer.start { session in
      try await session.open(["AUTH PLAIN", "SIZE 10"])
      try await session.quit()
    }
    defer { server.stop() }
    let report = try await send(server, MessageFile())
    let failure = try #require(notSent(report))
    #expect(failure.step == .preparation)
    #expect(failure.reason == .messageTooLarge(size: sampleSize, limit: 10))
    #expect(!failure.serverAnswered)
    #expect(report.server?.sizeLimit == 10)
  }

  @Test("8BITMIME is declared for a message with 8-bit bytes, and only then")
  func eightBit() async throws {
    let text = "Subject: caf\u{E9}\r\n\r\nna\u{EF}ve\r\n"
    let server = try await SMTPScriptedServer.start { session in
      try await session.open()
      try await session.acceptMessage(
        mail: "MAIL FROM:<alice@example.test> SIZE=\(text.utf8.count) BODY=8BITMIME")
      try await session.quit()
    }
    defer { server.stop() }
    let report = try await send(server, MessageFile(text), contains8BitBytes: true)
    #expect(report.outcome.failure == nil)
  }

  @Test("a message with 8-bit bytes is refused before sending when 8BITMIME is not offered")
  func eightBitNotOffered() async throws {
    let server = try await SMTPScriptedServer.start { session in
      try await session.open(["AUTH PLAIN", "SIZE 100000"])
      try await session.quit()
    }
    defer { server.stop() }
    let failure = try #require(
      notSent(try await send(server, MessageFile("caf\u{E9}\r\n"), contains8BitBytes: true)))
    #expect(failure.step == .preparation)
    #expect(failure.reason == .notOffered(.eightBitMIME))
  }

  @Test("SMTPUTF8 for a non-ASCII address, with BODY=8BITMIME")
  func smtpUTF8() async throws {
    let recipient = "j\u{F6}rg@b\u{FC}cher.test"
    let server = try await SMTPScriptedServer.start { session in
      try await session.open(standardExtensions + ["SMTPUTF8"])
      try await session.acceptMessage(
        mail: "MAIL FROM:<alice@example.test> SIZE=\(sampleSize) BODY=8BITMIME SMTPUTF8",
        recipients: [recipient])
      try await session.quit()
    }
    defer { server.stop() }
    let report = try await send(
      server, MessageFile(),
      envelope: SMTPEnvelope(sender: "alice@example.test", recipients: [recipient]))
    #expect(report.outcome.failure == nil)
    #expect(report.server?.supportsSMTPUTF8 == true)
  }

  @Test("a message that needs SMTPUTF8 is refused before sending when it is not offered")
  func smtpUTF8NotOffered() async throws {
    for (needs, envelope) in [
      (true, sampleEnvelope),
      (false, SMTPEnvelope(sender: "\u{E9}@example.test", recipients: ["bob@example.test"])),
    ] {
      let server = try await SMTPScriptedServer.start { session in
        try await session.open()
        try await session.quit()
      }
      defer { server.stop() }
      let failure = try #require(
        notSent(try await send(server, MessageFile(), needsSMTPUTF8: needs, envelope: envelope)))
      #expect(failure.step == .preparation)
      #expect(failure.reason == .notOffered(.smtpUTF8))
    }
  }

  @Test("the check reports the size limit, SMTPUTF8 and 8BITMIME and quits")
  func check() async throws {
    let server = try await SMTPScriptedServer.start { session in
      try await session.open(["SIZE 5000", "SMTPUTF8", "AUTH PLAIN"])
      try await session.quit()
    }
    defer { server.stop() }
    let info = try await server.client().check(credentials: alice)
    try await server.result()
    #expect(
      info
        == SMTPServerInfo(
          sizeLimit: 5000, supportsSMTPUTF8: true, supports8BitMIME: false,
          authenticationMechanisms: ["PLAIN"]))
  }
}

@Suite("Refusals", .hangTimeLimit)
struct SMTPRefusalTests {
  @Test("a refused recipient abandons the transaction: no DATA, QUIT")
  func recipientRefused() async throws {
    let server = try await SMTPScriptedServer.start { session in
      try await session.open()
      try await session.expect("MAIL FROM:<alice@example.test> SIZE=\(sampleSize)")
      try await session.send(lines: "250 2.1.0 Ok")
      try await session.expect("RCPT TO:<bob@example.test>")
      try await session.send(lines: "250 2.1.5 Ok")
      try await session.expect("RCPT TO:<nobody@example.test>")
      try await session.send(lines: "550 5.1.1 <nobody@example.test>: User unknown")
      try await session.quit()
    }
    defer { server.stop() }
    let report = try await send(
      server, MessageFile(),
      envelope: SMTPEnvelope(
        sender: "alice@example.test",
        recipients: ["bob@example.test", "nobody@example.test", "carol@example.test"]))
    let failure = try #require(notSent(report))
    #expect(failure.step == .recipient)
    #expect(
      failure.reason
        == .recipientRefused(
          address: "nobody@example.test",
          reply: reply("550 5.1.1 <nobody@example.test>: User unknown"), acceptedBefore: 1))
    #expect(!failure.isTemporary)
  }

  @Test("a recipient refused for now is temporary")
  func recipientTemporary() async throws {
    let server = try await SMTPScriptedServer.start { session in
      try await session.open()
      try await session.expect("MAIL FROM:<alice@example.test> SIZE=\(sampleSize)")
      try await session.send(lines: "250 2.1.0 Ok")
      try await session.expect("RCPT TO:<bob@example.test>")
      try await session.send(lines: "450 4.2.0 Mailbox busy")
      try await session.quit()
    }
    defer { server.stop() }
    let failure = try #require(notSent(try await send(server, MessageFile())))
    #expect(failure.isTemporary)
    #expect(failure.serverAnswered)
  }

  @Test("552 after an accepted recipient is the recipient limit, temporary")
  func recipientLimit() async throws {
    let server = try await SMTPScriptedServer.start { session in
      try await session.open()
      try await session.expect("MAIL FROM:<alice@example.test> SIZE=\(sampleSize)")
      try await session.send(lines: "250 2.1.0 Ok")
      try await session.expect("RCPT TO:<a@example.test>")
      try await session.send(lines: "250 2.1.5 Ok")
      try await session.expect("RCPT TO:<b@example.test>")
      try await session.send(lines: "552 5.5.3 Too many recipients (max 1)")
      try await session.quit()
    }
    defer { server.stop() }
    let failure = try #require(
      notSent(
        try await send(
          server, MessageFile(),
          envelope: SMTPEnvelope(
            sender: "alice@example.test", recipients: ["a@example.test", "b@example.test"]))))
    #expect(
      failure.reason
        == .recipientLimit(
          accepted: 1, limit: 1, reply: reply("552 5.5.3 Too many recipients (max 1)")))
    #expect(failure.isTemporary)
  }

  @Test(
    "the recipient limit at the third RCPT, after two accepted",
    arguments: ["552 Too many recipients", "552 5.5.3 Too many recipients"])
  func recipientLimitAtThird(text: String) async throws {
    let recipients = ["a@example.test", "b@example.test", "c@example.test"]
    let server = try await SMTPScriptedServer.start { session in
      try await session.open()
      try await session.expect("MAIL FROM:<alice@example.test> SIZE=\(sampleSize)")
      try await session.send(lines: "250 2.1.0 Ok")
      for recipient in recipients.prefix(2) {
        try await session.expect("RCPT TO:<\(recipient)>")
        try await session.send(lines: "250 2.1.5 Ok")
      }
      try await session.expect("RCPT TO:<c@example.test>")
      try await session.send(lines: text)
      try await session.quit()
    }
    defer { server.stop() }
    let failure = try #require(
      notSent(
        try await send(
          server, MessageFile(),
          envelope: SMTPEnvelope(sender: "alice@example.test", recipients: recipients))))
    #expect(failure.reason == .recipientLimit(accepted: 2, limit: nil, reply: reply(text)))
    #expect(failure.isTemporary)
  }

  @Test("552 5.2.2 (mailbox full) after an accepted recipient refuses that recipient for good")
  func mailboxFullAfterAccepted() async throws {
    let recipients = ["a@example.test", "b@example.test"]
    let server = try await SMTPScriptedServer.start { session in
      try await session.open()
      try await session.expect("MAIL FROM:<alice@example.test> SIZE=\(sampleSize)")
      try await session.send(lines: "250 2.1.0 Ok")
      try await session.expect("RCPT TO:<a@example.test>")
      try await session.send(lines: "250 2.1.5 Ok")
      try await session.expect("RCPT TO:<b@example.test>")
      try await session.send(lines: "552 5.2.2 Mailbox full")
      try await session.quit()
    }
    defer { server.stop() }
    let failure = try #require(
      notSent(
        try await send(
          server, MessageFile(),
          envelope: SMTPEnvelope(sender: "alice@example.test", recipients: recipients))))
    #expect(
      failure.reason
        == .recipientRefused(
          address: "b@example.test", reply: reply("552 5.2.2 Mailbox full"), acceptedBefore: 1))
    #expect(!failure.isTemporary)
  }

  @Test("552 at the first recipient is refused for good")
  func firstRecipient552() async throws {
    let server = try await SMTPScriptedServer.start { session in
      try await session.open()
      try await session.expect("MAIL FROM:<alice@example.test> SIZE=\(sampleSize)")
      try await session.send(lines: "250 2.1.0 Ok")
      try await session.expect("RCPT TO:<bob@example.test>")
      try await session.send(lines: "552 5.2.2 Mailbox full")
      try await session.quit()
    }
    defer { server.stop() }
    let failure = try #require(notSent(try await send(server, MessageFile())))
    guard case .recipientRefused(_, let refusal, 0) = failure.reason else {
      Issue.record("expected recipientRefused, got \(failure.reason)")
      return
    }
    #expect(refusal.code == 552)
    #expect(!failure.isTemporary)
  }

  @Test("refusals at the greeting, MAIL, DATA and the end of data name their step")
  func refusalsByStep() async throws {
    let cases: [(SMTPStep, String, @Sendable (SMTPServerSession) async throws -> Void)] = [
      (
        .greeting, "554 5.3.2 No service",
        { session in
          try await session.send(lines: "554 5.3.2 No service")
          try await session.quit()
        }
      ),
      (
        .mailFrom, "451 4.3.0 Try later",
        { session in
          try await session.open()
          _ = try await session.line()
          try await session.send(lines: "451 4.3.0 Try later")
          try await session.quit()
        }
      ),
      (
        .data, "554 5.5.1 No valid recipients",
        { session in
          try await session.open()
          _ = try await session.line()
          try await session.send(lines: "250 Ok")
          _ = try await session.line()
          try await session.send(lines: "250 Ok")
          try await session.expect("DATA")
          try await session.send(lines: "554 5.5.1 No valid recipients")
          try await session.quit()
        }
      ),
      (
        .endOfData, "554 5.7.1 Spam",
        { session in
          try await session.open()
          _ = try await session.line()
          try await session.send(lines: "250 Ok")
          _ = try await session.line()
          try await session.send(lines: "250 Ok")
          try await session.expect("DATA")
          try await session.send(lines: "354 Go")
          _ = try await session.readData()
          try await session.send(lines: "554 5.7.1 Spam")
          try await session.quit()
        }
      ),
    ]
    for (step, text, script) in cases {
      let server = try await SMTPScriptedServer.start(script)
      defer { server.stop() }
      let failure = try #require(notSent(try await send(server, MessageFile())))
      #expect(failure.step == step)
      #expect(failure.reason == .refused(reply(text)))
      #expect(failure.isTemporary == text.hasPrefix("4"))
    }
  }

  @Test("a multi-line greeting is fine")
  func multiLineGreeting() async throws {
    let server = try await SMTPScriptedServer.start { session in
      try await session.send(lines: "220-scripted.test ESMTP", "220-more", "220 ready")
      try await session.ehlo()
      try await session.acceptPlain()
      try await session.quit()
    }
    defer { server.stop() }
    _ = try await server.client().check(credentials: alice)
    try await server.result()
  }
}

@Suite("Malformed replies", .hangTimeLimit)
struct SMTPMalformedTests {
  @Test(
    "malformed, oversized and unsolicited replies are protocol violations; the connection closes",
    arguments: [
      "this is not SMTP\r\n",
      "220 " + String(repeating: "x", count: 5000) + "\r\n",
      String(repeating: "220-x\r\n", count: 200) + "220 x\r\n",
      "220 ready\r\n250 unsolicited\r\n",
    ])
  func malformed(greeting: String) async throws {
    let server = try await SMTPScriptedServer.start { session in
      try await session.send(greeting)
      // No QUIT (and nothing else) after a protocol violation: the client just closes.
      try await session.expectEnd("no QUIT after a protocol violation")
    }
    defer { server.stop() }
    let failure = try #require(notSent(try await send(server, MessageFile())))
    guard case .protocolViolation = failure.reason else {
      Issue.record("expected protocolViolation, got \(failure.reason)")
      return
    }
    #expect(failure.isTemporary)
  }

  @Test("a 2xx greeting other than 220 is a protocol violation; the client closes, no QUIT")
  func greeting250() async throws {
    let server = try await SMTPScriptedServer.start { session in
      try await session.send(lines: "250 scripted.test hello")
      try await session.expectEnd("no EHLO or QUIT after a wrong greeting")
    }
    defer { server.stop() }
    let failure = try #require(notSent(try await send(server, MessageFile())))
    #expect(failure.step == .greeting)
    guard case .protocolViolation = failure.reason else {
      Issue.record("expected protocolViolation, got \(failure.reason)")
      return
    }
  }

  @Test("334 in answer to DATA is a protocol violation: no data, no QUIT")
  func data334() async throws {
    let server = try await SMTPScriptedServer.start { session in
      try await session.open()
      try await session.expect("MAIL FROM:<alice@example.test> SIZE=\(sampleSize)")
      try await session.send(lines: "250 2.1.0 Ok")
      try await session.expect("RCPT TO:<bob@example.test>")
      try await session.send(lines: "250 2.1.5 Ok")
      try await session.expect("DATA")
      try await session.send(lines: "334 what?")
      try await session.expectEnd("no data after a wrong reply to DATA")
    }
    defer { server.stop() }
    let failure = try #require(notSent(try await send(server, MessageFile())))
    #expect(failure.step == .data)
    guard case .protocolViolation = failure.reason else {
      Issue.record("expected protocolViolation, got \(failure.reason)")
      return
    }
  }

  @Test("a refused TCP connection: connect failed, the server did not answer")
  func connectionRefused() async throws {
    // A port that was listening a moment ago and is closed now.
    let listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
      .bind(host: "127.0.0.1", port: 0).get()
    let port = try #require(listener.localAddress?.port)
    try await listener.close()
    let file = try MessageFile()
    let client = SMTPClient(
      configuration: SMTPConfiguration(
        host: "127.0.0.1", port: port, security: .plaintextLoopbackOnlyForTesting),
      clock: ManualClock().timeoutClock)
    let report = await client.send(file.message(), envelope: sampleEnvelope, credentials: alice)
    guard case .notSent(let failure) = report.outcome,
      case .noAnswer(.connectFailed) = failure.reason
    else {
      Issue.record("expected connectFailed, got \(report.outcome)")
      return
    }
    #expect(failure.step == .connect)
    #expect(!failure.serverAnswered)
    #expect(failure.isTemporary)
    #expect(report.server == nil)
  }

  @Test("a reply during the data, before its end, is a protocol violation and not sent")
  func replyDuringData() async throws {
    let server = try await SMTPScriptedServer.start { session in
      try await session.open()
      _ = try await session.line()
      try await session.send(lines: "250 Ok")
      _ = try await session.line()
      try await session.send(lines: "250 Ok")
      try await session.expect("DATA")
      try await session.send(lines: "354 Go", "554 5.0.0 Go away")
      _ = try await session.readToEnd()
    }
    defer { server.stop() }
    let report = try await send(server, MessageFile(String(repeating: "x\r\n", count: 100_000)))
    // The reply may arrive while the data is still going out (not sent), or after the
    // terminator was written (then it answers the terminator and refuses the message).
    switch report.outcome {
    case .notSent(let failure):
      switch failure.reason {
      case .protocolViolation, .refused: break
      default: Issue.record("unexpected \(failure)")
      }
    default: Issue.record("unexpected \(report.outcome)")
    }
  }
}
