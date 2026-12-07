import Dispatch
import GRDB
import Synchronization

/// The store's observations (``MailDatabase/observe(scheduling:_:)``): which writes change what
/// each one reads, and its fetches.
///
/// A GRDB value observation registers a transaction observer of its own on the writing
/// connection, and GRDB asks each of them about each statement a write runs: with the fifty
/// pages of a long message list open, that alone made a batch of 500 headers ten times slower to
/// write. Here one recorder (``ChangeRecorder``) watches the writes for every observation:
/// during a transaction it notes the tables that changed (and the columns of those only
/// updated), and once the transaction committed it hands them to a queue of its own, which
/// starts the fetch of each observation whose region they touch, on a reader connection. A
/// write waits for none of it.
final class StoreObservations: Sendable {
  private let writer: any DatabaseWriter
  /// What each observation does with a committed change, by identifier.
  private let observers = Mutex<(next: Int, byID: [Int: @Sendable ([DatabaseEventKind]) -> Void])>(
    (0, [:]))
  /// Hands each committed change to the observations, in the order of the commits.
  private let queue = DispatchQueue(label: "MailStore.StoreObservations")

  /// Starts watching the writes of `writer`, from now on and for as long as it is open.
  init(writer: any DatabaseWriter) {
    self.writer = writer
    // Weak: the writer keeps the recorder for as long as it is open, and the observations keep
    // the writer. The block on the queue holds it weakly too.
    let recorder = ChangeRecorder { [weak self] changes in
      guard let self else { return }
      queue.async { [weak self] in self?.committed(changes) }
    }
    writer.add(transactionObserver: recorder, extent: .databaseLifetime)
  }

  /// Calls `changed` with every change committed from now on, on the queue of the observations,
  /// until the returned identifier is passed to ``remove(_:)``.
  func add(_ changed: @escaping @Sendable ([DatabaseEventKind]) -> Void) -> Int {
    observers.withLock { observers in
      let id = observers.next
      observers.next += 1
      observers.byID[id] = changed
      return id
    }
  }

  func remove(_ id: Int) {
    _ = observers.withLock { $0.byID.removeValue(forKey: id) }
  }

  /// Runs `body` with a reader connection, after every write committed before the call.
  func read(_ body: @escaping @Sendable (Result<Database, any Error>) -> Void) {
    writer.asyncRead(body)
  }

  private func committed(_ changes: [DatabaseEventKind]) {
    let observers = observers.withLock { Array($0.byID.values) }
    for changed in observers { changed(changes) }
  }
}

/// The transaction observer of the store's observations: notes what each transaction changes
/// and reports it once it is committed.
///
/// GRDB calls it on the writing connection's queue only, one call at a time, which is what makes
/// its unguarded state safe.
private final class ChangeRecorder: TransactionObserver, @unchecked Sendable {
  /// How the statements of the transaction announced they change a table (by lowercased name).
  private enum Announced {
    /// Rows inserted or deleted: the whole table.
    case rows
    /// Rows updated in these columns only.
    case columns(Set<String>)
  }

  private let committed: @Sendable ([DatabaseEventKind]) -> Void
  private var announced: [String: Announced] = [:]
  /// The tables (by lowercased name) where a row changed in the transaction.
  private var touched: Set<String> = []
  /// The table of the previous change, as reported: most changes follow one of the same table.
  private var lastTouched: String?

  init(committed: @escaping @Sendable ([DatabaseEventKind]) -> Void) {
    self.committed = committed
  }

  func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool {
    let table = eventKind.tableName.lowercased()
    switch (eventKind, announced[table]) {
    case (_, .rows?):
      break
    case (.update(_, let columns), .columns(let known)?):
      if !columns.isSubset(of: known) { announced[table] = .columns(known.union(columns)) }
    case (.update(_, let columns), nil):
      announced[table] = .columns(columns)
    default:
      announced[table] = .rows
    }
    return true
  }

  func databaseDidChange(with event: DatabaseEvent) {
    let table = event.tableName
    if table != lastTouched {
      touched.insert(table.lowercased())
      lastTouched = table
    }
  }

  func databaseDidCommit(_ db: Database) {
    defer { reset() }
    guard !touched.isEmpty else { return }
    // A table changed without an announcement (none is expected) counts as changed throughout.
    committed(
      touched.map { table in
        if case .columns(let columns)? = announced[table] {
          return .update(tableName: table, columnNames: columns)
        }
        return .insert(tableName: table)
      })
  }

