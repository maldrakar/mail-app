import Dispatch
import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// Writes to a file descriptor of the process (standard output or standard error).
struct FileOutput: TextOutput, ByteOutput {
  let handle: FileHandle

  static let standardOutput = FileOutput(handle: .standardOutput)
  static let standardError = FileOutput(handle: .standardError)

  func write(_ text: String) {
    handle.write(Data(text.utf8))
  }

  func write(bytes: UnsafeRawBufferPointer) throws {
    try RawFile.writeAll(handle.fileDescriptor, bytes)
  }
}

/// The process's standard input; prompts go to standard error.
struct StandardInput: TextInput {
  let prompts: any TextOutput

  func readAll() -> String {
    String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
  }

  func readAllBytes() -> Data {
    FileHandle.standardInput.readDataToEndOfFile()
  }

  func readLine() -> String? {
    Swift.readLine(strippingNewline: true)
  }

  func readSecret(prompt: String) -> String? {
    #if canImport(Darwin)
      // readpassphrase turns echo off on the terminal itself (not standard input), restores it
      // on Ctrl-C, and writes the prompt to the terminal. It cuts input that does not fit the
      // buffer; PasswordInput refuses a password that fills it.
      var buffer = [CChar](repeating: 0, count: PasswordInput.maximumTypedLength + 1)
      defer {
        for index in buffer.indices { buffer[index] = 0 }
      }
      guard readpassphrase(prompt, &buffer, buffer.count, RPP_REQUIRE_TTY) != nil else {
        return nil
      }
      return buffer.withUnsafeBufferPointer { pointer in
        pointer.baseAddress.map { String(cString: $0) }
      }
    #else
      // No portable no-echo prompt yet (the Linux client is a later stage, 0017); the caller
      // explains --password-stdin.
      return nil
    #endif
  }
}

enum Terminal {
  /// What the process's terminal is, from its file descriptors and `variables`.
  static func current(variables: [String: String]) -> TerminalInfo {
    let outputIsTerminal = isatty(STDOUT_FILENO) == 1
    return TerminalInfo(
      outputIsTerminal: outputIsTerminal, inputIsTerminal: isatty(STDIN_FILENO) == 1,
      windowWidth: outputIsTerminal ? windowWidth() : nil, variables: variables)
  }

  private static func windowWidth() -> Int? {
    #if canImport(Darwin)
      var size = winsize()
      guard ioctl(STDOUT_FILENO, TIOCGWINSZ, &size) == 0, size.ws_col > 0 else { return nil }
      return Int(size.ws_col)
    #else
      // ioctl is variadic in C and not imported on Linux; COLUMNS is used instead.
      return nil
    #endif
  }
}

/// Interrupting signals (SIGINT, SIGTERM) as a stream.
enum Signals {
  /// From now on, SIGINT and SIGTERM no longer end the process: each is delivered on the
  /// returned stream instead. After the first one, the default action is restored, so a second
  /// Ctrl-C ends a shutdown that takes too long.
  static func interrupts() -> AsyncStream<Int32> {
    let (stream, continuation) = AsyncStream<Int32>.makeStream()
    let watched: [Int32] = [SIGINT, SIGTERM]
    var sources: [any DispatchSourceSignal] = []
    for number in watched {
      signal(number, SIG_IGN)
      let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
      source.setEventHandler {
        for other in watched { signal(other, SIG_DFL) }
        continuation.yield(number)
      }
      source.resume()
      sources.append(source)
    }
    let holder = SignalSources(sources)
    continuation.onTermination = { _ in holder.cancelAll() }
    return stream
  }
}

/// Keeps the signal sources alive while their stream is in use. The array never changes after
/// creation and cancelling a dispatch source is thread-safe, but swift-corelibs Dispatch does
/// not mark its source types Sendable.
private final class SignalSources: @unchecked Sendable {
  private let sources: [any DispatchSourceSignal]

  init(_ sources: [any DispatchSourceSignal]) {
    self.sources = sources
  }

  func cancelAll() {
    for source in sources { source.cancel() }
  }
}
