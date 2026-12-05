/// The first pass of the HTML sanitiser (0021): rewrites any HTML, in time linear in its size, as
/// well-nested markup that SwiftSoup then parses in linear time too.
///
/// SwiftSoup's tree builder follows the HTML standard, whose error recovery costs more than linear
/// time on hostile input: open formatting elements are compared, searched and rebuilt for later
/// tags, and many tags search the stack of open elements, which the input can make as long as
/// itself. A message of a few hundred kilobytes could take minutes. This pass reads the input
/// once, tokenises it as the HTML standard does, and builds the tree with the standard's main
/// rules: implied end tags, the scopes in which an end tag applies, tables, formatting elements
/// reopened after a block that closed them, foreign content. Every rule costs constant work per
/// token, because each open element remembers where the nearest boundary of each kind of scope
/// is; elements are popped at most once after being pushed. What it writes:
///
/// - only elements on ``HTMLAllowList/elements``, renamed ``prefix``*name* so that SwiftSoup
///   treats each as an unknown element (constant work, no error recovery), and `style` with its
///   raw text up to (not including) the first end tag a parser would take as its end;
///   everything else is dropped, with its content when it is on
///   ``HTMLAllowList/removedWithContent``;
/// - the first `body` start tag, for its attributes;
/// - only allowed attributes, the first of each name, double-quoted with `"` escaped;
/// - text as it came, with `<` escaped: character references are left for SwiftSoup to decode,
///   and an empty comment keeps two pieces of text from joining into one;
/// - an end tag for every start tag written, in order, never more than `maximumDepth` deep.
///
/// So the only text of the sender's that reaches SwiftSoup is text without `<`, attribute values
/// without `"` and style sheets without their end tag: SwiftSoup reads exactly the tags written
/// here, however the input was meant to confuse a tokeniser. It decides the tree's shape, never
/// what is safe: the second pass checks every element, attribute and style again.
/// Formatting elements a browser would reopen are reopened at most
/// ``maximumReopenedFormattingElements`` at a time (per table cell), and within a budget of
/// written bytes the size of the input, so the output stays proportional to the input.
///
/// Every loop of the pass adds its iterations to ``Result/steps`` (tokens, elements pushed and
/// popped, entries of the formatting list looked at, attributes read), so that tests can check
/// that its work stays proportional to the input without timing it.
///
/// It also counts the nodes it writes: elements, their attributes (a reopened formatting
/// element's again), runs of text and empty comments, each of which costs SwiftSoup and the
/// second pass about a kilobyte of memory. Once more than `maximumNodes` would be written it
/// stops and reports ``Result/nodeLimitReached``, so that the caller shows the message as text
/// and SwiftSoup never reads it.
struct HTMLNormalizer {
  /// The prefix of every element name written, except `style` and `body`. Short, as it is
  /// written twice per element; no HTML element's name starts with it, and a sender's own
  /// `x-` elements are not on the allow-list, so they are dropped rather than taken for ours.
  static let prefix = "x-"
  /// How many open formatting elements (`b`, `font`, `a` and the like) are remembered for
  /// reopening; browsers remember any number.
  static let maximumReopenedFormattingElements = 16

  /// How deep written elements may nest.
  let maximumDepth: Int
  /// How many nodes (elements, attributes, runs of text, empty comments) may be written; see
  /// above.
  var maximumNodes = Int.max

  /// The rewritten HTML, whether elements were dropped because they nested too deep, the work
  /// done, the nodes written and whether there were too many of them (see above). When
  /// ``nodeLimitReached`` is true, ``html`` is empty: the input must not be parsed.
  struct Result {
    let html: String
    let depthLimitReached: Bool
    let steps: Int
    let nodes: Int
    let nodeLimitReached: Bool
  }

  func normalize(_ html: String) -> Result {
    var pass = Pass(
      input: Array(html.utf8), maximumDepth: maximumDepth, maximumNodes: maximumNodes)
    pass.run()
    return Result(
      html: pass.nodeLimitReached ? "" : String(decoding: pass.output, as: UTF8.self),
      depthLimitReached: pass.depthLimitReached, steps: pass.steps, nodes: pass.nodes,
      nodeLimitReached: pass.nodeLimitReached)
  }
}

