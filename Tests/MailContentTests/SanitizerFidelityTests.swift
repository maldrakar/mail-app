import Testing

@testable import MailContent

/// Ordinary mail renders as it did before the first pass (``HTMLNormalizer``) was added, when
/// SwiftSoup's full error recovery built the tree: each expected output below is what that
/// single-pass sanitiser gave, except where a test says otherwise.
@Suite struct SanitizerFidelityTests {
  /// Well-formed and typically sloppy markup, and the body the single-pass sanitiser gave.
  static let unchanged: [(input: String, body: String)] = [
    // Lists with implied ends, nested lists, definition lists.
    (
      "<ul><li>one<li>two<li>three</ul><ol><li>a<ol><li>b</ol><li>c</ol>",
      "<ul><li>one</li><li>two</li><li>three</li></ul>"
        + "<ol><li>a<ol><li>b</li></ol></li><li>c</li></ol>"
    ),
    (
      "<dl><dt>a<dd>b<dt>c<dd>d</dl>",
      "<dl><dt>a</dt><dd>b</dd><dt>c</dt><dd>d</dd></dl>"
    ),
    ("<li>a<li>b", "<li>a</li><li>b</li>"),
    // Tables: implied sections and rows, nested tables, every part, attributes.
    (
      "<table><td>a</td><td>b</td></table>",
      "<table><tbody><tr><td>a</td><td>b</td></tr></tbody></table>"
    ),
    (
      "<table><tr><td><table><tr><td>inner</td></tr></table></td><td>x</td></tr></table>",
      "<table><tbody><tr><td><table><tbody><tr><td>inner</td></tr></tbody></table></td>"
        + "<td>x</td></tr></tbody></table>"
    ),
    (
      "<table><tr><td>a<td>b</tr><tr><td>c</table>",
      "<table><tbody><tr><td>a</td><td>b</td></tr><tr><td>c</td></tr></tbody></table>"
    ),
    (
      "<table>\n  <tr>\n    <td>a</td>\n  </tr>\n</table>",
      "<table>\n  <tbody><tr>\n    <td>a</td>\n  </tr>\n</tbody></table>"
    ),
    (
      "<table><caption>cap</caption><colgroup><col width=10><col></colgroup><thead><tr><th>h"
        + "</th></tr></thead><tfoot><tr><td>f</td></tr></tfoot><tbody><tr><td>b</td></tr></tbody>"
        + "</table>",
      "<table><caption>cap</caption><colgroup><col width=\"10\" /><col /></colgroup><thead><tr>"
        + "<th>h</th></tr></thead><tfoot><tr><td>f</td></tr></tfoot><tbody><tr><td>b</td></tr>"
        + "</tbody></table>"
    ),
    (
      "<table width=600 align=center><tbody bgcolor=#fff><tr valign=top><td width=50% nowrap>x"
        + "</td></tr></tbody></table>",
      "<table width=\"600\" align=\"center\"><tbody bgcolor=\"#fff\"><tr valign=\"top\">"
        + "<td width=\"50%\" nowrap>x</td></tr></tbody></table>"
    ),
    (
      "<table><tr>&nbsp;<td>a</td>x</tr></table>",
      "<table><tbody><tr>&nbsp;<td>a</td>x</tr></tbody></table>"
    ),
    (
      "<table><form><tr><td><input>a</td></tr></form></table>",
      "<table><tbody><tr><td>a</td></tr></tbody></table>"
    ),
    (
      "<table><tr><td><a href=https://e.com/><img src=cid:a border=0></a></td></tr></table>",
      "<table><tbody><tr><td><a href=\"https://e.com/\"><img src=\"cid:a\" border=\"0\" /></a>"
        + "</td></tr></tbody></table>"
    ),
    (
      "<!DOCTYPE html><p>intro<table><tr><td>cell</td></tr></table>after",
      "<p>intro</p><table><tbody><tr><td>cell</td></tr></tbody></table>after"
    ),
    // Formatting elements left open across paragraphs, blocks, list items, table cells.
    (
      "<p><i>a</p><p>b</i></p>c",
      "<p><i>a</i></p><p><i>b</i></p>c"
    ),
    ("<div><u>a</div><div>b</div>", "<div><u>a</u></div><div><u>b</u></div>"),
    (
      "<ul><li><b>a<li>b</ul>c",
      "<ul><li><b>a</b></li><li><b>b</b></li></ul><b>c</b>"
    ),
    (
      "<font color=red><b>x</font>y</b>z",
      "<font color=\"red\"><b>x</b></font><b>y</b>z"
    ),
    (
      "<font face=Arial><table><tr><td>in cell</td></tr></table>after</font>",
      "<font face=\"Arial\"><table><tbody><tr><td>in cell</td></tr></tbody></table>after</font>"
    ),
    (
      "<p><small>s<ins>i</ins><del>d</del></small><sup>1</sup></p>",
      "<p><small>s<ins>i</ins><del>d</del></small><sup>1</sup></p>"
    ),
    // Blocks, headings, paragraphs with implied ends.
    (
      "<center><table><tr><td>c</td></tr></table></center><center>text",
      "<center><table><tbody><tr><td>c</td></tr></tbody></table></center><center>text</center>"
    ),
    ("<h1>Title<h2>Sub</h2><p>x</h1>y", "<h1>Title</h1><h2>Sub</h2><p>xy</p>"),
    ("<p>a<address>b</address>c", "<p>a</p><address>b</address>c"),
    ("<div>x</p>y</div>", "<div>x<p></p>y</div>"),
    ("<span><div>a</div></span>b", "<span><div>a</div></span>b"),
    (
      "<a href='https://e.com/'><div>block link</div></a>",
      "<a href=\"https://e.com/\"><div>block link</div></a>"
    ),
    (
      "<details open><summary>s</summary>d</details>",
      "<details open><summary>s</summary>d</details>"
    ),
    (
      "<ruby>漢<rp>(</rp><rt>kan</rt><rp>)</rp></ruby>",
      "<ruby>漢<rp>(</rp><rt>kan</rt><rp>)</rp></ruby>"
    ),
    ("<pre>\nline1\n  line2</pre>", "<pre>\nline1\n  line2</pre>"),
    // Void elements, written in either form.
    (
      "a<br/>b<br>c<hr>d<img src=cid:x />e<wbr>f</br>g",
      "a<br />b<br />c<hr />d<img src=\"cid:x\" />e<wbr />f<br />g"
    ),
    // Styles in the body, entities, unknown elements, conditional comments.
    (
      "<body><style>p{color:red}</style><p>x</p><style>.a{color:blue}</style></body>",
      "<style>p{color:red}</style><p>x</p><style>.a{color:blue}</style>"
    ),
    (
      "<p>&amp; &lt; &gt; &quot; &nbsp; &copy; &eacute; &#8364; &#x20AC; &notit; &amp</p>",
      "<p>&amp; &lt; &gt; \" &nbsp; © é € € &amp;notit; &amp;</p>"
    ),
    ("<o:p>x</o:p><custom-el>y</custom-el><st1:place>z</st1:place>", "xyz"),
    (
      "a<!--[if mso]><table><tr><td><![endif]-->b<!--[if mso]></td></tr></table><![endif]-->c",
      "abc"
    ),
    ("pre<html><head><title>t</title></head><body>x</body></html>post", "prexpost"),
    // Removed elements end where a browser ends them.
    ("<p>a<button>b</button>c</p>", "<p>ac</p>"),
    ("<p>a<select><option>b</select>c</p>", "<p>ac</p>"),
    ("<p>a<textarea>b<p>c</textarea>d</p>", "<p>ad</p>"),
    ("<nobr>a</nobr><nobr>b", "ab"),
  ]

