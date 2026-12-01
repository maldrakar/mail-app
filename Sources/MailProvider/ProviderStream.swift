import Synchronization

/// The results of a streamed provider call, produced one element at a time as the caller reads.
///
/// - Back-pressure: the provider produces the next element only when it is asked for, so a slow
///   reader slows the server down instead of making the provider buffer.
/// - The stream is valid only inside the closure it was passed to, and is read by one task at a
///   time.
/// - It never ends early without saying so: when the provider cannot deliver everything, the
///   stream throws a ``MailProviderError`` after the elements it did deliver. A stream that
///   returns `nil` has delivered everything.
/// - After it threw or returned `nil`, it keeps returning `nil`.
public struct ProviderStream<Element: Sendable>: AsyncSequence, Sendable {
  private let produce: @Sendable () async throws -> Element?

  /// A stream whose elements come from `next`, which returns `nil` at the end. Providers wrap
  /// their own sources with it; `next` is called by one task at a time.
  public init(_ next: @escaping @Sendable () async throws -> Element?) {
    let finished = Atomic(false)
    self.produce = {
      if finished.load(ordering: .acquiring) { return nil }
      do {
        if let element = try await next() { return element }
        finished.store(true, ordering: .releasing)
        return nil
      } catch {
        finished.store(true, ordering: .releasing)
        throw error
      }
    }
  }

  /// A stream that yields `elements`, then ends, or throws `error` after them when it is given.
  public init(_ elements: [Element], thenThrowing error: (any Error)? = nil) {
    let remaining = Mutex(elements[...])
    let failure = Mutex(error)
    self.init {
      if let element = remaining.withLock({ $0.popFirst() }) { return element }
      let error = failure.withLock { pending -> (any Error)? in
        defer { pending = nil }
        return pending
      }
      if let error { throw error }
      return nil
    }
  }

  /// A stream with no elements.
  public static var empty: ProviderStream { ProviderStream([]) }

  public func makeAsyncIterator() -> AsyncIterator {
    AsyncIterator(produce: produce)
  }

  /// Reads the rest of the stream into an array.
  public func collect() async throws -> [Element] {
    var all: [Element] = []
    for try await element in self { all.append(element) }
    return all
  }

  /// The iterator of a ``ProviderStream``.
  public struct AsyncIterator: AsyncIteratorProtocol {
    let produce: @Sendable () async throws -> Element?

    public mutating func next() async throws -> Element? {
      try await produce()
    }
  }
}
