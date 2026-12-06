import Foundation
import MailTransportTestSupport
import NIOCore
import NIOSSL
import Testing

@testable import MailSMTP

@Suite("TLS", .hangTimeLimit)
struct SMTPTLSTests {
  @Test("implicit TLS: a message is sent")
  func implicitTLS() async throws {
    let server = try await SMTPScriptedServer.start(tls: try serverTLS()) { session in
      try await session.open()
      try await session.acceptMessage()
      try await session.quit()
      let raw = try await session.rawReceived()
      #expect(!raw.contains(ascii: "EHLO"))
    }
    defer { server.stop() }
    let file = try MessageFile()
    let report = await server.client(security: .tls(testTLS)).send(
      file.message(), envelope: sampleEnvelope, credentials: alice)
    try await server.result()
    #expect(report.outcome.failure == nil)
  }

  @Test("implicit TLS with an untrusted certificate fails at connect; nothing is sent")
  func implicitTLSUntrusted() async throws {
    let server = try await SMTPScriptedServer.start(
      tls: try serverTLS(TestCertificates.untrusted)
    ) { session in
      let rest = try await session.readToEnd()
      #expect(rest.isEmpty)
    }
    defer { server.stop() }
    let file = try MessageFile()
    let report = await server.client(security: .tls(testTLS)).send(
      file.message(), envelope: sampleEnvelope, credentials: alice)
    try await server.result()
    guard case .notSent(let failure) = report.outcome,
      case .noAnswer(.tlsFailed) = failure.reason
    else {
      Issue.record("expected tlsFailed, got \(report.outcome)")
      return
    }
    #expect(failure.step == .connect)
    #expect(!failure.serverAnswered)
  }

  @Test("implicit TLS with the wrong name fails")
  func implicitTLSWrongName() async throws {
    let server = try await SMTPScriptedServer.start(
      tls: try serverTLS(TestCertificates.wrongDNSAndIP)
    ) { session in
      _ = try await session.readToEnd()
    }
    defer { server.stop() }
    do {
      _ = try await server.client(security: .tls(testTLS)).check(credentials: alice)
      Issue.record("expected a failure")
    } catch {
      guard case .noAnswer(.tlsFailed) = error.reason else {
        Issue.record("expected tlsFailed, got \(error)")
        return
      }
    }
    try await server.result()
  }

  @Test("STARTTLS: EHLO again after TLS, earlier capabilities thrown away, AUTH only inside TLS")
  func startTLS() async throws {
    let tls = try serverTLS()
    let server = try await SMTPScriptedServer.start { session in
      try await session.greet()
      // Before TLS: AUTH PLAIN and SIZE 99; after: AUTH LOGIN only and SIZE 5000.
      try await session.ehlo(["STARTTLS", "AUTH PLAIN", "SIZE 99"])
      try await session.expect("STARTTLS")
      try await session.startTLS(tls)
      try await session.ehlo(["AUTH LOGIN", "SIZE 5000", "8BITMIME"])
      try await session.expect("AUTH LOGIN")
      try await session.send(lines: "334 VXNlcm5hbWU6")
      try await session.expect("YWxpY2U=")
      try await session.send(lines: "334 UGFzc3dvcmQ6")
      try await session.expect("c2VjcmV0")
      try await session.send(lines: "235 2.7.0 Accepted")
      try await session.quit()
      let plaintext = try await session.plaintextBeforeTLS()
      #expect(plaintext == Array("EHLO [127.0.0.1]\r\nSTARTTLS\r\n".utf8))
    }
    defer { server.stop() }
    let info = try await server.client(security: .startTLS(testTLS)).check(credentials: alice)
    try await server.result()
    #expect(info.sizeLimit == 5000)
    #expect(info.authenticationMechanisms == ["LOGIN"])
    #expect(info.supports8BitMIME)
  }

  @Test("STARTTLS: a message is sent inside TLS")
  func startTLSSend() async throws {
    let tls = try serverTLS()
    let server = try await SMTPScriptedServer.start { session in
      try await session.greet()
      try await session.ehlo(["STARTTLS"])
      try await session.expect("STARTTLS")
      try await session.startTLS(tls)
      try await session.ehlo()
      try await session.acceptPlain()
      try await session.acceptMessage()
      try await session.quit()
    }
    defer { server.stop() }
    let file = try MessageFile()
    let report = await server.client(security: .startTLS(testTLS)).send(
      file.message(), envelope: sampleEnvelope, credentials: alice)
    try await server.result()
    #expect(report.outcome.failure == nil)
  }

