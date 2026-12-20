// Shared plumbing for velodive-cli: argument parsing, output (plain or --json), exit codes.
//
// Output rules: results go to stdout (plain text, or one JSON document with --json);
// progress notes and prompts go to stderr, so `--json | jq` always sees clean JSON.
// Exit codes: 0 success, 1 the command ran but failed / found no match, 2 usage or setup problem.

import Foundation
import VeloDiveShared

enum CLI {
    static let version = "0.1.0"
    /// --json: print one JSON document on stdout instead of plain text.
    static var json = false
    /// Objects that must outlive the call that made them (scanners, agents, clients,
    /// timers): the factories hand back plain objects and nothing else holds them.
    static var keep: [AnyObject] = []

    /// A plain-text result line (skipped in --json mode).
    static func out(_ line: String = "") {
        guard !json else { return }
        print(line)
        fflush(stdout)
    }

    /// A progress note or prompt for the person at the terminal (stderr, both modes).
    static func note(_ line: String) {
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }

    /// Prints a JSON document on stdout (only call in --json mode).
    static func emit(_ object: [String: Any]) {
        print(JSON.string(object))
        fflush(stdout)
    }

    /// Flushes and leaves with `_exit`, skipping C++ static destructors: if a speech model
    /// is still loaded, ggml-metal's destructor aborts (GGML_ASSERT rsets count == 0, exit 134).
    /// Nothing else in the CLI needs atexit work; stdout/stderr are flushed here.
    static func finish(_ code: Int32) -> Never {
        fflush(stdout)
        fflush(stderr)
        _exit(code)
    }

    /// Reports a failure in the current output mode and exits.
    static func fail(_ message: String, code: Int32 = 1) -> Never {
        if json {
            emit(["ok": false, "error": message])
        } else {
            note("velodive-cli: " + message)
        }
        finish(code)
    }

    static func usageError(_ message: String) -> Never {
        fail(message + " (run velodive-cli --help for usage)", code: 2)
    }

    /// Runs `body` on the main queue after `seconds`.
    static func after(_ seconds: Double, _ body: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: body)
    }
}

// MARK: - Arguments

/// Options for one subcommand. Unknown options are usage errors (catches typos).
/// Accepts `--name value`, `--name=value`, and `--` to end options.
struct Args {
    private(set) var positional: [String] = []
    private var flags = Set<String>()
    private var values: [String: String] = [:]

    init(_ raw: [String], flags allowedFlags: Set<String> = [], values allowedValues: Set<String> = []) {
        var i = 0
        var onlyPositional = false
        while i < raw.count {
            let arg = raw[i]
            i += 1
            if onlyPositional || !arg.hasPrefix("-") || arg == "-" {
                positional.append(arg)
                continue
            }
            if arg == "--" { onlyPositional = true; continue }
            var name = arg
            var inline: String?
            if arg.hasPrefix("--"), let eq = arg.firstIndex(of: "=") {
                name = String(arg[..<eq])
                inline = String(arg[arg.index(after: eq)...])
            }
            if allowedFlags.contains(name), inline == nil {
                flags.insert(name)
            } else if allowedValues.contains(name) {
                if let v = inline {
                    values[name] = v
                } else if i < raw.count {
                    values[name] = raw[i]
                    i += 1
                } else {
                    CLI.usageError("\(name) needs a value")
                }
            } else {
                CLI.usageError("unknown option \(arg)")
            }
        }
    }

    func has(_ flag: String) -> Bool { flags.contains(flag) }
    func value(_ name: String) -> String? { values[name] }

    /// All positional words joined: `velodive-cli instant open safari` works without quotes.
    var text: String { positional.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines) }

    func int(_ name: String, in range: ClosedRange<Int>) -> Int? {
        guard let raw = values[name] else { return nil }
        guard let v = Int(raw), range.contains(v) else {
            CLI.usageError("\(name) must be a whole number from \(range.lowerBound) to \(range.upperBound)")
        }
        return v
    }

    func double(_ name: String, in range: ClosedRange<Double>) -> Double? {
        guard let raw = values[name] else { return nil }
        guard let v = Double(raw), range.contains(v) else {
            CLI.usageError("\(name) must be a number from \(Fmt.num(range.lowerBound)) to \(Fmt.num(range.upperBound))")
        }
        return v
    }
}

// MARK: - JSON

enum JSON {
    /// Pretty, key-sorted JSON. Non-finite numbers become null; unknown values become strings.
    static func string(_ object: Any) -> String {
        let clean = sanitize(object)
        let options: JSONSerialization.WritingOptions = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard JSONSerialization.isValidJSONObject(clean),
              let data = try? JSONSerialization.data(withJSONObject: clean, options: options),
              let text = String(data: data, encoding: .utf8) else {
            return "{\"ok\": false, \"error\": \"could not encode the result as JSON\"}"
        }
        return text
    }

    /// One-line JSON for a value (used for unknown event shapes in plain output).
    static func compact(_ object: Any) -> String {
        let clean = sanitize(object)
        let wrapped: Any = JSONSerialization.isValidJSONObject(clean) ? clean : [clean]
        guard let data = try? JSONSerialization.data(withJSONObject: wrapped, options: [.sortedKeys, .withoutEscapingSlashes]),
              var text = String(data: data, encoding: .utf8) else { return String(describing: object) }
        if !(clean is [Any]) && !(clean is [String: Any]) { text = String(text.dropFirst().dropLast()) }
        return text
    }

    static func sanitize(_ value: Any) -> Any {
        switch value {
        case let d as [String: Any]: return d.mapValues(sanitize)
        case let a as [Any]: return a.map(sanitize)
        case is String, is Bool, is Int, is Int32, is Int64, is NSNull: return value
        // Shortest decimal form (1.37, not 1.3700000000000001), via NSDecimalNumber.
        case let d as Double: return d.isFinite ? NSDecimalNumber(string: String(d)) : NSNull()
        case let f as Float: return f.isFinite ? NSDecimalNumber(string: String(Double(f))) : NSNull()
        case let n as NSNumber: return n
        default: return String(describing: value)
        }
    }
}

/// Builds a dictionary from pairs, leaving out nil values.
func dict(_ pairs: [(String, Any?)]) -> [String: Any] {
    var d: [String: Any] = [:]
    for (k, v) in pairs {
        if let v = v { d[k] = v }
    }
    return d
}
