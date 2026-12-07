import Foundation
import MailCredentials
import MailModel
import MailProvider
import Synchronization
import Testing

@testable import MailProviderIMAP
@testable import MailSMTP

private func reply(_ code: Int, _ enhanced: (Int, Int, Int)? = nil, _ text: String = "text")
  -> SMTPReply
{
  SMTPReply(
    code: code,
    enhancedCode: enhanced.map {
      SMTPEnhancedStatusCode(statusClass: $0.0, subject: $0.1, detail: $0.2)
    },
    lines: [text])
}

private func mapped(_ step: SMTPStep, _ reason: SMTPFailure.Reason, sizeLimit: Int? = 1_000)
  -> OutgoingFailure
{
  OutgoingMapping.failure(
    SMTPFailure(step: step, reason: reason), sizeLimit: sizeLimit, removing: [])
}

/// Every `SMTPFailure` reason mapped to the provider interface's terms, at each step where the
/// mapping differs.
@Suite(.timeLimit(.minutes(1)))
struct OutgoingMappingTests {
  @Test func refusalsAreTemporaryOrPermanentByTheirCode() {
    for step in [SMTPStep.greeting, .ehlo, .mailFrom, .data, .endOfData] {
      let soon = mapped(step, .refused(reply(451, (4, 3, 0), "try later")))
      #expect(soon.reason == .refused(temporary: true), "\(step)")
      #expect(soon.category == .refusedForNow)
      #expect(soon.serverText == "try later")
      #expect(soon.serverAnswered)
      let never = mapped(step, .refused(reply(554, (5, 7, 1), "spam")))
      #expect(never.reason == .refused(temporary: false), "\(step)")
      #expect(never.category == .permanent)
      #expect(never.serverText == "spam")
    }
  }

