import Testing

@testable import MailContent

/// The first pass of the sanitiser: what it writes is well nested, within the depth limit and
/// proportional to the input whatever the input (which is what keeps SwiftSoup's work linear),
/// and its tree-building rules give what a browser gives on common errors.
@Suite struct HTMLNormalizerTests {
  /// Checks the first pass's output: only renamed elements (and `style`, `body`, empty
  /// comments), every end tag matching the last open start tag, never deeper than
  /// `maximumDepth`, nothing left open. Returns the deepest nesting seen, and what is wrong
  /// (`nil` when nothing is).
  static func structure(of html: String, maximumDepth: Int) -> (depth: Int, problem: String?) {
    let bytes = Array(html.utf8)
    let prefix = Array(("<" + HTMLNormalizer.prefix).utf8)
    let endPrefix = Array(("</" + HTMLNormalizer.prefix).utf8)
    func starts(_ pattern: [UInt8], at index: Int) -> Bool {
      index + pattern.count <= bytes.count && Array(bytes[index..<index + pattern.count]) == pattern
    }
    func after(_ byte: UInt8, from start: Int) -> Int {
      var index = start
      var quoted = false
      while index < bytes.count {
        if bytes[index] == UInt8(ascii: "\"") { quoted.toggle() }
        if !quoted, bytes[index] == byte { return index + 1 }
        index += 1
      }
      return bytes.count
    }
    var open: [String] = []
    var deepest = 0
    var index = 0
    while index < bytes.count {
      guard bytes[index] == UInt8(ascii: "<") else {
        index += 1
        continue
      }
      if starts(Array("<!---->".utf8), at: index) {
        index += 7
      } else if starts(Array("<style>".utf8), at: index) {
        guard open.count < maximumDepth else { return (deepest, "style beyond the limit") }
        let close = Array("</style>".utf8)
        var end = index + 7
        while end < bytes.count, !starts(close, at: end) { end += 1 }
        guard end < bytes.count else { return (deepest, "unclosed style") }
        index = end + close.count
      } else if starts(Array("<body".utf8), at: index) {
        index = after(UInt8(ascii: ">"), from: index)
      } else if starts(endPrefix, at: index) {
        let end = after(UInt8(ascii: ">"), from: index)
        let name = String(decoding: bytes[(index + endPrefix.count)..<(end - 1)], as: UTF8.self)
        guard open.popLast() == name else { return (deepest, "end tag \(name) does not match") }
        index = end
      } else if starts(prefix, at: index) {
        var nameEnd = index + prefix.count
        while nameEnd < bytes.count, bytes[nameEnd] != UInt8(ascii: " "),
          bytes[nameEnd] != UInt8(ascii: ">")
        {
          nameEnd += 1
        }
        let name = String(decoding: bytes[(index + prefix.count)..<nameEnd], as: UTF8.self)
        guard HTMLAllowList.elements.contains(name) else { return (deepest, "element \(name)") }
        open.append(name)
        deepest = max(deepest, open.count)
        guard open.count <= maximumDepth else { return (deepest, "deeper than the limit") }
        index = after(UInt8(ascii: ">"), from: index)
      } else {
        return (
          deepest,
          "markup at \(index): \(String(decoding: bytes[index...].prefix(20), as: UTF8.self))"
        )
      }
    }
    return (deepest, open.isEmpty ? nil : "\(open.count) elements left open")
  }

  // MARK: Hostile input

  @Test(arguments: HostileShape.all) func hostileShapesAreWrittenWellNestedAndProportionate(
    shape: HostileShape
  ) throws {
    let input = shape.build(3_000)
    let maximumDepth = HTMLSanitizer.defaultMaximumDepth
    let normalized = HTMLNormalizer(maximumDepth: maximumDepth).normalize(input)
    let structure = Self.structure(of: normalized.html, maximumDepth: maximumDepth)
    #expect(structure.problem == nil, "\(shape.name)")
    // Elements reopened after blocks are within a budget the size of the input; each start
    // tag adds at most its matching end tag.
    #expect(normalized.html.utf8.count <= 3 * input.utf8.count + 100, "\(shape.name)")
    #expect(normalized.depthLimitReached == (structure.depth == maximumDepth), "\(shape.name)")

    let result = sanitise(input)
    #expect(result.problems.allSatisfy { $0 == .depthLimitReached }, "\(shape.name)")
    #expect(try SanitizerOutputCheck.violations(result.html).isEmpty, "\(shape.name)")
  }

  @Test(arguments: SanitizerFixtures.all) func fixturesAreWrittenWellNested(input: String) {
    let normalized = HTMLNormalizer(maximumDepth: 8).normalize(input)
    #expect(Self.structure(of: normalized.html, maximumDepth: 8).problem == nil, "\(input)")
  }