/// One element on the stack of open elements.
private struct Frame {
  let name: String
  /// Whether its start tag was written (so its end tag must be).
  let written: Bool
  /// Whether it removes its content (``HTMLAllowList/removedWithContent``).
  let suppressing: Bool
  /// Whether it is an SVG or MathML element, and if so whether its content is HTML again.
  let foreign: Bool
  let integrationPoint: Bool
  /// Whether it is a table cell or caption: formatting elements are not reopened across it.
  let marker: Bool
  /// The formatting entry it belongs to.
  var entry: Int?
  /// The index of the nearest element, at or below this one, that bounds each kind of scope.
  let defaultScope: Int
  let listScope: Int
  let tableScope: Int
  let special: Int
  let listItemStop: Int
}

/// Attributes as written, and how many there are.
private struct RenderedAttributes {
  var bytes: [UInt8] = []
  var count = 0
}

/// An entry of the list of formatting elements to reopen, or a marker.
private struct FormattingEntry {
  let id: Int
  let name: String
  let attributes: RenderedAttributes
  /// The stack index of its open element, or `nil` when it was closed by another element.
  var frame: Int?
  let isMarker: Bool
}

private struct Pass {
  let input: [UInt8]
  let maximumDepth: Int
  let maximumNodes: Int
  var output: [UInt8] = []
  var depthLimitReached = false
  /// The work done, for the tests that check it stays linear in the input. Every loop must add
  /// its iterations here, above all every search over the open elements (`stack`,
  /// `positions`) or the list of formatting elements (`formatting`, `markers`): a search that
  /// does not count is one that could turn quadratic unnoticed.
  var steps = 0
  /// The nodes written: elements, attributes, runs of text, empty comments.
  var nodes = 0
  var nodeLimitReached = false

  private var position = 0
  private var stack: [Frame] = []
  /// The stack indices of the open elements of each name (and of each heading under `#h`).
  private var positions: [String: [Int]] = [:]
  private var writtenDepth = 0
  private var suppression = 0
  private var formatting: [FormattingEntry] = []
  private var markers: [Int] = []
  private var nextEntry = 0
  private var reopeningBudget: Int
  private var bodyWritten = false
  private var sawDoctype = false
  private var lastWasText = false
  private var lastTextHasAmpersand = false
  /// The attributes of the tag just read: name and value ranges in `input`.
  private var attributes: [(name: Range<Int>, value: Range<Int>)] = []

  init(input: [UInt8], maximumDepth: Int, maximumNodes: Int) {
    self.input = input
    self.maximumDepth = maximumDepth
    self.maximumNodes = maximumNodes
    reopeningBudget = input.count
    output.reserveCapacity(input.count + input.count / 8)
  }

  mutating func run() {
    while position < input.count, !nodeLimitReached {
      steps += 1
      let start = position
      while position < input.count, input[position] != Byte.lessThan { position += 1 }
      if position > start { text(start..<position) }
      if position < input.count { markup() }
    }
    if nodeLimitReached {
      output = []
      return
    }
    pop(to: 0)
  }

  /// Counts nodes written; past the limit, the pass stops after the current token.
  private mutating func countNodes(_ count: Int = 1) {
    nodes += count
    if nodes > maximumNodes { nodeLimitReached = true }
  }

  // MARK: Tokenising

  /// Reads the markup starting with the `<` at `position`.
  private mutating func markup() {
    let start = position
    guard start + 1 < input.count else {
      text(start..<input.count)
      position = input.count
      return
    }
    let next = input[start + 1]
    if Byte.isLetter(next) {
      guard let tag = readTag(nameStart: start + 1) else {
        position = input.count
        return
      }
      position = tag.end
      startTag(tag.name, selfClosing: tag.selfClosing)
    } else if next == Byte.slash {
      let after = start + 2
      if after >= input.count {
        text(start..<input.count)
        position = input.count
      } else if Byte.isLetter(input[after]) {
        guard let tag = readTag(nameStart: after) else {
          position = input.count
          return
        }
        position = tag.end
        endTag(tag.name)
      } else {
        // `</>` is dropped; anything else is a bogus comment up to `>`.
        position = self.end(after: Byte.greaterThan, from: after)
      }
    } else if next == Byte.exclamation {
      declaration()
    } else if next == Byte.question {
      position = end(after: Byte.greaterThan, from: start + 1)
    } else {
      text(start..<start + 1)
      position = start + 1
    }
  }

