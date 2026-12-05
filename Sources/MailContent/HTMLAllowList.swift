/// The HTML allow-list of the sanitiser (0021): which elements are kept, which are removed with
/// everything inside them, and which attributes each kept element may carry.
///
/// An element on neither list is unwrapped: the element goes, its content stays (and is checked
/// in turn). Attribute values are kept as text; the serialiser escapes them. Addresses (`href`,
/// `src`) and `style` go through their own rules (``URLFilter``, ``CSSSanitizer``).
enum HTMLAllowList {
  /// Elements kept (with their allowed attributes).
  static let elements: Set<String> = [
    "a", "abbr", "acronym", "address", "article", "aside", "b", "bdi", "bdo", "big",
    "blockquote", "br", "caption", "center", "cite", "code", "col", "colgroup", "dd", "del",
    "details", "dfn", "div", "dl", "dt", "em", "figcaption", "figure", "font", "footer", "h1",
    "h2", "h3", "h4", "h5", "h6", "header", "hr", "i", "img", "ins", "kbd", "li", "main", "mark",
    "nav", "ol", "p", "pre", "q", "rp", "rt", "ruby", "s", "samp", "section", "small", "span",
    "strike", "strong", "style", "sub", "summary", "sup", "table", "tbody", "td", "tfoot", "th",
    "thead", "time", "tr", "tt", "u", "ul", "var", "wbr",
  ]

  /// Elements removed with their content: code, embedded documents and plug-ins, forms'
  /// controls, foreign content (SVG, MathML), media, and everything in a document's head that
  /// loads or redirects.
  static let removedWithContent: Set<String> = [
    "applet", "area", "audio", "base", "basefont", "bgsound", "button", "canvas", "datalist",
    "embed", "fencedframe", "frame", "frameset", "iframe", "input", "keygen", "link",
    "math", "meta", "noembed", "noframes", "noscript", "object", "optgroup", "option", "output",
    "param", "portal", "script", "select", "source", "svg", "template", "textarea", "title",
    "track", "video",
  ]

  /// Attributes allowed on every kept element.
  static let globalAttributes: Set<String> = [
    "align", "class", "dir", "id", "lang", "style", "title",
  ]

  /// Attributes allowed on particular elements, besides the global ones.
  static let elementAttributes: [String: Set<String>] = [
    "a": ["href", "name"],
    "body": ["alink", "bgcolor", "link", "text", "vlink"],
    "col": ["span", "valign", "width"],
    "colgroup": ["span", "valign", "width"],
    "del": ["datetime"],
    "details": ["open"],
    "font": ["color", "face", "size"],
    "hr": ["color", "noshade", "size", "width"],
    "img": ["alt", "border", "height", "hspace", "src", "vspace", "width"],
    "ins": ["datetime"],
    "li": ["type", "value"],
    "ol": ["reversed", "start", "type"],
    "table": [
      "bgcolor", "border", "cellpadding", "cellspacing", "frame", "height", "rules", "summary",
      "width",
    ],
    "tbody": ["bgcolor", "height", "valign"],
    "td": [
      "abbr", "bgcolor", "colspan", "headers", "height", "nowrap", "rowspan", "scope", "valign",
      "width",
    ],
    "tfoot": ["bgcolor", "height", "valign"],
    "th": [
      "abbr", "bgcolor", "colspan", "headers", "height", "nowrap", "rowspan", "scope", "valign",
      "width",
    ],
    "thead": ["bgcolor", "height", "valign"],
    "time": ["datetime"],
    "tr": ["bgcolor", "height", "valign"],
    "ul": ["type"],
  ]

  /// Marks an image whose remote address the sanitiser removed (value ``blockedImageValue``), so
  /// that a UI can show the place and offer to load images. Not on the allow-list: only the
  /// sanitiser writes it, a marker in the input is dropped, so a sender cannot forge it.
  static let blockedImageAttribute = "data-mail-remote-image"
  /// The value of ``blockedImageAttribute``.
  static let blockedImageValue = "blocked"

  /// Whether `attribute` (in lower case) is allowed on `element`.
  static func allows(_ attribute: String, on element: String) -> Bool {
    globalAttributes.contains(attribute) || elementAttributes[element]?.contains(attribute) == true
  }
}
