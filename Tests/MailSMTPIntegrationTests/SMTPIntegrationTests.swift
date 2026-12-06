import Foundation
import MailSMTP
import Testing

/// The submission service of the test server started by `scripts/integration.sh` (see
/// `scripts/mail-test-server.sh`), read from the `MAIL_TEST_*` environment variables. `nil` when
/// they are absent: the tests are then skipped.
///
/// Messages go to the second test user only. Their subjects start with
/// `MAIL_TEST_SMTP_MARKER`; `scripts/integration.sh` then checks over IMAP which arrived.
struct SubmissionServer: Sendable {
  var host: String
  var plainPort: Int
  var tlsPort: Int
  var startTLSPort: Int
  var maximumSize: Int
  var certificatePEM: Data
  var user: String
  var password: String
  var sender: String
  var recipient: String
  var marker: String

  static let current: SubmissionServer? = {
    let environment = ProcessInfo.processInfo.environment
    guard let host = environment["MAIL_TEST_SMTP_HOST"],
      let plainPort = environment["MAIL_TEST_SMTP_PORT"].flatMap(Int.init),
      let tlsPort = environment["MAIL_TEST_SMTPS_PORT"].flatMap(Int.init),
      let startTLSPort = environment["MAIL_TEST_SMTP_STARTTLS_PORT"].flatMap(Int.init),
      let maximumSize = environment["MAIL_TEST_SMTP_MAX_SIZE"].flatMap(Int.init),
      let certificatePath = environment["MAIL_TEST_TLS_CERT"],
      let certificate = FileManager.default.contents(atPath: certificatePath),
      let user = environment["MAIL_TEST_USER1"],
      let password = environment["MAIL_TEST_PASSWORD1"],
      let sender = environment["MAIL_TEST_ADDRESS1"],
      let recipient = environment["MAIL_TEST_ADDRESS2"]
    else { return nil }
    return SubmissionServer(
      host: host, plainPort: plainPort, tlsPort: tlsPort, startTLSPort: startTLSPort,
      maximumSize: maximumSize, certificatePEM: certificate, user: user, password: password,
      sender: sender, recipient: recipient,
      marker: environment["MAIL_TEST_SMTP_MARKER"] ?? "swift-smtp-\(UUID().uuidString)")
  }()

  static var isAvailable: Bool { current != nil }

  enum Port: String, CaseIterable, Sendable {
    case plain, tls, startTLS
  }

  /// A client for `port`, trusting only the per-run certificate (verified for the IP address).
  func client(_ port: Port) -> SMTPClient {
    let options = SMTPConfiguration.TLSOptions(trustRoots: .pemCertificates(certificatePEM))
    let configuration: SMTPConfiguration
    switch port {
    case .plain:
      configuration = SMTPConfiguration(
        host: host, port: plainPort, security: .plaintextLoopbackOnlyForTesting,
        connectTimeout: .seconds(10), replyTimeout: .seconds(30))
    case .tls:
      configuration = SMTPConfiguration(
        host: host, port: tlsPort, security: .tls(options), connectTimeout: .seconds(10),
        replyTimeout: .seconds(30))
    case .startTLS:
      configuration = SMTPConfiguration(
        host: host, port: startTLSPort, security: .startTLS(options),
        connectTimeout: .seconds(10), replyTimeout: .seconds(30))
    }
    return SMTPClient(configuration: configuration)
  }

  var credentials: SMTPCredentials { .password(username: user, password: password) }
}

/// A message file for the test, removed when the value is released.
final class MessageFile: Sendable {
  let url: URL
  let byteCount: Int

  init(_ bytes: [UInt8]) throws {
    url = FileManager.default.temporaryDirectory.appendingPathComponent(
      "smtp-integration-\(UUID().uuidString).eml")
    try Data(bytes).write(to: url)
    byteCount = bytes.count
  }

  /// A message from `sender` to `recipient` with `subject` and `body` (CRLF line ends).
  convenience init(subject: String, from sender: String, to recipient: String, body: String)
    throws
  {
    let text =
      "From: <\(sender)>\r\nTo: <\(recipient)>\r\nSubject: \(subject)\r\n"
      + "Message-ID: <\(UUID().uuidString)@smtp-integration.test>\r\n"
      + "MIME-Version: 1.0\r\nContent-Type: text/plain; charset=utf-8\r\n"
      + "Content-Transfer-Encoding: 8bit\r\n\r\n" + body
    try self.init(Array(text.utf8))
  }

  deinit {
    try? FileManager.default.removeItem(at: url)
  }

  func message(byteCount: Int? = nil) -> SMTPMessage {
    SMTPMessage(
      file: url, byteCount: byteCount ?? self.byteCount, needsSMTPUTF8: false,
      contains8BitBytes: true)
  }
}