  /// A comment, doctype, CDATA section (in foreign content) or bogus comment at `position`.
  private mutating func declaration() {
    let start = position
    if matches("<!--", at: start, ignoringCase: false) {
      var index = start + 4
      if index < input.count, input[index] == Byte.greaterThan {
        position = index + 1
        return
      }
      if index + 1 < input.count, input[index] == Byte.dash, input[index + 1] == Byte.greaterThan {
        position = index + 2
        return
      }
      while index + 2 < input.count {
        if input[index] == Byte.dash, input[index + 1] == Byte.dash {
          if input[index + 2] == Byte.greaterThan {
            position = index + 3
            return
          }
          if input[index + 2] == Byte.exclamation, index + 3 < input.count,
            input[index + 3] == Byte.greaterThan
          {
            position = index + 4
            return
          }
        }
        index += 1
      }
      position = input.count
    } else if matches("<!doctype", at: start, ignoringCase: true) {
      sawDoctype = true
      position = end(after: Byte.greaterThan, from: start + 9)
    } else if inForeignContent, matches("<![CDATA[", at: start, ignoringCase: false) {
      var index = start + 9
      while index + 2 < input.count {
        if input[index] == Byte.closeBracket, input[index + 1] == Byte.closeBracket,
          input[index + 2] == Byte.greaterThan
        {
          position = index + 3
          return
        }
        index += 1
      }
      position = input.count
    } else {
      position = end(after: Byte.greaterThan, from: start + 2)
    }
  }

  /// Reads a tag whose name starts at `nameStart`, its attributes into `attributes`; `nil` when
  /// the input ends inside it (the tag is then dropped, as a browser drops it).
  private mutating func readTag(nameStart: Int) -> (name: String, selfClosing: Bool, end: Int)? {
    var index = nameStart
    while index < input.count, !Byte.endsTagName(input[index]) { index += 1 }
    guard index < input.count else { return nil }
    let name = lowercased(nameStart..<index)
    attributes.removeAll(keepingCapacity: true)
    while index < input.count {
      let byte = input[index]
      if Byte.isSpace(byte) {
        index += 1
        continue
      }
      if byte == Byte.greaterThan { return (name, false, index + 1) }
      if byte == Byte.slash {
        index += 1
        if index < input.count, input[index] == Byte.greaterThan { return (name, true, index + 1) }
        continue
      }
      steps += 1
      let nameStart = index
      index += 1
      while index < input.count, !Byte.endsAttributeName(input[index]) { index += 1 }
      let attributeName = nameStart..<index
      while index < input.count, Byte.isSpace(input[index]) { index += 1 }
      var value = index..<index
      if index < input.count, input[index] == Byte.equals {
        index += 1
        while index < input.count, Byte.isSpace(input[index]) { index += 1 }
        guard index < input.count else { return nil }
        let quote = input[index]
        if quote == Byte.quote || quote == Byte.apostrophe {
          guard let close = input[(index + 1)...].firstIndex(of: quote) else { return nil }
          value = (index + 1)..<close
          index = close + 1
        } else {
          let valueStart = index
          while index < input.count, !Byte.isSpace(input[index]),
            input[index] != Byte.greaterThan
          {
            index += 1
          }
          value = valueStart..<index
        }
      }
      attributes.append((attributeName, value))
    }
    return nil
  }

  /// The index of the `<` of the end tag that ends a raw text element named `name` whose content
  /// starts at `start`, or the end of the input.
  private func rawTextEnd(_ name: String, from start: Int) -> Int {
    let pattern = "</" + name
    let length = pattern.utf8.count
    var index = start
    while let lessThan = input[index...].firstIndex(of: Byte.lessThan) {
      let after = lessThan + length
      if after < input.count, matches(pattern, at: lessThan, ignoringCase: true),
        Byte.endsTagName(input[after])
      {
        return lessThan
      }
      index = lessThan + 1
    }
    return input.count
  }