  @Test func sizeRefusalsAreTooLargeOnlyWhereTheyMeanSize() {
    // 552 without an enhanced code: the size at MAIL and at the message, not elsewhere.
    for step in [SMTPStep.mailFrom, .data, .messageContent, .endOfData] {
      let failure = mapped(step, .refused(reply(552, nil, "too big")))
      #expect(failure.reason == .tooLarge(limit: 1_000), "\(step)")
      #expect(failure.category == .permanent)
      #expect(failure.serverText == "too big")
    }
    for step in [SMTPStep.greeting, .ehlo, .startTLS] {
      #expect(mapped(step, .refused(reply(552))).reason == .refused(temporary: false), "\(step)")
    }
    // Enhanced codes x.3.4 and x.2.3, permanent only.
    #expect(mapped(.endOfData, .refused(reply(554, (5, 3, 4)))).reason == .tooLarge(limit: 1_000))
    #expect(
      mapped(.endOfData, .refused(reply(552, (5, 2, 3))), sizeLimit: nil).reason
        == .tooLarge(limit: nil))
    #expect(
      mapped(.endOfData, .refused(reply(452, (4, 3, 4)))).reason == .refused(temporary: true))
    // 552 with another enhanced code (mailbox full) is a plain refusal.
    #expect(
      mapped(.mailFrom, .refused(reply(552, (5, 2, 2)))).reason == .refused(temporary: false))
    // Found from the announced limit before sending: no answer.
    let early = mapped(.preparation, .messageTooLarge(size: 2_000, limit: 1_000), sizeLimit: nil)
    #expect(early.reason == .tooLarge(limit: 1_000))
    #expect(early.serverText == nil)
    #expect(!early.serverAnswered)
    #expect(early.category == .permanent)
  }

  @Test func rejectedCredentialsNeedTheUser() {
    let failure = mapped(.authentication, .authenticationRejected(reply(535, (5, 7, 8), "bad")))
    #expect(failure.reason == .authenticationRejected)
    #expect(failure.category == .needsUser)
    #expect(failure.serverText == "bad")
  }

  @Test func recipientsAreRefusedForNowOrForGood() {
    let soon = mapped(
      .recipient,
      .recipientRefused(
        address: "b@example.test", reply: reply(450, nil, "busy"), acceptedBefore: 1))
    #expect(soon.reason == .recipientRefused(address: "b@example.test", temporary: true))
    #expect(soon.category == .refusedForNow)
    #expect(soon.serverText == "busy")
    let never = mapped(
      .recipient,
      .recipientRefused(
        address: "c@example.test", reply: reply(550, (5, 1, 1), "no such user"),
        acceptedBefore: 0))
    #expect(never.reason == .recipientRefused(address: "c@example.test", temporary: false))
    #expect(never.category == .permanent)
    #expect(never.serverText == "no such user")
  }

  @Test func theRecipientLimitIsARefusalForNow() {
    let failure = mapped(
      .recipient,
      .recipientLimit(accepted: 100, limit: 100, reply: reply(452, (4, 5, 3), "100 max")))
    #expect(failure.reason == .recipientLimit(accepted: 100, limit: 100))
    #expect(failure.category == .refusedForNow)
    #expect(failure.serverText == "100 max")
    let unnamed = mapped(
      .recipient, .recipientLimit(accepted: 3, limit: nil, reply: reply(552, nil, "too many")))
    #expect(unnamed.reason == .recipientLimit(accepted: 3, limit: nil))
  }

  @Test func missingCapabilitiesNeedTheUserOrRefuseTheMessage() {
    let cases: [(SMTPExtensionNeeded, OutgoingFailure.Capability, OutgoingFailure.Category)] = [
      (.startTLS, .secureConnectionUpgrade, .needsUser),
      (.authentication(offered: ["CRAM-MD5"]), .signInMethod(offered: ["CRAM-MD5"]), .needsUser),
      (.smtpUTF8, .nonASCIIAddresses, .permanent),
      (.eightBitMIME, .eightBitContent, .permanent),
    ]
    for (needed, capability, category) in cases {
      let failure = mapped(.preparation, .notOffered(needed))
      #expect(failure.reason == .notOffered(capability))
      #expect(failure.category == category)
      #expect(failure.serverText == nil)
    }
  }

  @Test func failuresWithoutAnAnswerWait() {
    let cases: [(SMTPConnectionProblem, OutgoingFailure.NoAnswer)] = [
      (.connectFailed("refused"), .connectFailed),
      (.tlsFailed("untrusted"), .secureConnectionFailed),
      (.timedOut, .timedOut),
      (.connectionClosed("reset"), .connectionLost),
      (.connectionClosed(nil), .connectionLost),
      (.cancelled, .cancelled),
    ]
    for step in [SMTPStep.connect, .greeting, .authentication, .recipient, .endOfData] {
      for (problem, cause) in cases {
        let failure = mapped(step, .noAnswer(problem))
        #expect(failure.reason == .noAnswer(cause), "\(step) \(problem)")
        #expect(failure.category == .waits)
        #expect(failure.serverText == nil)
        #expect(!failure.serverAnswered)
      }
      let violation = mapped(step, .protocolViolation("250 where 354 must come"))
      #expect(violation.reason == .noAnswer(.invalidAnswer))
      #expect(violation.category == .waits)
      #expect(violation.serverText == nil)
    }
  }

  @Test func theCallersStopWaitsAndNeverCounts() {
    let failure = mapped(.messageContent, .stoppedByCaller("the store is full"))
    #expect(failure.reason == .stoppedBeforeCommitting)
    #expect(failure.category == .waits)
    #expect(!failure.countsTowardBound)
    #expect(failure.serverText == nil)
    #expect(failure.detail.contains("the store is full"))
  }

  @Test func onlyRefusalsForNowCountTowardTheBound() {
    let counted = [
      mapped(.mailFrom, .refused(reply(451, (4, 3, 0)))),
      mapped(.greeting, .refused(reply(421, nil))),
      mapped(
        .recipient,
        .recipientRefused(address: "b@example.test", reply: reply(452), acceptedBefore: 0)),
      mapped(.recipient, .recipientLimit(accepted: 2, limit: nil, reply: reply(552))),
    ]
    for failure in counted {
      #expect(failure.countsTowardBound, "\(failure)")
      #expect(failure.serverAnswered)
    }
    let notCounted = [
      mapped(.endOfData, .refused(reply(554))),
      mapped(.authentication, .authenticationRejected(reply(535))),
      mapped(.authentication, .refused(reply(504, (5, 5, 4)))),
      mapped(.connect, .noAnswer(.timedOut)),
      mapped(.endOfData, .protocolViolation("garbage")),
      mapped(.preparation, .messageTooLarge(size: 2, limit: 1)),
      mapped(.messageContent, .stoppedByCaller("stop")),
    ]
    for failure in notCounted {
      #expect(!failure.countsTowardBound, "\(failure)")
    }
    // A 5xx answer to signing in other than a rejected credential refuses this message.
    #expect(mapped(.authentication, .refused(reply(504, (5, 5, 4)))).category == .permanent)
  }

  @Test func invalidRequestsArePermanent() {
    for step in [SMTPStep.connect, .messageContent] {
      let failure = mapped(step, .invalidRequest("the file cannot be read"))
      #expect(failure.reason == .invalidRequest)
      #expect(failure.category == .permanent)
      #expect(failure.detail.contains("the file cannot be read"))
    }
  }

  @Test func outcomesKeepTheirMeaning() {
    #expect(
      OutgoingMapping.outcome(
        .sent(reply(250, (2, 0, 0), "queued as 1")), sizeLimit: nil, removing: [])
        == .accepted(serverText: "queued as 1"))
    let refused = SMTPFailure(step: .endOfData, reason: .refused(reply(554, nil, "no")))
    #expect(
      OutgoingMapping.outcome(.notSent(refused), sizeLimit: nil, removing: [])
        == .notSent(mapped(.endOfData, .refused(reply(554, nil, "no")), sizeLimit: nil)))
    for problem in [SMTPConnectionProblem.timedOut, .connectionClosed(nil), .cancelled] {
      let lost = SMTPFailure(step: .endOfData, reason: .noAnswer(problem))
      guard
        case .mayHaveBeenAccepted(let failure) = OutgoingMapping.outcome(
          .mayHaveBeenAccepted(lost), sizeLimit: nil, removing: [])
      else {
        Issue.record("\(problem) is not \"may have been accepted\"")
        continue
      }
      #expect(failure.category == .waits)
      #expect(failure.serverText == nil)
    }
    let malformed = SMTPFailure(step: .endOfData, reason: .protocolViolation("garbage"))
    #expect(
      OutgoingMapping.outcome(.mayHaveBeenAccepted(malformed), sizeLimit: nil, removing: [])
        == .mayHaveBeenAccepted(mapped(.endOfData, .protocolViolation("garbage"))))
  }

  @Test func theSecretIsRemovedFromTextAndDetail() {
    let forms = Redaction.forms(of: "hunter2", username: "alice", host: "smtp.test", port: 465)
    let failure = OutgoingMapping.failure(
      SMTPFailure(
        step: .authentication, reason: .authenticationRejected(reply(535, nil, "bad hunter2"))),
      sizeLimit: nil, removing: forms)
    #expect(failure.serverText == "bad <redacted>")
    #expect(!failure.detail.contains("hunter2"))
    #expect(
      OutgoingMapping.outcome(.sent(reply(250, nil, "ok hunter2")), sizeLimit: nil, removing: forms)
        == .accepted(serverText: "ok <redacted>"))
  }

  @Test func filesSentMessagesItselfFollowsTheProviderKind() {
    let store = InMemoryCredentialStore()
    for (kind, files) in [
      (ProviderKind.gmail, true), (.microsoft, true), (.fastmail, true), (.genericIMAP, false),
      (.iCloud, false), (.yahoo, false), (.yandex, false), (.mailRu, false),
      (ProviderKind(rawValue: "unknown"), false),
    ] {
      let account = Account(
        displayName: "A", emailAddress: "a@example.test", providerKind: kind,
        incoming: ServerSettings(host: "imap.test", port: 993, security: .tls, username: "a"),
        outgoing: ServerSettings(host: "smtp.test", port: 465, security: .tls, username: "a"))
      #expect(
        IMAPProvider(account: account, credentialStore: store).filesSentMessagesItself == files,
        "\(kind.rawValue)")
    }
    let bare = IMAPProvider(
      accountID: AccountID(),
      server: ServerSettings(host: "imap.test", port: 993, security: .tls, username: "a"),
      credentialStore: store)
    #expect(!bare.filesSentMessagesItself)
  }
}

