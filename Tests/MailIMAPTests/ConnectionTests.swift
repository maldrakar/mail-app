import Foundation
import MailContent
import MailModel
import MailTransportTestSupport
import Testing

@testable import MailIMAP

/// `{n}` CRLF followed by the text: an IMAP literal.
func literal(_ text: String) -> String {
  "{\(text.utf8.count)}\r\n\(text)"
}

/// Greets, accepts LOGIN and EXAMINE INBOX.
func prelude(_ session: ServerSession, capabilities: String = "IMAP4rev1 LITERAL+") async throws {
  try await session.greet(capabilities)
  try await session.acceptLogin(capabilities: capabilities)
  try await session.acceptExamine()
}

/// Connects, logs in and opens INBOX. The inactivity timeout runs on `clock`, which moves only
/// when the test advances it.
func openInbox(
  _ server: ScriptedServer, clock: ManualClock = ManualClock(), inactivity: Duration = .seconds(30),
  maximumResponseSize: Int = 1 << 20, transport: some IMAPTransport = PosixTransport()
)
  async throws -> IMAPConnection
{
  let connection = try await IMAPConnection.connect(
    server.configuration(inactivity: inactivity, maximumResponseSize: maximumResponseSize),
    transport: transport, clock: clock.timeoutClock)
  try await connection.authenticate(.password(username: "alice", password: "secret"))
  _ = try await connection.examine("INBOX")
  return connection
}

@Suite(.hangTimeLimit) struct GreetingAndAuthenticationTests {
  @Test func greetingCapabilitiesAreRead() async throws {
    let server = try await ScriptedServer.start { session in
      try await session.greet("IMAP4rev1 LITERAL+ AUTH=PLAIN SASL-IR")
      try await session.drain()
    }
    let connection = try await IMAPConnection.connect(server.configuration())
    #expect(await connection.capabilities == ["IMAP4REV1", "LITERAL+", "AUTH=PLAIN", "SASL-IR"])
    await connection.close()
    try await server.result()
  }

  @Test func capabilitiesAreRequestedWhenTheGreetingHasNone() async throws {
    let server = try await ScriptedServer.start { session in
      try await session.send(lines: "* OK ready")
      let tag = try await session.expect("CAPABILITY")
      try await session.send(lines: "* CAPABILITY IMAP4rev1 IDLE", "\(tag) OK done")
      try await session.drain()
    }
    let connection = try await IMAPConnection.connect(server.configuration())
    #expect(await connection.capabilities == ["IMAP4REV1", "IDLE"])
    await connection.close()
    try await server.result()
  }

