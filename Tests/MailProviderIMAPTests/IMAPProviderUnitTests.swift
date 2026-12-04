import Foundation
import MailCredentials
import MailIMAP
import MailModel
import MailProvider
import Testing

@testable import MailProviderIMAP

/// The IMAP provider's mappings, without a server (the server-backed tests are in
/// MailProviderIntegrationTests).
@Suite(.timeLimit(.minutes(1)))
struct IMAPProviderUnitTests {
  // MARK: Error classification

  typealias Kind = MailProviderError.Kind

  static let no = ServerResponse(status: .no, code: nil, text: "failed")

  /// Every `IMAPError` case, with the kind and session state it must map to. The switch in
  /// `ErrorClassification` has no default, so a new case fails to compile until it is mapped;
  /// this table makes the chosen mapping explicit.
  static let table: [(IMAPError, Kind, Bool)] = [
    (.invalidConfiguration("x"), .permanent, true),
    (.connectFailed("refused"), .transient, true),
    (.tlsHandshakeFailed("untrusted"), .secureConnectionFailed, true),
    (.connectTimeout, .transient, true),
    (.inactivityTimeout, .transient, true),
    (.authenticationFailed(nil), .authenticationRejected, false),
    (.noUsableAuthenticationMechanism("x"), .unsupported, false),
    (.commandFailed(command: "EXAMINE", response: no), .permanent, false),
    (.protocolViolation("x"), .permanent, true),
    (.connectionClosed("BYE"), .transient, true),
    (.responseTooLarge(limit: 1, uid: 9), .permanent, true),
    (.commandInProgress, .invalidRequest, false),
    (.streamReadConcurrently, .invalidRequest, false),
    (.connectionUnavailable(reason: "x"), .transient, true),
    (.noMailboxSelected, .invalidRequest, false),
    (.messageNotFound(uid: 5), .messageNotFound, false),
    (.unsupportedByServer("CONDSTORE"), .unsupported, false),
    (.invalidArgument("x"), .invalidRequest, false),
  ]

