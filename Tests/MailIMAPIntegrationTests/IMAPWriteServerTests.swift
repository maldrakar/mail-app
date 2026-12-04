import MailIMAP
import MailModel
import Testing

/// Writes against the real test server. In the serialized ``IMAPServerTests`` suite, so that the
/// test that kills the server's session processes never hits these connections.
extension IMAPServerTests {
  private var testServer: TestServer { TestServer.current! }

  /// A new mailbox holding `count` small messages with UIDs 1 to `count`.
  private func makeMailbox(_ prefix: String, count: Int) throws -> String {
    let mailbox = TestServer.uniqueMailbox(prefix)
    try testServer.writeMessages(to: mailbox, count: count) { TestServer.smallMessage($0) }
    return mailbox
  }

  /// The flags and keywords of every message of `mailbox`, by UID, read on a new connection.
  private func flags(in mailbox: String) async throws -> [UInt32: (MessageFlags, Set<String>)] {
    let connection = try await testServer.connect()
    _ = try await connection.examine(mailbox)
    let result = try await connection.fetchHeaders(uids: [1...UInt32.max], items: .minimal) {
      stream in
      var flags: [UInt32: (MessageFlags, Set<String>)] = [:]
      for try await fetched in stream {
        flags[fetched.header.uid] = (fetched.header.flags, fetched.header.keywords)
      }
      return flags
    }
    try await connection.logout()
    return result
  }

  @Test func writeFlagsAddedAndRemovedAreSeenByASecondSession() async throws {
    let mailbox = try makeMailbox("Flags", count: 3)
    let connection = try await testServer.connect()
    let selected = try await connection.select(mailbox)
    #expect(!selected.isReadOnly)
    try await connection.storeFlags(
      .add, flags: [.seen, .flagged], keywords: ["$Done"], uids: [1...2])
    try await connection.storeFlags(.remove, flags: .flagged, keywords: ["$Done"], uids: [2...2])
    let seen = try await flags(in: mailbox)
    #expect(seen[1]?.0 == [.seen, .flagged] && seen[1]?.1 == ["$Done"])
    #expect(seen[2]?.0 == [.seen] && seen[2]?.1 == [])
    #expect(seen[3]?.0 == [] && seen[3]?.1 == [])
    try await connection.logout()
  }

  @Test func writeMoveReturnsTheNewUIDs() async throws {
    let source = try makeMailbox("MoveFrom", count: 3)
    let target = try makeMailbox("MoveTo", count: 1)
    let connection = try await testServer.connect()
    #expect(await connection.supportsMove)
    #expect(await connection.supportsUIDPlus)
    let targetValidity = try await connection.examine(target).uidValidity
    _ = try await connection.select(source)
    let moved = try await connection.moveMessages(uids: [1...1, 3...3], to: target)
    #expect(
      moved == CopiedUIDs(destinationUIDValidity: targetValidity, destinationUIDs: [1: 2, 3: 3]))
    #expect(try await connection.uids(in: [1...UInt32.max]) == [2...2])
    _ = try await connection.examine(target)
    #expect(try await connection.uids(in: [1...UInt32.max]) == [1...3])
    try await connection.logout()
  }

  @Test func writeCopyThenExpungeRemovesOnlyTheChosenMessages() async throws {
    let source = try makeMailbox("CopyFrom", count: 4)
    let target = try makeMailbox("CopyTo", count: 1)
    let connection = try await testServer.connect()
    // Opened once first, so the server indexes the message written straight into its folder.
    _ = try await connection.examine(target)
    _ = try await connection.select(source)
    // Another client marked message 4 deleted: it must survive.
    try await connection.storeFlags(.add, flags: .deleted, uids: [4...4])
    let copied = try #require(try await connection.copyMessages(uids: [1...2], to: target))
    #expect(copied.destinationUIDs == [1: 2, 2: 3])
    let chosen = copied.destinationUIDs.keys.sorted().map { $0...$0 }
    try await connection.storeFlags(.add, flags: .deleted, uids: chosen)
    try await connection.expunge(uids: chosen)
    #expect(try await connection.uids(in: [1...UInt32.max]) == [3...4])
    let seen = try await flags(in: source)
    #expect(seen[4]?.0 == [.deleted])
    #expect(try await flags(in: target).count == 3)
    try await connection.logout()
  }

  @Test func writeMoveToAMissingMailboxIsAnsweredTRYCREATE() async throws {
    let source = try makeMailbox("MoveMissing", count: 1)
    let connection = try await testServer.connect()
    _ = try await connection.select(source)
    await #expect {
      try await connection.moveMessages(uids: [1...1], to: TestServer.uniqueMailbox("Nowhere"))
    } throws: { error in
      guard case IMAPError.commandFailed(_, let response) = error else { return false }
      return response.status == .no && response.code == "TRYCREATE"
    }
    // The connection goes on, and the message is still there.
    #expect(try await connection.uids(in: [1...UInt32.max]) == [1...1])
    try await connection.logout()
  }
}