  @Test(arguments: unchanged) func ordinaryMarkupComesOutAsBefore(
    sample: (input: String, body: String)
  ) {
    #expect(sanitise(sample.input).html == sanitisedDocument(body: sample.body))
  }

  @Test func aGmailReplyComesOutAsBefore() {
    let input = """
      <div dir="ltr">Hi,<div><br></div><div>Thanks for the <i>notes</i>.</div><br><div \
      class="gmail_quote"><div dir="ltr" class="gmail_attr">On Mon, Jan 1, 2024 at 10:00 AM Bob \
      &lt;<a href="mailto:bob@example.com">bob@example.com</a>&gt; wrote:<br></div><blockquote \
      class="gmail_quote" style="margin:0px 0px 0px 0.8ex;border-left:1px solid \
      rgb(204,204,204);padding-left:1ex"><div dir="ltr">Original text<br clear="all"><div><br>\
      </div>-- <br><div dir="ltr" class="gmail_signature">Bob</div></div>
      </blockquote></div>
      """
    let body = """
      <div dir="ltr">Hi,<div><br /></div><div>Thanks for the <i>notes</i>.</div><br /><div \
      class="gmail_quote"><div dir="ltr" class="gmail_attr">On Mon, Jan 1, 2024 at 10:00 AM Bob \
      &lt;<a href="mailto:bob@example.com">bob@example.com</a>&gt; wrote:<br /></div><blockquote \
      class="gmail_quote" style="margin:0px 0px 0px 0.8ex;border-left:1px solid \
      rgb(204,204,204);padding-left:1ex"><div dir="ltr">Original text<br /><div><br /></div>-- \
      <br /><div dir="ltr" class="gmail_signature">Bob</div></div>
      </blockquote></div></div>
      """
    #expect(sanitise(input).html == sanitisedDocument(body: body))
  }

