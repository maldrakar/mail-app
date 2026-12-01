/// A set of message UIDs in one mailbox, kept as sorted, non-overlapping, non-adjacent ranges.
///
/// A UID identifies a message within one mailbox for as long as the mailbox's
/// ``MailboxValidity`` stays the same (see ``MailProviderSession``). UID 0 is not a valid UID:
/// ranges are clipped to start at 1, and a range that holds only 0 is ignored.
///
/// The set is compact for the usual case of mostly contiguous UIDs, so a mailbox of tens of
/// thousands of messages costs a few ranges, not one entry per message.
public struct MessageUIDSet: Hashable, Sendable, ExpressibleByArrayLiteral, CustomStringConvertible
{
  /// The ranges, ascending, with gaps of at least one UID between them.
  public private(set) var ranges: [ClosedRange<UInt32>]

  /// The empty set.
  public init() {
    ranges = []
  }

  /// The set of the UIDs in `ranges`, in any order, overlapping or not.
  public init(_ ranges: some Sequence<ClosedRange<UInt32>>) {
    self.ranges = []
    for range in ranges { insert(range) }
  }

  /// The set of the given UIDs, in any order.
  public init(uids: some Sequence<UInt32>) {
    self.ranges = []
    for uid in uids { insert(uid...uid) }
  }

  public init(arrayLiteral elements: ClosedRange<UInt32>...) {
    self.init(elements)
  }

  /// Every UID: `1...UInt32.max`.
  public static let all = MessageUIDSet([1...UInt32.max])

  /// Whether the set holds no UID.
  public var isEmpty: Bool { ranges.isEmpty }

  /// The number of UIDs in the set.
  public var count: Int {
    ranges.reduce(0) { $0 + Int($1.upperBound - $1.lowerBound) + 1 }
  }

  /// The smallest UID, or `nil` when the set is empty.
  public var min: UInt32? { ranges.first?.lowerBound }

  /// The largest UID, or `nil` when the set is empty.
  public var max: UInt32? { ranges.last?.upperBound }

  /// From the smallest to the largest UID, or `nil` when the set is empty.
  public var span: ClosedRange<UInt32>? {
    guard let min, let max else { return nil }
    return min...max
  }

  /// Every UID in ascending order. The sequence is lazy, so it is cheap even for ``all``.
  public var ascending: some Sequence<UInt32> {
    ranges.lazy.flatMap { $0 }
  }

  /// Every UID in descending order. Lazy, like ``ascending``.
  public var descending: some Sequence<UInt32> {
    ranges.reversed().lazy.flatMap { $0.reversed() }
  }

  /// Whether `uid` is in the set (binary search).
  public func contains(_ uid: UInt32) -> Bool {
    let index = firstIndex(endingAtOrAfter: uid)
    return index < ranges.count && ranges[index].contains(uid)
  }

  /// Adds one UID.
  public mutating func insert(_ uid: UInt32) {
    insert(uid...uid)
  }

  /// Adds a range of UIDs, merging it with the ranges it overlaps or touches.
  public mutating func insert(_ range: ClosedRange<UInt32>) {
    guard range.upperBound >= 1 else { return }
    var lower = Swift.max(range.lowerBound, 1)
    var upper = range.upperBound
    // Fast path: appending in ascending order.
    if let last = ranges.last, lower > last.upperBound, lower - last.upperBound > 1 {
      ranges.append(lower...upper)
      return
    }
    // The first range that ends at or after lower - 1 (so it overlaps or touches).
    let start = firstIndex(endingAtOrAfter: lower - 1)
    var end = start
    // Every range that starts at or before upper + 1 (written to avoid overflow at UInt32.max).
    while end < ranges.count, ranges[end].lowerBound - 1 <= upper {
      lower = Swift.min(lower, ranges[end].lowerBound)
      upper = Swift.max(upper, ranges[end].upperBound)
      end += 1
    }
    ranges.replaceSubrange(start..<end, with: [lower...upper])
  }

  /// The UIDs in either set.
  public func union(_ other: MessageUIDSet) -> MessageUIDSet {
    var result = self
    for range in other.ranges { result.insert(range) }
    return result
  }

  /// The UIDs of this set that are not in `other`.
  public func subtracting(_ other: MessageUIDSet) -> MessageUIDSet {
    var result: [ClosedRange<UInt32>] = []
    var removal = other.ranges.makeIterator()
    var current = removal.next()
    for range in ranges {
      var lower = range.lowerBound
      var exhausted = false
      while !exhausted, let cut = current, cut.lowerBound <= range.upperBound {
        if cut.upperBound < lower {
          current = removal.next()
          continue
        }
        if cut.lowerBound > lower { result.append(lower...(cut.lowerBound - 1)) }
        if cut.upperBound >= range.upperBound {
          exhausted = true
        } else {
          lower = cut.upperBound + 1
          current = removal.next()
        }
      }
      if !exhausted { result.append(lower...range.upperBound) }
    }
    return MessageUIDSet(result)
  }

  /// The UIDs in both sets.
  public func intersection(_ other: MessageUIDSet) -> MessageUIDSet {
    var result: [ClosedRange<UInt32>] = []
    var left = 0
    var right = 0
    while left < ranges.count, right < other.ranges.count {
      let a = ranges[left]
      let b = other.ranges[right]
      let lower = Swift.max(a.lowerBound, b.lowerBound)
      let upper = Swift.min(a.upperBound, b.upperBound)
      if lower <= upper { result.append(lower...upper) }
      if a.upperBound < b.upperBound { left += 1 } else { right += 1 }
    }
    return MessageUIDSet(result)
  }

  /// Splits the set into consecutive parts of at most `size` UIDs each, ascending or newest
  /// (highest UID) first. Every UID is in exactly one part; no part is empty.
  ///
  /// - Parameter size: At least 1; smaller values are treated as 1.
  public func batches(ofAtMost size: Int, newestFirst: Bool) -> [MessageUIDSet] {
    let size = Swift.max(size, 1)
    var batches: [MessageUIDSet] = []
    var current: [ClosedRange<UInt32>] = []
    var room = size
    func flush() {
      guard !current.isEmpty else { return }
      batches.append(MessageUIDSet(current))
      current = []
      room = size
    }
    for range in newestFirst ? ranges.reversed() : ranges {
      var lower = range.lowerBound
      var upper = range.upperBound
      while true {
        let length = Int(upper - lower) + 1
        if length <= room {
          current.append(lower...upper)
          room -= length
          if room == 0 { flush() }
          break
        }
        // Take `room` UIDs from the end the order starts at.
        let taken = UInt32(room - 1)
        if newestFirst {
          current.append((upper - taken)...upper)
          upper = upper - taken - 1
        } else {
          current.append(lower...(lower + taken))
          lower = lower + taken + 1
        }
        flush()
      }
    }
    flush()
    return batches
  }

  public var description: String {
    "["
      + ranges.map { $0.count == 1 ? "\($0.lowerBound)" : "\($0.lowerBound)-\($0.upperBound)" }
      .joined(separator: ",") + "]"
  }

  /// The index of the first range whose upper bound is at least `uid` (binary search), or
  /// `ranges.count`.
  private func firstIndex(endingAtOrAfter uid: UInt32) -> Int {
    var low = 0
    var high = ranges.count
    while low < high {
      let middle = (low + high) / 2
      if ranges[middle].upperBound < uid { low = middle + 1 } else { high = middle }
    }
    return low
  }
}
