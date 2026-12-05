import Foundation
import Testing

@testable import MailContent

/// HTML with more nodes than ``HTMLSanitizer/Limits/maximumNodes`` is shown as text, and the
/// first pass stops before SwiftSoup would read it (SwiftSoup's memory grows with every node).
@Suite struct NodeLimitTests {
  static func sanitizer(_ maximumNodes: Int) -> HTMLSanitizer {
    HTMLSanitizer(limits: HTMLSanitizer.Limits(maximumNodes: maximumNodes))
  }

  @Test func theFirstPassCountsWhatItWrites() {
    let normalizer = HTMLNormalizer(maximumDepth: 256, maximumNodes: 100)
    // Two elements and two runs of text.
    #expect(normalizer.normalize("<p>a<b>b</b></p>").nodes == 4)
    // Dropped elements are not counted; runs of text they separated join into one node...
    #expect(normalizer.normalize("<zz>a</zz>b<zz>c").nodes == 1)
    // ...unless an empty comment keeps them apart: a node, and the run after it another.
    #expect(normalizer.normalize("<zz>a&amp;</zz>b").nodes == 3)
    // Void elements, `style` and `body` count too, and so does each attribute kept.
    #expect(normalizer.normalize("<body><style>p{}</style><br><img src=cid:a>").nodes == 5)
    #expect(normalizer.normalize("<p class=a onclick=b id=c CLASS=d>x").nodes == 4)
    #expect(normalizer.normalize("<body dir=rtl lang=en>").nodes == 3)
  }

  /// A formatting element reopened after a block closed it is written again, attributes too.
  @Test func reopenedFormattingElementsCountAgain() {
    let normalizer = HTMLNormalizer(maximumDepth: 256, maximumNodes: 100)
    let normalized = normalizer.normalize("<p><b class=a>x</p>y")
    #expect(normalized.html.components(separatedBy: "<x-b class=\"a\">").count == 3)
    // The paragraph, the bold element and its attribute twice, two runs of text.
    #expect(normalized.nodes == 7)
  }

  /// Attributes cost memory as elements do: many on few elements reach the limit too.
  @Test func attributesCountTowardsTheLimit() {
    let cell =
      "<td abbr=1 bgcolor=1 colspan=1 headers=1 height=1 nowrap=1 rowspan=1 scope=1 valign=1 "
      + "width=1 align=1 class=1 dir=1 id=1 lang=1 title=1>"
    let input = "<table><tr>" + String(repeating: cell, count: 20)
    // 20 cells and 3 elements around them, 16 attributes each.
    #expect(HTMLNormalizer(maximumDepth: 256).normalize(input).nodes == 23 + 20 * 16)
    let normalized = HTMLNormalizer(maximumDepth: 256, maximumNodes: 100).normalize(input)
    #expect(normalized.nodeLimitReached)
    #expect(normalized.html.isEmpty)
    #expect(Self.sanitizer(100).sanitize(input).problems == [.tooManyNodes])
    #expect(Self.sanitizer(343).sanitize(input).problems.isEmpty)
  }

  @Test func flatElementsOverTheLimitAreShownAsText() {
    let input = String(repeating: "<a href=\"https://e.example/\">x</a>", count: 20)
    let normalized = HTMLNormalizer(maximumDepth: 256, maximumNodes: 25).normalize(input)
    #expect(normalized.nodeLimitReached)
    #expect(normalized.html.isEmpty)
    // The pass stopped at the limit rather than reading the rest.
    #expect(normalized.nodes == 26)

    let result = Self.sanitizer(25).sanitize(input)
    #expect(result.problems == [.tooManyNodes])
    #expect(
      result.html
        == sanitisedDocument(
          body: "<div style=\"white-space:pre-wrap\">\(String(repeating: "x", count: 20))</div>"))
    #expect(result.blockedRemoteImages == 0)
  }

  @Test func theFallbackTextIsShownWhenGiven() {
    let input = String(repeating: "<i>t</i>", count: 30)
    let result = Self.sanitizer(10).sanitize(input, fallbackText: "<plain & simple>")
    #expect(result.problems == [.tooManyNodes])
    #expect(result.html.contains("&lt;plain &amp; simple&gt;"))
    #expect(!result.html.contains("tttt"))
  }

  @Test func htmlAtTheLimitIsSanitisedAsUsual() {
    let input = String(repeating: "<b>x</b>", count: 10)
    let normalized = HTMLNormalizer(maximumDepth: 256, maximumNodes: 20).normalize(input)
    #expect(normalized.nodes == 20)
    #expect(!normalized.nodeLimitReached)
    let result = Self.sanitizer(20).sanitize(input)
    #expect(result.problems.isEmpty)
    #expect(result.html == sanitisedDocument(body: input))
  }

  /// Text kept apart by empty comments makes as many nodes as elements do.
  @Test func runsOfTextCountAsNodes() {
    let input = String(repeating: "x&amp;<zz>", count: 40)
    #expect(Self.sanitizer(50).sanitize(input).problems == [.tooManyNodes])
    #expect(Self.sanitizer(200).sanitize(input).problems.isEmpty)
  }

  /// Ordinary newsletters stay far below the default limit.
  @Test func aLargeNewsletterIsFarBelowTheDefaultLimit() {
    let html = SanitizerMeasurementTests.newsletter(bytes: 1_024 * 1_024)
    let normalized = HTMLNormalizer(
      maximumDepth: HTMLSanitizer.defaultMaximumDepth,
      maximumNodes: HTMLSanitizer.defaultMaximumNodes
    ).normalize(html)
    #expect(!normalized.nodeLimitReached)
    // Under a tenth of the limit: one as dense stays under it up to the 10 MB input limit.
    #expect(
      normalized.nodes * 10 < HTMLSanitizer.defaultMaximumNodes, "\(normalized.nodes)")
  }

  /// A style sheet or `style` attribute too long to read is dropped, the rest kept.
  @Test func styleTooLongIsDropped() {
    let limits = HTMLSanitizer.Limits(maximumStyleBytes: 20)
    let sanitizer = HTMLSanitizer(limits: limits)
    let short = sanitizer.sanitize("<style>p{color:red}</style><p style=\"color:red\">x</p>")
    #expect(short.problems.isEmpty)
    #expect(short.html.contains("p{color:red}"))
    #expect(short.html.contains("<p style=\"color:red\">x</p>"))

    let long = String(repeating: "color:red;", count: 3)
    let sheet = sanitizer.sanitize("<style>p{\(long)}</style><p>x</p>")
    #expect(sheet.problems == [.styleTooLarge])
    #expect(!sheet.html.contains("<style"))
    let attribute = sanitizer.sanitize("<p style=\"\(long)\" title=t>x</p>")
    #expect(attribute.problems == [.styleTooLarge])
    #expect(attribute.html.contains("<p title=\"t\">x</p>"))
  }
}