  func databaseDidRollback(_ db: Database) {
    reset()
  }

  private func reset() {
    announced.removeAll(keepingCapacity: true)
    touched.removeAll(keepingCapacity: true)
    lastTouched = nil
  }
}

/// The values of one observation of the store (``MailDatabase/observe(scheduling:_:)``): the
/// current value, then a new one after each committed write that changes what it reads.
///
/// Each iterator starts an observation of its own, which ends when the iterator is released or
/// the task reading it is cancelled. Only the newest unread value is kept, and a value equal to
/// the one before is not emitted.
struct StoreObservation<Element: Equatable & Sendable>: AsyncSequence, Sendable {
  let database: MailDatabase
  let scheduler: any ValueObservationScheduler
  let fetch: @Sendable (Database) throws -> Element

  func makeAsyncIterator() -> Iterator {
    let (stream, continuation) = AsyncThrowingStream.makeStream(
      of: Element.self, bufferingPolicy: .bufferingNewest(1))
    let subscription = Subscription(
      database: database, scheduler: scheduler, fetch: fetch, continuation: continuation)
    continuation.onTermination = { _ in subscription.cancel() }
    subscription.start()
    return Iterator(base: stream.makeAsyncIterator(), subscription: subscription)
  }

  struct Iterator: AsyncIteratorProtocol {
    var base: AsyncThrowingStream<Element, any Error>.AsyncIterator
    /// Ends the observation when the iterator is released.
    let subscription: Subscription.Holder

    init(base: AsyncThrowingStream<Element, any Error>.AsyncIterator, subscription: Subscription) {
      self.base = base
      self.subscription = Subscription.Holder(subscription)
    }

    mutating func next() async throws -> Element? {
      try await base.next()
    }
  }

  /// One running observation: its region, its fetches and what it delivered.
  final class Subscription: Sendable {
    /// Ends the subscription when released.
    final class Holder: Sendable {
      let subscription: Subscription
      init(_ subscription: Subscription) { self.subscription = subscription }
      deinit { subscription.cancel() }
    }

    /// A fetch and the delivery of its value form one step: the next fetch starts only once
    /// the value before it has been handed to the scheduler, so values reach the scheduler in
    /// the order of their fetches.
    private enum Phase {
      /// No fetch or delivery under way.
      case idle
      /// A fetch, or the delivery of its value, is under way.
      case fetching
      /// The same, and a write committed meanwhile changed what the observation reads.
      case fetchingAndNeedsFetch
    }

    private struct State {
      var phase = Phase.fetching
      /// What the first fetch read; `nil` until it ran, and then every change counts.
      var region: DatabaseRegion?
      var last: Element?
      var id: Int?
      var isCancelled = false
    }

    private let database: MailDatabase
    private let scheduler: any ValueObservationScheduler
    private let fetch: @Sendable (Database) throws -> Element
    private let continuation: AsyncThrowingStream<Element, any Error>.Continuation
    private let state = Mutex(State())

    init(
      database: MailDatabase, scheduler: any ValueObservationScheduler,
      fetch: @escaping @Sendable (Database) throws -> Element,
      continuation: AsyncThrowingStream<Element, any Error>.Continuation
    ) {
      self.database = database
      self.scheduler = scheduler
      self.fetch = fetch
      self.continuation = continuation
    }

    /// Follows the writes, then fetches the first value: a write committed before the fetch
    /// is in it, and every later one makes another fetch.
    func start() {
      let id = database.observations.add { [weak self] changes in self?.changed(changes) }
      let cancelled = state.withLock { state in
        state.id = id
        return state.isCancelled
      }
      if cancelled {
        database.observations.remove(id)
        return
      }
      fetchNow()
    }

    func cancel() {
      let id: Int?? = state.withLock { state in
        guard !state.isCancelled else { return nil }
        state.isCancelled = true
        return .some(state.id)
      }
      guard let id else { return }
      if let id { database.observations.remove(id) }
      continuation.finish()
    }

    /// A committed write changed `changes`: fetches again if it touches what the observation
    /// reads, once the fetch under way (if any) has ended.
    private func changed(_ changes: [DatabaseEventKind]) {
      let start = state.withLock { state -> Bool? in
        if state.isCancelled { return nil }
        if let region = state.region,
          !changes.contains(where: { region.isModified(byEventsOfKind: $0) })
        {
          return nil
        }
        switch state.phase {
        case .idle:
          state.phase = .fetching
          return true
        case .fetching, .fetchingAndNeedsFetch:
          state.phase = .fetchingAndNeedsFetch
          return false
        }
      }
      switch start {
      case true?: fetchNow()
      case false?: database.observationTestHook.withLock { $0 }?(.fetchDeferred)
      case nil: break
      }
    }

