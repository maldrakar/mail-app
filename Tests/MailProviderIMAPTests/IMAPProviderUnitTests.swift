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
    (.responseTooLarge(limit: 1, uid: 9), .messageTooLarge, true),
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
      #expect(classified.detail == error.description)
    }
    #expect(ErrorClassification.classify(IMAPError.responseTooLarge(limit: 1, uid: 9)).uid == 9)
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

  @Test func theSecretIsRemovedFromErrorDescriptions() {
    let secret = "s3cr3t-Pa55"
    let echoing = IMAPError.commandFailed(
      command: "LOGIN",
      response: ServerResponse(status: .bad, code: nil, text: "bad argument \(secret)"))
    let classified = ErrorClassification.classify(echoing, removing: secret)
    #expect(!classified.detail.contains(secret))
    #expect(!classified.description.contains(secret))
    #expect(classified.detail.contains("<redacted>"))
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