// MARK: - Submitting through the provider

/// What a stand-in outgoing transport was given.
private final class TransportLog: Sendable {
  struct Entry: Sendable {
    var host: String
    var port: Int
    var security: SMTPConfiguration.Security
    var username: String
    var password: String
  }

  private let entries = Mutex<[Entry]>([])

  var all: [Entry] { entries.withLock { $0 } }

  func record(_ configuration: SMTPConfiguration, _ credentials: SMTPCredentials) {
    guard case .password(let username, let password) = credentials.secret else { return }
    entries.withLock {
      $0.append(
        Entry(
          host: configuration.host, port: configuration.port, security: configuration.security,
          username: username, password: password))
    }
  }

  /// A transport that records its calls and answers `outcome` (and `check`).
  func transport(
    outcome: SMTPSendOutcome = .sent(reply(250, (2, 0, 0), "queued")),
    check: Result<SMTPServerInfo, SMTPFailure> = .success(
      SMTPServerInfo(
        sizeLimit: 5_000, supportsSMTPUTF8: true, supports8BitMIME: false,
        authenticationMechanisms: ["PLAIN"]))
  ) -> OutgoingTransport {
    OutgoingTransport(
      send: { configuration, _, _, credentials, _ in
        self.record(configuration, credentials)
        return (outcome, try? check.get())
      },
      check: { configuration, credentials in
        self.record(configuration, credentials)
        return check
      })
  }
}