  @Test func byeGreetingIsAClosedConnection() async throws {
    let server = try await ScriptedServer.start { session in
      try await session.send(lines: "* BYE too many connections")
    }
    await #expect(throws: IMAPError.connectionClosed("too many connections")) {
      try await IMAPConnection.connect(server.configuration())
    }
    try await server.result()
  }

  @Test func loginSucceedsAndCapabilitiesAreReadAgain() async throws {
    let server = try await ScriptedServer.start { session in
      try await session.greet("IMAP4rev1 LITERAL+")
      let tag = try await session.expect("LOGIN \"alice\" \"secret\"")
      try await session.send(lines: "\(tag) OK Logged in")
      let capability = try await session.expect("CAPABILITY")
      try await session.send(lines: "* CAPABILITY IMAP4rev1 CONDSTORE", "\(capability) OK done")
      try await session.drain()
    }
    let connection = try await IMAPConnection.connect(server.configuration())
    try await connection.authenticate(.password(username: "alice", password: "secret"))
    #expect(await connection.isAuthenticated)
    #expect(await connection.capabilities == ["IMAP4REV1", "CONDSTORE"])
    await connection.close()
    try await server.result()
  }

  @Test func capabilitiesInTheLoginAnswerReplaceTheGreetingOnes() async throws {
    let server = try await ScriptedServer.start { session in
      try await session.greet("IMAP4rev1 LITERAL+ AUTH=PLAIN SASL-IR")
      let tag = try await session.expect("AUTHENTICATE PLAIN", prefix: true)
      try await session.send(lines: "\(tag) OK [CAPABILITY IMAP4rev1 ENABLE QRESYNC] Logged in")
      try await session.drain()
    }
    let connection = try await IMAPConnection.connect(server.configuration())
    try await connection.authenticate(.password(username: "alice", password: "secret"))
    #expect(await connection.capabilities == ["IMAP4REV1", "ENABLE", "QRESYNC"])
    await connection.close()
    try await server.result()
  }

  @Test func rejectedLoginKeepsTheConnectionUsable() async throws {
    let server = try await ScriptedServer.start { session in
      try await session.greet("IMAP4rev1 LITERAL+")
      let tag = try await session.expect("LOGIN \"alice\" \"wrong\"")
      try await session.send(lines: "\(tag) NO [AUTHENTICATIONFAILED] Authentication failed.")
      try await session.acceptLogin(capabilities: "IMAP4rev1")
      try await session.drain()
    }
    let connection = try await IMAPConnection.connect(server.configuration())
    await #expect(
      throws: IMAPError.authenticationFailed(
        ServerResponse(status: .no, code: "AUTHENTICATIONFAILED", text: "Authentication failed."))
    ) {
      try await connection.authenticate(.password(username: "alice", password: "wrong"))
    }
    try await connection.authenticate(.password(username: "alice", password: "secret"))
    await connection.close()
    try await server.result()
  }

  @Test func plainIsUsedWhenAdvertised() async throws {
    let server = try await ScriptedServer.start { session in
      try await session.greet("IMAP4rev1 AUTH=PLAIN SASL-IR")
      let tag = try await session.expect("AUTHENTICATE PLAIN ", prefix: true)
      try await session.send(lines: "\(tag) OK [CAPABILITY IMAP4rev1] Logged in")
      try await session.drain()
    }
    let connection = try await IMAPConnection.connect(server.configuration())
    try await connection.authenticate(.password(username: "alice", password: "secret"))
    await connection.close()
    try await server.result()
  }

  @Test func loginDisabledWithoutPlainHasNoMechanism() async throws {
    let server = try await ScriptedServer.start { session in
      try await session.greet("IMAP4rev1 LOGINDISABLED")
      try await session.drain()
    }
    let connection = try await IMAPConnection.connect(server.configuration())
    await #expect(throws: IMAPError.self) {
      try await connection.authenticate(.password(username: "alice", password: "secret"))
    }
    await connection.close()
    try await server.result()
  }

  /// The client's SASL initial response, decoded from the AUTHENTICATE line.
  private func initialResponse(_ line: String) throws -> [UInt8] {
    let encoded = try #require(line.split(separator: " ").last)
    return try #require(Base64.decode(Array(encoded.utf8)))
  }

  @Test func xoauth2IsSentInlineWithSASLIR() async throws {
    let expected = Array("user=alice@example.com\u{1}auth=Bearer token-123\u{1}\u{1}".utf8)
    let server = try await ScriptedServer.start { session in
      try await session.greet("IMAP4rev1 SASL-IR AUTH=XOAUTH2")
      let line = try #require(try await session.readLine())
      #expect(line.hasPrefix("A1 AUTHENTICATE XOAUTH2 "))
      #expect(try initialResponse(line) == expected)
      try await session.send(lines: "A1 OK [CAPABILITY IMAP4rev1] Logged in")
      try await session.drain()
    }
    let connection = try await IMAPConnection.connect(server.configuration())
    try await connection.authenticate(
      .oauth2(username: "alice@example.com", accessToken: "token-123"))
    await connection.close()
    try await server.result()
  }

  @Test func oauthBearerIsPreferredAndCarriesHostAndPort() async throws {
    let server = try await ScriptedServer.start { session in
      try await session.greet("IMAP4rev1 SASL-IR AUTH=XOAUTH2 AUTH=OAUTHBEARER")
      let line = try #require(try await session.readLine())
      #expect(line.hasPrefix("A1 AUTHENTICATE OAUTHBEARER "))
      let port = session.localPort
      let expected = Array(
        "n,a=alice@example.com,\u{1}host=127.0.0.1\u{1}port=\(port)\u{1}auth=Bearer tok\u{1}\u{1}"
          .utf8)
      #expect(try initialResponse(line) == expected)
      try await session.send(lines: "A1 OK [CAPABILITY IMAP4rev1] Logged in")
      try await session.drain()
    }
    let connection = try await IMAPConnection.connect(server.configuration())
    try await connection.authenticate(.oauth2(username: "alice@example.com", accessToken: "tok"))
    await connection.close()
    try await server.result()
  }

  @Test func xoauth2WithoutSASLIRAndAnErrorChallenge() async throws {
    let expected = Array("user=alice\u{1}auth=Bearer expired\u{1}\u{1}".utf8)
    let server = try await ScriptedServer.start { session in
      try await session.greet("IMAP4rev1 AUTH=XOAUTH2")
      let tag = try await session.expect("AUTHENTICATE XOAUTH2")
      try await session.send(lines: "+ ")
      let response = try #require(try await session.readLine())
      #expect(Base64.decode(Array(response.utf8)) == expected)
      // Google's error challenge; the client must answer with an empty line.
      try await session.send(lines: "+ eyJzdGF0dXMiOiI0MDEifQ==")
      #expect(try await session.readLine() == "")
      try await session.send(lines: "\(tag) NO [AUTHENTICATIONFAILED] Invalid credentials")
      try await session.drain()
    }
    let connection = try await IMAPConnection.connect(server.configuration())
    await #expect(throws: IMAPError.self) {
      try await connection.authenticate(.oauth2(username: "alice", accessToken: "expired"))
    }
    #expect(await !connection.isAuthenticated)
    await connection.close()
    try await server.result()
  }

  @Test func oauthWithoutAnOAuthMechanismIsRefusedLocally() async throws {
    let server = try await ScriptedServer.start { session in
      try await session.greet("IMAP4rev1 AUTH=PLAIN")
      try await session.drain()
    }
    let connection = try await IMAPConnection.connect(server.configuration())
    await #expect(throws: IMAPError.self) {
      try await connection.authenticate(.oauth2(username: "alice", accessToken: "t"))
    }
    await connection.close()
    try await server.result()
  }
}

