import Foundation
import MailModel
import MailProvider

/// The test server started by `scripts/integration.sh` (see `scripts/mail-test-server.sh`), read
/// from the `MAIL_TEST_*` environment variables. `nil` when they are absent: the server-backed
/// tests are then skipped.
struct EngineTestServer: Sendable {
  struct User: Sendable {
    var name: String
    var password: String
    var maildir: String
  }

  var directory: String
  var host: String
  var plainPort: Int
  var alice: User
  var bob: User

  static let current: EngineTestServer? = {
    let environment = ProcessInfo.processInfo.environment
    guard let directory = environment["MAIL_TEST_SERVER_DIR"],
      let host = environment["MAIL_TEST_IMAP_HOST"],
      let plainPort = environment["MAIL_TEST_IMAP_PORT"].flatMap(Int.init),
      let user1 = environment["MAIL_TEST_USER1"],
      let password1 = environment["MAIL_TEST_PASSWORD1"],
      let maildir1 = environment["MAIL_TEST_MAILDIR1"],
      let user2 = environment["MAIL_TEST_USER2"],
      let password2 = environment["MAIL_TEST_PASSWORD2"],
      let maildir2 = environment["MAIL_TEST_MAILDIR2"]
    else { return nil }
    return EngineTestServer(
      directory: directory, host: host, plainPort: plainPort,
      alice: User(name: user1, password: password1, maildir: maildir1),
      bob: User(name: user2, password: password2, maildir: maildir2))
  }()

  static var isAvailable: Bool { current != nil }

  /// An account for `user` on the plaintext port (the TLS proxy always closes cleanly, so tests
  /// of abrupt connection loss use plaintext).
  func account(_ user: User) -> Account {
    let settings = ServerSettings(host: host, port: plainPort, security: .none, username: user.name)
    return Account(
      displayName: user.name, emailAddress: "\(user.name)@example.test",
      providerKind: .genericIMAP, incoming: settings, outgoing: settings)
  }

  // MARK: Fixtures

  /// A new mailbox name, unique to the calling test.
  static func uniqueMailbox(_ prefix: String) -> String {
    "\(prefix)-\(UUID().uuidString.prefix(8))"
  }

  /// Writes `count` small messages straight into a new Maildir++ folder of `user`, before the
  /// server first opens it. Message `i` (1-based) gets UID `i`.
  func writeMessages(to mailbox: String, of user: User, count: Int) throws {
    try writeMessages(
      to: mailbox, of: user,
      contents: (1...count).map { Self.message($0, subject: "\(mailbox) \($0)") })
  }

