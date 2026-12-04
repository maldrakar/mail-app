import MailModel
import MailProvider
import Testing

@testable import MailProviderIMAP

/// The provider's writes against the real test server. In the serialized
/// ``IMAPProviderServerTests`` suite, so that the test that kills the server's session
/// processes never hits these sessions.
extension IMAPProviderServerTests {
  private var testServer: ProviderTestServer { ProviderTestServer.current! }

  private func openSession() async throws -> any MailProviderSession {
    try await testServer.provider(testServer.alice).openSession()
  }

  /// A new mailbox of alice holding `count` small messages with UIDs 1 to `count`.
  private func makeMailbox(_ prefix: String, count: Int) throws -> String {
    let mailbox = ProviderTestServer.uniqueMailbox(prefix)
    try testServer.writeMessages(to: mailbox, of: testServer.alice, count: count) {
      ProviderTestServer.message($0)
    }
    return mailbox
  }

  /// The headers of every message of `mailbox`, read on a new session.
  private func headers(in mailbox: String) async throws -> [UInt32: MessageHeader] {
    let session = try await openSession()
    let validity = try await session.status(of: mailbox).validity
    let batches = try await session.fetchHeaders(
      in: mailbox, validity: validity, uids: .all, options: HeaderFetchOptions(detail: .minimal)
    ) { try await $0.collect() }
    await session.close()
    return Dictionary(uniqueKeysWithValues: batches.joined().map { ($0.uid, $0) })
  }

  @Test func writeFlagChangesAreSeenByASecondSession() async throws {
    let mailbox = try makeMailbox("Flags", count: 3)
    let session = try await openSession()
    #expect(session.writeSupport == WriteSupport(move: .singleStep, removesChosenMessages: true))
    let validity = try await session.status(of: mailbox).validity
    try await session.changeFlags(
      in: mailbox, validity: validity, uids: .all,
      FlagEdit(addFlags: [.seen, .flagged], addKeywords: ["$Done"]))
    try await session.changeFlags(
      in: mailbox, validity: validity, uids: [2...2],
      FlagEdit(removeFlags: .flagged, removeKeywords: ["$Done"]))
    let seen = try await headers(in: mailbox)
    #expect(seen[1]?.flags == [.seen, .flagged] && seen[1]?.keywords == ["$Done"])
    #expect(seen[2]?.flags == [.seen] && seen[2]?.keywords == [])
    #expect(seen[3]?.flags == [.seen, .flagged])
    await session.close()
  }

  @Test func writeMoveReturnsTheNewUIDs() async throws {
    let source = try makeMailbox("MoveFrom", count: 3)
    let target = try makeMailbox("MoveTo", count: 1)
    let session = try await openSession()
    let validity = try await session.status(of: source).validity
    let targetValidity = try await session.status(of: target).validity
    // UID 9 does not exist: it is skipped.
    let result = try await session.moveMessages(
      in: source, validity: validity, uids: [2...3, 9...9], to: target)
    #expect(
      result
        == MoveResult(
          newUIDs: .reported(validity: targetValidity, uids: [2: 2, 3: 3]), sourcesRemoved: true))
    #expect(try await session.messageUIDs(in: source, validity: validity) == [1...1])
    #expect(try await session.messageUIDs(in: target, validity: targetValidity) == [1...3])
    await session.close()
  }

  @Test func writeCopyThenRemoveTouchesOnlyTheChosenMessages() async throws {
    let source = try makeMailbox("CopyFrom", count: 4)
    let target = try makeMailbox("CopyTo", count: 1)
    let session = try await openSession()
    let validity = try await session.status(of: source).validity
    // Opened once first, so the server indexes the message written straight into its folder.
    _ = try await session.status(of: target)
    // Another \Deleted message in the same mailbox, which the removal must leave alone.
    try await session.changeFlags(
      in: source, validity: validity, uids: [4...4], FlagEdit(addFlags: .deleted))
    let copied = try await session.copyMessages(
      in: source, validity: validity, uids: [1...2], to: target)
    guard case .reported(let targetValidity, let uids) = copied else {
      Issue.record("no new UIDs: \(copied)")
      return
    }
    #expect(uids == [1: 2, 2: 3])
    try await session.removeMessages(
      in: source, validity: validity, uids: MessageUIDSet(uids: uids.keys))
    #expect(try await session.messageUIDs(in: source, validity: validity) == [3...4])
    #expect(try await headers(in: source)[4]?.flags == [.deleted])
    #expect(try await session.messageUIDs(in: target, validity: targetValidity) == [1...3])
    await session.close()
  }

  @Test func writeRemovalIsForGood() async throws {
    let mailbox = try makeMailbox("Remove", count: 3)
    let session = try await openSession()
    let validity = try await session.status(of: mailbox).validity
    try await session.removeMessages(in: mailbox, validity: validity, uids: [2...2])
    // Repeating it is harmless.
    try await session.removeMessages(in: mailbox, validity: validity, uids: [2...2])
    await session.close()
    let other = try await openSession()
    #expect(try await other.messageUIDs(in: mailbox, validity: validity) == [1...1, 3...3])
    await other.close()
  }

  @Test func writeWithAStaleValidityIsRefusedBeforeAnythingIsSent() async throws {
    let mailbox = try makeMailbox("Stale", count: 2)
    let target = try makeMailbox("StaleTo", count: 1)
    let session = try await openSession()
    let validity = try await session.status(of: mailbox).validity
    let stale = MailboxValidity(uidValidity: 1)
    #expect(stale != validity)
    await #expect {
      try await session.changeFlags(
        in: mailbox, validity: stale, uids: .all, FlagEdit(addFlags: .seen))
    } throws: { ($0 as? MailProviderError)?.kind == .mailboxReset }
    await #expect {
      _ = try await session.moveMessages(in: mailbox, validity: stale, uids: .all, to: target)
    } throws: { ($0 as? MailProviderError)?.kind == .mailboxReset }
    await #expect {
      try await session.removeMessages(in: mailbox, validity: stale, uids: .all)
    } throws: { ($0 as? MailProviderError)?.kind == .mailboxReset }
    #expect(session.isUsable)
    let seen = try await headers(in: mailbox)
    #expect(seen.keys.sorted() == [1, 2])
    #expect(seen.values.allSatisfy { $0.flags.isEmpty })
    await session.close()
  }

  @Test func writeMoveToAMissingMailboxNamesIt() async throws {
    let source = try makeMailbox("MoveMissing", count: 1)
    let missing = ProviderTestServer.uniqueMailbox("Nowhere")
    let session = try await openSession()
    let validity = try await session.status(of: source).validity
    await #expect {
      _ = try await session.moveMessages(in: source, validity: validity, uids: .all, to: missing)
    } throws: { error in
      let error = error as? MailProviderError
      return error?.kind == .mailboxNotFound && error?.mailbox == missing
        && error?.reportedByServer == true && error?.sessionEnded == false
    }
    #expect(session.isUsable)
    #expect(try await session.messageUIDs(in: source, validity: validity) == [1...1])
    await session.close()
  }
}