  /// The index after the first `byte` at or after `start`, or the end of the input.
  private func end(after byte: UInt8, from start: Int) -> Int {
    guard start < input.count, let found = input[start...].firstIndex(of: byte) else {
      return input.count
    }
    return found + 1
  }

  private func matches(_ text: String, at index: Int, ignoringCase: Bool) -> Bool {
    var offset = index
    for expected in text.utf8 {
      guard offset < input.count else { return false }
      let byte = ignoringCase ? ASCII.lowercased(input[offset]) : input[offset]
      guard byte == expected else { return false }
      offset += 1
    }
    return true
  }

  private func lowercased(_ range: Range<Int>) -> String {
    String(decoding: input[range].lazy.map(ASCII.lowercased), as: UTF8.self)
  }

  // MARK: Building

  private var inForeignContent: Bool {
    guard let top = stack.last else { return false }
    return top.foreign && !top.integrationPoint
  }

  private var top: Frame? { stack.last }

  private func topmost(_ name: String) -> Int? { positions[name]?.last }

  private mutating func startTag(_ tagName: String, selfClosing: Bool) {
    var name = tagName
    if inForeignContent {
      let breaksOut =
        Names.breakingOutOfForeignContent.contains(name)
        || (name == "font" && hasAttribute(["color", "face", "size"]))
      guard breaksOut else {
        if !selfClosing {
          push(name, foreign: true, integrationPoint: Names.integrationPoints.contains(name))
        }
        return
      }
      while let top, top.foreign, !top.integrationPoint { pop() }
    }
    if name == "image" { name = "img" }
    switch name {
    case "html", "head":
      break
    case "body":
      if !bodyWritten, suppression == 0 {
        bodyWritten = true
        let rendered = renderedAttributes(of: "body")
        countNodes(1 + rendered.count)
        write("<body")
        output += rendered.bytes
        write(">")
      }
    case "svg", "math":
      reconstructFormatting()
      if !selfClosing { push(name, foreign: true) }
    case "style":
      let end = rawTextEnd(name, from: position)
      if suppression == 0 {
        if writtenDepth < maximumDepth {
          countNodes()
          write("<style>")
          output += input[position..<end]
          write("</style>")
        } else {
          depthLimitReached = true
        }
      }
      position = end
    case "xmp":
      let end = rawTextEnd(name, from: position)
      closeParagraph()
      text(position..<end, escaped: true)
      position = end
    case "plaintext":
      closeParagraph()
      text(position..<input.count, escaped: true)
      position = input.count
    case _ where Names.skippedRawText.contains(name):
      position = rawTextEnd(name, from: position)
    case "a":
      // A link opened inside a link closes it. When a block was opened inside the first link,
      // a browser moves that block out of it; the block cannot be moved once written, so the
      // first link stays open around it, and the web view, reading the nested links, moves the
      // block out as a browser does.
      if let index = lastFormattingEntry(named: "a") {
        let id = formatting[index].id
        if let frame = formatting[index].frame, frame >= (top?.special ?? -1) { pop(to: frame) }
        if let index = formattingIndex(of: id) { formatting.remove(at: index) }
      }
      pushFormatting(name)
    case _ where Names.formatting.contains(name):
      pushFormatting(name)
    case "li", "dd", "dt":
      let candidates = name == "li" ? [topmost("li")] : [topmost("dd"), topmost("dt")]
      if let index = candidates.compactMap({ $0 }).max(), index > (top?.listItemStop ?? -1) {
        pop(to: index)
      }
      closeParagraph()
      push(name)
    case _ where Names.headings.contains(name):
      closeParagraph()
      if let top, Names.headings.contains(top.name) { pop() }
      push(name)
    case "table":
      if sawDoctype { closeParagraph() }
      if let top, Names.tableStructure.contains(top.name), top.tableScope >= 0 {
        pop(to: top.tableScope)
      }
      push(name)
    case "caption", "colgroup", "tbody", "thead", "tfoot":
      guard topmost("table") != nil else { break }
      clearTableStack(keeping: [])
      push(name)
    case "tr":
      guard topmost("table") != nil else { break }
      clearTableStack(keeping: Names.tableSections)
      if top?.name == "table" { push("tbody", withAttributes: false) }
      push(name)
    case "td", "th":
      guard topmost("table") != nil else { break }
      clearTableStack(keeping: Names.tableSections.union(["tr"]))
      if top?.name == "table" { push("tbody", withAttributes: false) }
      if let top, Names.tableSections.contains(top.name) { push("tr", withAttributes: false) }
      push(name)
    case "col":
      if let top, top.name == "table" || top.name == "colgroup" { void(name) }
    case "hr":
      closeParagraph()
      void(name)
    case _ where Names.void.contains(name):
      reconstructFormatting()
      void(name)
    case "button":
      if let index = topmost(name), index >= (top?.defaultScope ?? -1) { pop(to: index) }
      reconstructFormatting()
      push(name)
    case "select":
      // A `select` inside a `select` ends it, and opens nothing.
      if let index = topmost(name), index >= (top?.defaultScope ?? -1) {
        pop(to: index)
      } else {
        reconstructFormatting()
        push(name)
      }
    case "option", "optgroup":
      if top?.name == "option" { pop() }
      push(name)
    default:
      if Names.closingParagraph.contains(name) {
        closeParagraph()
      } else {
        reconstructFormatting()
      }
      if HTMLAllowList.elements.contains(name) || HTMLAllowList.removedWithContent.contains(name) {
        push(name)
      }
    }
  }