  @Test func everyIMAPErrorIsClassifiedDeliberately() {
    for (error, kind, ended) in Self.table {
      let classified = ErrorClassification.classify(error)
      #expect(classified.kind == kind, "\(error)")
      #expect(classified.sessionEnded == ended, "\(error)")
      // What the server reported is marked as such; everything else keeps the IMAP layer's
      // description.
      let fromServer: Bool =
        switch error {
        case .commandFailed, .authenticationFailed(.some): true
        default: false
        }
      #expect(
        classified.detail
          == (fromServer ? "the server reported an error: \(error)" : error.description))
      // Consumers go by the typed flag, not by the detail's wording.
      #expect(classified.reportedByServer == fromServer, "\(error)")
    }
    // A closed connection is the server's doing only with its BYE.
    let closed = IMAPError.connectionClosed("Shutting down")
    let bye = ErrorClassification.classify(closed, serverBye: "Shutting down")
    #expect(bye.detail == "the server reported an error and ended the session (BYE): Shutting down")
    #expect(bye.reportedByServer)
    #expect(
      ErrorClassification.classify(closed).detail == "the connection was closed: Shutting down")
    #expect(!ErrorClassification.classify(closed).reportedByServer)
    let dropped = ErrorClassification.classify(IMAPError.connectionClosed(nil), serverBye: "x")
    #expect(dropped.detail == "the connection was closed")
    #expect(!dropped.reportedByServer)
    // Too large is `messageTooLarge` only in a header batch or a body fetch, which re-map it
    // there.
    let tooLarge = ErrorClassification.classify(
      IMAPError.responseTooLarge(limit: 1, uid: 9), during: "fetching changes in INBOX")
    #expect(tooLarge.uid == nil)
    #expect(
      tooLarge.detail
        == "a response element exceeded 1 bytes (UID 9) while fetching changes in INBOX")
    #expect(ErrorClassification.classify(IMAPError.messageNotFound(uid: 5)).uid == 5)
    let cancelled = ErrorClassification.classify(CancellationError())
    #expect(cancelled.kind == .cancelled && cancelled.sessionEnded)
    struct Other: Error {}
    #expect(ErrorClassification.classify(Other()).kind == .permanent)
  }

  @Test func refusalsAreClassifiedByTheirResponseCode() {
    let expected: [(String?, ServerResponse.Status, Kind)] = [
      ("AUTHENTICATIONFAILED", .no, .authenticationRejected),
      ("AUTHORIZATIONFAILED", .no, .authenticationRejected),
      ("EXPIRED", .no, .authenticationRejected),
      ("UNAVAILABLE", .no, .transient),
      ("INUSE", .no, .transient),
      ("LIMIT", .no, .transient),
      ("SERVERBUG", .no, .transient),
      ("EXPUNGEISSUED", .no, .transient),
      ("NONEXISTENT", .no, .mailboxNotFound),
      ("nonexistent", .no, .mailboxNotFound),
      ("NOPERM", .no, .permanent),
      ("CANNOT", .no, .permanent),
      (nil, .no, .permanent),
      ("UNAVAILABLE", .bad, .permanent),
    ]
    for (code, status, kind) in expected {
      let response = ServerResponse(status: status, code: code, text: "text")
      #expect(ErrorClassification.kind(of: response) == kind, "\(response)")
    }
  }

  @Test func credentialStoreFailuresAreClassified() {
    #expect(
      ErrorClassification.classify(CredentialStoreError.temporarilyUnavailable("locked")).kind
        == .transient)
    #expect(
      ErrorClassification.classify(CredentialStoreError.unreadableItem("x")).kind
        == .credentialsMissing)
    #expect(ErrorClassification.classify(CredentialStoreError.failed("x")).kind == .permanent)
  }

  @Test func refusedSignInsAreClassifiedByTheServersAnswer() {
    func no(_ code: String?) -> ServerResponse {
      ServerResponse(status: .no, code: code, text: "refused")
    }
    func bad(_ code: String?) -> ServerResponse {
      ServerResponse(status: .bad, code: code, text: "refused")
    }
    let expected: [(ServerResponse?, Kind)] = [
      (nil, .authenticationRejected),
      (no(nil), .authenticationRejected),
      (no("AUTHENTICATIONFAILED"), .authenticationRejected),
      (no("AUTHORIZATIONFAILED"), .authenticationRejected),
      (no("EXPIRED"), .authenticationRejected),
      (no("UNAVAILABLE"), .transient),
      (no("INUSE"), .transient),
      (no("LIMIT"), .transient),
      (no("SERVERBUG"), .transient),
      (bad(nil), .permanent),
      (bad("AUTHENTICATIONFAILED"), .permanent),
    ]
    for (response, kind) in expected {
      let classified = ErrorClassification.classify(IMAPError.authenticationFailed(response))
      #expect(classified.kind == kind, "\(String(describing: response))")
      #expect(!classified.sessionEnded)
    }
  }

  @Test func theSecretAndItsSASLFormsAreRemovedFromErrorDescriptions() {
    let secret = "s3cr3t-Pa55"
    let forms = Redaction.forms(
      of: secret, username: "alice@example.com", host: "imap.example.com", port: 993)
    // What a server could echo: the secret, and the Base64 initial responses of PLAIN, XOAUTH2
    // and OAUTHBEARER that carry it, with and without padding.
    let plain = Data([0] + Array("alice@example.com".utf8) + [0] + Array(secret.utf8))
      .base64EncodedString()
    let xoauth2 = Data("user=alice@example.com\u{1}auth=Bearer \(secret)\u{1}\u{1}".utf8)
      .base64EncodedString()
    let oauthBearer = Data(
      ("n,a=alice@example.com,\u{1}host=imap.example.com\u{1}port=993\u{1}auth=Bearer \(secret)"
        + "\u{1}\u{1}").utf8
    ).base64EncodedString()
    var unpadded = plain
    while unpadded.hasSuffix("=") { unpadded.removeLast() }
    for echoed in [secret, plain, xoauth2, oauthBearer, unpadded] {
      let error = IMAPError.commandFailed(
        command: "AUTHENTICATE",
        response: ServerResponse(status: .bad, code: nil, text: "bad argument \(echoed) here"))
      let classified = ErrorClassification.classify(error, removing: forms)
      #expect(!classified.detail.contains(echoed), "\(classified.detail)")
      #expect(!classified.description.contains(secret))
      #expect(classified.detail.contains("bad argument <redacted> here"))
    }
    #expect(Redaction.forms(of: "", username: "a", host: "h", port: 1).isEmpty)
  }

  // MARK: Mailboxes

  static func listed(
    _ path: String, delimiter: String? = "/", role: MailboxRole = .none, selectable: Bool = true
  ) -> IMAPMailbox {
    IMAPMailbox(
      descriptor: MailboxDescriptor(path: path, delimiter: delimiter, role: role),
      attributes: [], isSelectable: selectable)
  }

  @Test func theInboxIsSpelledOneWayAndListedOnce() {
    let mailboxes = Mapping.mailboxes([
      Self.listed("Inbox"),
      Self.listed("INBOX", role: .inbox),
      Self.listed("inbox/Projects"),
      Self.listed("Входящие/Отчёты"),
      Self.listed("Входящие", selectable: false),
      Self.listed("[Gmail]/Sent Mail", role: .sent),
      Self.listed("Flat", delimiter: nil),
    ])
    #expect(
      mailboxes.map(\.path) == [
        "INBOX", "inbox/Projects", "Входящие/Отчёты", "Входящие", "[Gmail]/Sent Mail", "Flat",
      ])
    #expect(mailboxes.filter { $0.role == .inbox }.map(\.path) == ["INBOX"])
    #expect(mailboxes[1].parentPath == "INBOX")
    #expect(mailboxes[2].parentPath == "Входящие")
    #expect(mailboxes[3].parentPath == nil && !mailboxes[3].isSelectable)
    #expect(mailboxes[4].parentPath == "[Gmail]" && mailboxes[4].role == .sent)
    #expect(mailboxes[5].parentPath == nil)
    for spelling in ["inbox", "Inbox", "INBOX", "iNbOx"] {
      #expect(Mapping.normalizedPath(spelling) == "INBOX")
    }
    #expect(Mapping.normalizedPath("Inbox/Sub") == "Inbox/Sub")
  }

  @Test func theStatusOfAnExaminedMailboxCarriesItsTokens() {
    let status = Mapping.status(
      SelectedMailbox(
        path: "INBOX", uidValidity: 7, uidNext: 11, highestModSequence: 99, messageCount: 10))
    #expect(status.validity == MailboxValidity(uidValidity: 7))
    #expect(status.changeCursor == ChangeCursor(modSequence: 99))
    #expect(status.nextUID == 11)
    #expect(status.messageCount == 10)
    let noModSequences = Mapping.status(
      SelectedMailbox(
        path: "INBOX", uidValidity: 7, uidNext: nil, highestModSequence: nil, messageCount: 0))
    #expect(noModSequences.changeCursor == nil)
  }

  @Test func longUIDListsAreSentAsTheirSpan() {
    let sparse = MessageUIDSet(uids: stride(from: UInt32(1), through: 1_001, by: 2))
    #expect(Mapping.requestRanges(sparse) == [1...1_001])
    let short = MessageUIDSet([1...5, 9...9])
    #expect(Mapping.requestRanges(short) == [1...5, 9...9])
  }

  /// A batch's commands join its UIDs only across gaps known to hold no message, so they never
  /// cover a message outside the batch, and hold at most 200 ranges each.
  @Test func batchCommandsCoverOnlyTheBatchAndKnownGaps() {
    let odd = MessageUIDSet(uids: stride(from: UInt32(1), through: 999, by: 2))
    let even = MessageUIDSet(uids: stride(from: UInt32(2), through: 1_000, by: 2))
    // Every even UID known absent: one range.
    #expect(IMAPProviderSession.commands(for: odd, absent: even) == [[1...999]])
    // UID 6 might exist (it was not listed, it lies outside the request): the command stops
    // before it and resumes after it.
    let batch = odd.subtracting([1...5])
    let commands = IMAPProviderSession.commands(
      for: batch, absent: even.subtracting([6...6]))
    #expect(commands == [[7...999]])
    let unknown = IMAPProviderSession.commands(for: odd, absent: even.subtracting([6...6]))
    #expect(unknown == [[1...5, 7...999]])
    // Nothing known absent: one range per UID, 200 per command.
    let split = IMAPProviderSession.commands(for: odd, absent: MessageUIDSet())
    #expect(split.map(\.count) == [200, 200, 100])
    #expect(MessageUIDSet(split.joined()) == odd)
    #expect(IMAPProviderSession.commands(for: MessageUIDSet(), absent: even).isEmpty)
  }

  // MARK: Settings and credentials

  @Test func secretsMapToTheIMAPSignIn() {
    let password = Mapping.credentials(.password("pw"), username: "alice")
    guard case .password("alice", "pw") = password else {
      Issue.record("unexpected \(password)")
      return
    }
    let app = Mapping.credentials(.appPassword("app"), username: "alice")
    guard case .password("alice", "app") = app else {
      Issue.record("unexpected \(app)")
      return
    }
    let oauth = Mapping.credentials(
      .oauth(OAuthTokens(accessToken: "at", refreshToken: "rt")), username: "alice")
    guard case .oauth2("alice", "at") = oauth else {
      Issue.record("unexpected \(oauth)")
      return
    }
  }

  @Test func connectionSecurityMapsToTheIMAPConfiguration() throws {
    let options = IMAPProvider.Options(
      trustRoots: .pemCertificates(Data("pem".utf8)), tlsServerName: "mail.example.com")
    let tls = try Mapping.configuration(
      ServerSettings(host: "imap.example.com", port: 993, security: .tls, username: "a"),
      options: options)
    #expect(
      tls.security
        == .tls(
          IMAPConfiguration.TLSOptions(
            trustRoots: .pemCertificates(Data("pem".utf8)), serverName: "mail.example.com")))
    let plain = try Mapping.configuration(
      ServerSettings(host: "127.0.0.1", port: 143, security: .none, username: "a"),
      options: options)
    #expect(plain.security == .plaintextLoopbackOnlyForTesting)
    #expect(throws: MailProviderError.self) {
      try Mapping.configuration(
        ServerSettings(host: "imap.example.com", port: 143, security: .startTLS, username: "a"),
        options: options)
    }
  }

  @Test func openingFailsWithoutAStoredCredentialBeforeConnecting() async throws {
    // Port 1 on loopback: the provider must fail before it tries to connect.
    let provider = IMAPProvider(
      accountID: AccountID(),
      server: ServerSettings(host: "127.0.0.1", port: 1, security: .none, username: "alice"),
      credentialStore: InMemoryCredentialStore())
    await #expect {
      try await provider.openSession()
    } throws: { error in
      let error = error as? MailProviderError
      return error?.kind == .credentialsMissing && error?.sessionEnded == true
    }
    let startTLS = IMAPProvider(
      accountID: AccountID(),
      server: ServerSettings(host: "127.0.0.1", port: 1, security: .startTLS, username: "alice"),
      credentialStore: InMemoryCredentialStore())
    await #expect {
      try await startTLS.openSession()
    } throws: { error in
      (error as? MailProviderError)?.kind == .unsupported
    }
  }
}
