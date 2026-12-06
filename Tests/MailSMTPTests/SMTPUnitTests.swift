import Foundation
import NIOCore
import Testing

@testable import MailSMTP

/// Parses `text` as one stream of replies with the given bounds.
private func parse(_ text: String, lineLength: Int = 4096, lines: Int = 128) throws(ReplyParser
  .Failure) -> [SMTPReply]
{
  var parser = ReplyParser(maximumLineLength: lineLength, maximumLines: lines)
  let bytes = Array(text.utf8)
  var replies: [SMTPReply] = []
  var index = 0
  var failure: ReplyParser.Failure?
  bytes.withUnsafeBytes { buffer in
    do throws(ReplyParser.Failure) {
      while index < buffer.count, let next = try parser.next(in: buffer, from: index) {
        replies.append(next.reply)
        index = next.end
      }
    } catch {
      failure = error
    }
  }
  if let failure { throw failure }
  return replies
}

@Suite("Replies")
struct ReplyParserTests {
  @Test("a single-line reply with an enhanced status code")
  func singleLine() throws {
    let replies = try parse("250 2.1.0 Ok\r\n")
    #expect(replies.count == 1)
    #expect(replies[0].code == 250)
    #expect(
      replies[0].enhancedCode == SMTPEnhancedStatusCode(statusClass: 2, subject: 1, detail: 0))
    #expect(replies[0].text == "2.1.0 Ok")
  }

  @Test("a multi-line reply, and a bare LF as the line end")
  func multiLine() throws {
    let replies = try parse("250-first\n250-SIZE 1000\r\n250 last\r\n")
    #expect(replies.count == 1)
    #expect(replies[0].lines == ["first", "SIZE 1000", "last"])
  }

  @Test("an enhanced code of another class than the reply is not one")
  func enhancedClassMismatch() throws {
    #expect(try parse("250 5.1.1 odd\r\n")[0].enhancedCode == nil)
    #expect(try parse("550 5.1.1 unknown\r\n")[0].enhancedCode?.description == "5.1.1")
    #expect(try parse("220 2.0.0\r\n")[0].enhancedCode?.description == "2.0.0")
    #expect(try parse("554 no code here\r\n")[0].enhancedCode == nil)
  }

  @Test("a reply split across reads is assembled")
  func split() throws {
    var parser = ReplyParser(maximumLineLength: 4096, maximumLines: 128)
    let first = Array("250-one\r\n25".utf8)
    let second = Array("0 two\r\n".utf8)
    let none = try first.withUnsafeBytes { try parser.next(in: $0, from: 0) }
    #expect(none == nil)
    #expect(parser.isMidReply)
    let reply = try second.withUnsafeBytes { try parser.next(in: $0, from: 0) }
    #expect(reply?.reply.lines == ["one", "two"])
  }

  @Test(
    "malformed replies are errors",
    arguments: [
      "hello\r\n", "25\r\n", "2500 x\r\n", "600 x\r\n", "199 x\r\n", "250x\r\n",
      "250-a\r\n251 b\r\n",
    ])
  func malformed(text: String) {
    #expect(throws: ReplyParser.Failure.self) { try parse(text) }
  }

  @Test("a line longer than the bound fails before its end arrives")
  func longLine() {
    #expect(throws: ReplyParser.Failure.self) {
      try parse("250 " + String(repeating: "x", count: 600), lineLength: 512)
    }
  }

  @Test("a line of exactly the bound passes; one byte more fails, with a bare LF or CRLF")
  func lineBoundEdges() throws {
    let atBound = "250 " + String(repeating: "x", count: 508)  // 512 bytes
    #expect(try parse(atBound + "\n", lineLength: 512).count == 1)
    #expect(try parse(atBound + "\r\n", lineLength: 512).count == 1)
    #expect(throws: ReplyParser.Failure.self) { try parse(atBound + "x\n", lineLength: 512) }
    #expect(throws: ReplyParser.Failure.self) { try parse(atBound + "x\r\n", lineLength: 512) }
  }

  @Test("a reply with more lines than the bound fails")
  func tooManyLines() {
    let text = String(repeating: "250-x\r\n", count: 20) + "250 end\r\n"
    #expect(throws: ReplyParser.Failure.self) { try parse(text, lines: 16) }
    #expect((try? parse(text, lines: 32))?.count == 1)
  }

  @Test("capabilities: keywords, parameters, AUTH= and the size limit")
  func capabilities() {
    let capabilities = SMTPCapabilities(
      ehlo: reply(
        "250-host greets\r\n250-size 2048\r\n250-AUTH=LOGIN\r\n250-auth plain xoauth2\r\n"
          + "250-SMTPUTF8\r\n250 8BITMIME"))
    #expect(capabilities.info.sizeLimit == 2048)
    #expect(capabilities.info.supportsSMTPUTF8)
    #expect(capabilities.info.supports8BitMIME)
    #expect(capabilities.authMechanisms == ["PLAIN", "LOGIN", "XOAUTH2"])
    #expect(!capabilities.startTLS)
    let unlimited = SMTPCapabilities(ehlo: reply("250-host\r\n250 SIZE 0"))
    #expect(unlimited.info.sizeLimit == nil)
    #expect(unlimited.offers("SIZE"))
  }
}