  private mutating func endTag(_ name: String) {
    if let index = topmost(name), stack[index].foreign {
      pop(to: index)
      return
    }
    switch name {
    case "br":
      reconstructFormatting()
      attributes.removeAll()
      void(name)
    case "html", "head", "body":
      break
    case "li":
      if let index = topmost(name), index >= (top?.listScope ?? -1) { pop(to: index) }
    case "p":
      // Without an open paragraph, a browser inserts an empty one.
      if let index = topmost(name), index >= (top?.defaultScope ?? -1) {
        pop(to: index)
      } else {
        push(name, withAttributes: false)
        pop()
      }
    case _ where Names.headings.contains(name):
      if let index = topmost("#h"), index >= (top?.defaultScope ?? -1) { pop(to: index) }
    case _
    where Names.tableStructure.contains(name) || name == "td" || name == "th"
      || name == "caption" || name == "colgroup":
      if let index = topmost(name), index >= (top?.tableScope ?? -1) { pop(to: index) }
    case _ where name == "a" || Names.formatting.contains(name):
      guard let entry = lastFormattingEntry(named: name) else {
        closeOther(name)
        break
      }
      let id = formatting[entry].id
      if let frame = formatting[entry].frame {
        // Not in scope (beyond a table cell, for example): the end tag is ignored.
        guard frame >= (top?.defaultScope ?? -1) else { break }
        pop(to: frame)
      }
      if let index = formattingIndex(of: id) { formatting.remove(at: index) }
    case _ where Names.special.contains(name):
      if let index = topmost(name), index >= (top?.defaultScope ?? -1) { pop(to: index) }
    default:
      closeOther(name)
    }
  }

  /// An end tag without rules of its own closes its element unless a special element is open
  /// within it.
  private mutating func closeOther(_ name: String) {
    if let index = topmost(name), index >= (top?.special ?? -1) { pop(to: index) }
  }

  private mutating func closeParagraph() {
    if let index = topmost("p"), index >= (top?.defaultScope ?? -1) { pop(to: index) }
  }

  /// Pops elements within the innermost table until the current one is the table or one of
  /// `keeping`.
  private mutating func clearTableStack(keeping names: Set<String>) {
    while let top, stack.count - 1 > top.tableScope, !names.contains(top.name) { pop() }
  }

  private func hasAttribute(_ names: Set<String>) -> Bool {
    attributes.contains { names.contains(lowercased($0.name)) }
  }

  // MARK: The stack