    private func fetchNow() {
      database.observations.read { [self] result in
        finish(result.flatMap { db in Result { try run(db) } })
      }
    }

    /// Fetches the value, recording the region the fetch reads the first time (and, in a debug
    /// build, checking every time that it reads the same one).
    private func run(_ db: Database) throws -> Element {
      let recorded = state.withLock { $0.region }
      guard recorded == nil || StoreObservations.checksRegions else { return try fetch(db) }
      let (value, region) = try StoreObservations.fetchRecordingRegion(db, fetch)
      if let recorded {
        assert(
          recorded == region,
          "an observation read \(region) after \(recorded): its region must not change")
      } else {
        state.withLock { $0.region = region }
        database.startedTracking(region)
      }
      return value
    }

    /// Hands the value of a fetch to the scheduler, then starts the next fetch if a write
    /// committed meanwhile. The phase stays `fetching` until the value is handed over: a
    /// commit that comes in between only asks for another fetch, which starts here, after.
    /// So values reach the scheduler one at a time, in the order of the fetches, and each
    /// scheduler the store is given (``ValueObservationScheduler/task`` in the app, one that
    /// runs the action at once in tests) keeps that order. No lock is held while scheduling.
    /// The action that yields a value never calls back into the observation. The one that ends
    /// the stream with an error does: `finish(throwing:)` calls the stream's termination
    /// handler, which calls ``cancel()``; that returns at once, the subscription being marked
    /// cancelled already. So a scheduler that runs either at once can neither deadlock nor
    /// re-enter the observation's work.
    private func finish(_ result: Result<Element, any Error>) {
      let value: Element
      switch result {
      case .success(let fetched):
        value = fetched
      case .failure(let error):
        let ended = state.withLock { state -> Int?? in
          guard !state.isCancelled else { return nil }
          state.isCancelled = true
          return .some(state.id)
        }
        guard let ended else { return }
        if let id = ended { database.observations.remove(id) }
        // Through the scheduler, after the values handed to it before.
        let continuation = continuation
        scheduler.schedule { continuation.finish(throwing: error) }
        return
      }
      let deliver = state.withLock { state -> Bool in
        guard !state.isCancelled, state.last != value else { return false }
        state.last = value
        return true
      }
      if deliver {
        database.observationTestHook.withLock { $0 }?(.delivering(value))
        let continuation = continuation
        scheduler.schedule { continuation.yield(value) }
      }
      let again = state.withLock { state -> Bool in
        guard !state.isCancelled else { return false }
        if state.phase == .fetchingAndNeedsFetch {
          state.phase = .fetching
          return true
        }
        state.phase = .idle
        return false
      }
      if again { fetchNow() }
    }
  }
}

/// What an observation of the store does, as told to ``MailDatabase/observationTestHook``.
enum ObservationTestEvent: Sendable {
  /// A fetch ended with this value, which is about to be handed to the scheduler.
  case delivering(any Sendable)
  /// A committed write asked for a fetch while one, or the delivery of its value, was under
  /// way: the fetch starts once that delivery is done.
  case fetchDeferred
}

extension StoreObservations {
  /// Whether each fetch of an observation checks it reads the region its first one read.
  #if DEBUG
    static let checksRegions = true
  #else
    static let checksRegions = false
  #endif

  /// Runs `fetch`, and returns its value with the region its statements read (all of the
  /// database if one of them cannot be read again).
  static func fetchRecordingRegion<Value>(
    _ db: Database, _ fetch: (Database) throws -> Value
  ) throws -> (Value, DatabaseRegion) {
    let statements = TracedStatements()
    db.trace(options: .statement) { event in
      if case .statement(let statement) = event { statements.sql.append(statement.sql) }
    }
    let value: Value
    do {
      defer { db.trace(options: []) }
      value = try fetch(db)
    }
    var region = DatabaseRegion()
    for sql in Set(statements.sql) {
      guard let statement = try? db.makeStatement(sql: sql) else {
        return (value, .fullDatabase)
      }
      region.formUnion(statement.databaseRegion)
    }
    return (value, region)
  }
}

/// The statements a fetch ran (``StoreObservations/fetchRecordingRegion(_:_:)``).
private final class TracedStatements {
  var sql: [String] = []
}
