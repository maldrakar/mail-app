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
    // the writer.
    let recorder = ChangeRecorder { [weak self] changes in
      self?.queue.async { self?.committed(changes) }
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

    private enum Phase {
      case idle, fetching, fetchingAndNeedsFetch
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
      let start = state.withLock { state -> Bool in
        if state.isCancelled { return false }
        if let region = state.region,
          !changes.contains(where: { region.isModified(byEventsOfKind: $0) })
        {
          return false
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
      if start { fetchNow() }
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

    private func finish(_ result: Result<Element, any Error>) {
      let value: Element
      switch result {
      case .success(let fetched):
        value = fetched
      case .failure(let error):
        let first = state.withLock { state in
          defer { state.isCancelled = true }
          return state.isCancelled ? nil : Optional(state.id)
        }
        guard let first else { return }
        if let id = first { database.observations.remove(id) }
        continuation.finish(throwing: error)
        return
      }
      let (deliver, again) = state.withLock { state -> (Bool, Bool) in
        if state.isCancelled { return (false, false) }
        let deliver = state.last != value
        if deliver { state.last = value }
        if state.phase == .fetchingAndNeedsFetch {
          state.phase = .fetching
          return (deliver, true)
        }
        state.phase = .idle
        return (deliver, false)
      }
      if deliver {
        let continuation = continuation
        scheduler.schedule { continuation.yield(value) }
      }
      if again { fetchNow() }
    }
  }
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