  @Test("STARTTLS not offered: nothing more is sent in clear, no AUTH, no QUIT")
  func startTLSNotOffered() async throws {
    let server = try await SMTPScriptedServer.start { session in
      try await session.greet()
      try await session.ehlo()
      // A client that sent AUTH or QUIT in clear here fails the test at once.
      try await session.expectEnd("nothing in clear without STARTTLS")
    }
    defer { server.stop() }
    let file = try MessageFile()
    let report = await server.client(security: .startTLS(testTLS)).send(
      file.message(), envelope: sampleEnvelope, credentials: alice)
    try await server.result()
    guard case .notSent(let failure) = report.outcome else {
      Issue.record("expected notSent, got \(report.outcome)")
      return
    }
    #expect(failure.step == .startTLS)
    #expect(failure.reason == .notOffered(.startTLS))
  }

  @Test("STARTTLS refused: nothing more is sent in clear")
  func startTLSRefused() async throws {
    let server = try await SMTPScriptedServer.start { session in
      try await session.greet()
      try await session.ehlo(["STARTTLS", "AUTH PLAIN"])
      try await session.expect("STARTTLS")
      try await session.send(lines: "454 4.7.0 TLS not available")
      try await session.expectEnd("nothing in clear after STARTTLS was refused")
    }
    defer { server.stop() }
    do {
      _ = try await server.client(security: .startTLS(testTLS)).check(credentials: alice)
      Issue.record("expected a failure")
    } catch {
      #expect(error.step == .startTLS)
      #expect(error.reason == .refused(reply("454 4.7.0 TLS not available")))
    }
    try await server.result()
  }

  @Test("STARTTLS answered with 250 instead of 220: a protocol violation, nothing more in clear")
  func startTLSAnswered250() async throws {
    let server = try await SMTPScriptedServer.start { session in
      try await session.greet()
      try await session.ehlo(["STARTTLS", "AUTH PLAIN"])
      try await session.expect("STARTTLS")
      try await session.send(lines: "250 2.0.0 sure")
      try await session.expectEnd("nothing in clear after a wrong reply to STARTTLS")
    }
    defer { server.stop() }
    do {
      _ = try await server.client(security: .startTLS(testTLS)).check(credentials: alice)
      Issue.record("expected a failure")
    } catch {
      #expect(error.step == .startTLS)
      guard case .protocolViolation = error.reason else {
        Issue.record("expected protocolViolation, got \(error)")
        return
      }
    }
    try await server.result()
  }

  @Test("STARTTLS with a failing handshake: no AUTH, nothing in clear after STARTTLS")
  func startTLSHandshakeFails() async throws {
    let tls = try serverTLS(TestCertificates.untrusted)
    let server = try await SMTPScriptedServer.start { session in
      try await session.greet()
      try await session.ehlo(["STARTTLS", "AUTH PLAIN"])
      try await session.expect("STARTTLS")
      try await session.startTLS(tls)
      _ = try await session.readToEnd()
      let plaintext = try await session.plaintextBeforeTLS()
      #expect(plaintext == Array("EHLO [127.0.0.1]\r\nSTARTTLS\r\n".utf8))
      let raw = try await session.rawReceived()
      #expect(!raw.contains(ascii: "AUTH"))
      #expect(!raw.contains(ascii: "QUIT"))
    }
    defer { server.stop() }
    do {
      _ = try await server.client(security: .startTLS(testTLS)).check(credentials: alice)
      Issue.record("expected a failure")
    } catch {
      #expect(error.step == .startTLS)
      guard case .noAnswer(.tlsFailed) = error.reason else {
        Issue.record("expected tlsFailed, got \(error)")
        return
      }
    }
    try await server.result()
  }

  @Test("STARTTLS injection: bytes after the 220 in the same read are thrown away")
  func startTLSInjection() async throws {
    let tls = try serverTLS()
    let server = try await SMTPScriptedServer.start { session in
      try await session.greet()
      try await session.ehlo(["STARTTLS"])
      try await session.expect("STARTTLS")
      // An attacker in the path appends a reply (and a capability list) to the 220.
      try await session.startTLS(
        tls,
        reply: "220 2.0.0 Ready\r\n" + ehloReply(["AUTH PLAIN", "SIZE 1"]))
      try await session.ehlo(["AUTH PLAIN", "SIZE 7000"])
      try await session.acceptPlain()
      try await session.quit()
    }
    defer { server.stop() }
    let info = try await server.client(security: .startTLS(testTLS)).check(credentials: alice)
    try await server.result()
    #expect(info.sizeLimit == 7000)
  }
}
