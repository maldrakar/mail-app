// Compile-only probe: does SwiftMail build for watchOS?
import SwiftMail

public func makeServer() -> IMAPServer {
  IMAPServer(host: "localhost", port: 993, transportSecurity: .implicitTLS)
}
