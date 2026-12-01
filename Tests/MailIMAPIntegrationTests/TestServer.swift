import Foundation
import MailIMAP

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

/// The test server started by `scripts/integration.sh` (see `scripts/mail-test-server.sh`),
/// read from the `MAIL_TEST_*` environment variables. `nil` when they are absent: the
/// server-backed tests are then skipped.
struct TestServer: Sendable {
  var directory: String
  var host: String
  var plainPort: Int
  var tlsPort: Int
  var certificatePEM: Data
  var user: String
  var password: String
  var maildir: String

  static let current: TestServer? = {
    let environment = ProcessInfo.processInfo.environment
    guard let directory = environment["MAIL_TEST_SERVER_DIR"],
      let host = environment["MAIL_TEST_IMAP_HOST"],
      let plainPort = environment["MAIL_TEST_IMAP_PORT"].flatMap(Int.init),
      let tlsPort = environment["MAIL_TEST_IMAPS_PORT"].flatMap(Int.init),
      let certificatePath = environment["MAIL_TEST_TLS_CERT"],
      let certificate = FileManager.default.contents(atPath: certificatePath),
      let user = environment["MAIL_TEST_USER1"],
      let password = environment["MAIL_TEST_PASSWORD1"],
      let maildir = environment["MAIL_TEST_MAILDIR1"]
    else { return nil }
    return TestServer(
      directory: directory, host: host, plainPort: plainPort, tlsPort: tlsPort,
      certificatePEM: certificate, user: user, password: password, maildir: maildir)
  }()

  static var isAvailable: Bool { current != nil }

  var credentials: IMAPCredentials { .password(username: user, password: password) }

  /// Plaintext to the local server (the TLS proxy always closes cleanly, so tests of abrupt
  /// connection loss use this).
  var plainConfiguration: IMAPConfiguration {
    IMAPConfiguration(
      host: host, port: plainPort, security: .plaintextLoopbackOnlyForTesting,
      connectTimeout: .seconds(10), commandInactivityTimeout: .seconds(30))
  }

  /// Implicit TLS trusting only the per-run certificate.
  func tlsConfiguration(
    trust: IMAPConfiguration.TrustRoots? = nil, serverName: String? = "localhost"
  ) -> IMAPConfiguration {
    IMAPConfiguration(
      host: host, port: tlsPort,
      security: .tls(
        .init(trustRoots: trust ?? .pemCertificates(certificatePEM), serverName: serverName)),
      connectTimeout: .seconds(10), commandInactivityTimeout: .seconds(30))
  }

  /// A logged-in plaintext connection.
  func connect() async throws -> IMAPConnection {
    let connection = try await IMAPConnection.connect(plainConfiguration)
    try await connection.authenticate(credentials)
    return connection
  }

  // MARK: Fixtures

  /// A new mailbox name, unique to the calling test.
  static func uniqueMailbox(_ prefix: String) -> String {
    "\(prefix)-\(UUID().uuidString.prefix(8))"
  }

  /// Writes messages straight into a new Maildir++ folder (before the server first opens it).
  /// `message(i)` returns the bytes of message `i` (1-based); messages are written in order, so
  /// message `i` gets UID `i`.
  func writeMessages(to mailbox: String, count: Int, _ message: (Int) -> [UInt8]) throws {
    let folder = (maildir as NSString).appendingPathComponent(".\(mailbox)")
    for sub in ["cur", "new", "tmp"] {
      try FileManager.default.createDirectory(
        atPath: (folder as NSString).appendingPathComponent(sub), withIntermediateDirectories: true)
    }
    let base = 1_780_000_000
    for index in 1...count {
      let bytes = message(index)
      let name = "\(base + index).M\(index)P\(getpid()).fixture,S=\(bytes.count):2,"
      let path = (folder as NSString).appendingPathComponent("cur/\(name)")
      guard FileManager.default.createFile(atPath: path, contents: Data(bytes)) else {
        throw FixtureError("cannot write \(path)")
      }
      let stamp = Date(timeIntervalSince1970: TimeInterval(base + index * 60))
      try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: path)
    }
  }

  /// A small text message.
  static func smallMessage(_ index: Int, subject: String? = nil, extraHeaders: String = "")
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
  func doveadm(_ arguments: [String], input: [UInt8]? = nil) throws -> String {
    try Self.run(["/bin/sh", Self.serverScript, "doveadm", directory] + arguments, input: input)
  }

  /// Sends SIGKILL to every IMAP session process of this server instance (Dovecot names them
  /// `dovecot-mailtest-<run dir>/imap`).
  func killIMAPSessions() throws {
    let instance = (directory as NSString).lastPathComponent
    _ = try? Self.run(["/usr/bin/pkill", "-KILL", "-f", "dovecot-mailtest-\(instance)/imap$"])
  }

  private static let serverScript: String = {
    // Tests/MailIMAPIntegrationTests/TestServer.swift -> scripts/mail-test-server.sh
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    return root.appendingPathComponent("scripts/mail-test-server.sh").path
  }()

  @discardableResult
  static func run(_ arguments: [String], input: [UInt8]? = nil) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: arguments[0])
    process.arguments = Array(arguments.dropFirst())
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    let stdin = Pipe()
    process.standardInput = stdin
    try process.run()
    if let input { stdin.fileHandleForWriting.write(Data(input)) }
    try stdin.fileHandleForWriting.close()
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

/// Memory measurements of this process.
enum Memory {
  /// Peak resident set size so far, in bytes.
  static var peakResident: Int {
    var usage = rusage()
    #if canImport(Darwin)
      getrusage(RUSAGE_SELF, &usage)
    #else
      // Glibc imports RUSAGE_SELF as an enum value; getrusage takes its raw value.
      getrusage(__rusage_who_t(RUSAGE_SELF.rawValue), &usage)
    #endif
    #if canImport(Darwin)
      return Int(usage.ru_maxrss)  // bytes on Darwin
    #else
      return Int(usage.ru_maxrss) * 1024  // kilobytes on Linux
    #endif
  }

  /// Current resident memory in bytes, or `nil` when it cannot be read.
  static var currentResident: Int? {
    #if canImport(Darwin)
      var info = mach_task_basic_info()
      var count = mach_msg_type_number_t(
        MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
      let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
          task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
        }
      }
      return result == KERN_SUCCESS ? Int(info.resident_size) : nil
    #else
      guard let statm = try? String(contentsOfFile: "/proc/self/statm", encoding: .utf8),
        let pages = statm.split(separator: " ").dropFirst().first.flatMap({ Int($0) })
      else { return nil }
      return pages * Int(sysconf(Int32(_SC_PAGESIZE)))
    #endif
  }
}

func megabytes(_ bytes: Int) -> String {
  String(format: "%.1f MB", Double(bytes) / 1_048_576)
}

func seconds(_ duration: Duration) -> String {
  let (whole, fraction) = duration.components
  return String(format: "%.2f s", Double(whole) + Double(fraction) / 1e18)
}
