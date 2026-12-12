import Foundation

/// File-based debug logger that works for GUI apps.
/// Writes to /tmp/llmits_debug.log when the file exists.
func debugLog(_ msg: String) {
    let logPath = "/tmp/llmits_debug.log"
    guard FileManager.default.fileExists(atPath: logPath) else { return }
    // /tmp is world-writable — never append to a log owned by someone else.
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: logPath),
          (attrs[.ownerAccountName] as? String) == NSUserName() else { return }

    // Redact sensitive tokens from log output
    let sanitized = redactTokens(msg)
    let line = "\(Date()): \(sanitized)\n"

    guard let data = line.data(using: .utf8) else { return }

    // Use URL + append to avoid repeated open/close churn (still not perfect but better)
    let url = URL(fileURLWithPath: logPath)
    if let handle = try? FileHandle(forWritingTo: url) {
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        handle.write(data)
    } else {
        try? data.write(to: url, options: .atomic)
    }
}

/// Redaction regexes, compiled once — NSRegularExpression creation is too
/// expensive to repeat for every log line.
private enum RedactionPatterns {
    static let token = try? NSRegularExpression(pattern: #"token=([A-Za-z0-9_\-\.]{10,})"#)
    static let bearer = try? NSRegularExpression(pattern: #"Bearer ([A-Za-z0-9_\-\.]{10,})"#)
}

/// Strips token values from log messages, keeping only the first 6 chars.
private func redactTokens(_ msg: String) -> String {
    var result = msg

    // Redact "token=XXX" patterns (keeping first 6 chars)
    for regex in [RedactionPatterns.token, RedactionPatterns.bearer].compactMap({ $0 }) {
        let range = NSRange(result.startIndex..., in: result)
        let matches = regex.matches(in: result, range: range).reversed()
        for match in matches {
            if let tokenRange = Range(match.range(at: 1), in: result) {
                let token = String(result[tokenRange])
                result.replaceSubrange(tokenRange, with: "\(token.prefix(6))…[redacted]")
            }
        }
    }

    return result
}