  /// Writes the given messages straight into a new Maildir++ folder of `user`, before the
  /// server first opens it. Message `i` (1-based) gets UID `i`.
  func writeMessages(to mailbox: String, of user: User, contents: [[UInt8]]) throws {
    let folder = (user.maildir as NSString).appendingPathComponent(".\(mailbox)")
    for sub in ["cur", "new", "tmp"] {
      try FileManager.default.createDirectory(
        atPath: (folder as NSString).appendingPathComponent(sub), withIntermediateDirectories: true)
    }
    let base = 1_780_000_000
    for (offset, bytes) in contents.enumerated() {
      let index = offset + 1
      let name =
        "\(base + index).M\(index)P\(ProcessInfo.processInfo.processIdentifier).engine,S=\(bytes.count):2,"
      let path = (folder as NSString).appendingPathComponent("cur/\(name)")
      guard FileManager.default.createFile(atPath: path, contents: Data(bytes)) else {
        throw FixtureError("cannot write \(path)")
      }
      let stamp = Date(timeIntervalSince1970: TimeInterval(base + index * 60))
      try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: path)
    }
  }

  static func message(_ index: Int, subject: String) -> [UInt8] {
    let text =
      "From: Sender \(index % 37) <sender\(index % 37)@example.test>\r\n"
      + "To: Alice <alice@example.test>\r\n" + "Subject: \(subject)\r\n"
      + "Date: Thu, 28 May 2026 12:\(String(format: "%02d", index % 60)):00 +0000\r\n"
      + "Message-ID: <engine-\(index)-\(UUID().uuidString)@example.test>\r\n"
      + "MIME-Version: 1.0\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n"
      + "Body of message \(index).\r\n"
    return Array(text.utf8)
  }

  /// Delivers one new message to `mailbox` of `user` through the server.
  func deliver(to mailbox: String, of user: User, subject: String) throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(
      "engine-\(UUID().uuidString).eml")
    try Data(Self.message(9_999, subject: subject)).write(to: path)
    defer { try? FileManager.default.removeItem(at: path) }
    try doveadm(["save", "-u", user.name, "-m", mailbox, path.path])
  }

  // MARK: Reading the server

  /// A message as the server holds it: its system flags and keywords.
  struct ServerMessage: Hashable {
    var flags: MessageFlags
    var keywords: Set<String>
  }

  /// The messages of every mailbox of `user` that can hold messages, by path and UID.
  ///
  /// One fetch over every mailbox, so the names come from Dovecot's own listing (looking a
  /// mailbox up by a name read from `doveadm mailbox list` misses non-ASCII names on macOS,
  /// whose Maildir folder names are stored decomposed). Mailboxes without messages are absent.
  func contents(of user: User) throws -> [String: [UInt32: ServerMessage]] {
    let output = try doveadm(["-f", "flow", "fetch", "-u", user.name, "mailbox uid flags", "all"])
    var contents: [String: [UInt32: ServerMessage]] = [:]
    for line in output.split(separator: "\n") {
      guard line.hasPrefix("mailbox="), let uidRange = line.range(of: " uid="),
        let flagsRange = line.range(of: " flags=")
      else { continue }
      let mailbox = String(line[line.index(line.startIndex, offsetBy: 8)..<uidRange.lowerBound])
      guard let uid = UInt32(line[uidRange.upperBound..<flagsRange.lowerBound]) else { continue }
      var message = ServerMessage(flags: [], keywords: [])
      for flag in line[flagsRange.upperBound...].split(separator: " ") {
        switch flag {
        case "\\Seen": message.flags.insert(.seen)
        case "\\Answered": message.flags.insert(.answered)
        case "\\Flagged": message.flags.insert(.flagged)
        case "\\Deleted": message.flags.insert(.deleted)
        case "\\Draft": message.flags.insert(.draft)
        case "\\Recent": break
        default: message.keywords.insert(String(flag))
        }
      }
      contents[mailbox, default: [:]][uid] = message
    }
    return contents
  }

  /// The UIDVALIDITY of a mailbox of `user`.
  func uidValidity(of mailbox: String, of user: User) throws -> UInt32 {
    let output = try doveadm([
      "-f", "flow", "mailbox", "status", "-u", user.name, "uidvalidity", mailbox,
    ])
    guard
      let value = output.split(separator: "=").last.flatMap({
        UInt32($0.trimmingCharacters(in: .whitespacesAndNewlines))
      })
    else { throw FixtureError("no UIDVALIDITY in \(output)") }
    return value
  }

  /// Runs `scripts/mail-test-server.sh doveadm DIR ARGS...` and returns its output.
  @discardableResult
  func doveadm(_ arguments: [String]) throws -> String {
    try Self.run(["/bin/sh", Self.serverScript, "doveadm", directory] + arguments)
  }

  /// Sends SIGKILL to every IMAP session process of this server instance; Dovecot starts new
  /// ones for new connections.
  func killIMAPSessions() {
    let instance = (directory as NSString).lastPathComponent
    _ = try? Self.run(["/usr/bin/pkill", "-KILL", "-f", "dovecot-mailtest-\(instance)/imap$"])
  }

  private static let serverScript: String = {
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
