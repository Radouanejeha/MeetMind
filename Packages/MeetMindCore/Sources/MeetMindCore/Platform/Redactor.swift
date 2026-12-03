import Foundation

/// Removes secrets from any text before it is logged or displayed.
public enum Redactor {
    private static let rules: [(NSRegularExpression, String)] = {
        let specs: [(String, String)] = [
            // Google API keys
            (#"AIza[0-9A-Za-z_\-]{20,}"#, "AIza[REDACTED]"),
            // JSON Web Tokens
            (#"eyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}"#, "[REDACTED_JWT]"),
            // Authorization: Bearer xxx
            (#"(?i)\bbearer\s+[A-Za-z0-9\-._~+/]+=*"#, "Bearer [REDACTED]"),
            // key=value / "key": "value" style secrets
            (#"(?i)\b(x-goog-api-key|api[_\-]?key|access[_\-]?token|refresh[_\-]?token|client[_\-]?secret|password|passwd|secret|token|key)(["']?\s*[=:]\s*["']?)[^\s&"',;}]+"#,
             "$1$2[REDACTED]"),
        ]
        return specs.map { (try! NSRegularExpression(pattern: $0.0), $0.1) }
    }()

    public static func redact(_ text: String) -> String {
        var result = text
        for (regex, template) in rules {
            let range = NSRange(result.startIndex..., in: result)
            result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: template)
        }
        return result
    }

    /// Masked representation suitable for the UI, e.g. `AIza••••••••3xQ`.
    public static func mask(_ secret: String) -> String {
        guard secret.count > 10 else { return String(repeating: "•", count: max(secret.count, 4)) }
        return "\(secret.prefix(4))••••••••\(secret.suffix(3))"
    }
}