@Suite("Dot-stuffing")
struct DotStufferTests {
  private func stuff(_ text: String, chunk: Int = 1) -> String {
    var stuffer = DotStuffer()
    var out = ByteBufferAllocator().buffer(capacity: 64)
    let bytes = Array(text.utf8)
    var start = 0
    while start < bytes.count {
      let end = min(start + chunk, bytes.count)
      bytes[start..<end].withUnsafeBytes { stuffer.process($0, into: &out) }
      start = end
    }
    stuffer.finish(into: &out)
    return String(buffer: out)
  }

  @Test("dots at line starts are doubled, whatever the chunking", arguments: [1, 2, 3, 7, 1000])
  func dots(chunk: Int) {
    #expect(
      stuff(".a\r\nb.\r\n..\r\n.\r\nend\r\n", chunk: chunk)
        == "..a\r\nb.\r\n...\r\n..\r\nend\r\n.\r\n")
  }

  @Test("bare LF and bare CR become CRLF", arguments: [1, 4, 1000])
  func lineEnds(chunk: Int) {
    #expect(stuff("a\nb\rc\r\n.d\n", chunk: chunk) == "a\r\nb\r\nc\r\n..d\r\n.\r\n")
  }

  @Test("a message without a final line end gets one; an empty message is just the end")
  func endings() {
    #expect(stuff("a") == "a\r\n.\r\n")
    #expect(stuff("a\r") == "a\r\n.\r\n")
    #expect(stuff("") == ".\r\n")
    #expect(stuff(".") == "..\r\n.\r\n")
  }
}

@Suite("SASL and credentials")
struct SASLTests {
  @Test("PLAIN, LOGIN and XOAUTH2 encodings")
  func encodings() {
    #expect(SASL.plain(username: "alice", password: "secret") == alicePlain)
    #expect(SASL.login("alice") == "YWxpY2U=")
    let xoauth2 = SASL.xoauth2(username: "alice@example.test", accessToken: "ya29.token")
    #expect(
      Data(base64Encoded: xoauth2)
        == Data("user=alice@example.test\u{1}auth=Bearer ya29.token\u{1}\u{1}".utf8))
  }

  @Test("credentials never show their secret")
  func redacted() {
    let credentials = SMTPCredentials.password(username: "alice", password: "hunter2")
    let token = SMTPCredentials.oauth2(username: "alice", accessToken: "ya29.secret")
    for text in [
      String(describing: credentials), String(reflecting: credentials),
      String(describing: token), String(reflecting: token), "\(credentials)",
    ] {
      #expect(!text.contains("hunter2"))
      #expect(!text.contains("ya29"))
    }
    #expect(Mirror(reflecting: credentials).children.isEmpty)
  }
}

@Suite("Requests")
struct RequestValidationTests {
  @Test("plaintext only to a loopback host")
  func plaintextLoopback() {
    for host in ["127.0.0.1", "::1", "localhost"] {
      let configuration = SMTPConfiguration(
        host: host, port: 25, security: .plaintextLoopbackOnlyForTesting)
      #expect(configuration.problem() == nil, "\(host)")
    }
    for host in ["mail.example.test", "192.0.2.1", "127.0.0.1.example.test"] {
      let configuration = SMTPConfiguration(
        host: host, port: 25, security: .plaintextLoopbackOnlyForTesting)
      #expect(configuration.problem() != nil, "\(host)")
    }
    #expect(SMTPConfiguration(host: "x", port: 0, security: .tls(.init())).problem() != nil)
  }

