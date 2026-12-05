import Foundation

/// Parses `adb shell content call` stdout (`Result: Bundle[{k1=v1, k2=v2}]`) and handles base64url encoding.
public enum ADBContentBundleParser {
    public static func parse(_ stdout: String) throws -> [String: String] {
        guard let startMarker = stdout.range(of: "Bundle[{"),
              let endMarker = stdout.range(of: "}]", options: .backwards, range: startMarker.upperBound..<stdout.endIndex) else {
            throw CompanionSyncError.malformedBundle(stdout.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        let body = String(stdout[startMarker.upperBound..<endMarker.lowerBound])
        if body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return [:]
        }

        // Split on ", " only when followed by a valid key name + "=" (preserving commas inside error messages).
        var result: [String: String] = [:]
        let pattern = try! NSRegularExpression(pattern: #"(?:^|, )([A-Za-z][A-Za-z0-9_]*)="#)
        let nsBody = body as NSString
        let matches = pattern.matches(in: body, range: NSRange(location: 0, length: nsBody.length))

        for (idx, match) in matches.enumerated() {
            let key = nsBody.substring(with: match.range(at: 1))
            let valStart = match.range.location + match.range.length
            let valEnd = (idx + 1 < matches.count) ? matches[idx + 1].range.location : nsBody.length
            let value = nsBody.substring(with: NSRange(location: valStart, length: max(0, valEnd - valStart)))
            result[key] = value
        }
        return result
    }

    public static func base64UrlEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func base64UrlDecode(_ encoded: String) -> Data? {
        var standard = encoded
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = standard.count % 4
        if remainder > 0 {
            standard += String(repeating: "=", count: 4 - remainder)
        }
        return Data(base64Encoded: standard)
    }
}