@Suite(.hangTimeLimit) struct MailboxTests {
  @Test func listMapsSpecialUseOddNamesAndModifiedUTF7() async throws {
    let server = try await ScriptedServer.start { session in
      try await session.greet("IMAP4rev1 LITERAL+ SPECIAL-USE LIST-EXTENDED")
      try await session.acceptLogin(capabilities: "IMAP4rev1 LITERAL+ SPECIAL-USE LIST-EXTENDED")
      let tag = try await session.expect("LIST \"\" \"*\" RETURN (SPECIAL-USE)")
      let lines: [String] = [
        "* LIST (\\HasNoChildren) \"/\" \"inbox\"",
        "* LIST (\\HasNoChildren \\Sent) \"/\" \"Sent Items\"",
        "* LIST (\\Noselect \\HasChildren) \"/\" \"&BB4EQgQ,BEAEMAQyBDsENQQ9BD0ESwQ1-\"",
        "* LIST (\\HasNoChildren) \"/\" &BB4EQgQ,BEAEMAQyBDsENQQ9BD0ESwQ1-/&BCIENQRBBEI-",
        "* LIST (\\Junk) \"/\" " + literal("Spam \"x\""),
        "* LIST (\\All \\HasNoChildren) NIL \"All Mail\"",
        "* LIST (\\Drafts) \".\" \"INBOX.Drafts\"",
        "* LIST (\\Archive) \"/\" \"Archive\"",
        "* LIST (\\Trash) \"/\" \"Deleted\"",
        "* LIST (\\Flagged) \"/\" \"Starred\"",
        tag + " OK List completed",
      ]
      try await session.send(lines.map { $0 + "\r\n" }.joined())
      let examine = try await session.expect(
        "EXAMINE \"&BB4EQgQ,BEAEMAQyBDsENQQ9BD0ESwQ1-/&BCIENQRBBEI-\"")
      try await session.send(lines: "* 0 EXISTS", "* OK [UIDVALIDITY 7] ok", "\(examine) OK done")
      try await session.drain()
    }
    let connection = try await IMAPConnection.connect(server.configuration())
    try await connection.authenticate(.password(username: "alice", password: "secret"))
    let mailboxes = try await connection.listMailboxes()
    var byPath: [String: IMAPMailbox] = [:]
    for mailbox in mailboxes { byPath[mailbox.descriptor.path] = mailbox }
    #expect(mailboxes.count == 10)
    #expect(byPath["INBOX"]?.descriptor.role == .inbox)
    #expect(byPath["Sent Items"]?.descriptor.role == .sent)
    #expect(byPath["Отправленные"]?.isSelectable == false)
    #expect(
      byPath["Отправленные/Тест"]?.descriptor
        == MailboxDescriptor(path: "Отправленные/Тест", delimiter: "/"))
    #expect(byPath["Spam \"x\""]?.descriptor.role == .junk)
    #expect(
      byPath["All Mail"]?.descriptor
        == MailboxDescriptor(path: "All Mail", delimiter: nil, role: .allMail))
    #expect(
      byPath["INBOX.Drafts"]?.descriptor
        == MailboxDescriptor(path: "INBOX.Drafts", delimiter: ".", role: .drafts))
    #expect(byPath["Archive"]?.descriptor.role == .archive)
    #expect(byPath["Deleted"]?.descriptor.role == .trash)
    #expect(byPath["Starred"]?.descriptor.role == .flagged)
    #expect(byPath["Sent Items"]?.attributes == ["\\HasNoChildren", "\\Sent"])
    let selected = try await connection.examine("Отправленные/Тест")
    #expect(selected.uidValidity == 7)
    await connection.close()
    try await server.result()
  }

  @Test func examineWithCondStoreEnablesQResync() async throws {
    let capabilities = "IMAP4rev1 LITERAL+ ENABLE CONDSTORE QRESYNC"
    let server = try await ScriptedServer.start { session in
      try await session.greet(capabilities)
      try await session.acceptLogin(capabilities: capabilities)
      let enable = try await session.expect("ENABLE QRESYNC")
      try await session.send(lines: "* ENABLED QRESYNC", "\(enable) OK enabled")
      let tag = try await session.expect("EXAMINE \"INBOX\"")
      try await session.send(
        lines: "* FLAGS (\\Seen)", "* 12 EXISTS", "* 0 RECENT",
        "* OK [UIDVALIDITY 3857529045] UIDs",
        "* OK [UIDNEXT 4392] next", "* OK [HIGHESTMODSEQ 90060115205545359] mod",
        "\(tag) OK [READ-ONLY] done")
      try await session.drain()
    }
    let connection = try await IMAPConnection.connect(server.configuration())
    try await connection.authenticate(.password(username: "alice", password: "secret"))
    let selected = try await connection.examine("INBOX")
    #expect(
      selected
        == SelectedMailbox(
          path: "INBOX", uidValidity: 3_857_529_045, uidNext: 4392,
          highestModSequence: 90_060_115_205_545_359, messageCount: 12))
    #expect(selected.syncState.highestModSequence == 90_060_115_205_545_359)
    #expect(await connection.reportsVanished)
    await connection.close()
    try await server.result()
  }

  @Test func examineWithoutCondStoreHasNoModSequence() async throws {
    let server = try await ScriptedServer.start { session in
      try await session.greet("IMAP4rev1")
      try await session.acceptLogin(capabilities: "IMAP4rev1")
      let tag = try await session.expect("EXAMINE \"INBOX\"")
      try await session.send(
        lines: "* 2 EXISTS", "* OK [UIDVALIDITY 9] UIDs", "* OK [NOMODSEQ] none", "\(tag) OK done")
      let missing = try await session.expect("EXAMINE \"Missing\"")
      try await session.send(lines: "\(missing) NO [NONEXISTENT] Mailbox doesn't exist: Missing")
      try await session.drain()
    }
    let connection = try await IMAPConnection.connect(server.configuration())
    try await connection.authenticate(.password(username: "alice", password: "secret"))
    let selected = try await connection.examine("INBOX")
    #expect(selected.highestModSequence == nil)
    #expect(selected.uidNext == nil)
    #expect(selected.messageCount == 2)
    await #expect(throws: IMAPError.self) { try await connection.examine("Missing") }
    #expect(await connection.selectedMailbox == nil)
    await connection.close()
    try await server.result()
  }
}