  @Test func anAppleMailReplyComesOutAsBefore() {
    let input = """
      <html><head><meta http-equiv="content-type" content="text/html; charset=utf-8"></head>\
      <body style="overflow-wrap: break-word; -webkit-nbsp-mode: space; line-break: \
      after-white-space;">Text<div><br></div><div>More text</div><div><br><blockquote \
      type="cite"><div>On 1 Jan, Bob wrote:</div><br class="Apple-interchange-newline"><div><div>\
      Quoted</div></div></blockquote></div><br></body></html>
      """
    let output = """
      <html><head></head><body style="overflow-wrap:break-word">Text<div><br /></div><div>More \
      text</div><div><br /><blockquote><div>On 1 Jan, Bob wrote:</div><br \
      class="Apple-interchange-newline" /><div><div>Quoted</div></div></blockquote></div><br />\
      </body></html>
      """
    #expect(sanitise(input).html == output)
  }

  /// The single-pass sanitiser gave the same, except that the white space between the head's
  /// elements stayed before the `style` element rather than after it.
  @Test func anOutlookMessageComesOutAsBefore() {
    let input = """
      <html xmlns:v="urn:schemas-microsoft-com:vml" xmlns:o="urn:schemas-microsoft-com:office:office"><head>
      <meta http-equiv="Content-Type" content="text/html; charset=utf-8"><meta name="Generator" content="Microsoft Word 15">
      <style><!--
      @font-face {font-family:Calibri;}
      p.MsoNormal, li.MsoNormal {margin:0cm; font-size:11.0pt; font-family:"Calibri",sans-serif;}
      @page WordSection1 {size:612.0pt 792.0pt;}
      --></style><!--[if gte mso 9]><xml><o:shapedefaults v:ext="edit" spidmax="1026" /></xml><![endif]--></head>
      <body lang="EN-US" link="#0563C1" vlink="#954F72" style="word-wrap:break-word"><div class="WordSection1">
      <p class="MsoNormal">Hi Anna,<o:p></o:p></p><p class="MsoNormal"><o:p>&nbsp;</o:p></p>
      <div><div style="border:none;border-top:solid #E1E1E1 1.0pt"><p class="MsoNormal"><b>From:</b> Bob &lt;bob@example.com&gt;<br><b>Sent:</b> Monday<o:p></o:p></p></div></div>
      <ul style="margin-top:0cm" type="disc"><li class="MsoListParagraph">One<o:p></o:p></li><li class="MsoListParagraph">Two<o:p></o:p></li></ul>
      </div></body></html>
      """
    let output = """
      <html><head><style>p.MsoNormal, li.MsoNormal{margin:0cm;font-size:11.0pt;font-family:"Calibri",sans-serif}</style>
      </head><body lang="EN-US" link="#0563C1" vlink="#954F72" style="word-wrap:break-word"><div class="WordSection1">
      <p class="MsoNormal">Hi Anna,</p><p class="MsoNormal">&nbsp;</p>
      <div><div style="border:none;border-top:solid #E1E1E1 1.0pt"><p class="MsoNormal"><b>From:</b> Bob &lt;bob@example.com&gt;<br /><b>Sent:</b> Monday</p></div></div>
      <ul style="margin-top:0cm" type="disc"><li class="MsoListParagraph">One</li><li class="MsoListParagraph">Two</li></ul>
      </div></body></html>
      """
    #expect(sanitise(input).html == output)
  }