  /// Pushes an element; its start tag is written when it is allowed, outside removed content
  /// and within the depth limit. `withAttributes` takes the current tag's attributes; an
  /// element implied by another tag has none.
  @discardableResult
  private mutating func push(
    _ name: String, withAttributes: Bool = true, rendered: RenderedAttributes? = nil,
    foreign: Bool = false,
    integrationPoint: Bool = false
  ) -> Int {
    steps += 1
    let index = stack.count
    let suppressing = HTMLAllowList.removedWithContent.contains(name)
    var written = false
    if suppression == 0, !suppressing, !foreign, HTMLAllowList.elements.contains(name) {
      if writtenDepth < maximumDepth {
        written = true
        writtenDepth += 1
        let attributes =
          rendered ?? (withAttributes ? renderedAttributes(of: name) : RenderedAttributes())
        countNodes(1 + attributes.count)
        write("<" + HTMLNormalizer.prefix + name)
        output += attributes.bytes
        write(">")
      } else {
        depthLimitReached = true
      }
    }
    if suppressing { suppression += 1 }
    let below = stack.last
    let marker = !foreign && Names.markers.contains(name)
    func boundary(_ set: Set<String>, _ inherited: Int?) -> Int {
      set.contains(name) ? index : (inherited ?? -1)
    }
    stack.append(
      Frame(
        name: name, written: written, suppressing: suppressing, foreign: foreign,
        integrationPoint: integrationPoint, marker: marker, entry: nil,
        defaultScope: boundary(Names.defaultScope, below?.defaultScope),
        listScope: boundary(Names.listScope, below?.listScope),
        tableScope: boundary(Names.tableScope, below?.tableScope),
        special: boundary(Names.special, below?.special),
        listItemStop: boundary(Names.listItemStops, below?.listItemStop)))
    positions[name, default: []].append(index)
    if Names.headings.contains(name) { positions["#h", default: []].append(index) }
    if marker {
      markers.append(formatting.count)
      formatting.append(
        FormattingEntry(
          id: -1, name: "", attributes: RenderedAttributes(), frame: nil, isMarker: true))
    }
    return index
  }

  private mutating func pop() {
    steps += 1
    let frame = stack.removeLast()
    positions[frame.name]?.removeLast()
    if Names.headings.contains(frame.name) { positions["#h"]?.removeLast() }
    if frame.written {
      writtenDepth -= 1
      write("</" + HTMLNormalizer.prefix + frame.name + ">")
    }
    if frame.suppressing { suppression -= 1 }
    if let id = frame.entry, let index = formattingIndex(of: id) {
      formatting[index].frame = nil
    }
    if frame.marker, let marker = markers.popLast() {
      steps += formatting.count - marker
      formatting.removeSubrange(marker...)
    }
  }

  /// Pops elements until the one at `index` is popped.
  private mutating func pop(to index: Int) {
    while stack.count > index { pop() }
  }

  /// A void element: written when allowed, outside removed content and within the depth limit.
  private mutating func void(_ name: String) {
    guard suppression == 0, !inForeignContent, HTMLAllowList.elements.contains(name) else {
      return
    }
    guard writtenDepth < maximumDepth else {
      depthLimitReached = true
      return
    }
    let rendered = renderedAttributes(of: name)
    countNodes(1 + rendered.count)
    write("<" + HTMLNormalizer.prefix + name)
    output += rendered.bytes
    write("></" + HTMLNormalizer.prefix + name + ">")
  }

  // MARK: Formatting elements

  private var lastMarker: Int { markers.last ?? -1 }

  private mutating func lastFormattingEntry(named name: String) -> Int? {
    var index = formatting.count - 1
    while index > lastMarker {
      steps += 1
      if formatting[index].name == name { return index }
      index -= 1
    }
    return nil
  }

  private mutating func formattingIndex(of id: Int) -> Int? {
    var index = formatting.count - 1
    while index > lastMarker {
      steps += 1
      if formatting[index].id == id { return index }
      index -= 1
    }
    return nil
  }

