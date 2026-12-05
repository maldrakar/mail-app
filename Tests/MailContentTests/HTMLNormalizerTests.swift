import SwiftSoup
import Testing

@testable import MailContent

/// The first pass of the sanitiser: what it writes is well nested, within the depth limit and
/// proportional to the input whatever the input (which is what keeps SwiftSoup's work linear),
/// and its tree-building rules give what a browser gives on common errors.
@Suite struct HTMLNormalizerTests {
  /// Checks the first pass's output: only renamed elements (and `style`, `body`, empty
  /// comments), every end tag matching the last open start tag, never deeper than
  /// `maximumDepth`, nothing left open, no `<` in text. Returns the deepest nesting seen, every
  /// element written with its depth (in order), and what is wrong (`nil` when nothing is).
  static func structure(of html: String, maximumDepth: Int) -> (
    depth: Int, elements: [String], problem: String?
  ) {
    var elements: [String] = []
    let (depth, problem) = structure(of: html, maximumDepth: maximumDepth, into: &elements)
    return (depth, elements, problem)
  }

  private static func structure(of html: String, maximumDepth: Int, into elements: inout [String])
    -> (depth: Int, problem: String?)
  {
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
        // The first end tag a parser would take as the style's end must be the one written.
        var end = index + 7
        while end + 8 <= bytes.count {
          let candidate = String(decoding: bytes[end..<end + 8], as: UTF8.self).lowercased()
          if candidate.hasPrefix("</style"),
            [" ", "\t", "\n", "\r", "\u{0C}", "/", ">"].contains(candidate.last)
          {
            break
          }
          end += 1
        }
        guard starts(Array("</style>".utf8), at: end) else { return (deepest, "style end") }
        index = end + 8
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
        elements.append("\(open.count) \(name)")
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

  /// The elements of SwiftSoup's reading of the first pass's output, each with its depth among
  /// them, in document order: the same list as ``structure(of:maximumDepth:)`` gives when
  /// SwiftSoup reads the output exactly as the first pass wrote it.
  static func parsedElements(of html: String) throws -> [String] {
    var elements: [String] = []
    var stack: [(Element, Int)] = try SwiftSoup.parseHTML(html).children().array().reversed()
      .map { ($0, 0) }
    while let (element, depth) = stack.popLast() {
      let name = element.tagNameNormal()
      var childDepth = depth
      if name.hasPrefix(HTMLNormalizer.prefix) {
        elements.append("\(depth) \(name.dropFirst(HTMLNormalizer.prefix.count))")
        childDepth += 1
      }
      stack += element.children().array().reversed().map { ($0, childDepth) }
    }
    return elements
  }

  /// The most steps the first pass may take per input byte, and the most bytes the first pass
  /// and the whole sanitiser may write per input byte, whatever the input. Measured worst
  /// cases, among the hostile shapes and floods of every formatting element with every block:
  /// 3.9 steps per byte (`<a><b><p>` repeated); the first pass writes 5.5 bytes per byte for
  /// formatting elements reopened in each new paragraph (`<b><p>` or `<a><b><p>` repeated:
  /// every element gets the normaliser's prefix and an end tag, and the formatting elements are
  /// opened again in each paragraph), 3.67 for a flood of `<a>` or `<a><p>`, 3.0 for one of
  /// `<p>`; the sanitiser writes at most 3.5.
  static let stepsPerByte = 4
  static let normalizedBytesPerByte = 6
  static let sanitisedBytesPerByte = 4

  /// The guard against work more than linear in the input, without timing anything: for every
  /// hostile shape, at a size where quadratic work would be hundreds of steps per byte, the
  /// first pass's steps and output, and the sanitiser's output, stay within a constant per
  /// input byte, and the cost per byte does not grow from a quarter of that size. What the first
  /// pass writes is well nested and at most the depth limit deep, so that SwiftSoup reads it with
  /// constant work per tag (every end tag closes the current element; nothing it holds is a
  /// formatting element it would reopen).
  @Test(arguments: HostileShape.all) func workStaysProportionalToTheInput(shape: HostileShape)
    throws
  {
    let maximumDepth = HTMLSanitizer.defaultMaximumDepth
    var costs: [Double] = []
    for count in [2_000, 8_000] {
      let input = shape.build(count)
      let bytes = input.utf8.count
      let normalized = HTMLNormalizer(maximumDepth: maximumDepth).normalize(input)
      let label = "\(shape.name) x\(count): \(normalized.steps) steps for \(bytes) bytes"
      #expect(normalized.steps <= Self.stepsPerByte * bytes + 100, "\(label)")
      #expect(
        normalized.html.utf8.count <= Self.normalizedBytesPerByte * bytes + 100, "\(label)")
      let structure = Self.structure(of: normalized.html, maximumDepth: maximumDepth)
      #expect(structure.problem == nil, "\(label)")
      #expect(normalized.depthLimitReached == (structure.depth == maximumDepth), "\(label)")
      costs.append(Double(normalized.steps) / Double(bytes))

      let result = sanitise(input)
      #expect(
        result.html.utf8.count <= Self.sanitisedBytesPerByte * bytes + 200,
        "\(label): \(result.html.utf8.count) bytes written")
      #expect(result.problems.allSatisfy { $0 == .depthLimitReached }, "\(label)")
      #expect(try SanitizerOutputCheck.violations(result.html).isEmpty, "\(label)")
    }
    #expect(costs[1] <= costs[0] * 1.25 + 0.1, "\(shape.name): steps per byte \(costs)")
  }

  @Test(arguments: SanitizerFixtures.all) func fixturesAreWrittenWellNested(input: String) throws {
    let normalized = HTMLNormalizer(maximumDepth: 8).normalize(input)
    let structure = Self.structure(of: normalized.html, maximumDepth: 8)
    #expect(structure.problem == nil, "\(input)")
    #expect(try Self.parsedElements(of: normalized.html) == structure.elements, "\(input)")
  }

  /// Random sequences of the markup that tokenisers disagree about: whatever the first pass
  /// reads, SwiftSoup reads its output as the tree it wrote, and the sanitiser's output is safe
  /// and does not change when sanitised again.
  @Test func randomMarkupIsWrittenAsItIsRead() throws {
    let pieces = [
      "<b>", "</b>", "<i id=\"a\">", "</i>", "<a href=\"https://e.com/?a=1&amp;b\">", "</a>",
      "<p>", "</p>", "<div title='x\"y'>", "</div>", "<table>", "<tr>", "<td>", "</td>",
      "</table>", "<li>", "<ul>", "</ul>", "<h1>", "</h2>", "<font color=red>", "</font>",
      "<span class=c", ">", "/>", "<br>", "</br>", "<img src=cid:a alt=\"<b>\">",
      "<img src=https://t.example/a.png>", "<style>", "</style>", "</STYLE ", "<script>",
      "</script>", "<textarea>", "</textarea>", "<title>", "</title>", "<xmp>", "</xmp>",
      "<noscript>", "</noscript>", "<svg>", "</svg>", "<math>", "<mtext>", "<foreignObject>",
      "<![CDATA[", "]]>", "<!--", "-->", "--!>", "<!doctype html>", "<?xml?>", "<x-b>", "</x-b>",
      "<x-script>", "<select>", "<option>", "<button>", "<template>", "</template>",
      "<plaintext>", "&amp;", "&lt;", "&", "amp;", "&#x3c;", "&#0;", "\u{0}", "<", ">", "\"",
      "'", "=", " ", "text", "Привет", "<o:p>", "</o:p>", "<body bgcolor=red>", "</body>",
      "<html>", "<head>", "</head>", "<caption>", "<col>", "<colgroup>", "<tbody>", "<th>",
      "<dd>", "<dt>", "<center>", "<pre>\n", "<p style='color:red'>", "<a name=x>",
    ]
    var generator = SeededGenerator(seed: 0x5EED)
    for round in 0..<400 {
      var input = ""
      for _ in 0..<Int.random(in: 1...60, using: &generator) {
        input += pieces.randomElement(using: &generator)!
      }
      let normalized = HTMLNormalizer(maximumDepth: 8).normalize(input)
      let structure = Self.structure(of: normalized.html, maximumDepth: 8)
      #expect(structure.problem == nil, "\(round): \(input)")
      #expect(
        try Self.parsedElements(of: normalized.html) == structure.elements, "\(round): \(input)")
      for policy in [RemoteImagePolicy.blocked, .allowed] {
        let once = sanitise(input, policy)
        #expect(
          try SanitizerOutputCheck.violations(once.html, remoteImagesAllowed: policy == .allowed)
            .isEmpty, "\(round): \(input) -> \(once.html)")
        let unmarked = once.html.replacingOccurrences(
          of: " data-mail-remote-image=\"blocked\"", with: "")
        #expect(sanitise(once.html, policy).html == unmarked, "\(round): \(input)")
      }
    }
  }

  @Test func theFirstPassWritesOnlyWhatItsReaderCannotMisread() {
    func normalize(_ html: String) -> String {
      HTMLNormalizer(maximumDepth: 256).normalize(html).html
    }
    // Attribute values double-quoted, quotes escaped, character references left to the parser.
    #expect(
      normalize("<p title='a\"b&amp;c' class=x CLASS=y onclick=z>t")
        == "<x-p title=\"a&quot;b&amp;c\" class=\"x\">t</x-p>")
    // `<` in text escaped; `&` kept for the parser to decode.
    #expect(normalize("a<1 &lt; b") == "a&lt;1 &lt; b")
    // A style ends where a parser ends it, whatever case and what follows the name.
    #expect(
      normalize("<style>a</stylex>b</STYLE\tc>d") == "<style>a</stylex>b</style>d")
    #expect(normalize("<style>a</style") == "<style>a</style</style>")
    // NUL: kept in text (the parser drops it), and a tag name holding it is not an allowed one.
    #expect(normalize("a\u{0}b<b\u{0}>c</b\u{0}>") == "a\u{0}bc")
    // A sender's own `x-` elements are not taken for the first pass's.
    #expect(normalize("<x-b>t</x-b><x-style>u</x-style>") == "tu")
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
    // A `select` inside a `select` ends it.
    #expect(sanitise("<select>a<select>b<select>c").html == sanitisedDocument(body: "b"))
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
