import Foundation
import MailModel
import Testing

@testable import MailAppModel
@testable import MailStore

/// A page whose rows change but keep their messages and order (a body stored, a flag changed)
/// is updated in place in the list: its changed rows are replaced, the other pages' rows stay as
/// they are, and the list is not joined again from every page.
extension MessageListUpdateTests {
  static let stored = Date(timeIntervalSince1970: 1_790_000_000)

  @Test func aStoredBodyUpdatesItsMessageInPlace() async throws {
    let world = try await World.make()
    // Messages 1 to 20, ten minutes apart; three pages of five loaded (20 to 6), more below.
    try await world.write(
      (1...20).map { Self.header($0, minute: Double($0) * 10) }, to: world.inbox)
    let list = await world.openList(world.inbox, pages: 3)
    let pages = Self.pages(list)
    let before = list.messages
    let rebuilds = list.rebuilds
    let pageUpdates = list.pageUpdates

    // A body stored for a message of the middle page.
    let thirteen = try #require(pages[1].first { $0.uid == 13 })
    #expect(thirteen.bodyState == .notDownloaded)
    #expect(
      try await world.store.recordBodyStored(
        thirteen.id, size: 1_000, downloadedAt: Self.stored, openedAt: nil))
    await until { list.message(thirteen.id)?.bodyState == .downloaded }
    await world.settle()
    let counts = Self.counts(world.fetches.take(), pages: pages)
    #expect(counts.pages == [0, 1, 0])
    #expect(counts.other == 0)

    // That message changed, in its place; every other one is as it was, in the same order.
    #expect(list.messages.map(\.id) == before.map(\.id))
    for (shown, old) in zip(list.messages, before) where shown.id != thirteen.id {
      #expect(shown == old)
    }
    var expected = thirteen
    expected.bodyState = .downloaded
    #expect(list.message(thirteen.id) == expected)
    #expect(list.rebuilds == rebuilds)
    #expect(list.pageUpdates == pageUpdates + 1)
    try await expectShowsStore(world, list, world.inbox, downTo: MessageList.Key(before[14]))

    // A body stored for a message below the list changes nothing it shows.
    let older = try #require(
      try await world.store.messages(in: world.inbox.id, limit: 100).messages.last)
    #expect(older.uid == 1)
    #expect(
      try await world.store.recordBodyStored(
        older.id, size: 1_000, downloadedAt: Self.stored, openedAt: nil))
    await world.settle()
    #expect(Self.counts(world.fetches.take(), pages: pages).pages == [0, 0, 0])
    #expect(list.rebuilds == rebuilds)
    #expect(list.pageUpdates == pageUpdates + 1)
  }

  /// Bodies stored back to back for every message of the mailbox, in a shuffled order, with
  /// flag changes among them, in a store opened from a file (whose fetches run on several
  /// readers while the next writes commit): the list never loses or reorders a message, is
  /// never joined again, and ends showing the store.
  @Test(arguments: [1, 2] as [UInt64])
  func aBurstOfStoredBodiesAcrossPagesEndsShowingTheStore(seed: UInt64) async throws {
    let directory = TemporaryDirectory()
    defer { directory.remove() }
    let world = try await World.make(
      store: try MailDatabase.open(at: directory.url.appending(path: "mail.sqlite")))
    try await world.write(
      (1...60).map { Self.header($0, minute: Double($0) * 10) }, to: world.inbox)
    let list = await world.openList(world.inbox, pages: 6)
    let end = MessageList.Key(try #require(list.messages.last))
    let order = list.messages.map(\.id)
    #expect(order.count == 30)
    let rebuilds = list.rebuilds
    let pageUpdates = list.pageUpdates

    var random = SplitMix(seed: seed)
    var ids = try await world.store.messages(in: world.inbox.id, limit: 100).messages.map(\.id)
    #expect(ids.count == 60)
    for index in ids.indices.reversed() {
      ids.swapAt(index, Int(random.next() % UInt64(index + 1)))
    }
    let flagged = (0..<10).map { _ in UInt32(random.next() % 60) + 1 }
    let store = world.store
    let inbox = world.inbox.id
    let date = Self.stored
    let writes = Task.detached {
      for (index, id) in ids.enumerated() {
        _ = try await store.recordBodyStored(id, size: 1_000, downloadedAt: date, openedAt: nil)
        if index % 6 == 5 {
          try await store.applyFlagChanges(
            [FlagChange(uids: [flagged[index / 6]], operation: .add, flags: .flagged)], in: inbox)
        }
      }
    }
    var reordered = false
    await until {
      if list.messages.map(\.id) != order { reordered = true }
      return list.messages.allSatisfy { $0.bodyState == .downloaded }
    }
    try await writes.value
    #expect(!reordered)
    try await expectShowsStore(world, list, world.inbox, downTo: end)
    #expect(list.messages.map(\.id) == order)
    #expect(list.rebuilds == rebuilds)
    #expect(list.pageUpdates > pageUpdates)
  }
}
