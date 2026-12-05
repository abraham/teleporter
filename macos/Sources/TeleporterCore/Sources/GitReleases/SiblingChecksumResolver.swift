import Foundation

/// Resolves an optional expected SHA-256 digest for a GitHub Release `.apk` asset by:
/// 1. Using GitHub's native JSON `digest` field (`asset.sha256Digest`) when present, or
/// 2. Fetching and parsing a sibling `.sha256` / `.sha256sum` / `SHA256SUMS` / `checksums.txt` asset from the same release.
public struct SiblingChecksumResolver: Sendable {
    public static let maxChecksumFileBytes = 64 * 1024

    private static let aggregateFilenames: Set<String> = [
        "sha256sums",
        "sha256sums.txt",
        "sha256sums.sha256",
        "checksums.txt",
        "checksums.sha256",
        "checksums-sha256.txt",
    ]

    private let transport: any HTTPTransport
    private let maxFileBytes: Int

    public init(
        transport: any HTTPTransport = URLSessionHTTPTransport(),
        maxFileBytes: Int = SiblingChecksumResolver.maxChecksumFileBytes
    ) {
        self.transport = transport
        self.maxFileBytes = maxFileBytes
    }

    public struct Candidate: Equatable, Sendable {
        public let asset: GitReleaseAsset
        public let isPerAssetSibling: Bool
    }

    /// Finds the highest-priority sibling checksum asset for `apkAsset` within `assets`.
    public static func findChecksumAsset(
        for apkAsset: GitReleaseAsset,
        in assets: [GitReleaseAsset],
        maxFileBytes: Int = maxChecksumFileBytes
    ) -> Candidate? {
        let apkLower = apkAsset.name.lowercased()
        let exactSuffixes = [
            "\(apkLower).sha256",
            "\(apkLower).sha256sum",
            "\(apkLower).sha256.txt",
        ]

        let eligible = assets.filter { $0.size <= Int64(maxFileBytes) }

        for targetName in exactSuffixes {
            if let match = eligible.first(where: { $0.name.lowercased() == targetName }) {
                return Candidate(asset: match, isPerAssetSibling: true)
            }
        }

        if let aggregate = eligible.first(where: { aggregateFilenames.contains($0.name.lowercased()) }) {
            return Candidate(asset: aggregate, isPerAssetSibling: false)
        }

        return nil
    }

    /// Parses a lowercase 64-char SHA-256 hex digest for `apkName` from GNU (`<hex>  <file>`, `<hex> *<file>`),
    /// BSD (`SHA256 (<file>) = <hex>`), or bare single-digest checksum files.
    public static func parseSHA256(
        from text: String,
        forAPKName apkName: String,
        allowBareDigest: Bool
    ) -> String? {
        let targetName = normalizedFilename(apkName)
        let lines = text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }

        guard !lines.isEmpty else { return nil }

        // 1. Named entries (GNU / BSD formats) matching `apkName`.
        for line in lines {
            if let parsed = parseNamedLine(line), normalizedFilename(parsed.filename) == targetName {
                return parsed.sha256
            }
        }

        // 2. Bare 64-hex digest (only permitted for exact per-asset sibling files like `app.apk.sha256`).
        if allowBareDigest, lines.count == 1 {
            let candidate = lines[0].lowercased()
            let hex = candidate.hasPrefix("sha256:") ? String(candidate.dropFirst("sha256:".count)) : candidate
            if isValidSHA256Hex(hex) {
                return hex
            }
        }

        return nil
    }

    /// Returns the expected lowercase 64-char SHA-256 hex digest for `asset` if available via
    /// GitHub's native `digest` field or a sibling `.sha256` checksum asset; otherwise `nil`.
    public func resolveExpectedSHA256(
        for asset: GitReleaseAsset,
        in release: GitRelease
    ) async -> String? {
        if let native = asset.sha256Digest?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           Self.isValidSHA256Hex(native) {
            return native
        }

        guard let candidate = Self.findChecksumAsset(
            for: asset,
            in: release.assets,
            maxFileBytes: maxFileBytes
        ) else {
            return nil
        }

        guard let response = try? await transport.get(url: candidate.asset.downloadURL, headers: [:]),
              response.statusCode == 200,
              response.body.count <= maxFileBytes,
              let text = String(data: response.body, encoding: .utf8) else {
            return nil
        }

        return Self.parseSHA256(
            from: text,
            forAPKName: asset.name,
            allowBareDigest: candidate.isPerAssetSibling
        )
    }

    private static func parseNamedLine(_ line: String) -> (sha256: String, filename: String)? {
        // BSD style: `SHA256 (filename.apk) = <64-hex>`
        if line.lowercased().hasPrefix("sha256"),
           let openParen = line.firstIndex(of: "("),
           let closeParen = line.lastIndex(of: ")"),
           openParen < closeParen,
           let eqIdx = line[closeParen...].firstIndex(of: "=") {
            let file = String(line[line.index(after: openParen)..<closeParen])
                .trimmingCharacters(in: .whitespaces)
            let hex = String(line[line.index(after: eqIdx)...])
                .trimmingCharacters(in: .whitespaces)
                .lowercased()
            if !file.isEmpty, isValidSHA256Hex(hex) {
                return (hex, file)
            }
        }

        // GNU style: `<64-hex>  <filename>` or `<64-hex> *<filename>`
        let parts = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        guard parts.count == 2 else { return nil }
        let hex = String(parts[0]).lowercased()
        guard isValidSHA256Hex(hex) else { return nil }
        var file = String(parts[1]).trimmingCharacters(in: .whitespaces)
        if file.hasPrefix("*") {
            file.removeFirst()
        }
        guard !file.isEmpty else { return nil }
        return (hex, file)
    }

    private static func normalizedFilename(_ raw: String) -> String {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix("./") {
            cleaned.removeFirst(2)
        }
        if let lastSlash = cleaned.lastIndex(of: "/") {
            cleaned = String(cleaned[cleaned.index(after: lastSlash)...])
        }
        return cleaned.lowercased()
    }

    private static func isValidSHA256Hex(_ value: String) -> Bool {
        value.count == 64 && value.allSatisfy(\.isHexDigit)
    }
}