/// A body with lines that need dot-stuffing and 8-bit text; `scripts/integration.sh` compares
/// what arrives with it.
let integrationBody =
  "First line.\r\n.A line starting with a dot\r\n..Two dots\r\n.\r\n"
  + "K\u{E4}se, \u{20AC} and \u{65E5}\u{672C}: an 8-bit line\r\nLast line.\r\n"

@Suite(
  "SMTP submission against the test server", .serialized,
  .enabled(if: SubmissionServer.isAvailable, "needs the MAIL_TEST_* environment"))
struct SMTPIntegrationTests {
  let server = SubmissionServer.current!

  @Test(
    "the check reports SIZE and 8BITMIME, and no SMTPUTF8",
    arguments: SubmissionServer.Port.allCases)
  func check(port: SubmissionServer.Port) async throws {
    let info = try await server.client(port).check(credentials: server.credentials)
    #expect(info.sizeLimit == server.maximumSize)
    #expect(info.supports8BitMIME)
    #expect(!info.supportsSMTPUTF8)
    #expect(info.authenticationMechanisms.contains("PLAIN"))
  }

  @Test("a message is sent and accepted", arguments: SubmissionServer.Port.allCases)
  func send(port: SubmissionServer.Port) async throws {
    let file = try MessageFile(
      subject: "\(server.marker)-\(port.rawValue)", from: server.sender, to: server.recipient,
      body: integrationBody)
    let report = await server.client(port).send(
      file.message(), envelope: SMTPEnvelope(sender: server.sender, recipients: [server.recipient]),
      credentials: server.credentials)
    guard case .sent(let reply) = report.outcome else {
      Issue.record("expected sent, got \(report.outcome)")
      return
    }
    #expect(reply.code == 250)
    #expect(reply.enhancedCode?.statusClass == 2)
    #expect(report.server?.sizeLimit == server.maximumSize)
  }

  @Test("a wrong password is authentication rejected", arguments: SubmissionServer.Port.allCases)
  func wrongPassword(port: SubmissionServer.Port) async throws {
    let wrong = SMTPCredentials.password(username: server.user, password: "not-the-password")
    do {
      _ = try await server.client(port).check(credentials: wrong)
      Issue.record("a wrong password was accepted")
    } catch {
      #expect(error.step == .authentication)
      guard case .authenticationRejected(let reply) = error.reason else {
        Issue.record("expected authenticationRejected, got \(error)")
        return
      }
      #expect(reply.code == 535)
      #expect(!error.description.contains("not-the-password"))
    }
  }

  @Test("an unknown recipient is refused for good and nothing is delivered")
  func unknownRecipient() async throws {
    let domain = server.recipient.split(separator: "@").last.map(String.init) ?? "localhost"
    let unknown = "nobody-\(UUID().uuidString.prefix(8).lowercased())@\(domain)"
    let file = try MessageFile(
      subject: "\(server.marker)-unknown", from: server.sender, to: server.recipient,
      body: integrationBody)
    let report = await server.client(.startTLS).send(
      file.message(),
      envelope: SMTPEnvelope(sender: server.sender, recipients: [server.recipient, unknown]),
      credentials: server.credentials)
    guard case .notSent(let failure) = report.outcome,
      case .recipientRefused(let address, let reply, let acceptedBefore) = failure.reason
    else {
      Issue.record("expected recipientRefused, got \(report.outcome)")
      return
    }
    #expect(address == unknown)
    #expect(acceptedBefore == 1)
    #expect(reply.isPermanentFailure)
    #expect(!failure.isTemporary)
  }

  @Test("an oversized message is refused before any data")
  func oversizedByTheClient() async throws {
    let file = try MessageFile(
      subject: "\(server.marker)-oversized", from: server.sender, to: server.recipient,
      body: String(repeating: "x", count: 76) + "\r\n")
    let report = await server.client(.tls).send(
      file.message(byteCount: server.maximumSize + 1),
      envelope: SMTPEnvelope(sender: server.sender, recipients: [server.recipient]),
      credentials: server.credentials)
    #expect(
      report.outcome
        == .notSent(
          SMTPFailure(
            step: .preparation,
            reason: .messageTooLarge(size: server.maximumSize + 1, limit: server.maximumSize))))
  }

  @Test("a message larger than it was declared is refused by the server after the data")
  func oversizedByTheServer() async throws {
    let line = String(repeating: "y", count: 78) + "\r\n"
    let body = String(repeating: line, count: server.maximumSize / line.utf8.count + 2)
    let file = try MessageFile(
      subject: "\(server.marker)-oversized-declared-small", from: server.sender,
      to: server.recipient, body: body)
    let report = await server.client(.plain).send(
      file.message(byteCount: 1000),
      envelope: SMTPEnvelope(sender: server.sender, recipients: [server.recipient]),
      credentials: server.credentials)
    guard case .notSent(let failure) = report.outcome, case .refused(let reply) = failure.reason
    else {
      Issue.record("expected a refusal, got \(report.outcome)")
      return
    }
    #expect(failure.step == .endOfData)
    #expect(reply.code == 552)
  }
}