  private mutating func pushFormatting(_ name: String) {
    reconstructFormatting()
    let rendered = renderedAttributes(of: name)
    let index = push(name, rendered: rendered)
    let remembered = formatting.count - lastMarker - 1
    guard suppression == 0, remembered < HTMLNormalizer.maximumReopenedFormattingElements else {
      return
    }
    formatting.append(
      FormattingEntry(
        id: nextEntry, name: name, attributes: rendered, frame: index, isMarker: false))
    stack[index].entry = nextEntry
    nextEntry += 1
  }

  /// Reopens the formatting elements that other elements closed, as a browser does before text
  /// and inline elements; within the budget, and only outside removed content.
  private mutating func reconstructFormatting() {
    guard suppression == 0, let last = formatting.last, !last.isMarker, last.frame == nil else {
      return
    }
    var first = formatting.count - 1
    while first > lastMarker + 1, formatting[first - 1].frame == nil {
      steps += 1
      first -= 1
    }
    for index in first..<formatting.count {
      steps += 1
      let entry = formatting[index]
      let cost =
        entry.attributes.bytes.count + 2 * (entry.name.utf8.count + HTMLNormalizer.prefix.count)
      guard cost <= reopeningBudget else {
        formatting.removeSubrange(index...)
        return
      }
      reopeningBudget -= cost
      let frame = push(entry.name, rendered: entry.attributes)
      formatting[index].frame = frame
      stack[frame].entry = entry.id
    }
  }

  // MARK: Writing

  private mutating func write(_ text: String) {
    output.append(contentsOf: text.utf8)
    lastWasText = false
  }

  /// Writes text: `<` escaped, and `&` too when the text came from a raw text element. Dropped
  /// markup between two pieces of text is replaced by an empty comment when needed, so that the
  /// pieces do not join into a character reference.
  private mutating func text(_ range: Range<Int>, escaped: Bool = false) {
    guard suppression == 0, !range.isEmpty else { return }
    reconstructFormatting()
    if lastWasText, lastTextHasAmpersand {
      // A comment, and a text node after it.
      countNodes(2)
      output.append(contentsOf: "<!---->".utf8)
    } else if !lastWasText {
      countNodes()
    }
    var ampersand = false
    if !escaped, !input[range].contains(Byte.lessThan) {
      output += input[range]
      ampersand = input[range].contains(Byte.ampersand)
    } else {
      for byte in input[range] {
        if byte == Byte.lessThan {
          output.append(contentsOf: "&lt;".utf8)
        } else if byte == Byte.ampersand {
          if escaped {
            output.append(contentsOf: "&amp;".utf8)
          } else {
            ampersand = true
            output.append(byte)
          }
        } else {
          output.append(byte)
        }
      }
    }
    lastWasText = true
    lastTextHasAmpersand = ampersand
  }

  /// The allowed attributes of the tag just read, for an element named `element`: the first of
  /// each name, values double-quoted.
  private func renderedAttributes(of element: String) -> RenderedAttributes {
    var rendered: [UInt8] = []
    var count = 0
    var seen: [String] = []
    for attribute in attributes {
      let name = lowercased(attribute.name)
      guard HTMLAllowList.allows(name, on: element), !seen.contains(name) else { continue }
      seen.append(name)
      count += 1
      rendered.append(Byte.space)
      rendered.append(contentsOf: name.utf8)
      rendered.append(contentsOf: "=\"".utf8)
      for byte in input[attribute.value] {
        if byte == Byte.quote {
          rendered.append(contentsOf: "&quot;".utf8)
        } else {
          rendered.append(byte)
        }
      }
      rendered.append(Byte.quote)
    }
    return RenderedAttributes(bytes: rendered, count: count)
  }
}

private enum Byte {
  static let lessThan = UInt8(ascii: "<")
  static let greaterThan = UInt8(ascii: ">")
  static let slash = UInt8(ascii: "/")
  static let exclamation = UInt8(ascii: "!")
  static let question = UInt8(ascii: "?")
  static let dash = UInt8(ascii: "-")
  static let equals = UInt8(ascii: "=")
  static let quote = UInt8(ascii: "\"")
  static let apostrophe = UInt8(ascii: "'")
  static let ampersand = UInt8(ascii: "&")
  static let closeBracket = UInt8(ascii: "]")
  static let space = UInt8(ascii: " ")

