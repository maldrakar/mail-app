import Foundation
import MailMeasurementSupport
import Testing

@testable import MailContent

/// How long sanitising takes on newsletter-like HTML of 1 MB and 5 MB (0021's open point on
/// SwiftSoup's speed), and on hostile shapes (``HostileShape``) at the repetition counts in
/// `MAIL_SANITIZER_MEASURE_COUNTS` (by default the largest within the input limit and half of it). A
/// measurement, not a check: it runs only when asked for, in a release build, and prints its
/// numbers.
///
///     MAIL_SANITIZER_MEASURE=1 swift test -c release -Xswiftc -enable-testing \
///       --filter SanitizerMeasurementTests
///
/// When `MAIL_MEASURE_OUTPUT` names a file, every number is also appended to it as one JSON
/// object per line, its name starting with `sanitizer.`: `sanitizer.newsletter.mb1.median` and
/// `.p95` (ms, of the five runs; `mb5` likewise), `sanitizer.hostile.<shape>.x<repetitions>` (ms,
/// one run; the shape's name in lower case with `_` between words), and for ``peakMemory()``
/// `sanitizer.memory.<shape>.size_<size>[.limit_<limit>].` followed by `peak_memory`,
/// `peak_memory.before` (MB), `nodes` (count) and `bytes_per_node` (bytes).
@Suite(
  .enabled(if: ProcessInfo.processInfo.environment["MAIL_SANITIZER_MEASURE"] == "1"), .serialized)
struct SanitizerMeasurementTests {
  /// A newsletter's head: a style sheet with resets, classes and a media query.
  static let head = """
    <head><meta http-equiv="Content-Type" content="text/html; charset=utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1"><title>Weekly news</title>
    <style type="text/css">
    body, table, td, a { -webkit-text-size-adjust: 100%; -ms-text-size-adjust: 100%; }
    table, td { mso-table-lspace: 0pt; mso-table-rspace: 0pt; border-collapse: collapse; }
    img { border: 0; height: auto; line-height: 100%; outline: none; text-decoration: none; }
    .wrapper { width: 100%; background-color: #f4f4f4; }
    .content { max-width: 600px; margin: 0 auto; font-family: Helvetica, Arial, sans-serif; }
    .button a { display: inline-block; padding: 12px 24px; border-radius: 4px; color: #fff; }
    .footer p { font-size: 12px; color: #999999; line-height: 18px; }
    @media screen and (max-width: 600px) {
      .content { width: 100% !important; } .column { display: block !important; width: 100%; }
      .hide-mobile { display: none !important; max-height: 0; overflow: hidden; }
    }
    </style></head>
    """

  /// One article: nested layout tables, inline styles, a remote image, links, text.
  static func article(_ index: Int) -> String {
    """
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" \
    class="content"><tr><td class="column" valign="top" style="padding: 20px 24px; \
    background-color: #ffffff; border-bottom: 1px solid #e5e5e5;">
    <a href="https://news.example.com/articles/\(index)?utm_source=newsletter&amp;utm_medium=email">\
    <img src="https://img.example.com/articles/\(index)/hero.jpg" width="552" height="276" \
    alt="Article \(index)" style="display: block; width: 100%; max-width: 552px; height: auto;"></a>
    <h2 style="font-family: Georgia, 'Times New Roman', serif; font-size: 22px; line-height: 28px; \
    color: #222222; margin: 16px 0 8px;">Headline number \(index): something happened today</h2>
    <p style="font-size: 15px; line-height: 22px; color: #444444; margin: 0 0 12px;">Lorem ipsum \
    dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor incididunt ut labore et \
    dolore magna aliqua. Ut enim ad minim veniam, quis nostrud exercitation ullamco laboris nisi \
    ut aliquip ex ea commodo consequat &mdash; &laquo;quoted&raquo; &amp; more.</p>
    <table cellpadding="0" cellspacing="0" border="0" class="button"><tr><td bgcolor="#0066cc" \
    style="border-radius: 4px;"><a href="https://news.example.com/r/\(index)" target="_blank" \
    style="color: #ffffff; text-decoration: none; font-weight: bold;">Read more</a></td></tr>\
    </table><img src="https://track.example.com/open/\(index).gif" width="1" height="1" alt="">
    </td></tr></table>

    """
  }

