import Foundation

/// Shared SHA-256 certificate fingerprint normalization, validation, and display formatting.
public enum CertificateFingerprint {
    public static func normalize(_ fingerprint: String) -> String {
        fingerprint
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: " ", with: "")
            .uppercased()
    }

    public static func isValidSHA256(_ fingerprint: String) -> Bool {
        let normalized = normalize(fingerprint)
        return normalized.count == 64 && normalized.allSatisfy(\.isHexDigit)
    }

    public static func formatColonSeparated(_ hex: String) -> String {
        let clean = normalize(hex)
        return stride(from: 0, to: clean.count, by: 2)
            .map { offset -> String in
                let start = clean.index(clean.startIndex, offsetBy: offset)
                let end = clean.index(start, offsetBy: min(2, clean.distance(from: start, to: clean.endIndex)))
                return String(clean[start..<end])
            }
            .joined(separator: ":")
    }
}
