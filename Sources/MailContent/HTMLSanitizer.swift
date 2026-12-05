import SwiftSoup

/// Whether a message's remote images may load (0009): blocked by default and for every sender
/// the user has not opted in.
public enum RemoteImagePolicy: Sendable, Hashable {
  /// Remote image addresses are removed and their places marked.
  case blocked
  /// Images from `http` and `https` addresses are kept; every other remote load is still
  /// removed.
  case allowed
}

/// Turns a message's HTML into HTML that is safe to show (0021).
///
/// Two passes. The first (``HTMLNormalizer``) tokenises the HTML as the HTML standard does and
/// builds its tree with the standard's main rules, in time linear in the input, writing it out
/// well nested, at most ``Limits/maximumDepth`` deep, with only allowed elements and attributes.
/// SwiftSoup parses that (also in linear time, as it holds no errors to recover from), a new
/// document is built from the parsed tree with only what the allow-lists keep
/// (``HTMLAllowList``, ``URLFilter``, ``CSSSanitizer``), and that new document is serialised by
/// SwiftSoup. Nothing of the input text reaches the output by string operations, so what a
/// browser parses from the output is what was checked. In a web view the result is the second
/// line of defence (0009 turns scripts and remote loads off); where there is none, as in the
/// command-line client, it is the only one.
///
/// Sanitising never fails and its time is linear in the input: input beyond ``Limits`` still
/// yields safe output (its text, never the raw HTML), and the result says which limit was
/// reached.
public struct HTMLSanitizer: Sendable {
  /// The largest input, in UTF-8 bytes, that is parsed as HTML. Larger input is shown as text.
  public static let defaultMaximumInputBytes = 10 * 1_024 * 1_024
  /// How deep kept elements may nest in the output. Elements deeper than this are unwrapped:
  /// their text is kept in the deepest element allowed.
  public static let defaultMaximumDepth = 256
  /// How many nodes the HTML may have once the first pass has dropped what is not kept:
  /// elements, their attributes, runs of text, and the empty comments that keep runs of text
  /// apart. HTML with more is shown as text, and SwiftSoup never reads it.
  ///
  /// SwiftSoup's tree and the sanitised copy cost memory in proportion to the nodes, at most
  /// about 1.3 KB each whatever their kind (measured on macOS 27, release build, peak resident
  /// size of the process: flat `<a>` elements 1.2 KB, runs of text kept apart 1.3 KB, table
  /// cells with 16 attributes 1.1 KB per node; the 3.4 million elements that fit in 10 MB
  /// would take about 4 GB). At this limit, with ``defaultMaximumStyleBytes``, the largest
  /// peak measured is 570 MB: 400,000 nodes of text kept apart, then a 255 KB `style`
  /// attribute of commas (`docs/known-limitations.md` lists the other shapes). That input
  /// leaves most of the 10 MB unused; filling the rest (about 7.7 MB) with `"` in an attribute
  /// or `&` in text, which every serialisation escapes (`&quot;`, `&amp;`: up to 6 bytes per
  /// byte, in the first pass's output and again in the sanitised output, whose buffer may hold
  /// twice that while it grows), adds about 200 MB: a worst case of about 800 MB, computed,
  /// not measured. Newsletters
  /// stay under it up to the 10 MB input limit: one laid out with tables, inline styles and
  /// links has about 38,000 nodes per MB (9 MB: 342,369 nodes, 449 MB).
  public static let defaultMaximumNodes = 400_000
  /// The longest style sheet (one `<style>` element) or `style` attribute, in UTF-8 bytes,
  /// whose CSS is read; a longer one is dropped. Reading CSS costs up to about 230 bytes of
  /// memory per byte of CSS (a sheet of commas: one token each), only while that one is read:
  /// 256 KB of CSS costs at most about 60 MB more.
  public static let defaultMaximumStyleBytes = 256 * 1_024

  /// Bounds on the work one message's HTML may cost.
  public struct Limits: Sendable, Hashable {
    public var maximumInputBytes: Int
    public var maximumDepth: Int
    public var maximumNodes: Int
    public var maximumStyleBytes: Int

    /// Creates limits.
    public init(
      maximumInputBytes: Int = HTMLSanitizer.defaultMaximumInputBytes,
      maximumDepth: Int = HTMLSanitizer.defaultMaximumDepth,
      maximumNodes: Int = HTMLSanitizer.defaultMaximumNodes,
      maximumStyleBytes: Int = HTMLSanitizer.defaultMaximumStyleBytes
    ) {
      self.maximumInputBytes = maximumInputBytes
      self.maximumDepth = maximumDepth
      self.maximumNodes = maximumNodes
      self.maximumStyleBytes = maximumStyleBytes
    }
  }