  /// As ``anOutlookMessageComesOutAsBefore()``, white space in the head aside.
  @Test func aNewsletterComesOutAsBefore() {
    let input = """
      <!DOCTYPE html PUBLIC "-//W3C//DTD XHTML 1.0 Transitional//EN" "http://www.w3.org/TR/xhtml1/DTD/xhtml1-transitional.dtd">
      <html xmlns="http://www.w3.org/1999/xhtml"><head><meta http-equiv="Content-Type" content="text/html; charset=UTF-8">
      <title>News</title><style type="text/css">body{margin:0;padding:0} .btn a{color:#fff}
      @media only screen and (max-width:600px){.col{width:100% !important}}</style></head>
      <body style="margin:0; padding:0;" bgcolor="#eeeeee"><center>
      <table border="0" cellpadding="0" cellspacing="0" width="100%" bgcolor="#eeeeee"><tr><td align="center" valign="top">
      <table border="0" cellpadding="0" cellspacing="0" width="600" class="container"><tr><td class="col" style="padding:20px">
      <h1 style="font-size:24px">Hello &amp; welcome</h1><p>First paragraph with <a href="https://example.com/a?x=1&amp;y=2">a link</a>.</p>
      <img src="https://img.example.com/hero.png" width="600" alt="Hero" style="display:block">
      </td></tr><tr><td class="btn" bgcolor="#0066cc"><a href="https://example.com/go">Go &rarr;</a></td></tr></table>
      </td></tr></table></center></body></html>
      """
    let output = """
      <html><head><style>body{margin:0;padding:0}
      .btn a{color:#fff}
      @media only screen and (max-width:600px){.col{width:100%!important}}</style>
      </head><body style="margin:0;padding:0" bgcolor="#eeeeee"><center>
      <table border="0" cellpadding="0" cellspacing="0" width="100%" bgcolor="#eeeeee"><tbody><tr><td align="center" valign="top">
      <table border="0" cellpadding="0" cellspacing="0" width="600" class="container"><tbody><tr><td class="col" style="padding:20px">
      <h1 style="font-size:24px">Hello &amp; welcome</h1><p>First paragraph with <a href="https://example.com/a?x=1&amp;y=2">a link</a>.</p>
      <img data-mail-remote-image="blocked" width="600" alt="Hero" style="display:block" />
      </td></tr><tr><td class="btn" bgcolor="#0066cc"><a href="https://example.com/go">Go →</a></td></tr></tbody></table>
      </td></tr></tbody></table></center></body></html>
      """
    let result = sanitise(input)
    #expect(result.html == output)
    #expect(result.blockedRemoteImages == 1)
  }

  // MARK: Known differences (docs/known-limitations.md)

  /// Where the result differs from the single-pass sanitiser's, which built a browser's tree.
  @Test func misnestedMarkupComesOutAsDocumented() {
    // Formatting closed inside a block it contains ends the block: before,
    // `<b>a</b><div><b>b</b>c</div>d`.
    #expect(
      sanitise("<b>a<div>b</b>c</div>d").html
        == sanitisedDocument(body: "<b>a<div>b</div></b>cd"))
    // The same, around paragraphs: the same text in the same formatting; before,
    // `<font ...><p>Para 1</p></font><p><font ...>Para 2</font></p><p>after</p>`, and
    // `<b></b><p><b>bold para</b></p>after` (the empty paragraph takes no space).
    #expect(
      sanitise("<font face=Arial size=2><p>Para 1<p>Para 2</font><p>after").html
        == sanitisedDocument(
          body: "<font face=\"Arial\" size=\"2\"><p>Para 1</p><p>Para 2</p></font><p>after</p>"))
    #expect(
      sanitise("<b><p>bold para</b></p>after").html
        == sanitisedDocument(body: "<b><p>bold para</p></b><p></p>after"))
    // A link opened inside a block inside a link: the links stay nested, for the web view to
    // take apart as a browser does; before, `<a href="#1">x</a><div><a href="#1"></a>
    // <a href="#2">y</a></div>`.
    #expect(
      sanitise("<a href=#1>x<div><a href=#2>y</a></div></a>").html
        == sanitisedDocument(body: "<a href=\"#1\">x<div><a href=\"#2\">y</a></div></a>"))
    // Without a doctype a browser keeps a table inside an open paragraph (quirks mode), as
    // the first pass now does; SwiftSoup closed the paragraph whatever the doctype.
    #expect(
      sanitise("<p>intro<table><tr><td>cell</td></tr></table>after").html
        == sanitisedDocument(
          body: "<p>intro<table><tbody><tr><td>cell</td></tr></tbody></table>after</p>"))
  }
}
