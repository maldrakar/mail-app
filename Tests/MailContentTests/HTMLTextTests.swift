import Testing

@testable import MailContent

/// ``HTMLText`` on its own; the command-line client's `show` tests read it through a message.
@Suite struct HTMLTextTests {
  /// The inline-style reading on its own, without the sanitiser in front of it.
  @Test func onlyValidDeclarationsHideText() {
    let shown = [
      #"<p style='font-family:"a;display:none;b"'>X</p>"#,
      #"<p style="font-family:&quot;a;display:none;b&quot;">X</p>"#,
      #"<p style="font-family:'a\';display:none;b'">X</p>"#,
      #"<p style="background:url(a;display:none)">X</p>"#,
      #"<p style="font-size:0zz">X</p>"#, #"<p style="font-size:0x">X</p>"#,
      #"<p style="font-size:0 0">X</p>"#, #"<p style="font-size:0e">X</p>"#,
      #"<p style="font-size:-0x">X</p>"#, #"<p style="opacity:0 0">X</p>"#,
      #"<p style="opacity:0px">X</p>"#, #"<p style="display:none none">X</p>"#,
      #"<p style="display:none important">X</p>"#, #"<p style="visibility:hidden 1">X</p>"#,
      #"<div style="visibility:hidden"><p style="visibility:visible">X</p></div>"#,
      // Under a zero-sized or invisible parent, any value that gives a size or visibility of
      // its own shows the text again.
      #"<div style="font-size:0"><p style="font-size:medium">X</p></div>"#,
      #"<div style="font-size:0"><p style="font-size:xx-small">X</p></div>"#,
      #"<div style="font-size:0"><p style="font-size:smaller">X</p></div>"#,
      #"<div style="font-size:0"><p style="font-size:initial">X</p></div>"#,
      #"<div style="font-size:0"><p style="font-size:revert">X</p></div>"#,
      #"<div style="font-size:0"><p style="font-size:calc(1em + 2px)">X</p></div>"#,
      #"<div style="font-size:0"><p style="font-size:max(1em, 2px)">X</p></div>"#,
      #"<div style="font-size:0"><p style="font-size:var(--size)">X</p></div>"#,
      #"<div style="font-size:0"><p style="font-size:12px">X</p></div>"#,
      #"<div style="font-size:0"><p style="font-size:1rem">X</p></div>"#,
      #"<div style="font-size:0"><p style="font-size:2vw">X</p></div>"#,
      #"<div style="font-size:0"><p style="font-size:1lh">X</p></div>"#,
      #"<div style="visibility:hidden"><p style="visibility:initial">X</p></div>"#,
      #"<div style="visibility:hidden"><p style="visibility:revert">X</p></div>"#,
      #"<div style="visibility:hidden"><p style="visibility:var(--v)">X</p></div>"#,
    ]
    for html in shown {
      #expect(HTMLText.text(from: html).contains("X"), "\(html)")
    }
    let hidden = [
      #"<p style="display:none">X</p>"#, #"<p style="DISPLAY : NONE ! important">X</p>"#,
      #"<p style="color:red;display:none!IMPORTANT">X</p>"#, #"<p style="font-size:0">X</p>"#,
      #"<p style="font-size:0.0em">X</p>"#, #"<p style="font-size:0PX">X</p>"#,
      #"<p style="font-size:0%">X</p>"#, #"<p style="font-size:+.0e0rem">X</p>"#,
      #"<p style="opacity:0">X</p>"#, #"<p style="opacity:0.0">X</p>"#,
      #"<p style="opacity:0%">X</p>"#, #"<p style="opacity:-1">X</p>"#,
      #"<p style="visibility:collapse">X</p>"#,
      #"<p style="font-family:&quot;a;b&quot;;display:none">X</p>"#,
      #"<div style="visibility:hidden"><p style="visibility:bogus">X</p></div>"#,
      // Only `inherit`, `unset`, invalid values and sizes relative to a zero parent's font
      // keep the parent's state.
      #"<div style="visibility:hidden"><p style="visibility:inherit">X</p></div>"#,
      #"<div style="visibility:hidden"><p style="visibility:unset">X</p></div>"#,
      #"<div style="font-size:0"><p style="font-size:inherit">X</p></div>"#,
      #"<div style="font-size:0"><p style="font-size:unset">X</p></div>"#,
      #"<div style="font-size:0"><p style="font-size:bogus">X</p></div>"#,
      #"<div style="font-size:0"><p style="font-size:1em">X</p></div>"#,
      #"<div style="font-size:0"><p style="font-size:50%">X</p></div>"#,
      #"<div style="font-size:0"><p style="font-size:2ex">X</p></div>"#,
      #"<div style="font-size:12px"><p style="font-size:0em">X</p></div>"#,
    ]
    for html in hidden {
      #expect(!HTMLText.text(from: html).contains("X"), "\(html)")
    }
  }
}