  @Test func aFloodOfFormattingElementsStopsAtTheDepthLimit() throws {
    var input = ""
    for index in 0..<2_000 { input += "<b id=\(index)>" }
    input += "x" + String(repeating: "<a>x", count: 2_000)
    let result = sanitise(input)
    #expect(result.problems == [.depthLimitReached])
    #expect(
      result.html.components(separatedBy: "<b ").count - 1 == HTMLSanitizer.defaultMaximumDepth)
    #expect(result.html.components(separatedBy: "x").count - 1 == 2_001)
    #expect(sanitise(result.html).html == result.html)
  }

  @Test func nestingUpToTheDepthLimitIsKept() {
    let limit = HTMLSanitizer.defaultMaximumDepth
    let atLimit = String(repeating: "<div>", count: limit) + "x"
    #expect(sanitise(atLimit).problems.isEmpty)
    #expect(sanitise(atLimit).html.components(separatedBy: "<div>").count - 1 == limit)
    let beyond = String(repeating: "<div>", count: limit + 1) + "x"
    #expect(sanitise(beyond).problems == [.depthLimitReached])
    // Many elements one after another, each closed, are not nesting.
    let flat = String(repeating: "<b>x</b><font color=red>y</font><a href=#a>z</a>", count: 5_000)
    #expect(sanitise(flat).problems.isEmpty)
  }

  @Test func reopenedFormattingElementsStayWithinTheirBudget() {
    var input = "<div>"
    for index in 0..<HTMLNormalizer.maximumReopenedFormattingElements {
      input += "<b title=\"\(String(repeating: "t", count: 100))\(index)\">"
    }
    input += "</div>" + String(repeating: "<div>x</div>", count: 2_000)
    let output = HTMLNormalizer(maximumDepth: 256).normalize(input).html
    #expect(output.utf8.count <= 4 * input.utf8.count)
    // The first blocks get their bold back, as in a browser; the last ones not any more.
    #expect(output.hasPrefix("<x-div><x-b title="))
    #expect(output.hasSuffix("<x-div>x</x-div>"))
  }

  // MARK: Error recovery as in a browser

  @Test func formattingIsReopenedAfterTheBlockThatClosedIt() {
    #expect(
      sanitise("<p><font face=Arial>text</p><p>more").html
        == sanitisedDocument(
          body: "<p><font face=\"Arial\">text</font></p><p><font face=\"Arial\">more</font></p>"))
    #expect(
      sanitise("<b><i>x</b>y</i>z").html == sanitisedDocument(body: "<b><i>x</i></b><i>y</i>z"))
    // A link opened inside a link closes it.
    #expect(
      sanitise("<a href=#1>x<a href=#2>y").html
        == sanitisedDocument(body: "<a href=\"#1\">x</a><a href=\"#2\">y</a>"))
    // An end tag beyond a table cell does not close what is outside the cell.
    #expect(
      sanitise("<b><table><tr><td></b>x</td></tr></table>y</b>z").html
        == sanitisedDocument(
          body: "<b><table><tbody><tr><td>x</td></tr></tbody></table>y</b>z"))
  }

  @Test func impliedEndTagsCloseParagraphsListsAndHeadings() {
    #expect(
      sanitise("<p>a<div>b</div><p>c<p>d").html
        == sanitisedDocument(body: "<p>a</p><div>b</div><p>c</p><p>d</p>"))
    #expect(
      sanitise("<ul><li>a<li>b<ul><li>c</ul></ul><dl><dt>t<dd>d<dt>u</dl>").html
        == sanitisedDocument(
          body: "<ul><li>a</li><li>b<ul><li>c</li></ul></li></ul>"
            + "<dl><dt>t</dt><dd>d</dd><dt>u</dt></dl>"))
    #expect(
      sanitise("<h1>a<h2>b</h1>c").html == sanitisedDocument(body: "<h1>a</h1><h2>b</h2>c"))
    #expect(
      sanitise("<div><span>a</div>b</span>c").html
        == sanitisedDocument(body: "<div><span>a</span></div>bc"))
  }

  @Test func tablesGetTheirImpliedSectionsAndRows() {
    #expect(
      sanitise("<table><td>a<table><tr><td>b</table>c</table>d").html
        == sanitisedDocument(
          body: "<table><tbody><tr><td>a<table><tbody><tr><td>b</td></tr></tbody></table>c"
            + "</td></tr></tbody></table>d"))
    #expect(
      sanitise("<table><tr><td>a</table><td>stray</td><tr>b").html
        == sanitisedDocument(
          body: "<table><tbody><tr><td>a</td></tr></tbody></table>strayb"))
  }

  @Test func removedElementsEndWhereABrowserEndsThem() {
    #expect(sanitise("<button>a<button>b</button>c").html == sanitisedDocument(body: "c"))
    #expect(
      sanitise("<div><select><option>a</div>b").html == sanitisedDocument(body: "<div></div>b"))
    #expect(sanitise("<svg><g><p>out</p></g></svg>").html == sanitisedDocument(body: "<p>out</p>"))
    #expect(
      sanitise("<svg><foreignObject><p>in</p></foreignObject></svg>after").html
        == sanitisedDocument(body: "after"))
    #expect(
      sanitise("<math><![CDATA[</math><p>x]]></math>y").html == sanitisedDocument(body: "y"))
  }

  @Test func renamedElementsCannotBeWrittenBySenders() {
    #expect(
      sanitise("<x-script>alert(1)</x-script><x-img src=x onerror=alert(1)><x-b>t</x-b>").html
        == sanitisedDocument(body: "alert(1)t"))
  }

  @Test func droppedMarkupDoesNotJoinTextIntoACharacterReference() {
    #expect(sanitise("a&am<!-- -->p;b").html == sanitisedDocument(body: "a&amp;amp;b"))
    #expect(sanitise("a&amp<unknown>;b").html == sanitisedDocument(body: "a&amp;;b"))
  }

  @Test func rawTextIsKeptAsText() {
    #expect(
      sanitise("<xmp><b>&amp;</b></xmp><plaintext></plaintext><i>").html
        == sanitisedDocument(body: "&lt;b&gt;&amp;amp;&lt;/b&gt;&lt;/plaintext&gt;&lt;i&gt;"))
    #expect(
      sanitise("<style>p { color: red }</style><body><p>x").html
        == sanitisedDocument(body: "<p>x</p>", head: "<style>p{color:red}</style>"))
  }
}
