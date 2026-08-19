import Foundation

/// Scrubs common secret shapes from prompt text before it is stored.
/// Only the redacted text is ever persisted — the raw form is dropped.
public struct Redactor: Sendable {
    public struct Rule: Sendable {
        public let name: String
        public let regex: NSRegularExpression
        public init(name: String, pattern: String, options: NSRegularExpression.Options = []) throws {
            self.name = name
            self.regex = try NSRegularExpression(pattern: pattern, options: options)
        }
    }

    public let rules: [Rule]

    public init(extraPatterns: [String: String] = [:]) {
        var rs: [Rule] = []
        // Order matters: multi-line blocks first so token rules don't chew into them.
        let builtin: [(String, String, NSRegularExpression.Options)] = [
            ("private-key", #"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----"#, []),
            ("aws-key", #"\bAKIA[0-9A-Z]{16}\b"#, []),
            ("github-token", #"\bgh[pousr]_[A-Za-z0-9]{20,}\b"#, []),
            ("sk-token", #"\bsk-(?:proj-|ant-|or-)?[A-Za-z0-9_-]{16,}\b"#, []),
            ("jwt", #"\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{5,}\b"#, []),
            ("bearer", #"(?i)\bBearer\s+[A-Za-z0-9._~+/=-]{20,}"#, []),
            ("slack-token", #"\bxox[baprs]-[A-Za-z0-9-]{10,}\b"#, []),
            // KEY=value lines where the key smells secret and the value is nontrivial.
            ("env-secret", #"(?im)^\s*(?:export\s+)?([A-Z0-9_]*(?:SECRET|TOKEN|PASSWORD|PASSWD|API_KEY|APIKEY|CREDENTIAL|PRIVATE_KEY)[A-Z0-9_]*)\s*=\s*['\"]?\S{8,}['\"]?\s*$"#, []),
        ]
        for (name, pattern, opts) in builtin {
            if let r = try? Rule(name: name, pattern: pattern, options: opts) { rs.append(r) }
        }
        for (name, pattern) in extraPatterns.sorted(by: { $0.key < $1.key }) {
            if let r = try? Rule(name: name, pattern: pattern) { rs.append(r) }
        }
        self.rules = rs
    }

    public struct Result: Sendable {
        public let text: String
        /// rule name -> replacement count, empty when nothing was scrubbed.
        public let hits: [String: Int]
    }

    public func redact(_ text: String) -> Result {
        var out = text
        var hits: [String: Int] = [:]
        for rule in rules {
            let range = NSRange(out.startIndex..., in: out)
            let matches = rule.regex.matches(in: out, range: range)
            guard !matches.isEmpty else { continue }
            hits[rule.name, default: 0] += matches.count
            if rule.name == "env-secret" {
                // Keep the variable name, scrub only the value.
                out = rule.regex.stringByReplacingMatches(
                    in: out, range: range, withTemplate: "$1=«redacted:env-secret»")
            } else {
                out = rule.regex.stringByReplacingMatches(
                    in: out, range: range, withTemplate: "«redacted:\(rule.name)»")
            }
        }
        return Result(text: out, hits: hits)
    }
}
