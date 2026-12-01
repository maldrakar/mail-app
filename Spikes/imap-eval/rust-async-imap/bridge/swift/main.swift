// Calls the async Rust bridge (UniFFI) from Swift against the local test server.
import Foundation

let environment = ProcessInfo.processInfo.environment
let host = environment["MAIL_TEST_IMAP_HOST"]!
let port = UInt16(environment["MAIL_TEST_IMAP_PORT"]!)!
let user = environment["MAIL_TEST_USER1"]!
let password = environment["MAIL_TEST_PASSWORD1"]!

func now() -> Double { Date().timeIntervalSince1970 }

// 1. One async call returning data.
let started = now()
let caps = try await capabilities(host: host, port: port, user: user, password: password)
print(String(format: "BRIDGE capabilities: %d items in %.0f ms, e.g. %@", caps.count, (now() - started) * 1000,
             caps.filter { $0.contains("QRESYNC") || $0.contains("CONDSTORE") || $0.contains("IDLE") }.joined(separator: " ")))

// 3. Swift Task cancellation of a long async Rust call (plain generated binding).
let scan = Task { try await slowFlagScan(host: host, port: port, user: user, password: password, mailbox: "INBOX", delayMs: 1) }
try await Task.sleep(nanoseconds: 300_000_000)
scan.cancel()
let cancelledAt = now()
let progressAtCancel = bridgeStats().progress
try await Task.sleep(nanoseconds: 1_000_000_000)
let progressLater = bridgeStats().progress
var samples: [UInt32] = []
for _ in 0..<5 {
    try await Task.sleep(nanoseconds: 2_000_000_000)
    samples.append(bridgeStats().progress)
}
print("BRIDGE cancel (generated binding): progress every 2 s after that: \(samples)")
let result = await scan.result
print(String(format: "BRIDGE cancel (generated binding): progress %d at cancel, %d one second later; Task returned %@ after %.1f s; completed=%@ dropped=%@",
             progressAtCancel, progressLater, String(describing: result), now() - cancelledAt,
             String(bridgeStats().completed), String(bridgeStats().droppedBeforeCompletion)))

// 4. The same with our own wrapper: withTaskCancellationHandler trips a Rust-side token.
let token = CancelToken()
let scan2 = Task {
    try await withTaskCancellationHandler {
        try await slowFlagScanCancellable(token: token, host: host, port: port, user: user, password: password, mailbox: "INBOX", delayMs: 1)
    } onCancel: {
        token.cancel()
    }
}
try await Task.sleep(nanoseconds: 300_000_000)
scan2.cancel()
let cancelledAt2 = now()
let result2 = await scan2.result
let returnMs = (now() - cancelledAt2) * 1000
let p1 = bridgeStats().progress
try await Task.sleep(nanoseconds: 500_000_000)
print(String(format: "BRIDGE cancel (token wrapper): Task returned %@ %.1f ms after cancel; progress %d then %d 0.5 s later; dropped=%@",
             String(describing: result2), returnMs, p1, bridgeStats().progress, String(bridgeStats().droppedBeforeCompletion)))

// 5. (last: a failed LOGIN makes Dovecot delay later logins from this IP) A Rust error enum arrives as a Swift Error enum.
do {
    _ = try await capabilities(host: host, port: port, user: user, password: "wrong")
    print("BRIDGE error-mapping: unexpected success")
} catch let error as ImapError {
    switch error {
    case .Authentication(let message): print("BRIDGE error-mapping: ImapError.Authentication(\(message))")
    default: print("BRIDGE error-mapping: other ImapError \(error)")
    }
}

