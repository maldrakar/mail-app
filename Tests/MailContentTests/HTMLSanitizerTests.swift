import Foundation
import SwiftSoup
import Testing

@testable import MailContent

/// The whole output document for a body (and head) as the sanitiser serialises it.
func sanitisedDocument(body: String, head: String = "") -> String {
  "<html><head>\(head)</head><body>\(body)</body></html>"
}

func sanitise(_ html: String, _ remoteImages: RemoteImagePolicy = .blocked) -> SanitizedHTML {
  HTMLSanitizer().sanitize(html, remoteImages: remoteImages)
}

/// Every hostile or odd input the tests use; each must give safe output that sanitising again
/// leaves unchanged.
enum SanitizerFixtures {
  static let all: [String] = [
    // Code
    "<p>a<script>alert(1)</script>b</p>",
    "<script src=https://evil.example/x.js></script><p>x</p>",
    "<head><script>alert(1)</script></head><body>x</body>",
    "<p onclick=alert(1) OnMouseOver='x' onerror=y>t</p><img src=cid:a onload=alert(1)>",
    "<body onload=alert(1) bgcolor=#fff background=https://t.example/bg.png>x</body>",
    // Links
    "<a href=javascript:alert(1)>x</a>",
    "<a href=' javascript:alert(1)'>x</a>",
    "<a href='java\tscript:alert(1)'>x</a>",
    "<a href='java\nscript:alert(1)'>x</a>",
    "<a href='java&#x09;script:alert(1)'>x</a>",
    "<a href='&#106;avascript:alert(1)'>x</a>",
    "<a href='javascript&colon;alert(1)'>x</a>",
    "<a href='JaVaScRiPt:alert(1)'>x</a>",
    "<a href='&#x01;javascript:alert(1)'>x</a>",
    "<a href='java&#0;script:alert(1)'>x</a>",
    "<a href='vbscript:msgbox(1)'>x</a>",
    "<a href='data:text/html;base64,PHNjcmlwdD5hbGVydCgxKTwvc2NyaXB0Pg=='>x</a>",
    "<a href='file:///etc/passwd'>x</a>",
    "<a href='ftp://example.com/'>x</a>",
    "<a href=\"https:javascript:alert(1)\">x</a>",
    "<a href=\"http:\\\\evil.example\">x</a>",
    "<a href='//evil.example/'>x</a>",
    "<a href='relative/page.html'>x</a>",
    "<a href='https://example.com/a?b=1&amp;c=2'>ok</a><a href='mailto:a@example.com'>m</a>",
    "<a href='#section'>f</a><a name=section>s</a>",
    "<a href='HTTP://EXAMPLE.COM/'>u</a><a href=' https://example.com/ '>t</a>",
    // Embedded documents, plug-ins, forms
    "<iframe src=https://evil.example/></iframe><p>x</p>",
    "<iframe srcdoc='<script>alert(1)</script>'></iframe>",
    "<object data=https://evil.example/x.swf><param name=a value=b>fallback</object>",
    "<embed src=https://evil.example/x.swf>",
    "<applet code=X.class>a</applet>",
    "<frameset><frame src=https://evil.example/></frameset>",
    "<form action=https://evil.example/><input name=p type=password><button formaction=https://evil.example/>Go</button><select><option>1</select><textarea>t</textarea>text</form>",
    // Head
    "<meta http-equiv=refresh content='0;url=https://evil.example/'><p>x</p>",
    "<head><meta http-equiv=refresh content='0;url=javascript:alert(1)'></head>",
    "<base href=https://evil.example/><a href=page>x</a><img src=pic.png>",
    "<link rel=stylesheet href=https://evil.example/x.css><link rel=prefetch href=https://t.example/>",
    "<link rel=preload as=font href=https://t.example/f.woff2><p>x</p>",
    "<title>Title</title><p>x</p>",
    // Images
    "<img src=https://t.example/p.gif alt=Logo width=10 height=20>",
    "<img src=http://t.example/p.gif><img src=HTTPS://t.example/q.gif>",
    "<img src=cid:logo@example.com alt=Logo>",
    "<img src='data:image/png;base64,iVBORw0KGgo='>",
    "<img src='data:image/svg+xml;base64,PHN2Zz48L3N2Zz4='>",
    "<img src='data:text/html,<script>alert(1)</script>'>",
    "<img src=javascript:alert(1)><img src=x onerror=alert(1)><img src=//t.example/p.gif>",
    "<img src=cid:a srcset='https://t.example/a.png 2x'><img src=cid:b ping=https://t.example/>",
    "<img src=cid:a data-mail-remote-image=blocked><img data-mail-remote-image=other>",
    "<picture><source srcset=https://t.example/a.webp><img src=cid:a></picture>",
    "<video src=https://t.example/v.mp4 poster=https://t.example/p.png></video>",
    "<audio src=https://t.example/a.mp3></audio><bgsound src=https://t.example/a.wav>",
    "<table background=https://t.example/bg.png><tr><td background=https://t.example/c.png>x</td></tr></table>",
    "<input type=image src=https://t.example/i.png>",
    "<a href=https://example.com/ ping=https://t.example/ping>x</a>",
    // CSS
    "<div style='background: url(https://t.example/bg.png)'>x</div>",
    "<div style=\"background-image: url('https://t.example/bg.png'); color: red\">x</div>",
    "<div style='background: \\75rl(https://t.example/bg.png)'>x</div>",
    "<div style='background: u\\72l(https://t.example/bg.png)'>x</div>",
    "<div style='background: ur/**/l(https://t.example/bg.png)'>x</div>",
    "<div style='background: URL(https://t.example/bg.png)'>x</div>",
    "<div style='background-image: image-set(\"https://t.example/a.png\" 1x)'>x</div>",
    "<div style='background-image: -webkit-image-set(url(https://t.example/a.png) 1x)'>x</div>",
    "<div style='width: expression(alert(1))'>x</div>",
    "<div style='width: e\\78pression(alert(1))'>x</div>",
    "<div style='width: exp/**/ression(alert(1))'>x</div>",
    "<div style='behavior: url(x.htc); -moz-binding: url(x.xml#y); color: blue'>x</div>",
    "<div style='position: fixed; top: 0; left: 0'>x</div><div style='position:STICKY'>y</div>",
    "<div style='position: absolute'>x</div><div style='position: relative; top: 2px'>y</div>",
    "<div style='@import url(https://t.example/x.css); color: red'>x</div>",
    "<div style='color: red; font-family: \"</style><script>alert(1)</script>\"'>x</div>",
    "<div style='color: var(--x); --x: url(https://t.example/a.png)'>x</div>",
    "<div style='list-style-image: url(cid:bullet); background: #fff url(data:image/png;base64,AAAA)'>x</div>",
    "<div style='background: url(data:image/svg+xml;base64,PHN2Zz48L3N2Zz4=)'>x</div>",
    "<div style='background: url(javascript:alert(1))'>x</div>",
    "<div style='cursor: url(https://t.example/c.cur), auto; content: url(https://t.example/c.png)'>x</div>",
    "<div style='color: red; width: 100px !important; font: bold 12px/1.5 Arial, \"Helvetica Neue\", sans-serif'>x</div>",
    "<div style='color: rgb(0, 0, 0); width: calc(100% - 20px); background: linear-gradient(red, blue)'>x</div>",
    "<div style='color: red; }; a { color: blue'>x</div>",
    "<div style='color: \"unterminated'>x</div>",
    "<div style='margin: 1\\65 3px; padding: \\31 0px'>x</div>",
    "<style>@import url(https://t.example/x.css); p { color: red }</style><p>x</p>",
    "<style>@import 'https://t.example/x.css';</style>",
    "<style>@font-face { font-family: X; src: url(https://t.example/f.woff2) }</style>",
    "<style>.a { background: url(https://t.example/a.png) } .b { background: url(cid:b) }</style>",
    "<style>.a { background-image: image-set(url(https://t.example/a.png) 1x) }</style>",
    "<style>.a { width: expression(alert(1)) } .b { behavior: url(x.htc) }</style>",
    "<style>.a { background: \\75rl(https://t.example/a.png) }</style>",
    "<style>.a { position: fixed } .b { color: red; position: sticky }</style>",
    "<style>p { color: red } </style><script>alert(1)</script><style> a { color: blue }</style>",
    "<style>a[href^=\"https\"]::after, a:not(.x) > b + i ~ u { color: red }</style>",
    "<style>@media screen and (max-width: 600px) { .x { width: 100% !important } }</style>",
    "<style>@media (min-width: 1px) { @import url(x.css); .y { color: red } }</style>",
    "<style>@supports (display: grid) { .x { display: grid } } @keyframes k { from { color: red } }</style>",
    "<style>@namespace url(http://www.w3.org/1999/xhtml); @charset 'utf-8'; @page { margin: 1cm }</style>",
    "<style><!-- p { color: red } --></style>",
    "<style>p { color: red }</style><style>q</style>",
    "<style>.a::before { content: url(https://t.example/a.png) }</style>",
    "<style>.a { --x: url(https://t.example/a.png); background: var(--x) }</style>",
    "<style>.a{color:red}/*</style><script>alert(1)</script>*/</style>",
    "<style>p { color: red;; ; color:blue }; p { color: green }</style>",
    // Foreign content
    "<svg><script>alert(1)</script></svg>after",
    "<svg><a xlink:href=javascript:alert(1)><text>click</text></a></svg>",
    "<svg><image xlink:href=https://t.example/a.png /></svg>",
    "<svg onload=alert(1)><use href=https://evil.example/x.svg#a /></svg>",
    "<math><maction actiontype=statusline xlink:href=javascript:alert(1)>x</maction></math>",
    "<math href=javascript:alert(1)>x</math>",
    // Mutation XSS
    "<noscript><p title=\"</noscript><img src=x onerror=alert(1)>\"></noscript>",
    "<svg><style><img src=x onerror=alert(1)></style></svg>",
    "<math><mtext><table><mglyph><style><img src=x onerror=alert(1)>",
    "<math><mtext><table><mglyph><style><!--</style><img title=\"--&gt;&lt;img src=1 onerror=alert(1)&gt;\">",
    "<form><math><mtext></form><form><mglyph><style></math><img src onerror=alert(1)>",
    "<svg></p><style><a id=\"</style><img src=1 onerror=alert(1)>\">",
    "<svg><p><style><a id=\"</style><img src=1 onerror=alert(1)>\">",
    "<math><mi><mglyph><svg><mtext><textarea><path id=\"</textarea><img onerror=alert(1) src=1>\">",
    "<a href=\"&#x6A;avascript:alert(1)\">x</a><xmp><img src=x onerror=alert(1)></xmp>",
    "<noembed><img title=\"</noembed><img src onerror=alert(1)>\"></noembed>",
    "<noframes><img title=\"</noframes><img src onerror=alert(1)>\"></noframes>",
    "<iframe><img title=\"</iframe><img src onerror=alert(1)>\"></iframe>",
    "<textarea><img title=\"</textarea><img src onerror=alert(1)>\"></textarea>",
    "<title><img title=\"</title><img src onerror=alert(1)>\"></title>",
    "<template><img src=x onerror=alert(1)></template>",
    "<plaintext><img src=x onerror=alert(1)>",
    "<p title='&lt;/p&gt;&lt;img src=x onerror=alert(1)&gt;'>x</p>",
    "<!--><img src=x onerror=alert(1)>-->",
    "<!-- --!><img src=x onerror=alert(1)> -->",
    "<![CDATA[<img src=x onerror=alert(1)>]]>",
    "<?xml version=\"1.0\"?><img src=x onerror=alert(1)>",
    "<table><a href=javascript:alert(1)>x</a><tr><td>y</td></tr></table>",
    "<a><table><a href=javascript:alert(1)>x</a></table></a>",
    "<select><img src=x onerror=alert(1)></select>",
    "<div id=\"x\" class=\"&quot; onmouseover=alert(1) x=&quot;\">y</div>",
    "<img src=\"x` `<script>alert(1)</script>\"` `>",
    // Malformed
    "<p>unclosed <b>bold <i>both",
    "a</ b</p></div></table>c</",
    "<<p>>x<</p>",
    "<table><tr><td>a<td>b<tr><td>c</table>",
    "<div<p>x</div>",
    "<p>&amp;&lt;&gt;&quot;&#39;&nbsp;&notanentity;&#xFFFFFF;&#0;</p>",
    "\u{0}<p>\u{0}x\u{0}</p>",
    "<p>emoji 😀 and Cyrillic Привет and RTL \u{202E}txt</p>",
    "",
    "plain text, no tags",
    "<html><body><p>Hi</p></body></html><p>after</p>",
    // Error recovery (the first pass's tree-building rules)
    "<p><font face=Arial>text</p><p>more",
    "<b><i>x</b>y</i>",
    "<b>a<div>b</b>c</div>",
    "<b id=1><table><tr><td></b></td></tr></table>x",
    "<i><i><a>x<a>y",
    "<a href=#1>x<a href=#2>y",
    "<div><b id=1><b id=2><b id=3></div><div>x</div><div>y</div>",
    "<span><span><li>x<li>y",
    "<ul><li>a<li>b</ul><dl><dt>t<dd>d</dl>",
    "<h1>a<h2>b</h1>c",
    "<table><span>x</span><tr><td>y",
    "<table><td>a<table><tr><td>b</table>c</table>",
    "<button>a<button>b</button>c",
    "<select><option>a<option>b</select>c",
    "<svg><p>breaks out</p></svg>",
    "<svg><foreignObject><p>inside</p></foreignObject></svg>after",
    "<x-script>alert(1)</x-script><x-img src=x onerror=alert(1)><x-b>t</x-b>",
    "a&am<!-- -->p;b",
    "<pre>\nfirst line</pre><xmp><b>&amp;</b></xmp>",
    "<p title=\"a\" title=\"b\" TITLE=c>x</p><div id='\"quoted\"'>y</div>",
    "<html><head><style>p{color:red}</style></head><body bgcolor=\"#ffffff\" text=\"#000000\"><table width=\"600\" cellpadding=\"0\"><tr><td align=\"center\" style=\"padding:10px\"><a href=\"https://example.com/\"><img src=\"https://t.example/logo.png\" alt=\"Logo\" width=\"100\"></a></td></tr></table></body></html>",
  ]
}