  @Test("a plaintext configuration to another host fails before connecting")
  func plaintextRefused() async {
    let client = SMTPClient(
      configuration: SMTPConfiguration(
        host: "192.0.2.1", port: 25, security: .plaintextLoopbackOnlyForTesting))
    let file = try! MessageFile()
    let report = await client.send(file.message(), envelope: sampleEnvelope, credentials: nil)
    guard case .notSent(let failure) = report.outcome, case .invalidRequest = failure.reason
    else {
      Issue.record("expected invalidRequest, got \(report.outcome)")
      return
    }
    #expect(failure.step == .connect)
    #expect(!failure.serverAnswered)
  }

  @Test("addresses with control characters or angle brackets, and no recipients, are refused")
  func envelopes() throws {
    let message = try MessageFile().message()
    #expect(SMTPClient.problem(message, sampleEnvelope) == nil)
    for envelope in [
      SMTPEnvelope(sender: "a@b", recipients: []),
      SMTPEnvelope(sender: "a@b\r\nRCPT TO:<x@y>", recipients: ["c@d"]),
      SMTPEnvelope(sender: "a@b", recipients: ["c@d>"]),
      SMTPEnvelope(sender: "a@b", recipients: [""]),
    ] {
      #expect(SMTPClient.problem(message, envelope) != nil, "\(envelope)")
    }
    #expect(SMTPClient.problem(message, SMTPEnvelope(sender: "", recipients: ["c@d"])) == nil)
  }

  @Test("RCPT classification: refused, limit, and 552 at the first recipient")
  func recipients() {
    func failure(_ text: String, accepted: Int) -> SMTPFailure.Reason? {
      do {
        try SMTPClient.checkRecipient(reply(text), address: "x@y", accepted: accepted)
        return nil
      } catch {
        return error.reason
      }
    }
    #expect(failure("250 2.1.5 Ok", accepted: 0) == nil)
    #expect(
      failure("550 5.1.1 unknown", accepted: 1)
        == .recipientRefused(address: "x@y", reply: reply("550 5.1.1 unknown"), acceptedBefore: 1))
    #expect(
      failure("452 4.5.3 Too many recipients, at most 100", accepted: 100)
        == .recipientLimit(
          accepted: 100, limit: 100, reply: reply("452 4.5.3 Too many recipients, at most 100")))
    #expect(
      failure("552 too many", accepted: 3)
        == .recipientLimit(accepted: 3, limit: nil, reply: reply("552 too many")))
    #expect(
      failure("552 5.5.3 too many", accepted: 0)
        == .recipientRefused(
          address: "x@y", reply: reply("552 5.5.3 too many"), acceptedBefore: 0))
    // 552 with another enhanced code after an accepted one: that recipient, for good.
    #expect(
      failure("552 5.2.2 Mailbox full", accepted: 1)
        == .recipientRefused(
          address: "x@y", reply: reply("552 5.2.2 Mailbox full"), acceptedBefore: 1))
    // An enhanced x.5.3 with any 4xx or 5xx code after an accepted one: the limit.
    #expect(
      failure("550 5.5.3 too many", accepted: 2)
        == .recipientLimit(accepted: 2, limit: nil, reply: reply("550 5.5.3 too many")))
    #expect(
      failure("451 4.5.3 too many", accepted: 1)
        == .recipientLimit(accepted: 1, limit: nil, reply: reply("451 4.5.3 too many")))
  }

  @Test("temporary and permanent failures, and whether the server answered")
  func classification() {
    let temporary = SMTPFailure(step: .mailFrom, reason: .refused(reply("451 4.3.0 later")))
    #expect(temporary.isTemporary)
    #expect(temporary.serverAnswered)
    let permanent = SMTPFailure(step: .mailFrom, reason: .refused(reply("550 5.7.1 no")))
    #expect(!permanent.isTemporary)
    let lost = SMTPFailure(step: .data, reason: .noAnswer(.connectionClosed(nil)))
    #expect(lost.isTemporary)
    #expect(!lost.serverAnswered)
    let limit = SMTPFailure(
      step: .recipient, reason: .recipientLimit(accepted: 1, limit: nil, reply: reply("552 x")))
    #expect(limit.isTemporary)
    #expect(limit.serverAnswered)
    let rejected = SMTPFailure(
      step: .authentication, reason: .authenticationRejected(reply("535 5.7.8 bad")))
    #expect(!rejected.isTemporary)
    #expect(SMTPSession.isCredentialRejection(reply("535 5.7.8 bad")))
    #expect(SMTPSession.isCredentialRejection(reply("554 5.7.8 bad")))
    #expect(!SMTPSession.isCredentialRejection(reply("554 5.7.0 policy")))
  }
}
