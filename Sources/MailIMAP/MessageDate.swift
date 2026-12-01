import Foundation

/// Date arithmetic and RFC 5322 date parsing without calendars or locales, so it behaves the same
/// on every platform.
enum MessageDate {
  /// The date for a calendar time with a zone offset in minutes, or `nil` when a field is out of
  /// range.
  static func make(
    year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int, zoneMinutes: Int
  ) -> Date? {
    guard (1...12).contains(month), (1...31).contains(day), (0...23).contains(hour),
      (0...59).contains(minute), (0...60).contains(second),
      (-24 * 60...24 * 60).contains(zoneMinutes)
    else { return nil }
    let days = daysFromCivil(year: year, month: month, day: day)
    let seconds = days * 86_400 + hour * 3_600 + minute * 60 + min(second, 59) - zoneMinutes * 60
    return Date(timeIntervalSince1970: TimeInterval(seconds))
  }

  /// Days since 1970-01-01 in the proleptic Gregorian calendar (Howard Hinnant's algorithm).
  static func daysFromCivil(year: Int, month: Int, day: Int) -> Int {
    let shiftedYear = month <= 2 ? year - 1 : year
    let era = (shiftedYear >= 0 ? shiftedYear : shiftedYear - 399) / 400
    let yearOfEra = shiftedYear - era * 400
    let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
    let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
    return era * 146_097 + dayOfEra - 719_468
  }

  /// Parses an RFC 5322 date such as `Thu, 28 May 2026 12:00:00 +0000`, leniently: the day of
  /// the week, the seconds and the zone are optional; comments and obsolete zone names (`GMT`,
  /// `EST`, …) are accepted; two-digit years follow RFC 5322's rule. Returns `nil` when no date
  /// can be read.
  static func parse(_ text: String) -> Date? {
    // Drop comments such as "(UTC)" and split into tokens.
    var cleaned = ""
    var depth = 0
    for character in text {
      if character == "(" {
        depth += 1
      } else if character == ")" {
        depth = max(0, depth - 1)
      } else if depth == 0 {
        cleaned.append(character == "," ? " " : character)
      }
    }
    var tokens = cleaned.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
    if let first = tokens.first, first.count >= 3, Int(first) == nil, monthNumber(first) == nil {
      tokens.removeFirst()  // day of week
    }
    guard tokens.count >= 4, let day = Int(tokens[0]), let month = monthNumber(tokens[1]),
      var year = Int(tokens[2])
    else { return nil }
    if tokens[2].count <= 2 {
      year += year < 50 ? 2000 : 1900
    } else if tokens[2].count == 3 {
      year += 1900
    }
    let timeParts = tokens[3].split(separator: ":").map { Int($0) }
    guard timeParts.count >= 2, timeParts.count <= 3, !timeParts.contains(nil) else { return nil }
    let hour = timeParts[0]!
    let minute = timeParts[1]!
    let second = timeParts.count == 3 ? timeParts[2]! : 0
    let zone = tokens.count > 4 ? zoneMinutes(tokens[4]) : 0
    return make(
      year: year, month: month, day: day, hour: hour, minute: minute, second: second,
      zoneMinutes: zone ?? 0)
  }

  private static func monthNumber(_ token: String) -> Int? {
    let months = [
      "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec",
    ]
    guard token.count >= 3 else { return nil }
    return months.firstIndex(of: String(token.prefix(3)).lowercased()).map { $0 + 1 }
  }

  private static func zoneMinutes(_ token: String) -> Int? {
    if let sign = token.first, sign == "+" || sign == "-", token.count == 5,
      let value = Int(token.dropFirst())
    {
      let minutes = value / 100 * 60 + value % 100
      return sign == "-" ? -minutes : minutes
    }
    let named: [String: Int] = [
      "UT": 0, "UTC": 0, "GMT": 0, "Z": 0, "EST": -300, "EDT": -240, "CST": -360, "CDT": -300,
      "MST": -420, "MDT": -360, "PST": -480, "PDT": -420, "MSK": 180,
    ]
    return named[token.uppercased()]
  }
}
