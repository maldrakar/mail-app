// Foundation only for `String(format:)`: three decimals exactly as the C library prints them, on
// macOS and Linux alike.
import Foundation

/// One measured number as the measurements write it: a JSON object on one line,
/// `{"name":"store.c100000.first_page.p95","value":1.9,"unit":"ms"}`.
///
/// The form every opt-in measurement appends to `MAIL_MEASURE_OUTPUT`, byte for byte what the
/// store measurement has written so far. The name and the unit are written as they are, without
/// escaping: they are dotted identifiers and units (`ms`, `count`, `bytes`), never text from
/// mail, and must not contain `"`, `\` or control characters.
public struct MeasurementLine: Hashable, Sendable {
  public var name: String
  public var value: Double
  public var unit: String

  public init(name: String, value: Double, unit: String) {
    self.name = name
    self.value = value
    self.unit = unit
  }

  /// The JSON object, without a line break.
  public var json: String {
    "{\"name\":\"\(name)\",\"value\":\(Self.format(value)),\"unit\":\"\(unit)\"}"
  }

  /// A number as the lines write it: a whole number for a count or a value of 10,000 or more,
  /// otherwise three decimals (`1.900`).
  ///
  /// A value outside `Int`'s range (or not finite) is written with three decimals (`nan` and
  /// `inf` are not JSON; measurements do not produce them).
  public static func format(_ value: Double) -> String {
    if value >= 10_000 || value == value.rounded(), let whole = Int(exactly: value.rounded()) {
      return String(whole)
    }
    return String(format: "%.3f", value)
  }
}