  static func isLetter(_ byte: UInt8) -> Bool {
    (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
      || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
  }

  /// HTML white space: tab, line feed, form feed, carriage return, space.
  static func isSpace(_ byte: UInt8) -> Bool {
    byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0C || byte == 0x0D
  }

  static func endsTagName(_ byte: UInt8) -> Bool {
    isSpace(byte) || byte == slash || byte == greaterThan
  }

  static func endsAttributeName(_ byte: UInt8) -> Bool {
    isSpace(byte) || byte == slash || byte == greaterThan || byte == equals
  }
}

/// The element names the tree-building rules treat alike (HTML standard, "tree construction").
private enum Names {
  static let formatting: Set<String> = [
    "b", "big", "code", "em", "font", "i", "s", "small", "strike", "strong", "tt", "u",
  ]
  static let headings: Set<String> = ["h1", "h2", "h3", "h4", "h5", "h6"]
  static let void: Set<String> = [
    "area", "base", "basefont", "bgsound", "br", "col", "embed", "frame", "hr", "img", "input",
    "keygen", "link", "meta", "param", "source", "track", "wbr",
  ]
  /// Raw text elements whose content is dropped; `style` and `xmp` are handled on their own.
  static let skippedRawText: Set<String> = [
    "iframe", "noembed", "noframes", "script", "textarea", "title",
  ]
  static let closingParagraph: Set<String> = [
    "address", "article", "aside", "blockquote", "center", "details", "dialog", "dir", "div", "dl",
    "fieldset", "figcaption", "figure", "footer", "form", "header", "hgroup", "listing", "main",
    "menu", "nav", "ol", "p", "pre", "search", "section", "summary", "ul",
  ]
  static let tableSections: Set<String> = ["tbody", "tfoot", "thead"]
  static let tableStructure: Set<String> = ["table", "tbody", "tfoot", "thead", "tr"]
  static let markers: Set<String> = ["caption", "td", "th"]
  static let special: Set<String> = [
    "address", "applet", "area", "article", "aside", "base", "basefont", "bgsound", "blockquote",
    "body", "br", "button", "caption", "center", "col", "colgroup", "dd", "details", "dir", "div",
    "dl", "dt", "embed", "fieldset", "figcaption", "figure", "footer", "form", "frame",
    "frameset", "h1", "h2", "h3", "h4", "h5", "h6", "head", "header", "hgroup", "hr", "html",
    "iframe", "img", "input", "keygen", "li", "link", "listing", "main", "marquee", "menu", "meta",
    "nav", "noembed", "noframes", "noscript", "object", "ol", "p", "param", "plaintext", "pre",
    "script", "search", "section", "select", "source", "style", "summary", "table", "tbody", "td",
    "template", "textarea", "tfoot", "th", "thead", "title", "tr", "track", "ul", "wbr", "xmp",
  ]
  static let integrationPoints: Set<String> = [
    "annotation-xml", "desc", "foreignobject", "mi", "mn", "mo", "ms", "mtext", "title",
  ]
  static let defaultScope = Set([
    "applet", "caption", "html", "marquee", "object", "table", "td", "template", "th",
  ]).union(integrationPoints)
  static let listScope: Set<String> = defaultScope.union(["ol", "ul"])
  static let tableScope: Set<String> = ["html", "table", "template"]
  /// Where the search for an open `li`, `dd` or `dt` to close stops.
  static let listItemStops: Set<String> = special.subtracting([
    "address", "dd", "div", "dt", "li", "p",
  ])
  static let breakingOutOfForeignContent: Set<String> = [
    "b", "big", "blockquote", "body", "br", "center", "code", "dd", "div", "dl", "dt", "em",
    "embed", "h1", "h2", "h3", "h4", "h5", "h6", "head", "hr", "i", "img", "li", "listing", "menu",
    "meta", "nobr", "ol", "p", "pre", "ruby", "s", "small", "span", "strike", "strong", "sub",
    "sup", "table", "tt", "u", "ul", "var",
  ]
}
