import Foundation
import MailModel
import Testing

@testable import MailAppModel

/// What a message that may have been sent says about its copy in Sent (0026, rule 7): a copy
/// found, none found when last checked (without claiming it was not sent), or nothing; the
/// answers it offers stay the same whatever was found.
@Suite
struct OutboxEvidenceTests {
  private static let account = AccountID(rawValue: UUID())
  private static let checked = Date(timeIntervalSince1970: 1_780_000_000)

  /// A message that may have been sent, in `state`, with `evidence`.
  private func entry(
    _ evidence: SentCopyEvidence?, state: OutboxState = .mayHaveBeenSent
  ) -> OutboxEntry {
    OutboxEntry(
      id: OutboxEntryID(rawValue: 1), accountID: Self.account, state: state,
      message: OutboxMessage(
        sender: "alice@example.test", recipients: ["bob@example.test"],
        messageIDHeader: "<one@example.test>", date: Self.checked,
        from: [EmailAddress(address: "alice@example.test")],
        to: [EmailAddress(address: "bob@example.test")], subject: "Hello"),
      file: OutgoingFile(
        name: String(repeating: "a", count: 32), size: 10, account: Self.account),
      sentCopyFile: nil, queuedAt: Self.checked, attemptCount: 1, attemptStartedAt: nil,
      failureCount: 0, firstFailureAt: nil, lastError: nil, lastErrorAt: Self.checked,
      retryAfter: nil, sentAt: nil, accountHold: nil, sentCopyEvidence: evidence)
  }

  @Test func aCopyFoundSaysTheMessageMostLikelyWentOut() {
    let found = entry(.found(foundAt: Self.checked, message: MessageID(rawValue: 9)))
    let sentence = "A copy was found in the Sent mailbox, so the message most likely went out."
    #expect(OutboxItem(found, hold: nil).sentCopy == sentence)
    let prompt = OutboxPrompt(found)
    #expect(prompt.message.hasSuffix(" " + sentence))
    #expect(prompt.choices == [.sendAgain, .markAsSent, .discard])
    #expect(OutboxItem(found, hold: nil).actions == [.sendAgain, .markAsSent, .discard])
  }

  @Test func noCopyFoundSaysWhenAndDoesNotClaimItWasNotSent() throws {
    let notFound = entry(.notFound(checkedAt: Self.checked))
    let when = Self.checked.formatted(date: .abbreviated, time: .shortened)
    let sentence =
      "No copy was in the Sent mailbox when last checked, at \(when). That does not mean it "
      + "was not sent: the provider may file it there late, or not at all."
    #expect(OutboxItem(notFound, hold: nil).sentCopy == sentence)
    let prompt = OutboxPrompt(notFound)
    #expect(prompt.message.hasSuffix(" " + sentence))
    #expect(prompt.choices == [.sendAgain, .markAsSent, .discard])
  }

  @Test func withoutALookNothingIsSaid() {
    let none = entry(nil)
    #expect(OutboxItem(none, hold: nil).sentCopy == nil)
    #expect(OutboxPrompt(none).message.hasSuffix("or discard it."))
    #expect(!OutboxPrompt(none).message.contains("Sent mailbox"))
    // Only a message that may have been sent says anything about a copy.
    let queued = entry(.notFound(checkedAt: Self.checked), state: .queued)
    #expect(OutboxItem(queued, hold: nil).sentCopy == nil)
  }
}
