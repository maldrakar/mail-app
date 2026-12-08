import Foundation
import MailTrace
import Testing

struct MeasurementLineTests {
  /// The form the store measurement writes (`MeasurementReport.jsonLines` in
  /// Sources/MailMeasurementSupport/MeasurementReport.swift), as it was before it used
  /// ``MeasurementLine``, copied as it is: the reference the lines must equal byte for byte.
  static func reference(_ name: String, _ value: Double, _ unit: String) -> String {
    let formatted =
      value >= 10_000 || value == value.rounded()
      ? String(Int(value.rounded()))
      : String(format: "%.3f", value)
    return "{\"name\":\"\(name)\",\"value\":\(formatted),\"unit\":\"\(unit)\"}"
  }

  @Test func aLineIsTheStoreMeasurementsForm() {
    #expect(
      MeasurementLine(name: "store.c100000.first_page.p95", value: 1.9, unit: "ms").json
        == #"{"name":"store.c100000.first_page.p95","value":1.900,"unit":"ms"}"#)
    #expect(
      MeasurementLine(name: "store.c100000.messages", value: 100_000, unit: "count").json
        == #"{"name":"store.c100000.messages","value":100000,"unit":"count"}"#)
  }

  @Test(arguments: [
    0, -0.0, 1, 1.5, 1.9, 0.0004, 0.0005, 0.0015, 0.1234567, 2.0005, 999.9995, 9_999.9994,
    9_999.9996, 10_000, 10_000.4, 10_000.5, 12_345.678, 1e9 + 0.25, -1.25, -12_345.5,
    -10_000.5, 123_456_789_012, Double.pi, 1.0 / 3.0,
  ])
  func valuesAreWrittenAsTheStoreMeasurementWritesThem(value: Double) {
    let line = MeasurementLine(name: "x.y", value: value, unit: "ms")
    #expect(line.json == Self.reference("x.y", value, "ms"))
  }

  @Test func manyGeneratedValuesAreWrittenAsTheStoreMeasurementWritesThem() {
    // Values around the rounding of three decimals and around 10,000, from a fixed sequence.
    var state: UInt64 = 0x9E37_79B9_7F4A_7C15
    for _ in 0..<20_000 {
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      let scale = [1.0, 10, 1_000, 10_000, 1_000_000][Int(state >> 61) % 5]
      let value = Double(state >> 11) / Double(1 << 53) * scale
      #expect(MeasurementLine.format(value) == Self.format(value), "\(value)")
    }
  }

  @Test func valuesTheStoreMeasurementCannotWriteDoNotStop() {
    #expect(MeasurementLine.format(.nan) == "nan")
    #expect(MeasurementLine.format(.infinity) == "inf")
    #expect(MeasurementLine.format(1e19) == "10000000000000000000.000")
  }

  static func format(_ value: Double) -> String {
    let json = reference("", value, "")
    return String(json.dropFirst(#"{"name":"","value":"#.count).dropLast(#","unit":""}"#.count))
  }
}
