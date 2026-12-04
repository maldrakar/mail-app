import Foundation
import MailContent
import Testing

/// How long sanitising takes on newsletter-like HTML of 1 MB and 5 MB (0021's open point on
/// SwiftSoup's speed). A measurement, not a check: it runs only when asked for, in a release
/// build, and prints its numbers.
///
///     MAIL_SANITIZER_MEASURE=1 swift test -c release -Xswiftc -enable-testing \
///       --filter SanitizerMeasurementTests
@Suite(.enabled(if: ProcessInfo.processInfo.environment["MAIL_SANITIZER_MEASURE"] == "1"))
struct SanitizerMeasurementTests {
  /// A newsletter's head: a style sheet with resets, classes and a media query.
  static let head = """
    <head><meta http-equiv="Content-Type" content="text/html; charset=utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1"><title>Weekly news</title>
    <style type="text/css">
    body, table, td, a { -webkit-text-size-adjust: 100%; -ms-text-size-adjust: 100%; }
    table, td { mso-table-lspace: 0pt; mso-table-rspace: 0pt; border-collapse: collapse; }
    img { border: 0; height: auto; line-height: 100%; outline: none; text-decoration: none; }
    .wrapper { width: 100%; background-color: #f4f4f4; }
    .content { max-width: 600px; margin: 0 auto; font-family: Helvetica, Arial, sans-serif; }
    .button a { display: inline-block; padding: 12px 24px; border-radius: 4px; color: #fff; }
    .footer p { font-size: 12px; color: #999999; line-height: 18px; }
    @media screen and (max-width: 600px) {
      .content { width: 100% !important; } .column { display: block !important; width: 100%; }
      .hide-mobile { display: none !important; max-height: 0; overflow: hidden; }
    }
    </style></head>
    """

  /// One article: nested layout tables, inline styles, a remote image, links, text.
  static func article(_ index: Int) -> String {
    """
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" \
    class="content"><tr><td class="column" valign="top" style="padding: 20px 24px; \
    background-color: #ffffff; border-bottom: 1px solid #e5e5e5;">
    <a href="https://news.example.com/articles/\(index)?utm_source=newsletter&amp;utm_medium=email">\
    <img src="https://img.example.com/articles/\(index)/hero.jpg" width="552" height="276" \
    alt="Article \(index)" style="display: block; width: 100%; max-width: 552px; height: auto;"></a>
    <h2 style="font-family: Georgia, 'Times New Roman', serif; font-size: 22px; line-height: 28px; \
    color: #222222; margin: 16px 0 8px;">Headline number \(index): something happened today</h2>
    <p style="font-size: 15px; line-height: 22px; color: #444444; margin: 0 0 12px;">Lorem ipsum \
    dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor incididunt ut labore et \
    dolore magna aliqua. Ut enim ad minim veniam, quis nostrud exercitation ullamco laboris nisi \
    ut aliquip ex ea commodo consequat &mdash; &laquo;quoted&raquo; &amp; more.</p>
    <table cellpadding="0" cellspacing="0" border="0" class="button"><tr><td bgcolor="#0066cc" \
    style="border-radius: 4px;"><a href="https://news.example.com/r/\(index)" target="_blank" \
    style="color: #ffffff; text-decoration: none; font-weight: bold;">Read more</a></td></tr>\
    </table><img src="https://track.example.com/open/\(index).gif" width="1" height="1" alt="">
    </td></tr></table>

    """
  }

  static func newsletter(bytes: Int) -> String {
    var body = ""
    var index = 0
    while body.utf8.count < bytes {
      body += article(index)
      index += 1
    }
    return "<!DOCTYPE html><html>" + head + "<body bgcolor=\"#f4f4f4\"><div class=\"wrapper\">"
      + body + "</div></body></html>"
  }

  @Test(arguments: [1, 5]) func sanitiseNewsletter(megabytes: Int) {
    let html = Self.newsletter(bytes: megabytes * 1_024 * 1_024)
    let clock = ContinuousClock()
    var times: [Duration] = []
    var result: SanitizedHTML?
    for _ in 0..<5 {
      times.append(clock.measure { result = HTMLSanitizer().sanitize(html) })
    }
    times.sort()
    print(
      "sanitise \(html.utf8.count) bytes: median \(times[2]), min \(times[0]), max \(times[4]); "
        + "output \(result?.html.utf8.count ?? 0) bytes, "
        + "\(result?.blockedRemoteImages ?? 0) remote images blocked")
    #expect(result?.problems.isEmpty == true)
  }
}
