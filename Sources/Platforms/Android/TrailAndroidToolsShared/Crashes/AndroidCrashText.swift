import Foundation
import TrailTools

/// Readers of the text Android writes about a crash, shared by the log stream and dropbox. Each
/// reads one documented line shape and copies what it says; nothing is reworded.
enum AndroidCrashText {
    /// The package a process belongs to: `com.x:remote` and `com.x:sandboxed_process0:…` are
    /// processes of `com.x`; native processes (`/system/bin/x`) have no package.
    static func package(ofProcess name: String?) -> String? {
        guard let name, !name.isEmpty, !name.hasPrefix("/") else { return nil }
        return name.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init)
    }

    /// `at com.x.Y.fire(CrashScreen.kt:50)`, `at java.lang.reflect.Method.invoke(Native Method)`.
    static func javaFrame(_ line: String, index: Int) -> CrashFrame? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("at ") else { return nil }
        let body = trimmed.dropFirst(3)
        guard let open = body.lastIndex(of: "("), body.last == ")" else {
            return Self.isJavaSymbol(body) ? CrashFrame(index: index, symbol: String(body), raw: line) : nil
        }
        let symbol = String(body[..<open])
        // React's component stack (`at RenderBomb (address at index.android.bundle:1:1375865)`,
        // `at RCTView (<anonymous>)`) rides in a JS fatal's message: a component, not a Java frame.
        guard Self.isJavaSymbol(symbol[...]) else { return nil }
        let location = body[body.index(after: open)..<body.index(before: body.endIndex)]
        var file: String?
        var number: Int?
        if let colon = location.lastIndex(of: ":"), let parsed = Int(location[location.index(after: colon)...]) {
            file = String(location[..<colon])
            number = parsed
        } else if location.contains(".") {
            file = String(location)
        }
        return CrashFrame(index: index, symbol: symbol, file: file, line: number, raw: line)
    }

    /// A Java frame names a qualified method (`pkg.Class.method`): a dot, no space.
    private static func isJavaSymbol(_ symbol: Substring) -> Bool {
        symbol.contains(".") && !symbol.contains(where: \.isWhitespace)
    }

    /// `#00 pc 00000000000a1b2c  /apex/…/libc.so (kill+12) (BuildId: …)`.
    static func nativeFrame(_ line: String) -> CrashFrame? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("#") else { return nil }
        let tokens = trimmed.split(separator: " ", omittingEmptySubsequences: true)
        guard tokens.count >= 4, tokens[1] == "pc",
              let index = Int(tokens[0].dropFirst()),
              let pc = UInt64(tokens[2], radix: 16)
        else { return nil }
        let path = String(tokens[3])
        let image = path.split(separator: "/").last.map(String.init)
        var symbol: String?
        var offset: Int?
        let afterPath = trimmed.range(of: path).map { $0.upperBound..<trimmed.endIndex }
        if let open = trimmed.range(of: " (", range: afterPath),
           let close = trimmed[open.upperBound...].firstIndex(of: ")")
        {
            let inside = trimmed[open.upperBound..<close]
            if !inside.hasPrefix("BuildId:") {
                if let plus = inside.lastIndex(of: "+"), let value = Int(inside[inside.index(after: plus)...]) {
                    symbol = String(inside[..<plus])
                    offset = value
                } else {
                    symbol = String(inside)
                }
            }
        }
        return CrashFrame(index: index, image: image, symbol: symbol, symbolOffset: offset, imageOffset: pc, raw: line)
    }

    /// `signal 11 (SIGSEGV), code 1 (SEGV_MAPERR), fault addr 0x0` (debuggerd) and
    /// `Fatal signal 11 (SIGSEGV), code 1 (SEGV_MAPERR), …` (libc): the signal name and the code's.
    static func signal(_ line: String) -> (signal: String, code: String?)? {
        guard let marker = line.range(of: "signal ") else { return nil }
        let rest = line[marker.upperBound...]
        guard let open = rest.firstIndex(of: "("), let close = rest[open...].firstIndex(of: ")") else { return nil }
        let name = String(rest[rest.index(after: open)..<close])
        guard name.hasPrefix("SIG") else { return nil }
        var code: String?
        if let codeMarker = rest[close...].range(of: "code "),
           let codeOpen = rest[codeMarker.upperBound...].firstIndex(of: "("),
           let codeClose = rest[codeOpen...].firstIndex(of: ")")
        {
            code = String(rest[rest.index(after: codeOpen)..<codeClose])
        }
        return (name, code)
    }

    /// `pid: 4890, tid: 4890, name: e.nativeandroid  >>> com.trail.sample.nativeandroid <<<`.
    static func debuggerdProcess(_ line: String) -> (pid: Int32, process: String?)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("pid: ") else { return nil }
        let digits = trimmed.dropFirst(5).prefix { $0.isNumber }
        guard let pid = Int32(digits) else { return nil }
        var process: String?
        if let open = trimmed.range(of: ">>> "), let close = trimmed.range(of: " <<<", range: open.upperBound..<trimmed.endIndex) {
            process = String(trimmed[open.upperBound..<close.lowerBound])
        }
        return (pid, process)
    }

    /// The value of `Key: value` when `line` is that key.
    static func value(of key: String, in line: String) -> String? {
        let prefix = key + ": "
        guard line.hasPrefix(prefix) else { return nil }
        return String(line.dropFirst(prefix.count))
    }

    /// `Abort message: 'TRAIL-CRASH-V1:abort'` → the text between the quotes.
    static func abortMessage(_ line: String) -> String? {
        guard let quoted = Self.value(of: "Abort message", in: line.trimmingCharacters(in: .whitespaces)) else {
            return nil
        }
        guard quoted.hasPrefix("'"), quoted.hasSuffix("'"), quoted.count >= 2 else { return quoted }
        return String(quoted.dropFirst().dropLast())
    }

    /// The exception type of a Java exception line (`com.x.Boom: message` → `com.x.Boom`).
    static func exceptionType(_ line: String) -> String? {
        let head = line.split(separator: ":", maxSplits: 1).first.map(String.init) ?? line
        let candidate = head.trimmingCharacters(in: .whitespaces)
        guard !candidate.isEmpty, !candidate.contains(" ") else { return nil }
        return candidate
    }

    /// React Native's fatal on Android surfaces as this Java exception.
    static func isJavaScriptFatal(exceptionType: String?) -> Bool {
        exceptionType?.hasSuffix("JavascriptException") == true
    }
}
