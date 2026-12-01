import MailModel
import MailProvider
import Testing

@Suite(.timeLimit(.minutes(1)))
struct MessageUIDSetTests {
  @Test func rangesAreMergedSortedAndClippedAtOne() {
    let set = MessageUIDSet([9...12, 1...3, 4...4, 0...0, 11...20, 30...31, 0...1])
    #expect(set.ranges == [1...4, 9...20, 30...31])
    #expect(set.count == 4 + 12 + 2)
    #expect(set.min == 1)
    #expect(set.max == 31)
    #expect(set.span == 1...31)
    #expect(set.description == "[1-4,9-20,30-31]")
    #expect(MessageUIDSet(uids: [5, 3, 4, 10]).ranges == [3...5, 10...10])
    #expect(MessageUIDSet().isEmpty)
    #expect(MessageUIDSet().span == nil)
  }

  @Test func theTopOfTheRangeDoesNotOverflow() {
    var set = MessageUIDSet([(UInt32.max - 1)...UInt32.max])
    set.insert(UInt32.max - 2)
    set.insert(1...5)
    #expect(set.ranges == [1...5, (UInt32.max - 2)...UInt32.max])
    #expect(MessageUIDSet.all.count == Int(UInt32.max))
    #expect(MessageUIDSet.all.contains(UInt32.max))
    #expect(!MessageUIDSet.all.contains(0))
  }

  @Test func setOperationsMatchABruteForceModel() {
    var random = SeededRandom(seed: 42)
    for _ in 0..<300 {
      let a = random.uids(upTo: 60)
      let b = random.uids(upTo: 60)
      let setA = MessageUIDSet(uids: a)
      let setB = MessageUIDSet(uids: b)
      #expect(Set(setA.union(setB).ascending) == a.union(b))
      #expect(Set(setA.subtracting(setB).ascending) == a.subtracting(b))
      #expect(Set(setA.intersection(setB).ascending) == a.intersection(b))
      #expect(setA.count == a.count)
      for uid in UInt32(0)...61 { #expect(setA.contains(uid) == a.contains(uid)) }
      // The ranges stay canonical: sorted, with gaps between them.
      for (left, right) in zip(setA.ranges, setA.ranges.dropFirst()) {
        #expect(right.lowerBound > left.upperBound + 1)
      }
    }
  }

  @Test func batchesCoverEveryUIDOnceInTheRequestedOrder() {
    let set = MessageUIDSet([1...7, 10...10, 20...24])
    let newest = set.batches(ofAtMost: 4, newestFirst: true)
    #expect(newest.map(\.count) == [4, 4, 4, 1])
    #expect(newest.flatMap { Array($0.descending) } == Array(set.descending))
    #expect(newest[0].ranges == [21...24])
    #expect(newest[1].ranges == [6...7, 10...10, 20...20])
    let oldest = set.batches(ofAtMost: 5, newestFirst: false)
    #expect(oldest.map(\.count) == [5, 5, 3])
    #expect(oldest.flatMap { Array($0.ascending) } == Array(set.ascending))
    #expect(MessageUIDSet().batches(ofAtMost: 10, newestFirst: true).isEmpty)
    #expect(set.batches(ofAtMost: 0, newestFirst: false).count == set.count)
  }
}

@Suite(.timeLimit(.minutes(1)))
struct SyncTokenTests {
  @Test func tokensMapOntoTheStoreColumns() throws {
    let status = MailboxStatus(
      path: "INBOX", validity: MailboxValidity(uidValidity: 1_700_000_000),
      changeCursor: ChangeCursor(modSequence: 12_345_678_901), messageCount: 3, nextUID: 42)
    let stored = try #require(MailboxSyncState(storing: status, progressCursor: "p"))
    #expect(stored.uidValidity == 1_700_000_000)
    #expect(stored.highestModSequence == 12_345_678_901)
    #expect(stored.uidNext == 42)
    #expect(stored.progressCursor == "p")
    #expect(stored.syncPoint == status.syncPoint)
    #expect(MailboxSyncState().syncPoint == nil)
  }

  @Test func tokensThatAreNotNumbersCannotBeStored() {
    let jmapLike = MailboxStatus(
      path: "a", validity: MailboxValidity(rawValue: "f00d"), changeCursor: nil, messageCount: 0,
      nextUID: nil)
    #expect(MailboxSyncState(storing: jmapLike) == nil)
    let cursorLike = MailboxStatus(
      path: "a", validity: MailboxValidity(uidValidity: 1),
      changeCursor: ChangeCursor(rawValue: "https://graph.example/delta?token=x"), messageCount: 0,
      nextUID: nil)
    #expect(MailboxSyncState(storing: cursorLike) == nil)
    // Only canonical decimals count, so two spellings can never compare unequal but store equal.
    #expect(MailboxValidity(rawValue: "007").uidValidity == nil)
    #expect(MailboxValidity(rawValue: "+7").uidValidity == nil)
    #expect(ChangeCursor(rawValue: "18446744073709551615").modSequence == UInt64.max)
  }

  @Test func errorDescriptionsNameTheKindAndTheSessionState() {
    let error = MailProviderError(.messageTooLarge, "too big", uid: 7, sessionEnded: true)
    #expect(error.description == "messageTooLarge: too big (UID 7) [session ended]")
    #expect(MailProviderError.sessionHasEnded("x").kind == .transient)
  }
}

@Suite(.timeLimit(.minutes(1)))
struct ProviderStreamTests {
  struct Boom: Error {}

  @Test func deliversElementsThenThrowsThenStaysFinished() async throws {
    let stream = ProviderStream([1, 2], thenThrowing: Boom())
    var iterator = stream.makeAsyncIterator()
    #expect(try await iterator.next() == 1)
    #expect(try await iterator.next() == 2)
    await #expect(throws: Boom.self) { try await iterator.next() }
    #expect(try await iterator.next() == nil)
    #expect(try await ProviderStream([3, 4]).collect() == [3, 4])
    #expect(try await ProviderStream<Int>.empty.collect() == [])
  }
}

/// A small deterministic generator, so failures reproduce.
struct SeededRandom {
  private var state: UInt64

  init(seed: UInt64) { state = seed }

  mutating func next() -> UInt64 {
    state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
    return state >> 33
  }

  mutating func uids(upTo limit: UInt32) -> Set<UInt32> {
    var result: Set<UInt32> = []
    let count = Int(next() % UInt64(limit))
    for _ in 0..<count { result.insert(UInt32(next() % UInt64(limit)) + 1) }
    return result
  }
}