  /// The bounds used.
  public var limits: Limits

  /// Creates a sanitiser.
  public init(limits: Limits = Limits()) {
    self.limits = limits
  }

  /// Sanitises `html`. `fallbackText` (the message's plain-text body, when it has one) is shown
  /// instead when the HTML cannot be sanitised within the limits; without it, the text is
  /// extracted from the HTML.
  public func sanitize(
    _ html: String, remoteImages: RemoteImagePolicy = .blocked, fallbackText: String? = nil
  ) -> SanitizedHTML {
    guard html.utf8.count <= limits.maximumInputBytes else {
      return textOnly(fallbackText ?? RoughText.extract(html), problem: .inputTooLarge)
    }
    let normalized = HTMLNormalizer(
      maximumDepth: limits.maximumDepth, maximumNodes: limits.maximumNodes
    ).normalize(html)
    guard !normalized.nodeLimitReached else {
      return textOnly(fallbackText ?? RoughText.extract(html), problem: .tooManyNodes)
    }
    do {
      let source = try SwiftSoup.parseHTML(normalized.html, "")
      var builder = CleanTreeBuilder(
        maximumDepth: limits.maximumDepth, maximumStyleBytes: limits.maximumStyleBytes,
        remoteImagesAllowed: remoteImages == .allowed)
      let output = try builder.build(from: source)
      let depthLimitReached = normalized.depthLimitReached || builder.depthLimitReached
      return SanitizedHTML(
        html: try Self.serialise(output),
        blockedRemoteImages: builder.blockedRemoteImages, inlineImages: builder.inlineImages,
        problems: (depthLimitReached ? [.depthLimitReached] : [])
          + (builder.styleTooLarge ? [.styleTooLarge] : []))
    } catch {
      return textOnly(fallbackText ?? RoughText.extract(html), problem: .unreadable)
    }
  }

  /// A document holding `text` only, escaped by the serialiser.
  private func textOnly(_ text: String, problem: SanitizerProblem) -> SanitizedHTML {
    var bounded = text
    if bounded.utf8.count > limits.maximumInputBytes {
      bounded = String(decoding: bounded.utf8.prefix(limits.maximumInputBytes), as: UTF8.self)
    }
    let document = Document.createShell("")
    var html = ""
    do {
      let container = try Element(Tag.valueOf("div"), "")
      try container.attr("style", "white-space:pre-wrap")
      try container.appendChild(TextNode(bounded, nil))
      try document.body()?.appendChild(container)
      html = try Self.serialise(document)
    } catch {
      html = ""
    }
    return SanitizedHTML(html: html, blockedRemoteImages: 0, inlineImages: [], problems: [problem])
  }

  private static func serialise(_ document: Document) throws -> String {
    document.outputSettings().prettyPrint(pretty: false).charset(.utf8)
    return try document.outerHtml()
  }
}

/// The result of sanitising: the HTML to show, and what a UI needs to know about it.
public struct SanitizedHTML: Sendable, Hashable {
  /// The sanitised HTML: a whole document (`<html><head>...</head><body>...</body></html>`).
  public let html: String
  /// How many remote image addresses were removed because remote images are blocked: `img`
  /// sources, and CSS background and list images.
  ///
  /// Each `img` whose remote address was removed carries `data-mail-remote-image="blocked"` and
  /// keeps its `alt`, `width` and `height`. Only the sanitiser writes that marker (a marker in
  /// the input is dropped, like any attribute off the allow-list), so a UI can trust both the
  /// marker and the count: the sender can forge neither. Sanitising the output again therefore
  /// drops the markers and counts nothing for them, as it can no longer tell them from a
  /// sender's.
  public let blockedRemoteImages: Int
  /// The `cid:` addresses (RFC 2392) of the images the document shows in place, as written in
  /// it: `img` sources, and images of `background` and `background-image` in `style`
  /// attributes. Images of `<style>` elements are not among them, as their rules may match
  /// nothing. The same whether remote images are kept or not; empty when the result is text
  /// (``SanitizerProblem/inputTooLarge`` and the like). Give it to
  /// ``ReadableMessage/parts(showing:)`` to know which parts to list as attachments.
  public let inlineImages: Set<String>
  /// What limited the result; empty when the whole HTML was sanitised.
  public let problems: [SanitizerProblem]

  /// Whether remote images were removed, so that a UI can offer to load them.
  public var hasBlockedRemoteImages: Bool { blockedRemoteImages > 0 }
}

