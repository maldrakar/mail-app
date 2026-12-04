import Foundation

/// Date arithmetic and RFC 5322 date parsing without calendars or locales, so it behaves the same
/// on every platform.
///
/// The input is a message's `Date:` header, which any sender controls, and a server's
/// INTERNALDATE: nothing here may trap, whatever the text. Every numeric field is read from a
/// bounded run of ASCII digits and checked against its range before any arithmetic, and the
/// arithmetic only runs on checked values (see ``years``), so it cannot overflow.
package enum MessageDate {
  /// The years a date may have. RFC 5322 years have four digits (two or three in the obsolete
  /// syntax, which maps into this range); IMAP's INTERNALDATE has four. Within this range, every
  /// intermediate value of ``daysFromCivil(year:month:day:)`` and ``make`` stays far below
  /// `Int32.max` days and `Int64.max` seconds.
  package static let years = 1...9999

  /// The longest digit run read as a year: longer runs are rejected before they are converted.
  private static let maximumYearDigits = 9

  /// The date for a calendar time with a zone offset in minutes, or `nil` when a field is out of
  /// range.
  package static func make(
    year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int, zoneMinutes: Int
  ) -> Date? {
    guard (0...23).contains(hour), (0...59).contains(minute), (0...60).contains(second),
      (-24 * 60...24 * 60).contains(zoneMinutes),
      let days = daysFromCivil(year: year, month: month, day: day)
    else { return nil }
    // At most 3,652,059 days in either direction: about 3.2e11 seconds.
    let seconds = days * 86_400 + hour * 3_600 + minute * 60 + min(second, 59) - zoneMinutes * 60
    return Date(timeIntervalSince1970: TimeInterval(seconds))
  }

  /// Days since 1970-01-01 in the proleptic Gregorian calendar (Howard Hinnant's algorithm), or
  /// `nil` when the year is outside ``years``, the month outside 1–12 or the day outside 1–31.
  /// A day past the end of its month counts on into the next month.
  package static func daysFromCivil(year: Int, month: Int, day: Int) -> Int? {
    guard years.contains(year), (1...12).contains(month), (1...31).contains(day) else {
      return nil
    }
    let shiftedYear = month <= 2 ? year - 1 : year
    let era = shiftedYear / 400  // `shiftedYear` is 0 or more
    let yearOfEra = shiftedYear - era * 400
    let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
    let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
    return era * 146_097 + dayOfEra - 719_468
  }

  /// Parses an RFC 5322 date such as `Thu, 28 May 2026 12:00:00 +0000`, leniently: the day of
  /// the week, the seconds and the zone are optional; comments and obsolete zone names (`GMT`,
  /// `EST`, …) are accepted; two- and three-digit years follow RFC 5322's rule (00–49 are
  /// 2000–2049, 50–99 and three digits are 1900 plus the value). An unknown or out-of-range zone
  /// counts as `+0000`. Returns `nil` when no date can be read or a field is out of range (a
  /// year outside ``years``, day 32, hour 24, …): the message then has no sent date.
  package static func parse(_ text: String) -> Date? {
    var tokens = tokens(Array(text.utf8))
    if let first = tokens.first, first.count >= 3, digits(first, atMost: 2) == nil,
      monthNumber(first) == nil
    {
      tokens.removeFirst()  // day of week
    }
    guard tokens.count >= 4, let day = digits(tokens[0], atMost: 2),
      let month = monthNumber(tokens[1]),
      var year = digits(tokens[2], atMost: maximumYearDigits)
    else { return nil }
    if tokens[2].count <= 2 {
      year += year < 50 ? 2000 : 1900
    } else if tokens[2].count == 3 {
      year += 1900
    }
    let timeParts = tokens[3].split(separator: UInt8(ascii: ":"), omittingEmptySubsequences: false)
    guard timeParts.count == 2 || timeParts.count == 3 else { return nil }
    var time: [Int] = []
    for part in timeParts {
      guard let value = digits(part, atMost: 2) else { return nil }
      time.append(value)
    }
    let zone = tokens.count > 4 ? zoneMinutes(tokens[4]) : nil
    return make(
      year: year, month: month, day: day, hour: time[0], minute: time[1],
      second: time.count == 3 ? time[2] : 0, zoneMinutes: zone ?? 0)
  }

  /// The tokens of a date: comments (nested, as RFC 5322 allows) dropped, commas and white
  /// space (folding included) as separators. Only the first six are kept, which is all a date
  /// has, so a long value costs one pass and no more memory than its first tokens.
  private static func tokens(_ bytes: [UInt8]) -> [ArraySlice<UInt8>] {
    var tokens: [ArraySlice<UInt8>] = []
    var depth = 0
    var start: Int?
    var index = 0
    func close() {
      if let begin = start { tokens.append(bytes[begin..<index]) }
      start = nil
    }
    while index < bytes.count, tokens.count < 6 {
      let byte = bytes[index]
      switch byte {
      case UInt8(ascii: "("):
        close()
        depth += 1
      case UInt8(ascii: ")"):
        close()
        depth = max(0, depth - 1)
      case UInt8(ascii: "\\") where depth > 0:
        index += 1  // a quoted pair inside a comment: skip the next byte too
      case UInt8(ascii: ","), UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\r"),
        UInt8(ascii: "\n"):
        close()
      default:
        if depth == 0, start == nil { start = index }
      }
      index += 1
    }
    if index >= bytes.count { index = bytes.count }
    close()
    return tokens
  }

  /// The value of a run of 1 to `limit` ASCII digits, or `nil` for anything else (a sign, other
  /// characters, an empty or longer run). `limit` is at most 18, so the value fits an `Int`.
  private static func digits(_ token: some Collection<UInt8>, atMost limit: Int) -> Int? {
    guard !token.isEmpty, token.count <= min(limit, 18) else { return nil }
    var value = 0
    for byte in token {
      guard byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") else { return nil }
      value = value * 10 + Int(byte - UInt8(ascii: "0"))
    }
    return value
  }

  private static func monthNumber(_ token: ArraySlice<UInt8>) -> Int? {
    let months = [
      "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec",
    ]
    guard token.count >= 3 else { return nil }
    let prefix = String(decoding: token.prefix(3), as: UTF8.self).lowercased()
    return months.firstIndex(of: prefix).map { $0 + 1 }
  }

  /// A zone's offset in minutes: `+hhmm` or `-hhmm` with hours 0–23 and minutes 0–59, or a
  /// known name. `nil` for anything else.
  private static func zoneMinutes(_ token: ArraySlice<UInt8>) -> Int? {
    if let sign = token.first, sign == UInt8(ascii: "+") || sign == UInt8(ascii: "-") {
      guard token.count == 5, let value = digits(token.dropFirst(), atMost: 4) else { return nil }
      let hours = value / 100
      let minutes = value % 100
      guard hours <= 23, minutes <= 59 else { return nil }
      let offset = hours * 60 + minutes
      return sign == UInt8(ascii: "-") ? -offset : offset
    }
    guard token.count <= 3 else { return nil }
    let named: [String: Int] = [
      "UT": 0, "UTC": 0, "GMT": 0, "Z": 0, "EST": -300, "EDT": -240, "CST": -360, "CDT": -300,
      "MST": -420, "MDT": -360, "PST": -480, "PDT": -420, "MSK": 180,
    ]
    return named[String(decoding: token, as: UTF8.self).uppercased()]
  }
}