/// A credential store that fails for one account and serves the others from memory.
private struct FailingCredentialStore: CredentialStore {
  let base: InMemoryCredentialStore
  let failing: AccountID
  let error: CredentialStoreError

  func secret(for account: AccountID) async throws -> AccountSecret? {
    if account == failing { throw error }
    return try await base.secret(for: account)
  }
  func setSecret(_ secret: AccountSecret, for account: AccountID) async throws {
    try await base.setSecret(secret, for: account)
  }
  func deleteSecret(for account: AccountID) async throws {
    try await base.deleteSecret(for: account)
  }
  func separateOutgoingSecret(for account: AccountID) async throws -> AccountSecret? {
    if account == failing { throw error }
    return try await base.separateOutgoingSecret(for: account)
  }
  func setSeparateOutgoingSecret(_ secret: AccountSecret, for account: AccountID) async throws {
    try await base.setSeparateOutgoingSecret(secret, for: account)
  }
  func deleteSeparateOutgoingSecret(for account: AccountID) async throws {
    try await base.deleteSeparateOutgoingSecret(for: account)
  }
}

private let message = OutgoingMessageFile(
  file: URL(fileURLWithPath: "/nonexistent/message.eml"), byteCount: 10,
  hasNonASCIIAddresses: false, contains8BitBytes: false)
private let envelope = SubmissionEnvelope(sender: "a@example.test", recipients: ["b@example.test"])

private func provider(
  _ account: AccountID, outgoing: ServerSettings?, store: any CredentialStore,
  transport: OutgoingTransport
) -> IMAPProvider {
  IMAPProvider(
    accountID: account,
    server: ServerSettings(host: "imap.test", port: 993, security: .tls, username: "in-user"),
    outgoing: outgoing, providerKind: .genericIMAP, credentialStore: store,
    options: IMAPProvider.Options(outgoingTLSServerName: "mail.test"),
    changeStrategyLimit: nil, outgoingTransport: transport)
}

private func smtpServer(_ username: String, security: ConnectionSecurity = .tls) -> ServerSettings {
  ServerSettings(host: "smtp.test", port: 465, security: security, username: username)
}

