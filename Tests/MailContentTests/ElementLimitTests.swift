import Foundation
import Testing

@testable import MailContent

/// HTML with more nodes than ``HTMLSanitizer/Limits/maximumElements`` is shown as text, and the
/// first pass stops before SwiftSoup would read it (SwiftSoup's memory grows with every node).
@Suite struct ElementLimitTests {
  static func sanitizer(_ maximumElements: Int) -> HTMLSanitizer {
    HTMLSanitizer(limits: HTMLSanitizer.Limits(maximumElements: maximumElements))
  }

  @Test func theFirstPassCountsWhatItWrites() {
    let normalizer = HTMLNormalizer(maximumDepth: 256, maximumElements: 100)
    // Two elements and two runs of text.
    #expect(normalizer.normalize("<p>a<b>b</b></p>").elements == 4)
    // Dropped elements are not counted; runs of text they separated join into one node...
    #expect(normalizer.normalize("<zz>a</zz>b<zz>c").elements == 1)
    // ...unless an empty comment keeps them apart: a node, and the run after it another.
    #expect(normalizer.normalize("<zz>a&amp;</zz>b").elements == 3)
    // Void elements, `style` and `body` count too.
    #expect(normalizer.normalize("<body><style>p{}</style><br><img src=cid:a>").elements == 4)
  }

  @Test func flatElementsOverTheLimitAreShownAsText() {
    let input = String(repeating: "<a href=\"https://e.example/\">x</a>", count: 20)
    let normalized = HTMLNormalizer(maximumDepth: 256, maximumElements: 25).normalize(input)
    #expect(normalized.elementLimitReached)
    #expect(normalized.html.isEmpty)
    // The pass stopped at the limit rather than reading the rest.
    #expect(normalized.elements == 26)

    let result = Self.sanitizer(25).sanitize(input)
    #expect(result.problems == [.tooManyElements])
    #expect(
      result.html
        == sanitisedDocument(
          body: "<div style=\"white-space:pre-wrap\">\(String(repeating: "x", count: 20))</div>"))
    #expect(result.blockedRemoteImages == 0)
  }

  @Test func theFallbackTextIsShownWhenGiven() {
    let input = String(repeating: "<i>t</i>", count: 30)
    let result = Self.sanitizer(10).sanitize(input, fallbackText: "<plain & simple>")
    #expect(result.problems == [.tooManyElements])
    #expect(result.html.contains("&lt;plain &amp; simple&gt;"))
    #expect(!result.html.contains("tttt"))
  }

  @Test func htmlAtTheLimitIsSanitisedAsUsual() {
    let input = String(repeating: "<b>x</b>", count: 10)
    let normalized = HTMLNormalizer(maximumDepth: 256, maximumElements: 20).normalize(input)
    #expect(normalized.elements == 20)
    #expect(!normalized.elementLimitReached)
    let result = Self.sanitizer(20).sanitize(input)
    #expect(result.problems.isEmpty)
    #expect(result.html == sanitisedDocument(body: input))
  }

  /// Text kept apart by empty comments makes as many nodes as elements do.
  @Test func runsOfTextCountAsNodes() {
    let input = String(repeating: "x&amp;<zz>", count: 40)
    #expect(Self.sanitizer(50).sanitize(input).problems == [.tooManyElements])
    #expect(Self.sanitizer(200).sanitize(input).problems.isEmpty)
  }

  /// Ordinary newsletters stay far below the default limit.
  @Test func aLargeNewsletterIsFarBelowTheDefaultLimit() {
    let html = SanitizerMeasurementTests.newsletter(bytes: 1_024 * 1_024)
    let normalized = HTMLNormalizer(
      maximumDepth: HTMLSanitizer.defaultMaximumDepth,
      maximumElements: HTMLSanitizer.defaultMaximumElements
    ).normalize(html)
    #expect(!normalized.elementLimitReached)
    // Under a tenth of the limit (and one of 5 MB, under half of it).
    #expect(
      normalized.elements * 10 < HTMLSanitizer.defaultMaximumElements, "\(normalized.elements)")
  }
}
