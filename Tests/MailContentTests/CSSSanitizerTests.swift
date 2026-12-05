import Testing

@testable import MailContent

@Suite struct CSSSanitizerTests {
  private func declarations(_ css: String, remoteImages: Bool = false) -> String {
    var sanitizer = CSSSanitizer(remoteImagesAllowed: remoteImages)
    return sanitizer.declarations(css)
  }

  private func stylesheet(_ css: String, remoteImages: Bool = false) -> String {
    var sanitizer = CSSSanitizer(remoteImagesAllowed: remoteImages)
    return sanitizer.stylesheet(css)
  }

  // MARK: Tokenizer

  @Test func escapesAndCommentsAreReadAsABrowserReadsThem() {
    #expect(CSSTokenizer.tokens("\\75rl(x)") == [.url("x")])
    #expect(CSSTokenizer.tokens("u\\72 l(x)") == [.url("x")])
    #expect(
      CSSTokenizer.tokens("UrL( 'x' )") == [
        .function("UrL"), .whitespace, .string("x"),
        .whitespace, .closeParen,
      ])
    #expect(
      CSSTokenizer.tokens("ur/**/l(x)") == [
        .ident("ur"), .function("l"), .ident("x"),
        .closeParen,
      ])
    #expect(CSSTokenizer.tokens("e\\78pression(") == [.function("expression")])
    #expect(CSSTokenizer.tokens("\\@import") == [.ident("@import")])
    #expect(CSSTokenizer.tokens("@\\69mport") == [.atKeyword("import")])
    #expect(CSSTokenizer.tokens("'a\\\nb' \"c") == [.string("ab"), .whitespace, .string("c")])
    #expect(CSSTokenizer.tokens("'a\nb'").first == .badString)
    #expect(CSSTokenizer.tokens("url(a b)") == [.badURL])
    #expect(CSSTokenizer.tokens("\\0 \\110000 ") == [.ident("\u{FFFD}\u{FFFD}")])
    #expect(
      CSSTokenizer.tokens("1.5em -2px +.5% 1e3 #fff")
        == [
          .dimension("1.5", unit: "em"), .whitespace, .dimension("-2", unit: "px"), .whitespace,
          .percentage("+.5"), .whitespace, .number("1e3"), .whitespace, .hash("fff"),
        ])
    #expect(CSSTokenizer.tokens("/* unterminated") == [])
  }

  // MARK: Declarations

  @Test func allowedDeclarationsAreWrittenOutCanonically() {
    #expect(
      declarations(
        " COLOR : Red ; font: bold 12px/1.5 Arial, 'Helvetica Neue', sans-serif;"
          + " width: calc(100% - 20px) !IMPORTANT; margin:0 auto")
        == "color:Red;font:bold 12px/1.5 Arial, \"Helvetica Neue\", sans-serif;"
        + "width:calc(100% - 20px)!important;margin:0 auto")
    #expect(
      declarations("color: rgb(0, 0, 0); background: linear-gradient(red, #00f)")
        == "color:rgb(0, 0, 0);background:linear-gradient(red, #00f)")
  }

  @Test func propertiesOffTheListAreDropped() {
    #expect(
      declarations(
        "behavior: url(x.htc); -moz-binding: url(x.xml#y); --x: 1; content: 'x'; cursor: auto;"
          + " filter: url(#f); transform: scale(2); z-index: 9; color: blue")
        == "color:blue")
  }

  @Test func overlayPositionsAreDropped() {
    #expect(declarations("position: fixed; top: 0") == "top:0")
    #expect(declarations("position: STICKY") == "")
    #expect(declarations("position: absolute") == "")
    #expect(declarations("position: \\66ixed") == "")
    #expect(declarations("position: fixed !important") == "")
    #expect(
      declarations("position: relative; position: static") == "position:relative;position:static")
  }

  @Test func functionsThatLoadOrRunAreDropped() {
    for css in [
      "width: expression(alert(1))", "width: e\\78pression(alert(1))",
      "width: EXPRESSION(alert(1))", "background-image: image-set('a.png' 1x)",
      "background-image: -webkit-image-set(url(a.png) 1x)", "color: var(--x)",
      "width: attr(data-x)", "background: cross-fade(url(a.png), red)",
      "background: element(#x)", "background: paint(x)", "background-image: src('x.png')",
      "width: env(safe-area-inset-left)",
    ] {
      #expect(declarations(css) == "", "\(css)")
    }
  }

  @Test func urlIsKeptOnlyForAllowedImagesInImageProperties() {
    #expect(declarations("background: url(cid:a)") == "background:url(\"cid:a\")")
    #expect(
      declarations("list-style-image: url('data:image/png;base64,AAAA')")
        == "list-style-image:url(\"data:image/png;base64,AAAA\")")
    #expect(
      declarations("background: #fff url(https://t.example/a.png) no-repeat")
        == "background:#fff none no-repeat")
    #expect(
      declarations("background: url(https://t.example/a.png)", remoteImages: true)
        == "background:url(\"https://t.example/a.png\")")
    #expect(declarations("background: url('javascript:alert(1)')") == "background:none")
    // Unquoted, the parenthesis makes it a malformed address, which drops the declaration.
    #expect(declarations("background: url(javascript:alert(1))") == "")
    #expect(declarations("background: url(data:image/svg+xml,x)") == "background:none")
    #expect(declarations("background: url(relative.png)") == "background:none")
    #expect(declarations("background: \\75rl(https://t.example/a.png)") == "background:none")
    #expect(declarations("background: URL( \"https://t.example/a.png\" )") == "background:none")
    // Only in image properties, and never inside another function.
    #expect(declarations("color: url(cid:a)") == "")
    #expect(declarations("background: linear-gradient(url(cid:a), red)") == "")
  }

  @Test func blockedRemoteImagesAreCounted() {
    var sanitizer = CSSSanitizer(remoteImagesAllowed: false)
    _ = sanitizer.declarations("background: url(https://a/1.png), url(http://a/2.png)")
    _ = sanitizer.stylesheet(".x { background-image: url('https://a/3.png') }")
    #expect(sanitizer.blockedRemoteImages == 3)
  }

  @Test func escapedAndMalformedDeclarationsDoNotGetThrough() {
    #expect(
      declarations("color: \"</style><script>\"") == "color:\"\\3c /style\\3e \\3c script\\3e \"")
    #expect(declarations("color: red; }; a { color: blue") == "color:red")
    #expect(declarations("color: \"unterminated") == "color:\"unterminated\"")
    // A line break ends a string as invalid; the quote after it opens a new string, as in a
    // browser, which swallows the rest.
    #expect(declarations("color: 'a\nb'; width: 1px") == "")
    #expect(declarations("color: 'a\nb; width: 1px") == "width:1px")
    #expect(declarations("@import url(x.css); color: red") == "color:red")
    #expect(declarations("color: red <b>") == "")
    #expect(declarations("color: red ! ie") == "")
    #expect(declarations("font-family: a\\3c b") == "font-family:a\\3c b")
    #expect(declarations("width: \\31 0px") == "width:\\31 0px")
    #expect(declarations("margin: 1\\65 3px") == "margin:1\\65 3px")
    #expect(declarations("color: red/**/blue") == "color:red/**/blue")
  }

  @Test func deepNestingIsDroppedWithoutRecursingWithoutBound() {
    let deep = "width: calc(" + String(repeating: "calc(", count: 10_000) + "1px"
    #expect(declarations(deep) == "")
    #expect(declarations(deep + "; color: red") == "")
    #expect(declarations(String(repeating: "(", count: 100_000)) == "")
  }

  // MARK: Style sheets

  @Test func styleRulesAndMediaBlocksAreKept() {
    #expect(
      stylesheet(
        "p { color: red } a[href^=\"https\"]:not(.x) > b + i ~ u, #id.c { width: 1px }"
          + " @media screen and (max-width: 600px) { .x { width: 100% !important } }")
        == "p{color:red}\na[href^=\"https\"]:not(.x) > b + i ~ u, #id.c{width:1px}\n"
        + "@media screen and (max-width: 600px){.x{width:100%!important}}")
  }

  @Test func atRulesOtherThanMediaAreDropped() {
    #expect(
      stylesheet(
        "@import url(https://t.example/x.css); @import 'y.css'; @font-face { font-family: X;"
          + " src: url(https://t.example/f.woff2) } @charset 'utf-8'; @namespace url(x);"
          + " @supports (display: grid) { .a { color: red } } @keyframes k { from { color: red } }"
          + " @page { margin: 1cm } @\\69mport url(z.css); p { color: blue }")
        == "p{color:blue}")
    #expect(
      stylesheet("@media (min-width: 1px) { @import url(x.css); .y { color: red } }")
        == "@media (min-width: 1px){.y{color:red}}")
    #expect(stylesheet("@media url(x) { .y { color: red } }") == "")
  }

  @Test func whiteSpaceAfterAnEscapeIsKept() {
    // The space that ends `\3e ` is part of the escape; the descendant combinator needs another.
    #expect(stylesheet(".d\\3e  .x { color: red }") == ".d\\3e  .x{color:red}")
    #expect(stylesheet(".d\\3e .x { color: red }") == ".d\\3e .x{color:red}")
  }

  @Test func rulesWithUnsafeSelectorsOrNoDeclarationsAreDropped() {
    #expect(
      stylesheet("p < q { color: red } p { behavior: url(x) } q { color: blue }")
        == "q{color:blue}")
    #expect(stylesheet("p:url(x) { color: red } p:has(a) { color: red }") == "")
    #expect(stylesheet(".a::before { content: url(https://t.example/a.png) }") == "")
    #expect(stylesheet("p { color: red") == "p{color:red}")
    #expect(stylesheet("p") == "")
    #expect(stylesheet("<!-- p { color: red } -->") == "p{color:red}")
  }

  @Test func writtenStyleSheetsNeverHoldMarkup() {
    let output = stylesheet(
      ".a{color:red}/*</style><script>alert(1)</script>*/ .b { font-family: \"</style>\" }"
        + " .c\\3c/style\\3e { color: red } .d\\3c \\2f style\\3e { color: red }")
    #expect(!output.contains("<"))
    #expect(
      output
        == ".a{color:red}\n.b{font-family:\"\\3c /style\\3e \"}\n.d\\3c \\2f style\\3e {color:red}")
  }
}
