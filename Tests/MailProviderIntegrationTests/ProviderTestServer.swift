import Foundation
import MailCredentials
import MailModel

@testable import MailProviderIMAP

/// The test server started by `scripts/integration.sh` (see `scripts/mail-test-server.sh`), read
/// from the `MAIL_TEST_*` environment variables, with both of its users as provider accounts.
/// `nil` when the variables are absent: the server-backed tests are then skipped.
struct ProviderTestServer: Sendable {
  /// One user of the server, as an account with its credential in its own in-memory store.
  struct User: Sendable {
    var name: String
    var password: String
    var maildir: String
    let accountID = AccountID()
  }

  var directory: String
  var host: String
  var plainPort: Int
  var tlsPort: Int
  var certificatePEM: Data
  var alice: User
  var bob: User

  static let current: ProviderTestServer? = {
    let environment = ProcessInfo.processInfo.environment
    guard let directory = environment["MAIL_TEST_SERVER_DIR"],
      let host = environment["MAIL_TEST_IMAP_HOST"],
      let plainPort = environment["MAIL_TEST_IMAP_PORT"].flatMap(Int.init),
      let tlsPort = environment["MAIL_TEST_IMAPS_PORT"].flatMap(Int.init),
      let certificatePath = environment["MAIL_TEST_TLS_CERT"],
      let certificate = FileManager.default.contents(atPath: certificatePath),
      let user1 = environment["MAIL_TEST_USER1"],
      let password1 = environment["MAIL_TEST_PASSWORD1"],
      let maildir1 = environment["MAIL_TEST_MAILDIR1"],
      let user2 = environment["MAIL_TEST_USER2"],
      let password2 = environment["MAIL_TEST_PASSWORD2"],
      let maildir2 = environment["MAIL_TEST_MAILDIR2"]
    else { return nil }
    return ProviderTestServer(
      directory: directory, host: host, plainPort: plainPort, tlsPort: tlsPort,
      certificatePEM: certificate,
      alice: User(name: user1, password: password1, maildir: maildir1),
      bob: User(name: user2, password: password2, maildir: maildir2))
  }()

  static var isAvailable: Bool { current != nil }

  /// Limits for tests: generous, so a loaded machine does not fail them.
  var options: IMAPProvider.Options {
    IMAPProvider.Options(
      trustRoots: .pemCertificates(certificatePEM), connectTimeout: .seconds(10),
      commandInactivityTimeout: .seconds(30))
  }

  /// A provider for `user` over plaintext to the local server (the TLS proxy always closes
  /// cleanly, so tests of abrupt connection loss use plaintext), or over TLS with `tls`.
  func provider(
    _ user: User, password: String? = nil, tls: Bool = false,
    changeStrategyLimit: ChangeStrategy? = nil, maximumResponseSize: Int? = nil
  ) async throws -> IMAPProvider {
    let store = InMemoryCredentialStore()
    try await store.setSecret(.password(password ?? user.password), for: user.accountID)
    var options = self.options
    if let maximumResponseSize { options.maximumResponseSize = maximumResponseSize }
    return IMAPProvider(
      accountID: user.accountID,
      server: ServerSettings(
        host: host, port: tls ? tlsPort : plainPort, security: tls ? .tls : .none,
        username: user.name),
      credentialStore: store, options: options, changeStrategyLimit: changeStrategyLimit)
  }

  // MARK: Fixtures

  /// A new mailbox name, unique to the calling test.
  static func uniqueMailbox(_ prefix: String) -> String {
    "\(prefix)-\(UUID().uuidString.prefix(8))"
  }

  /// Writes messages straight into a new Maildir++ folder of `user` (before the server first
  /// opens it). Message `i` (1-based) gets UID `i`. Returns the bytes written, by UID.
  @discardableResult
  func writeMessages(
    to mailbox: String, of user: User, count: Int, _ message: (Int) -> [UInt8]
  ) throws -> [[UInt8]] {
    let folder = (user.maildir as NSString).appendingPathComponent(".\(mailbox)")
    for sub in ["cur", "new", "tmp"] {
      try FileManager.default.createDirectory(
        atPath: (folder as NSString).appendingPathComponent(sub), withIntermediateDirectories: true)
    }
    let base = 1_780_000_000
    var written: [[UInt8]] = []
    for index in 1...count {
      let bytes = message(index)
      let name =
        "\(base + index).M\(index)P\(ProcessInfo.processInfo.processIdentifier).fixture,S=\(bytes.count):2,"
      let path = (folder as NSString).appendingPathComponent("cur/\(name)")
      guard FileManager.default.createFile(atPath: path, contents: Data(bytes)) else {
        throw FixtureError("cannot write \(path)")
      }
      let stamp = Date(timeIntervalSince1970: TimeInterval(base + index * 60))
      try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: path)
      written.append(bytes)
    }
    return written
  }

  /// A small text message.
  static func message(_ index: Int, subject: String? = nil, extraHeaders: String = "")
    -> [UInt8]
  {
    let text =
      "From: Sender \(index % 37) <sender\(index % 37)@example.test>\r\n"
      + "To: Alice <alice@example.test>\r\n"
      + "Subject: \(subject ?? "Message \(index)")\r\n"
      + "Date: Thu, 28 May 2026 12:\(String(format: "%02d", index % 60)):00 +0000\r\n"
      + "Message-ID: <m\(index)@example.test>\r\n" + extraHeaders
      + "MIME-Version: 1.0\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n"
      + "Body of message \(index).\r\n"
    return Array(text.utf8)
  }

  /// Runs `scripts/mail-test-server.sh doveadm DIR ARGS...` and returns its output.
  @discardableResult
  func doveadm(_ arguments: [String]) throws -> String {
    try Self.run(["/bin/sh", Self.serverScript, "doveadm", directory] + arguments)
  }

  /// Sends SIGKILL to every IMAP session process of this server instance (Dovecot names them
  /// `dovecot-mailtest-<run dir>/imap`).
  func killIMAPSessions() throws {
    let instance = (directory as NSString).lastPathComponent
    _ = try? Self.run(["/usr/bin/pkill", "-KILL", "-f", "dovecot-mailtest-\(instance)/imap$"])
  }

  private static let serverScript: String = {
    // Tests/MailProviderIntegrationTests/ProviderTestServer.swift -> scripts/mail-test-server.sh
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    return root.appendingPathComponent("scripts/mail-test-server.sh").path
  }()

  @discardableResult
  static func run(_ arguments: [String]) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: arguments[0])
    process.arguments = Array(arguments.dropFirst())
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let text = String(decoding: data, as: UTF8.self)
    guard process.terminationStatus == 0 else {
      throw FixtureError("\(arguments.joined(separator: " ")) failed: \(text)")
    }
    return text
  }
}

struct FixtureError: Error, CustomStringConvertible {
  var description: String
  init(_ description: String) { self.description = description }
}