/// Submissions and checks through ``IMAPProvider``, with a stand-in for the SMTP client: the
/// credential and configuration it is given, and failures before connecting. Two accounts in
/// each test, one failing while the other succeeds.
@Suite(.timeLimit(.minutes(1)))
struct IMAPProviderSendingTests {
  @Test func theSeparateOutgoingSecretIsUsedWhenSetElseTheAccountsSecret() async throws {
    let alice = AccountID()
    let bob = AccountID()
    let store = InMemoryCredentialStore(
      [alice: .password("alice-in"), bob: .appPassword("bob-both")],
      outgoing: [alice: .password("alice-out")])
    let log = TransportLog()
    let transport = log.transport()
    let aliceResult = await provider(
      alice, outgoing: smtpServer("alice-out-user"), store: store, transport: transport
    ).submit(message, envelope: envelope)
    #expect(aliceResult.outcome == .accepted(serverText: "queued"))
    #expect(
      aliceResult.server
        == OutgoingServerInfo(
          sizeLimit: 5_000, acceptsNonASCIIAddresses: true, accepts8BitContent: false))
    let bobInfo = try await provider(
      bob, outgoing: smtpServer("bob", security: .startTLS), store: store, transport: transport
    ).checkOutgoingServer()
    #expect(bobInfo.sizeLimit == 5_000)
    let entries = log.all
    #expect(entries.map(\.username) == ["alice-out-user", "bob"])
    #expect(entries.map(\.password) == ["alice-out", "bob-both"])
    #expect(entries.map(\.host) == ["smtp.test", "smtp.test"])
    #expect(entries.map(\.port) == [465, 465])
    #expect(
      entries.map(\.security) == [
        .tls(SMTPConfiguration.TLSOptions(serverName: "mail.test")),
        .startTLS(SMTPConfiguration.TLSOptions(serverName: "mail.test")),
      ])
  }

  @Test func missingOrUnreadableCredentialsFailBeforeConnecting() async throws {
    let good = AccountID()
    let missing = AccountID()
    let base = InMemoryCredentialStore([good: .password("pw")])
    let log = TransportLog()
    let transport = log.transport()
    let locked = AccountID()
    let damaged = AccountID()
    let broken = AccountID()
    let cases: [(AccountID, (any CredentialStore), OutgoingFailure.Reason)] = [
      (missing, base, .credentialsMissing),
      (
        locked,
        FailingCredentialStore(
          base: base, failing: locked, error: .temporarilyUnavailable("locked")),
        .credentialUnavailable
      ),
      (
        damaged,
        FailingCredentialStore(base: base, failing: damaged, error: .unreadableItem("damaged")),
        .credentialsMissing
      ),
      // A store that failed for good (retrying will not help) holds the account.
      (
        broken, FailingCredentialStore(base: base, failing: broken, error: .failed("broken")),
        .credentialsMissing
      ),
    ]
    for (account, store, expected) in cases {
      let failing = provider(account, outgoing: smtpServer("x"), store: store, transport: transport)
      guard case .notSent(let failure) = await failing.submit(message, envelope: envelope).outcome
      else {
        Issue.record("\(expected): sent")
        continue
      }
      #expect(failure.reason == expected)
      #expect(failure.category == (expected == .credentialUnavailable ? .waits : .needsUser))
      await #expect(throws: OutgoingFailure.self) { try await failing.checkOutgoingServer() }
      // The other account, on the same store, still sends.
      let other = provider(good, outgoing: smtpServer("good"), store: store, transport: transport)
      #expect(
        await other.submit(message, envelope: envelope).outcome == .accepted(serverText: "queued"))
    }
    #expect(log.all.allSatisfy { $0.username == "good" })
    #expect(log.all.count == cases.count)
  }

  @Test func anUnusableOutgoingServerIsNotConfigured() async throws {
    let good = AccountID()
    let other = AccountID()
    let store = InMemoryCredentialStore([
      good: .password("pw"),
      other: .oauth(OAuthTokens(accessToken: "token", refreshToken: nil, expiresAt: nil)),
    ])
    let log = TransportLog()
    let transport = log.transport()
    let unusable: [(AccountID, ServerSettings?)] = [
      (good, nil),
      (good, ServerSettings(host: "", port: 465, security: .tls, username: "a")),
      (good, ServerSettings(host: "smtp.test", port: 0, security: .tls, username: "a")),
      (good, ServerSettings(host: "smtp.test", port: 25, security: .none, username: "a")),
      // An OAuth token cannot sign in to the outgoing server yet.
      (other, smtpServer("other")),
    ]
    for (account, outgoing) in unusable {
      let broken = provider(account, outgoing: outgoing, store: store, transport: transport)
      #expect(
        await broken.submit(message, envelope: envelope).outcome.failure?.reason == .notConfigured,
        "\(String(describing: outgoing))")
      do {
        _ = try await broken.checkOutgoingServer()
        Issue.record("the check succeeded")
      } catch {
        #expect(error.reason == .notConfigured)
        #expect(error.category == .needsUser)
      }
    }
    #expect(log.all.isEmpty)
    // Plaintext to this machine is allowed, for test servers; the other account still sends.
    let local = provider(
      good, outgoing: ServerSettings(host: "127.0.0.1", port: 2525, security: .none, username: "a"),
      store: store, transport: transport)
    #expect(
      await local.submit(message, envelope: envelope).outcome == .accepted(serverText: "queued"))
    #expect(log.all.map(\.security) == [.plaintextLoopbackOnlyForTesting])
  }

  @Test func theSMTPOutcomeIsMappedAndRedacted() async throws {
    let alice = AccountID()
    let bob = AccountID()
    let store = InMemoryCredentialStore([alice: .password("s3cret-a"), bob: .password("s3cret-b")])
    let log = TransportLog()
    let lost = provider(
      alice, outgoing: smtpServer("alice"), store: store,
      transport: log.transport(
        outcome: .mayHaveBeenAccepted(
          SMTPFailure(step: .endOfData, reason: .noAnswer(.connectionClosed("s3cret-a"))))))
    guard
      case .mayHaveBeenAccepted(let failure) = await lost.submit(message, envelope: envelope)
        .outcome
    else {
      Issue.record("not \"may have been accepted\"")
      return
    }
    #expect(failure.reason == .noAnswer(.connectionLost))
    #expect(!failure.detail.contains("s3cret-a"))
    let rejected = provider(
      bob, outgoing: smtpServer("bob"), store: store,
      transport: log.transport(
        check: .failure(
          SMTPFailure(
            step: .authentication, reason: .authenticationRejected(reply(535, nil, "no s3cret-b"))
          ))))
    do {
      _ = try await rejected.checkOutgoingServer()
      Issue.record("the check succeeded")
    } catch {
      #expect(error.reason == .authenticationRejected)
      #expect(error.serverText == "no <redacted>")
    }
  }
}

