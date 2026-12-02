import MailCLI

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

// The command-line client. Everything but wiring the live environment lives in MailCLI, where
// it is unit-tested.
let status = await MailCLI.run(Array(CommandLine.arguments.dropFirst()), environment: .live())
exit(status)
