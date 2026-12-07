import Foundation
import Testing

/// `account set-outgoing` run as a subprocess against the local test server's submission
/// service (plaintext on localhost, where it accepts AUTH). Run by `scripts/integration.sh`;
/// skipped without its environment. A check signs in and sends nothing.
@Suite(
  .serialized, .timeLimit(.minutes(5)),
  .enabled(
    if: CLITestServer.current != nil && SubmissionService.current != nil,
    "needs MAIL_APP_CLI and the MAIL_TEST_* environment"))
struct CLIOutgoingTests {
  private var server: CLITestServer { CLITestServer.current! }

  @Test func accountSetOutgoingIsCheckedAgainstTheSubmissionService() throws {
    let submission = try #require(SubmissionService.current)
    let client = try CLIClient(server)
    defer { client.cleanUp() }
    let alice = server.alice
    let added = try client.run(
      [
        "account", "add", "--email", "alice@example.test", "--host", server.host, "--port",
        String(server.plainPort), "--security", "none", "--username", alice.name,
        "--password-stdin", "--json",
      ], stdin: alice.password + "\n")
    try #require(added.status == 0, "\(added.errors)")

    let outgoing = [
      "account", "set-outgoing", "alice@example.test", "--host", submission.host, "--port",
      String(submission.port), "--security", "none", "--username", alice.name,
    ]

    // The right password: accepted and saved, as a separate outgoing password.
    let right = try client.run(outgoing + ["--password-stdin", "--json"], stdin: alice.password)
    #expect(right.status == 0, "\(right.errors)")
    #expect(!right.output.contains(alice.password) && !right.errors.contains(alice.password))
    let document = try json(right.output)
    if let maximumSize = submission.maximumSize {
      #expect(document["sizeLimit"] as? Int == maximumSize)
    }
    let saved = try #require(document["account"] as? [String: Any])
    #expect(saved["separateOutgoingPassword"] as? Bool == true)
    let settings = try #require(saved["outgoing"] as? [String: Any])
    #expect(settings["host"] as? String == submission.host)
    #expect(settings["port"] as? Int == submission.port)
    #expect(settings["security"] as? String == "none")
    #expect(settings["username"] as? String == alice.name)
    let before = try listed(client)
    #expect(before["separateOutgoingPassword"] as? Bool == true)
    #expect((before["outgoing"] as? [String: Any])?["port"] as? Int == submission.port)

    // A wrong password: refused by the server, nothing saved.
    for extra in [["--json"], []] {
      let wrong = try client.run(
        outgoing + ["--password-stdin"] + extra, stdin: "not-the-password-42\n")
      #expect(wrong.status == 2, "\(wrong.errors)")
      #expect(!wrong.errors.contains("not-the-password-42"))
      #expect(!wrong.output.contains("not-the-password-42"))
      if extra.isEmpty {
        #expect(wrong.errors.contains("rejected the user name or password"))
      } else {
        let error = try #require(try lastJSONLine(wrong.errors)["error"] as? [String: Any])
        #expect(error["code"] as? String == "authenticationRejected")
      }
    }
    #expect(NSDictionary(dictionary: try listed(client)) == NSDictionary(dictionary: before))
    let credentials = try Data(
      contentsOf: client.directory.appendingPathComponent("credentials.json"))
    #expect(credentials.range(of: Data("not-the-password-42".utf8)) == nil)
    #expect(try client.dataBytes().range(of: Data("not-the-password-42".utf8)) == nil)

    // Back to the account's password (the same one here): checked, the separate one removed.
    let same = try client.run(outgoing + ["--same-password"])
    #expect(same.status == 0, "\(same.errors)")
    #expect(same.output.contains("It sends with the account's password."))
    #expect(try listed(client)["separateOutgoingPassword"] as? Bool == false)
  }

  /// The only account of `account list --json`.
  private func listed(_ client: CLIClient) throws -> [String: Any] {
    let list = try client.run(["account", "list", "--json"])
    try #require(list.status == 0, "\(list.errors)")
    let accounts = try #require(try json(list.output)["accounts"] as? [[String: Any]])
    try #require(accounts.count == 1)
    return accounts[0]
  }
}

/// The test server's submission service: its host, plaintext port and announced size limit
/// (when known).
struct SubmissionService {
  var host: String
  var port: Int
  var maximumSize: Int?

  static let current: SubmissionService? = {
    let environment = ProcessInfo.processInfo.environment
    guard let host = environment["MAIL_TEST_SMTP_HOST"],
      let port = environment["MAIL_TEST_SMTP_PORT"].flatMap(Int.init)
    else { return nil }
    return SubmissionService(
      host: host, port: port,
      maximumSize: environment["MAIL_TEST_SMTP_MAX_SIZE"].flatMap(Int.init))
  }()
}