/// A stand-in for the SMTP client's moment: awaits it, and reports what the client reports
/// (acceptance, or not sent with the caller's stop when it throws).
private let momentTransport = OutgoingTransport(
  send: { _, _, _, _, beforeEndOfData in
    do {
      try await beforeEndOfData()
    } catch {
      return (
        .notSent(
          SMTPFailure(step: .messageContent, reason: .stoppedByCaller(String(describing: error)))),
        nil
      )
    }
    return (.sent(reply(250, (2, 0, 0), "queued")), nil)
  },
  check: { _, _ in .failure(SMTPFailure(step: .connect, reason: .noAnswer(.timedOut))) })

private struct SaveFailed: Error {}

/// Counts calls of a moment.
private final class Calls: Sendable {
  private let count = Mutex(0)
  func add() { count.withLock { $0 += 1 } }
  var value: Int { count.withLock { $0 } }
}

@Suite(.timeLimit(.minutes(1)))
struct IMAPProviderCommitMomentTests {
  @Test func theMomentPassesThroughAndItsStopIsNotSentAndWaits() async throws {
    let alice = AccountID()
    let bob = AccountID()
    let carol = AccountID()
    let store = InMemoryCredentialStore([alice: .password("a"), bob: .password("b")])
    let aliceCalls = Calls()
    let stopped = await provider(
      alice, outgoing: smtpServer("alice"), store: store, transport: momentTransport
    ).submit(message, envelope: envelope) {
      aliceCalls.add()
      throw SaveFailed()
    }
    #expect(aliceCalls.value == 1)
    guard case .notSent(let failure) = stopped.outcome else {
      Issue.record("not \"not sent\": \(stopped.outcome)")
      return
    }
    #expect(failure.reason == .stoppedBeforeCommitting)
    #expect(failure.category == .waits)
    #expect(!failure.countsTowardBound)

    // The other account's moment passes through and its message is sent.
    let bobCalls = Calls()
    let sent = await provider(
      bob, outgoing: smtpServer("bob"), store: store, transport: momentTransport
    ).submit(message, envelope: envelope) { bobCalls.add() }
    #expect(sent.outcome == .accepted(serverText: "queued"))
    #expect(bobCalls.value == 1)

    // A failure before connecting (no credential) never reaches the moment.
    let carolCalls = Calls()
    let early = await provider(
      carol, outgoing: smtpServer("carol"), store: store, transport: momentTransport
    ).submit(message, envelope: envelope) { carolCalls.add() }
    #expect(early.outcome.failure?.reason == .credentialsMissing)
    #expect(carolCalls.value == 0)
  }
}

extension SubmissionOutcome {
  /// The failure of an outcome that is not an acceptance.
  fileprivate var failure: OutgoingFailure? {
    switch self {
    case .accepted: nil
    case .notSent(let failure), .mayHaveBeenAccepted(let failure): failure
    }
  }
}