/// What limited a sanitised result. None of these lets unsafe HTML through.
public enum SanitizerProblem: Sendable, Hashable {
  /// The HTML was larger than ``HTMLSanitizer/Limits/maximumInputBytes``: the result is the
  /// fallback text, or the text extracted from the HTML.
  case inputTooLarge
  /// The HTML had more nodes than ``HTMLSanitizer/Limits/maximumNodes``: the result is the
  /// fallback text, or the text extracted from the HTML.
  case tooManyNodes
  /// Elements nested deeper than ``HTMLSanitizer/Limits/maximumDepth`` were unwrapped: their
  /// text is kept, their formatting and images are not.
  case depthLimitReached
  /// A style sheet or `style` attribute longer than ``HTMLSanitizer/Limits/maximumStyleBytes``
  /// was dropped: the message looks plainer than it should.
  case styleTooLarge
  /// The HTML parser failed: the result is the fallback text, or the text extracted from the
  /// HTML.
  case unreadable
}

/// Builds the sanitised document from a parsed one, without recursion.
private struct CleanTreeBuilder {
  let maximumDepth: Int
  let maximumStyleBytes: Int
  var css: CSSSanitizer
  private(set) var blockedImages = 0
  private(set) var depthLimitReached = false
  private(set) var styleTooLarge = false

  init(maximumDepth: Int, maximumStyleBytes: Int, remoteImagesAllowed: Bool) {
    self.maximumDepth = maximumDepth
    self.maximumStyleBytes = maximumStyleBytes
    css = CSSSanitizer(remoteImagesAllowed: remoteImagesAllowed)
  }

  /// Whether CSS `text` is short enough to read; notes it when it is not.
  private mutating func readable(_ text: String) -> Bool {
    guard text.utf8.count <= maximumStyleBytes else {
      styleTooLarge = true
      return false
    }
    return true
  }

  var blockedRemoteImages: Int { blockedImages + css.blockedRemoteImages }

  /// The `cid:` addresses of the `img` sources kept.
  private(set) var imageSources: Set<String> = []

  /// The `cid:` addresses of the images the document shows in place (``SanitizedHTML/inlineImages``).
  var inlineImages: Set<String> { imageSources.union(css.backgroundImages) }

  mutating func build(from source: Document) throws -> Document {
    let output = Document.createShell("")
    guard let head = output.head(), let body = output.body() else { return output }
    let html = source.getChildNodes().compactMap { $0 as? Element }.first {
      $0.tagNameNormal() == "html"
    }
    guard let html else { return output }
    for child in html.getChildNodes() {
      guard let element = child as? Element else { continue }
      switch element.tagNameNormal() {
      case "head":
        try copyChildren(of: element, into: head)
      case "body":
        try copyAttributes(of: element, named: "body", to: body)
        try copyChildren(of: element, into: body)
      default:
        // `frameset` and anything else the parser put beside the body.
        if !HTMLAllowList.removedWithContent.contains(element.tagNameNormal()) {
          try copyChildren(of: element, into: body)
        }
      }
    }
    return output
  }

  /// Copies what is kept of `source`'s content into `destination`, depth first, with a stack
  /// instead of recursion (the input may nest as deep as it likes).
  private mutating func copyChildren(of source: Element, into destination: Element) throws {
    var stack: [(node: Node, parent: Element, depth: Int)] = source.getChildNodes().reversed()
      .map { ($0, destination, 1) }
    while let (node, parent, depth) = stack.popLast() {
      if let text = node as? TextNode {
        try parent.appendChild(TextNode(text.getWholeText(), nil))
        continue
      }
      if let data = node as? DataNode {
        // The raw text of an unwrapped element such as `xmp`: text now, escaped on output.
        try parent.appendChild(TextNode(data.getWholeData(), nil))
        continue
      }
      // Comments, doctypes and processing instructions are dropped.
      guard let element = node as? Element else { continue }
      let name = Self.sourceName(of: element)
      if HTMLAllowList.removedWithContent.contains(name) { continue }
      if name == "style" {
        if depth <= maximumDepth {
          try copyStyle(element, into: parent)
        } else {
          depthLimitReached = true
        }
        continue
      }
      var childParent = parent
      var childDepth = depth
      if HTMLAllowList.elements.contains(name) {
        if depth <= maximumDepth {
          let copy = try Element(Tag.valueOf(name), "")
          try copyAttributes(of: element, named: name, to: copy)
          try parent.appendChild(copy)
          childParent = copy
          childDepth = depth + 1
        } else {
          depthLimitReached = true
        }
      }
      for child in element.getChildNodes().reversed() {
        stack.append((child, childParent, childDepth))
      }
    }
  }