  static func newsletter(bytes: Int) -> String {
    var body = ""
    var index = 0
    while body.utf8.count < bytes {
      body += article(index)
      index += 1
    }
    return "<!DOCTYPE html><html>" + head + "<body bgcolor=\"#f4f4f4\"><div class=\"wrapper\">"
      + body + "</div></body></html>"
  }

  /// A shape's name as part of a JSON line's name: lower case, `_` between words.
  static func slug(_ name: String) -> String {
    String(name.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "_" })
  }

  @Test(arguments: [1, 5]) func sanitiseNewsletter(megabytes: Int) throws {
    let html = Self.newsletter(bytes: megabytes * 1_024 * 1_024)
    let clock = ContinuousClock()
    var times: [Duration] = []
    var result: SanitizedHTML?
    for _ in 0..<5 {
      times.append(clock.measure { result = HTMLSanitizer().sanitize(html) })
    }
    times.sort()
    print(
      "sanitise \(html.utf8.count) bytes: median \(times[2]), min \(times[0]), max \(times[4]); "
        + "output \(result?.html.utf8.count ?? 0) bytes, "
        + "\(result?.blockedRemoteImages ?? 0) remote images blocked")
    #expect(result?.problems.isEmpty == true)
    var report = MeasurementReport(prefix: "sanitizer")
    report.timing("newsletter.mb\(megabytes)", times)
    try report.appendToRequestedOutput()
  }

  /// The repetition counts the hostile shapes are measured at: `MAIL_SANITIZER_MEASURE_COUNTS`, a
  /// comma-separated list of counts, in which `max` stands for the largest count within the
  /// input size limit and `max/N` for that divided by `N`. By default `max/2` and `max`, so that
  /// the two times show whether doubling the input doubles the time.
  static var counts: [String] {
    let list = ProcessInfo.processInfo.environment["MAIL_SANITIZER_MEASURE_COUNTS"] ?? "max/2,max"
    return list.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
  }

  static func repetitions(_ count: String, of shape: HostileShape) -> Int? {
    guard count.hasPrefix("max") else { return Int(count) }
    let largest = shape.largestCount(within: HTMLSanitizer.defaultMaximumInputBytes)
    guard let divisor = Int(count.dropFirst("max/".count)) else { return largest }
    return largest / divisor
  }

  @Test(arguments: HostileShape.all) func sanitiseHostileShape(shape: HostileShape) throws {
    var report = MeasurementReport(prefix: "sanitizer.hostile.\(Self.slug(shape.name))")
    for count in Self.counts {
      guard let repetitions = Self.repetitions(count, of: shape) else { continue }
      let html = shape.build(repetitions)
      var result: SanitizedHTML?
      let time = ContinuousClock().measure { result = HTMLSanitizer().sanitize(html) }
      print(
        "\(shape.name) x\(repetitions) (\(html.utf8.count) bytes): \(time); "
          + "output \(result?.html.utf8.count ?? 0) bytes, problems \(result?.problems ?? [])")
      #expect(
        result?.problems.allSatisfy { $0 == .depthLimitReached || $0 == .tooManyNodes } == true)
      report.value("x\(repetitions)", time.milliseconds, unit: "ms")
    }
    try report.appendToRequestedOutput()
  }

  /// The peak memory of sanitising one input, for choosing ``HTMLSanitizer/defaultMaximumNodes``.
  /// `MAIL_SANITIZER_MEASURE_MEMORY` names the input as `shape:size`, `size` a count for the
  /// shapes of ``memoryShapes`` that repeat elements, kilobytes for those that fill a style sheet
  /// or an attribute, megabytes for `newsletter`; `MAIL_SANITIZER_MEASURE_LIMIT` is the node
  /// limit (none by default). The process's peak resident size is a high-water mark, so run one
  /// input per process.
  @Test func peakMemory() throws {
    let environment = ProcessInfo.processInfo.environment
    guard let input = environment["MAIL_SANITIZER_MEASURE_MEMORY"] else { return }
    let parts = input.split(separator: ":")
    let size = Int(parts.last ?? "") ?? 0
    let shape = String(parts.first ?? "")
    let html = try #require(Self.memoryShape(shape, size: size), "unknown shape \(shape)")
    let limit = environment["MAIL_SANITIZER_MEASURE_LIMIT"].flatMap { Int($0) } ?? Int.max
    let nodes = HTMLNormalizer(maximumDepth: HTMLSanitizer.defaultMaximumDepth)
      .normalize(html).nodes
    let before = PeakMemory.residentBytes()
    let result = HTMLSanitizer(limits: HTMLSanitizer.Limits(maximumNodes: limit))
      .sanitize(html)
    let after = PeakMemory.residentBytes()
    print(
      "\(input) (\(html.utf8.count) bytes, \(nodes) nodes), limit \(limit): peak "
        + "\(after / 1_048_576) MB (\(before / 1_048_576) MB before), "
        + "\((after - before) / max(nodes, 1)) bytes per node; problems \(result.problems)")
    let limitPart = limit == Int.max ? "" : ".limit_\(limit)"
    var report = MeasurementReport(
      prefix: "sanitizer.memory.\(Self.slug(shape)).size_\(size)\(limitPart)")
    report.value("peak_memory", Double(after) / 1_048_576, unit: "MB")
    report.value("peak_memory.before", Double(before) / 1_048_576, unit: "MB")
    report.value("nodes", Double(nodes), unit: "count")
    report.value("bytes_per_node", Double((after - before) / max(nodes, 1)), unit: "bytes")
    try report.appendToRequestedOutput()
  }

  /// `piece` repeated to fill `kilobytes` between `prefix` and `suffix`.
  static func filled(_ prefix: String, _ piece: String, _ suffix: String, kilobytes: Int)
    -> String
  {
    prefix + String(repeating: piece, count: kilobytes * 1_024 / piece.utf8.count) + suffix
  }

  /// An input `peakMemory` measures.
  static func memoryShape(_ shape: String, size: Int) -> String? {
    switch shape {
    case "newsletter": return newsletter(bytes: size * 1_024 * 1_024)
    // Repeated elements: the size is a count.
    case "flat-links": return String(repeating: "<a>", count: size)
    case "text-runs": return String(repeating: "x<zz>", count: size)
    case "split-text-runs": return String(repeating: "x&amp;<zz>", count: size)
    case "attribute-cells":
      let cell =
        "<td abbr=1 bgcolor=1 colspan=1 headers=1 height=1 nowrap=1 rowspan=1 scope=1 valign=1 "
        + "width=1 align=1 class=1 dir=1 id=1 lang=1 title=1>"
      return "<table><tr>" + String(repeating: cell, count: size)
    case "styled-runs":
      return String(repeating: "<b style=\"color:red;margin:0 1px\">x</b>", count: size)
    case "reopened-fonts":
      return String(repeating: "<font face=a color=b size=1 class=c id=d title=e>", count: 16)
        + String(repeating: "<p>x", count: size)
    case "runs-then-style":
      // Nodes, then the longest style attribute read, at the end of the document.
      return String(repeating: "x&amp;<zz>", count: size)
        + filled("<p style=\"", ",", "\">x", kilobytes: 255)
    // Filled to a size in kilobytes.
    case "style-commas": return filled("<style>", ",", "</style>x", kilobytes: size)
    case "style-blocks": return filled("<style>", "{a}", "</style>x", kilobytes: size)
    case "style-rules": return filled("<style>", "a{color:red}", "</style>x", kilobytes: size)
    case "style-functions": return filled("<style>", "a(b)", "</style>x", kilobytes: size)
    case "style-attribute-commas": return filled("<p style=\"", ",", "\">x", kilobytes: size)
    case "style-attribute-declarations":
      return filled("<p style=\"", "color:red;", "\">x", kilobytes: size)
    case "long-attribute": return filled("<p title=\"", "x", "\">x", kilobytes: size)
    case "long-text": return filled("<p>", "x", "", kilobytes: size)
    default: return nil
    }
  }
}

