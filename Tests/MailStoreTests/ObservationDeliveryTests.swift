import Dispatch
import Foundation
import GRDB
import MailModel
import Synchronization
import Testing

@testable import MailStore

/// Writes never wait for the store's observations: in a store opened from a file, each new
/// value is fetched on a reader connection after the write committed. Values still come in the
/// order of the writes, never go back, and the last one shows every write.
///
/// An observation's fetch here is held at will (on GRDB's reader queue, never on a thread of
/// Swift's tasks) and tells when it runs; nothing waits for time. The time limit only turns a
/// value that never comes into a failure instead of a test that never ends.
@Suite(.timeLimit(.minutes(1))) struct ObservationDeliveryTests {
  /// A store in a temporary directory, with one account and its inbox.
  private struct World {
    var directory: URL
    var store: MailDatabase
    var inbox: MailboxID

    static func make() async throws -> World {
      let directory = Fixtures.temporaryDirectory()
      let store = try MailDatabase.open(at: directory.appending(path: "mail.sqlite"))
      let account = Fixtures.account()
      try await store.createAccount(account)
      let inbox = try await store.upsertMailboxes(
        [MailboxDescriptor(path: "INBOX", delimiter: "/", role: .inbox)], for: account.id)[0].id
      return World(directory: directory, store: store, inbox: inbox)
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    func write(_ uid: UInt32) async throws {
      try await store.writeMessages(
        [Fixtures.header(uid: uid)], to: inbox, syncState: MailboxSyncState(uidValidity: 1))
    }

    /// Observes how many messages the store holds, each fetch reported to and held by `fetches`;
    /// returns once the observation follows the store's writes, with its first value.
    func observeCount(
      _ fetches: Fetches, scheduling scheduler: some ValueObservationScheduler
    ) async throws -> (values: StoreObservation<Int>.AsyncIterator, first: Int?) {
      let (tracking, tracks) = AsyncStream<Void>.makeStream()
      store.observedRegionTestHook.withLock { $0 = { _ in tracks.yield() } }
      defer { store.observedRegionTestHook.withLock { $0 = nil } }
      var values = store.observe(scheduling: scheduler) { db in
        let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message") ?? 0
        fetches.fetched(onWriter: !db.configuration.readonly)
        return count
      }.makeAsyncIterator()
      let first = try await values.next()
      // The region is tracked on the writer's queue once the observation follows the writes:
      // a write made from now on is seen as one.
      var tracked = tracking.makeAsyncIterator()
      _ = await tracked.next()
      return (values, first)
    }
  }

  /// The fetches of an observation, counted once ``arm()`` is called and held when asked to.
  final class Fetches: Sendable {
    private struct State {
      var armed = false
      var count = 0
      var onWriter = 0
      var holds: [Int: DispatchSemaphore] = [:]
    }

    private let state = Mutex(State())
    /// The number of each fetch, from 1, sent as it starts (after it has read).
    let started: AsyncStream<Int>
    private let starting: AsyncStream<Int>.Continuation

    init() {
      (started, starting) = AsyncStream.makeStream()
    }

    /// Counts the fetches from now on.
    func arm() { state.withLock { $0.armed = true } }

    /// Makes fetch `number` wait, once it has read, until the returned semaphore is signalled.
    func hold(_ number: Int) -> DispatchSemaphore {
      let semaphore = DispatchSemaphore(value: 0)
      state.withLock { $0.holds[number] = semaphore }
      return semaphore
    }

    /// How many counted fetches ran on the writer connection.
    var onWriter: Int { state.withLock { $0.onWriter } }

    /// Called by the fetch. A fetch on the writer is counted but never held: holding it would
    /// hold the write.
    func fetched(onWriter: Bool) {
      let (number, hold): (Int?, DispatchSemaphore?) = state.withLock { state in
        guard state.armed else { return (nil, nil) }
        state.count += 1
        if onWriter { state.onWriter += 1 }
        return (state.count, onWriter ? nil : state.holds[state.count])
      }
      guard let number else { return }
      starting.yield(number)
      hold?.wait()
    }
  }

  @Test func aWriteReturnsWhileTheFetchItCausedIsHeld() async throws {
    let world = try await World.make()
    defer { world.remove() }
    let fetches = Fetches()
    let scheduler = DeliverySignallingScheduler()
    var deliveries = scheduler.deliveries.makeAsyncIterator()
    let observed = try await world.observeCount(fetches, scheduling: scheduler)
    var values = observed.values
    #expect(observed.first == 0)
    _ = await deliveries.next()
    var started = fetches.started.makeAsyncIterator()
    let held = fetches.hold(1)
    fetches.arm()

    try await world.write(1)
    // The fetch the write caused runs, held, after the write returned; more writes return
    // meanwhile.
    #expect(await started.next() == 1)
    try await world.write(2)
    try await world.write(3)
    #expect(fetches.onWriter == 0)

    held.signal()
    // The held fetch read before the second write; one more fetch follows it.
    _ = await deliveries.next()
    _ = await deliveries.next()
    #expect(try await values.next() == 3)
    #expect(await started.next() == 2)
    #expect(fetches.onWriter == 0)
  }

  @Test func everyWriteReachesTheObservationInOrder() async throws {
    let world = try await World.make()
    defer { world.remove() }
    let fetches = Fetches()
    let scheduler = DeliverySignallingScheduler()
    var deliveries = scheduler.deliveries.makeAsyncIterator()
    let observed = try await world.observeCount(fetches, scheduling: scheduler)
    var values = observed.values
    #expect(observed.first == 0)
    _ = await deliveries.next()
    var started = fetches.started.makeAsyncIterator()
    let firstFetch = fetches.hold(1)
    let secondFetch = fetches.hold(2)
    fetches.arm()

    // Three writes while the first fetch, which read after the first, is held.
    try await world.write(1)
    #expect(await started.next() == 1)
    for uid: UInt32 in 2...4 { try await world.write(uid) }

    // Its value comes first; then a fetch that sees the three writes made while it was held.
    firstFetch.signal()
    _ = await deliveries.next()
    #expect(try await values.next() == 1)
    #expect(await started.next() == 2)
    secondFetch.signal()
    _ = await deliveries.next()
    #expect(try await values.next() == 4)

    // A burst of writes read as they come: values only grow, and the last shows every write.
    let writes = Task { for uid: UInt32 in 5...24 { try await world.write(uid) } }
    var seen: [Int] = []
    while let value = try await values.next() {
      seen.append(value)
      if value == 24 { break }
    }
    try await writes.value
    #expect(seen.last == 24)
    #expect(zip(seen, seen.dropFirst()).allSatisfy { $0 < $1 }, "\(seen)")
    #expect(fetches.onWriter == 0)
  }

  /// What the observation in ``aValueHeldOnItsWayIsNotOvertakenByANewerOne()`` did.
  private enum Step: Equatable {
    /// Value 1 is held between its fetch and the scheduler.
    case holding
    /// Another value is about to be handed to the scheduler.
    case delivering(Int)
    /// A write asked for a fetch, deferred until the value under way is handed over.
    case deferred
  }

  /// A value held between its fetch and the scheduler: a write committed meanwhile waits for it
  /// instead of fetching and delivering its newer value first, so the consumer never sees the
  /// older value after the newer one and ends on the newest.
  @Test func aValueHeldOnItsWayIsNotOvertakenByANewerOne() async throws {
    let world = try await World.make()
    defer { world.remove() }
    let observed = try await world.observeCount(
      Fetches(), scheduling: DeliverySignallingScheduler())
    var values = observed.values
    #expect(observed.first == 0)
    let (steps, step) = AsyncStream<Step>.makeStream()
    let release = DispatchSemaphore(value: 0)
    // Held on a reader's thread, never on one of Swift's tasks.
    world.store.observationTestHook.withLock { hook in
      hook = { event in
        switch event {
        case .delivering(let value as Int) where value == 1:
          step.yield(.holding)
          release.wait()
        case .delivering(let value as Int):
          step.yield(.delivering(value))
        case .delivering:
          Issue.record("an unexpected value: \(event)")
        case .fetchDeferred:
          step.yield(.deferred)
        }
      }
    }
    defer { world.store.observationTestHook.withLock { $0 = nil } }
    var next = steps.makeAsyncIterator()

    try await world.write(1)
    // The first write may come while the first value is still on its way.
    var first = await next.next()
    while first == .deferred { first = await next.next() }
    #expect(first == .holding)
    try await world.write(2)
    var seen: [Int] = []
    switch await next.next() {
    case .deferred?:
      break
    case .delivering(let value)?:
      // The second write's fetch ran and its value went out while the first was held.
      #expect(value == 2)
      seen.append(try #require(try await values.next()))
    case let other:
      Issue.record("unexpected: \(String(describing: other))")
    }
    release.signal()
    while let value = try await values.next() {
      seen.append(value)
      if value == 2 || seen.count > 1 && value < seen[seen.count - 2] { break }
    }
    #expect(zip(seen, seen.dropFirst()).allSatisfy { $0 < $1 }, "\(seen)")
    #expect(seen.last == 2)
  }

  /// The drafts' observation tracks their attachments also while there is no draft: its region
  /// is the one its first read reads.
  @Test func theDraftsObservationTracksAttachmentsWithoutDrafts() async throws {
    let (store, account, _) = try await Fixtures.store()
    let regions = Mutex<[DatabaseRegion]>([])
    store.observedRegionTestHook.withLock { hook in
      hook = { region in regions.withLock { $0.append(region) } }
    }
    defer { store.observedRegionTestHook.withLock { $0 = nil } }
    var drafts = store.observeDrafts(of: account.id).makeAsyncIterator()
    #expect(try await drafts.next() == [])
    let tracked = regions.withLock { $0 }
    #expect(!tracked.isEmpty)
    for region in tracked {
      #expect(region.isModified(byEventsOfKind: .insert(tableName: "draft")))
      #expect(region.isModified(byEventsOfKind: .insert(tableName: "draftAttachment")))
    }
  }
}