  /// The name an element had before ``HTMLNormalizer`` renamed it. Names without the prefix are
  /// the parser's own (`html`, `head`, `body`) and `style`.
  private static func sourceName(of element: Element) -> String {
    let name = element.tagNameNormal()
    guard name.hasPrefix(HTMLNormalizer.prefix) else { return name }
    return String(name.dropFirst(HTMLNormalizer.prefix.count))
  }

  /// A `<style>` element with its CSS sanitised, or nothing when no rule is kept.
  private mutating func copyStyle(_ element: Element, into parent: Element) throws {
    let text = element.getChildNodes().map { node -> String in
      if let data = node as? DataNode { return data.getWholeData() }
      if let text = node as? TextNode { return text.getWholeText() }
      return ""
    }.joined()
    guard readable(text) else { return }
    let stylesheet = css.stylesheet(text)
    guard !stylesheet.isEmpty else { return }
    let copy = try Element(Tag.valueOf("style"), "")
    try copy.appendChild(DataNode(Array(stylesheet.utf8), []))
    try parent.appendChild(copy)
  }

  private mutating func copyAttributes(of source: Element, named name: String, to copy: Element)
    throws
  {
    guard let attributes = source.getAttributes() else { return }
    for attribute in attributes {
      let key = attribute.getKey().lowercased()
      guard HTMLAllowList.allows(key, on: name) else { continue }
      let value = attribute.getValue()
      switch key {
      case "href":
        if let link = URLFilter.link(value) { try copy.attr(key, link) }
      case "src":
        switch URLFilter.image(value) {
        case .local(let address):
          try copy.attr(key, address)
          if URLFilter.scheme(of: address) == "cid" { imageSources.insert(address) }
        case .remote(let address):
          if css.remoteImagesAllowed {
            try copy.attr(key, address)
          } else {
            blockedImages += 1
            try copy.attr(HTMLAllowList.blockedImageAttribute, HTMLAllowList.blockedImageValue)
          }
        case .rejected:
          break
        }
      case "style":
        guard readable(value) else { continue }
        let declarations = css.declarations(value)
        if !declarations.isEmpty { try copy.attr(key, declarations) }
      default:
        try copy.attr(key, value)
      }
    }
  }
}

/// Text from HTML too large to parse: tags, comments, and the content of `script` and `style`
/// elements are skipped, entities decoded. Rough, linear, and safe because the result is only
/// ever written out as escaped text.
enum RoughText {
  static func extract(_ html: String) -> String {
    let bytes = Array(html.utf8)
    var output: [UInt8] = []
    output.reserveCapacity(bytes.count / 2)
    var index = 0
    while index < bytes.count {
      guard bytes[index] == UInt8(ascii: "<") else {
        output.append(bytes[index])
        index += 1
        continue
      }
      if matches(bytes, at: index, "<!--") {
        index = end(of: bytes, from: index + 4, after: "-->")
      } else if let name = ["script", "style"].first(where: { opens(bytes, at: index, $0) }) {
        index = end(of: bytes, from: index + 1, after: "</" + name)
        index = end(of: bytes, from: index, after: ">")
      } else {
        index = end(of: bytes, from: index + 1, after: ">")
      }
    }
    let text = String(decoding: output, as: UTF8.self)
    return (try? Entities.unescape(text)) ?? text
  }

  /// Whether `bytes` at `index` holds `text`, ignoring ASCII case.
  private static func matches(_ bytes: [UInt8], at index: Int, _ text: String) -> Bool {
    let pattern = Array(text.utf8)
    guard index + pattern.count <= bytes.count else { return false }
    for offset in pattern.indices
    where ASCII.lowercased(bytes[index + offset]) != ASCII.lowercased(pattern[offset]) {
      return false
    }
    return true
  }

  /// Whether a start tag named `name` begins at `index`.
  private static func opens(_ bytes: [UInt8], at index: Int, _ name: String) -> Bool {
    guard matches(bytes, at: index, "<" + name) else { return false }
    let after = index + 1 + name.utf8.count
    guard after < bytes.count else { return true }
    let byte = bytes[after]
    return byte == UInt8(ascii: ">") || byte == UInt8(ascii: "/") || ASCII.isWhitespace(byte)
  }

  /// The index after the first `text` at or after `start`, or the end of `bytes`.
  private static func end(of bytes: [UInt8], from start: Int, after text: String) -> Int {
    let pattern = Array(text.utf8)
    var index = start
    while index + pattern.count <= bytes.count {
      if ASCII.lowercased(bytes[index]) == ASCII.lowercased(pattern[0]),
        matches(bytes, at: index, text)
      {
        return index + pattern.count
      }
      index += 1
    }
    return bytes.count
  }
}