/// An input shape that makes an HTML tree builder do more than linear work if nothing bounds it:
/// many elements kept open at once, which later tokens search through or rebuild. The first two
/// are the shapes that took SwiftSoup alone 146 s (40,000 repetitions, 469 KB) and 12.5 s
/// (140 KB).
struct HostileShape: Sendable, CustomTestStringConvertible {
  let name: String
  let build: @Sendable (Int) -> String

  var testDescription: String { name }

  /// The largest repetition count whose input is at most `bytes` long.
  func largestCount(within bytes: Int) -> Int {
    let sample = 1_000
    let perRepetition = Double(build(sample).utf8.count) / Double(sample)
    var count = Int(Double(bytes) / perRepetition)
    while build(count).utf8.count > bytes { count = count * 99 / 100 }
    return count
  }

  static func repeated(_ count: Int, _ piece: (Int) -> String) -> String {
    var text = ""
    for index in 0..<count { text += piece(index) }
    return text
  }

  static let all: [HostileShape] = [
    HostileShape(name: "formatting elements with attributes") {
      repeated($0) { "<b id=\($0)>" } + "x"
    },
    HostileShape(name: "misnested formatting elements") {
      String(repeating: "<i>", count: $0) + String(repeating: "<a>x", count: $0)
    },
    HostileShape(name: "font elements with attributes") {
      repeated($0) { "<font face=f\($0)>" } + "x"
    },
    HostileShape(name: "formatting rebuilt in every block") {
      "<div>" + repeated(100) { "<b id=\($0)>" } + "</div>"
        + String(repeating: "<div>x</div>", count: $0)
    },
    HostileShape(name: "formatting kept open behind table cells") {
      repeated($0) { "<b id=\($0)><table><tr><td></b></td></tr></table>" } + "x"
    },
    HostileShape(name: "formatting around blocks closed out of order") {
      String(repeating: "<b><div>", count: $0) + String(repeating: "</b>", count: $0)
    },
    HostileShape(name: "nested links") {
      repeated($0) { "<a href=#\($0)>x" }
    },
    HostileShape(name: "unmatched end tags under open elements") {
      String(repeating: "<span>", count: $0) + String(repeating: "</x>", count: $0)
    },
    HostileShape(name: "block end tags under open elements") {
      String(repeating: "<span>", count: $0) + String(repeating: "</div>", count: $0)
    },
    HostileShape(name: "paragraph end tags under open blocks") {
      String(repeating: "<div>", count: $0) + String(repeating: "</p>", count: $0)
    },
    HostileShape(name: "list items under open elements") {
      String(repeating: "<span>", count: $0) + String(repeating: "<li>", count: $0)
    },
    HostileShape(name: "open paragraphs") { String(repeating: "<p>x", count: $0) },
    HostileShape(name: "open list items") { "<ul>" + String(repeating: "<li>x", count: $0) },
    HostileShape(name: "open table cells") {
      "<table><tr>" + String(repeating: "<td>x", count: $0)
    },
    HostileShape(name: "nested tables") {
      String(repeating: "<table><tr><td>", count: $0) + "x"
    },
    HostileShape(name: "foster-parented elements in a table") {
      "<table>" + String(repeating: "<span>x", count: $0)
    },
    HostileShape(name: "forms") { String(repeating: "<form>x", count: $0) },
    HostileShape(name: "selects") { String(repeating: "<select>x", count: $0) },
    HostileShape(name: "templates") { String(repeating: "<template>x", count: $0) },
    // The most the first pass writes per input byte: 3.67 for a flood of links, 5.5 for
    // formatting elements reopened in each new paragraph.
    HostileShape(name: "links") { String(repeating: "<a>", count: $0) },
    HostileShape(name: "formatting reopened in every paragraph") {
      String(repeating: "<a><b><p>", count: $0)
    },
  ]
}
