import Foundation
import SwiftUI

/// Crash capture fixture: crashes on demand so each crash kind can be measured end to end.
/// `simctl launch <udid> app.vivaz.trail.sample.crash --crash <kind> [--after <seconds>]`
/// or the buttons. Kinds: swift (fatalError), objc (uncaught NSException), segv (bad pointer),
/// abort (abort()), exit (clean exit(0), never a crash).
@main
struct TrailCrashSampleApp: App {
    init() {
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "--crash"), arguments.indices.contains(index + 1) {
            let kind = arguments[index + 1]
            var delay = 1.0
            if let after = arguments.firstIndex(of: "--after"), arguments.indices.contains(after + 1) {
                delay = Double(arguments[after + 1]) ?? delay
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { Crasher.crash(kind) }
        }
    }

    var body: some Scene {
        WindowGroup {
            VStack(spacing: 16) {
                Text("Crash Sample").font(.title)
                ForEach(["swift", "objc", "segv", "abort", "exit"], id: \.self) { kind in
                    Button(kind) { Crasher.crash(kind) }
                        .accessibilityIdentifier("crash.\(kind)")
                        .buttonStyle(.borderedProminent)
                }
            }
        }
    }
}

enum Crasher {
    static func crash(_ kind: String) {
        switch kind {
        case "swift":
            fatalError("Trail crash sample: swift fatal")
        case "objc":
            NSException(name: .invalidArgumentException, reason: "Trail crash sample: objc exception", userInfo: nil).raise()
        case "segv":
            let pointer = UnsafeMutablePointer<Int>(bitPattern: 0x8)!
            pointer.pointee = 42
        case "abort":
            abort()
        case "exit":
            exit(0)
        default:
            break
        }
    }
}
