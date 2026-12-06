import Foundation

/// The SASL responses the client sends (RFC 4954), base64-encoded. Their results carry secrets:
/// they go to the channel and nowhere else.
enum SASL {
  /// PLAIN (RFC 4616): no authorization identity, NUL, user name, NUL, password.
  static func plain(username: String, password: String) -> String {
    base64("\0\(username)\0\(password)")
  }

  /// One LOGIN response (the user name, then the password), each its own line.
  static func login(_ value: String) -> String {
    base64(value)
  }

  /// XOAUTH2 (Google's and Microsoft's format): `user=` name ^A `auth=Bearer ` token ^A ^A.
  static func xoauth2(username: String, accessToken: String) -> String {
    base64("user=\(username)\u{1}auth=Bearer \(accessToken)\u{1}\u{1}")
  }

  private static func base64(_ text: String) -> String {
    Data(text.utf8).base64EncodedString()
  }
}