@Suite struct HTMLSanitizerTests {
  // MARK: Every fixture

  @Test(arguments: SanitizerFixtures.all) func outputIsSafeWhenParsedAgain(input: String) throws {
    for policy in [RemoteImagePolicy.blocked, .allowed] {
      let output = sanitise(input, policy).html
      let violations = try SanitizerOutputCheck.violations(
        output, remoteImagesAllowed: policy == .allowed)
      #expect(violations.isEmpty, "\(input) -> \(output)")
    }
  }

  @Test(arguments: SanitizerFixtures.all) func sanitisingTwiceChangesNothing(input: String) {
    for policy in [RemoteImagePolicy.blocked, .allowed] {
      let once = sanitise(input, policy)
      let twice = sanitise(once.html, policy)
      // Except for the marks on blocked remote images, which only the sanitiser writes: the
      // second pass takes them for a sender's and drops them.
      let unmarked = once.html.replacingOccurrences(
        of: " data-mail-remote-image=\"blocked\"", with: "")
      #expect(twice.html == unmarked, "\(input)")
      #expect(sanitise(twice.html, policy).html == twice.html, "\(input)")
    }
  }

  // MARK: Code

  @Test func scriptsAreRemovedWithTheirContent() {
    #expect(
      sanitise("<p>a<script>alert(1)</script>b</p>").html
        == sanitisedDocument(body: "<p>ab</p>"))
    #expect(
      sanitise("<head><script src=x.js></script></head><body>x<script>y</script></body>").html
        == sanitisedDocument(body: "x"))
  }

  @Test func eventHandlersAreRemoved() throws {
    let output = sanitise(
      "<p onclick=alert(1) OnMouseOver='x' class=c>t</p><img src=cid:a onerror=alert(1)>"
    ).html
    #expect(output == sanitisedDocument(body: "<p class=\"c\">t</p><img src=\"cid:a\" />"))
    let document = try SwiftSoup.parseHTML(output)
    for element in try document.getAllElements() {
      for attribute in element.getAttributes() ?? Attributes() {
        #expect(!attribute.getKey().lowercased().hasPrefix("on"))
      }
    }
  }

  // MARK: Links

  static let hostileLinks = [
    "javascript:alert(1)", " javascript:alert(1)", "\u{1}javascript:alert(1)",
    "java\tscript:alert(1)", "java\nscript:alert(1)", "java\rscript:alert(1)",
    "java&#x09;script:alert(1)", "java&#10;script:alert(1)", "&#106;avascript:alert(1)",
    "&#x6A;&#x61;&#x76;&#x61;script:alert(1)", "javascript&colon;alert(1)",
    "JaVaScRiPt:alert(1)", "JAVASCRIPT:alert(1)", "java&#0;script:alert(1)",
    "java\u{0}script:alert(1)", "javascript\u{FF1A}alert(1)", "vbscript:msgbox(1)",
    "VBScript:msgbox(1)", "data:text/html;base64,PHNjcmlwdD5hbGVydCgxKTwvc2NyaXB0Pg==",
    "data:text/html,<script>alert(1)</script>", " DATA:text/html,x", "data:image/png;base64,AAAA",
    "file:///etc/passwd", "ftp://example.com/", "x-unknown:thing", "//evil.example/",
    "relative/page.html", "/absolute/path", "?query", "", "   ", "http", "javascript",
  ]

  @Test(arguments: hostileLinks) func linksOtherThanWebAndMailLoseTheirAddress(href: String) {
    let escaped = href.replacingOccurrences(of: "\"", with: "&quot;")
    #expect(
      sanitise("<a href=\"\(escaped)\">x</a>").html == sanitisedDocument(body: "<a>x</a>"))
  }

  @Test func webMailAndFragmentLinksAreKept() {
    #expect(
      sanitise(
        "<a href='https://example.com/a?b=1&amp;c=2'>s</a><a href=http://example.com/>h</a>"
          + "<a href='mailto:a@example.com?subject=Hi'>m</a><a href='#top'>f</a>"
      ).html
        == sanitisedDocument(
          body: "<a href=\"https://example.com/a?b=1&amp;c=2\">s</a>"
            + "<a href=\"http://example.com/\">h</a>"
            + "<a href=\"mailto:a@example.com?subject=Hi\">m</a><a href=\"#top\">f</a>"))
    // White space a browser ignores is removed; the address is kept as the browser reads it.
    #expect(
      sanitise("<a href=' HTTPS://exa\tmple.com/\n'>x</a>").html
        == sanitisedDocument(body: "<a href=\"https://example.com/\">x</a>"))
    // A browser's URL parser skips any slashes and backslashes after `http:` and `https:`.
    #expect(
      sanitise("<a href='https:javascript:alert(1)'>x</a><a href='http:\\\\evil.example'>y</a>")
        .html
        == sanitisedDocument(
          body: "<a href=\"https://javascript:alert(1)\">x</a>"
            + "<a href=\"http://evil.example\">y</a>"))
    #expect(
      sanitise("<img src='https:/\\t.example/a.png'>", .allowed).html
        == sanitisedDocument(body: "<img src=\"https://t.example/a.png\" />"))
  }

  // MARK: Embedded documents, forms, head

  @Test func framesObjectsAndPluginsAreRemoved() {
    #expect(
      sanitise(
        "<iframe src=https://evil.example/>inner</iframe><object data=x.swf><param name=a>"
          + "fallback</object><embed src=x.swf><applet code=X>a</applet><p>kept</p>"
      ).html == sanitisedDocument(body: "<p>kept</p>"))
  }

  @Test func formsLoseTheirControlsButKeepTheirText() {
    #expect(
      sanitise(
        "<form action=https://evil.example/ method=post>Name <input name=n> <select><option>o"
          + "</select><textarea>t</textarea><button formaction=https://evil.example/>Go</button>"
          + "</form>"
      ).html == sanitisedDocument(body: "Name  "))
  }

  @Test func metaBaseLinkAndTitleAreRemoved() {
    #expect(
      sanitise(
        "<head><meta http-equiv=refresh content='0;url=https://evil.example/'><base "
          + "href=https://evil.example/><link rel=stylesheet href=https://evil.example/x.css>"
          + "<title>T</title></head><body><a href=page>x</a></body>"
      ).html == sanitisedDocument(body: "<a>x</a>"))
  }

  @Test func loadingAttributesAreRemoved() {
    #expect(
      sanitise(
        "<img src=cid:a srcset='https://t.example/a.png 2x' ping=https://t.example/>"
          + "<table background=https://t.example/bg.png><tr><td background=x.png>c</td></tr>"
          + "</table><a href=https://example.com/ ping=https://t.example/ target=_blank>l</a>"
      ).html
        == sanitisedDocument(
          body: "<img src=\"cid:a\" /><table><tbody><tr><td>c</td></tr></tbody></table>"
            + "<a href=\"https://example.com/\">l</a>"))
  }

  // MARK: Images

  @Test func localImagesAreKeptAndSVGDataIsNot() {
    #expect(
      sanitise(
        "<img src=cid:logo@example.com alt=Logo><img src='data:image/png;base64,iVBORw0KGgo='>"
          + "<img src='data:image/svg+xml;base64,PHN2Zz48L3N2Zz4=' alt=s>"
          + "<img src='data:text/html,x'>"
      ).html
        == sanitisedDocument(
          body: "<img src=\"cid:logo@example.com\" alt=\"Logo\" />"
            + "<img src=\"data:image/png;base64,iVBORw0KGgo=\" /><img alt=\"s\" /><img />"))
  }

  @Test func remoteImagesAreRemovedAndMarkedWhenBlocked() throws {
    let result = sanitise(
      "<img src=https://t.example/a.png alt=Logo width=10><img src=http://t.example/b.gif>"
        + "<img src=cid:c><div style='background: url(https://t.example/bg.png)'>x</div>")
    #expect(result.blockedRemoteImages == 3)
    #expect(result.hasBlockedRemoteImages)
    #expect(
      result.html
        == sanitisedDocument(
          body: "<img data-mail-remote-image=\"blocked\" alt=\"Logo\" width=\"10\" />"
            + "<img data-mail-remote-image=\"blocked\" /><img src=\"cid:c\" />"
            + "<div style=\"background:none\">x</div>"))
    let document = try SwiftSoup.parseHTML(result.html)
    let marked = try document.select("img[data-mail-remote-image=blocked]")
    #expect(marked.size() == 2)
    #expect(try marked.first()?.attr("alt") == "Logo")
    #expect(try document.select("img[src^=http]").isEmpty())
  }

  @Test func remoteImagesAreKeptWhenAllowedAndNothingElseRemoteIs() throws {
    let input =
      "<head><link rel=stylesheet href=https://evil.example/x.css>"
      + "<style>@import url(https://evil.example/y.css); @font-face { font-family: F; "
      + "src: url(https://evil.example/f.woff2) } .a { background: url(https://t.example/bg.png) }"
      + "</style></head><body><img src=https://t.example/a.png alt=A>"
      + "<iframe src=https://evil.example/frame></iframe><video src=https://evil.example/v.mp4>"
      + "</video><img src=cid:c srcset='https://evil.example/2x.png 2x'>"
      + "<div style='background-image: url(https://t.example/b.png)'>x</div></body>"
    let result = sanitise(input, .allowed)
    #expect(result.blockedRemoteImages == 0)
    #expect(!result.hasBlockedRemoteImages)
    #expect(
      result.html
        == sanitisedDocument(
          body: "<img src=\"https://t.example/a.png\" alt=\"A\" /><img src=\"cid:c\" />"
            + "<div style=\"background-image:url(&quot;https://t.example/b.png&quot;)\">x</div>",
          head: "<style>.a{background:url(\"https://t.example/bg.png\")}</style>"))
    #expect(try SanitizerOutputCheck.violations(result.html, remoteImagesAllowed: true).isEmpty)
    #expect(!result.html.contains("evil.example"))
  }

  @Test func theBlockedMarkerIsWrittenOnlyByTheSanitiser() {
    // A marker in the input is dropped and not counted, whatever it is on.
    let forged = sanitise(
      "<img data-mail-remote-image=blocked alt=a><img data-mail-remote-image=x>"
        + "<p data-mail-remote-image=blocked>t</p>")
    #expect(forged.html == sanitisedDocument(body: "<img alt=\"a\" /><img /><p>t</p>"))
    #expect(forged.blockedRemoteImages == 0)
    #expect(!forged.hasBlockedRemoteImages)
    // Never beside an address that is kept, before or after the address, nor counted then.
    for policy in [RemoteImagePolicy.blocked, .allowed] {
      let local = sanitise(
        "<img data-mail-remote-image=blocked src=cid:a><img src=cid:b data-mail-remote-image=blocked>",
        policy)
      #expect(local.html == sanitisedDocument(body: "<img src=\"cid:a\" /><img src=\"cid:b\" />"))
      #expect(local.blockedRemoteImages == 0)
    }
    let allowed = sanitise(
      "<img src=https://t.example/x data-mail-remote-image=blocked>"
        + "<img data-mail-remote-image=blocked src=https://t.example/y>", .allowed)
    #expect(
      allowed.html
        == sanitisedDocument(
          body: "<img src=\"https://t.example/x\" /><img src=\"https://t.example/y\" />"))
    #expect(allowed.blockedRemoteImages == 0)
    // A removed address and the sender's marker on one image: one marker, counted once.
    let both = sanitise("<img data-mail-remote-image=blocked src=https://t.example/x>")
    #expect(both.html == sanitisedDocument(body: "<img data-mail-remote-image=\"blocked\" />"))
    #expect(both.blockedRemoteImages == 1)
    // Sanitising the output again drops the markers, which it cannot tell from a sender's.
    let first = sanitise("<img src=https://t.example/a.png alt=a><img src=cid:b>")
    #expect(first.blockedRemoteImages == 1)
    let second = sanitise(first.html)
    #expect(second.html == sanitisedDocument(body: "<img alt=\"a\" /><img src=\"cid:b\" />"))
    #expect(second.blockedRemoteImages == 0)
  }

  @Test func theOutputCheckRejectsLinksABrowserWouldRepair() {
    for link in [
      "https:javascript:alert(1)", "http:\\\\evil.example", "https:///evil.example",
      "http://\\evil.example", "https:evil.example", "javascript:alert(1)", "http://",
      "//evil.example", "data:text/html,x",
    ] {
      #expect(!SanitizerOutputCheck.isSafeLink(link), "\(link)")
      #expect(!SanitizerOutputCheck.isSafeImage(link, remoteImagesAllowed: true), "\(link)")
    }
    #expect(SanitizerOutputCheck.isSafeLink("https://example.com/"))
    #expect(SanitizerOutputCheck.isSafeImage("https://t.example/a.png", remoteImagesAllowed: true))
  }

  // MARK: Foreign content and mutation XSS

  @Test func svgAndMathAreRemovedWithTheirContent() {
    #expect(
      sanitise(
        "<svg><script>alert(1)</script><a xlink:href=javascript:alert(1)><text>t</text></a>"
          + "<image xlink:href=https://t.example/a.png /></svg><math href=javascript:x>m</math>"
          + "<p>after</p>"
      ).html == sanitisedDocument(body: "<p>after</p>"))
  }

  static let mutationSamples = SanitizerFixtures.all.filter {
    $0.contains("onerror") || $0.contains("<noscript") || $0.contains("<svg")
      || $0.contains("<math")
  }

  @Test(arguments: mutationSamples) func mutationSamplesYieldNoScriptHandlerOrLoad(input: String)
    throws
  {
    let output = sanitise(input).html
    let document = try SwiftSoup.parseHTML(output)
    #expect(try document.select("script, svg, math, iframe, noscript, style img").isEmpty())
    for element in try document.getAllElements() {
      for attribute in element.getAttributes() ?? Attributes() {
        let key = attribute.getKey().lowercased()
        #expect(!key.hasPrefix("on"), "\(input) -> \(output)")
        if key == "src" || key == "href" {
          #expect(
            SanitizerOutputCheck.isSafeImage(attribute.getValue(), remoteImagesAllowed: false)
              || SanitizerOutputCheck.isSafeLink(attribute.getValue()),
            "\(input) -> \(output)")
        }
      }
    }
  }

  @Test func theNoscriptSampleGivesNothingExecutable() {
    #expect(
      sanitise("<noscript><p title=\"</noscript><img src=x onerror=alert(1)>\"></noscript>").html
        == sanitisedDocument(body: ""))
    // An `img` ends SVG content, as in a browser: an HTML image, without its handler.
    #expect(
      sanitise("<svg><style><img src=x onerror=alert(1)></style></svg>").html
        == sanitisedDocument(body: "<img />"))
    #expect(
      sanitise("<math><mtext><table><mglyph><style><img src=x onerror=alert(1)>").html
        == sanitisedDocument(body: ""))
  }

  @Test func attributeTextThatLooksLikeMarkupStaysText() throws {
    let output = sanitise("<p title='&lt;/p&gt;&lt;img src=x onerror=alert(1)&gt;'>x</p>").html
    let document = try SwiftSoup.parseHTML(output)
    #expect(try document.select("img").isEmpty())
    #expect(try document.select("p").first()?.attr("title") == "</p><img src=x onerror=alert(1)>")
  }

  // MARK: Malformed input and limits

  @Test func malformedMarkupIsRepaired() {
    #expect(
      sanitise("<p>unclosed <b>bold <i>both").html
        == sanitisedDocument(body: "<p>unclosed <b>bold <i>both</i></b></p>"))
    // `</ b</p>` is a bogus comment; stray end tags are ignored.
    #expect(sanitise("a</ b</p></div></table>c</").html == sanitisedDocument(body: "ac&lt;/"))
    #expect(
      sanitise("<table><tr><td>a<td>b<tr><td>c</table>").html
        == sanitisedDocument(
          body: "<table><tbody><tr><td>a</td><td>b</td></tr><tr><td>c</td></tr></tbody></table>"))
  }

  @Test func anXMLDeclarationIsReadAsHTMLAsABrowserReadsIt() {
    // SwiftSoup's `parse` switches to its XML parser on `<?xml`; a browser does not.
    #expect(
      sanitise(
        "<?xml version=\"1.0\" encoding=\"utf-8\"?><!DOCTYPE html PUBLIC \"-//W3C//DTD XHTML 1.0"
          + " Transitional//EN\" \"http://www.w3.org/TR/xhtml1/DTD/xhtml1-transitional.dtd\">"
          + "<html xmlns=\"http://www.w3.org/1999/xhtml\"><body><p>x</p>"
          + "<img src=cid:a onerror=alert(1)><script>alert(1)</script></body></html>"
      ).html == sanitisedDocument(body: "<p>x</p><img src=\"cid:a\" />"))
  }

  @Test func tablesNestedAThousandDeepEndWithinTheDepthLimit() throws {
    let input = String(repeating: "<table><tr><td>", count: 1_000) + "deep"
    let result = sanitise(input)
    #expect(result.problems == [.depthLimitReached])
    let document = try SwiftSoup.parseHTML(result.html)
    #expect(try document.body()?.text() == "deep")
    // table, tbody, tr, td: four levels each, up to the depth limit.
    #expect(try document.select("table").size() == HTMLSanitizer.defaultMaximumDepth / 4)
    #expect(sanitise(result.html).html == result.html)
  }

  @Test func elementsBeyondTheDepthLimitAreUnwrappedToTheirText() {
    let sanitizer = HTMLSanitizer(limits: .init(maximumDepth: 2))
    let result = sanitizer.sanitize(
      "<div><p><b>x<img src=cid:a></b><style>p{color:red}</style>y</p></div>")
    #expect(result.html == sanitisedDocument(body: "<div><p>xy</p></div>"))
    #expect(result.problems == [.depthLimitReached])
  }

  @Test func aFiveMegabyteInputIsSanitised() throws {
    // Mostly text, so that the check stays quick in a debug build; the release-build
    // measurement (SanitizerMeasurementTests) covers markup-heavy newsletters.
    let block =
      "<table><tr><td style='padding: 4px; color: #333'><a href='https://example.com/x'>"
      + "<img src='https://t.example/i.png' alt='i'></a> "
      + String(repeating: "Some text &amp; more. ", count: 100) + "</td></tr></table>"
    let count = 5 * 1_024 * 1_024 / block.utf8.count + 1
    let input = String(repeating: block, count: count)
    #expect(input.utf8.count > 5 * 1_024 * 1_024)
    let result = sanitise(input)
    #expect(result.problems.isEmpty)
    #expect(result.blockedRemoteImages == count)
    let document = try SwiftSoup.parseHTML(result.html)
    #expect(try document.select("table").size() == count)
    #expect(try document.select("img[src]").isEmpty())
  }

  @Test func inputBeyondTheSizeLimitBecomesEscapedText() throws {
    let sanitizer = HTMLSanitizer(limits: .init(maximumInputBytes: 100))
    let input =
      "<html><head><style>p { color: red }</style><script>alert(1)</script></head><body>"
      + "<p onclick=x>Hello &amp; <b>welcome</b></p><!-- note --><img src=x onerror=alert(1)>"
      + String(repeating: " ", count: 100) + "</body></html>"
    let extracted = sanitizer.sanitize(input)
    #expect(extracted.problems == [.inputTooLarge])
    let document = try SwiftSoup.parseHTML(extracted.html)
    #expect(try document.body()?.text() == "Hello & welcome")
    #expect(try document.select("img, script, p, b").isEmpty())
    let fallback = sanitizer.sanitize(input, fallbackText: "Plain <b>text</b>")
    #expect(
      fallback.html
        == sanitisedDocument(
          body: "<div style=\"white-space:pre-wrap\">Plain &lt;b&gt;text&lt;/b&gt;</div>"))
    #expect(sanitizer.sanitize(fallback.html).html.count > 0)
  }

  @Test func textIsEscapedAndCharactersSurvive() {
    #expect(
      sanitise("<p>&amp;&lt;&gt;&quot; 😀 Привет</p><p>1 < 2 > 0</p>").html
        == sanitisedDocument(body: "<p>&amp;&lt;&gt;\" 😀 Привет</p><p>1 &lt; 2 &gt; 0</p>"))
  }

  @Test func keptElementsKeepTheirAllowedAttributes() {
    let input =
      "<body bgcolor=#fff text=#000 onload=x><table width=600 cellpadding=0 border=0 "
      + "align=center><tr><td valign=top colspan=2 style='padding: 10px' data-x=y>"
      + "<font face=Arial color=red size=2>t</font></td></tr></table></body>"
    #expect(
      sanitise(input).html
        == "<html><head></head><body bgcolor=\"#fff\" text=\"#000\">"
        + "<table width=\"600\" cellpadding=\"0\" border=\"0\" align=\"center\"><tbody><tr>"
        + "<td valign=\"top\" colspan=\"2\" style=\"padding:10px\">"
        + "<font face=\"Arial\" color=\"red\" size=\"2\">t</font></td></tr></tbody></table>"
        + "</body></html>")
  }
}
