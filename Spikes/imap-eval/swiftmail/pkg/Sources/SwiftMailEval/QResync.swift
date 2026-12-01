// Kept in its own file: importing NIOIMAP next to SwiftMail makes names such as IMAPServer and
// Flag ambiguous. SwiftMail's enable(_:) takes NIOIMAPCore.Capability values.
import NIOIMAP
import SwiftMail

func enableQResync(_ server: SwiftMail.IMAPServer) async throws {
  _ = try await server.enable([.qresync])
}
