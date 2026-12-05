import Foundation
import Testing
@testable import TeleporterCore

private final class RecordingHTTPTransport: HTTPTransport, @unchecked Sendable {
    struct RecordedRequest: Equatable {
        let url: URL
        let headers: [String: String]
    }

    private let handler: (URL, [String: String]) -> HTTPResponse
    private(set) var requests: [RecordedRequest] = []

    init(handler: @escaping (URL, [String: String]) -> HTTPResponse) {
        self.handler = handler
    }

    func get(url: URL, headers: [String: String]) async throws -> HTTPResponse {
        requests.append(RecordedRequest(url: url, headers: headers))
        return handler(url, headers)
    }
}

private final class InMemoryTokenStore: TokenStore, @unchecked Sendable {
    private var tokens: [String: String]

    init(tokens: [String: String] = [:]) {
        self.tokens = tokens
    }

    func readToken(for account: String) throws -> String? {
        tokens[account]
    }

    func saveToken(_ token: String, for account: String) throws {
        tokens[account] = token
    }

    func deleteToken(for account: String) throws {
        tokens.removeValue(forKey: account)
    }
}

@Suite("GitHub Releases Provider & APK Asset Resolver")
struct GitReleasesTests {
    private static var fixturesDir: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("shared/fixtures")
    }

    private func loadFixture(_ relativePath: String) throws -> Data {
        try Data(contentsOf: Self.fixturesDir.appendingPathComponent(relativePath))
    }

    @Test("GitRepoReference parses owner/repo shorthand and GitHub/GitLab/Codeberg URLs")
    func parseRepoReferences() throws {
        let shorthand = try GitRepoReference.parse("teleporter-studio/fixture-app")
        #expect(shorthand.provider == .github)
        #expect(shorthand.owner == "teleporter-studio")
        #expect(shorthand.repo == "fixture-app")
        #expect(shorthand.canonicalURL.absoluteString == "https://github.com/teleporter-studio/fixture-app")

        let ghURL = try GitRepoReference.parse("https://github.com/teleporter-studio/fixture-app/releases/latest")
        #expect(ghURL.provider == .github)
        #expect(ghURL.owner == "teleporter-studio")
        #expect(ghURL.repo == "fixture-app")

        let gitSuffix = try GitRepoReference.parse("https://github.com/teleporter-studio/fixture-app.git")
        #expect(gitSuffix.repo == "fixture-app")

        let gitlab = try GitRepoReference.parse("https://gitlab.com/my-org/my-app")
        #expect(gitlab.provider == .gitlab)
        #expect(gitlab.owner == "my-org")
        #expect(gitlab.repo == "my-app")

        let codeberg = try GitRepoReference.parse("https://codeberg.org/alice/cool-app")
        #expect(codeberg.provider == .gitea)
        #expect(codeberg.host == "codeberg.org")

        #expect(throws: GitReleaseError.self) {
            _ = try GitRepoReference.parse("http://github.com/insecure/repo")
        }
        #expect(throws: GitReleaseError.self) {
            _ = try GitRepoReference.parse("not-a-repo")
        }
    }

    @Test("GitHubReleaseProvider fetches latest release, parses digest & rate limits, and handles ETag 304")
    func fetchLatestAndETagNotModified() async throws {
        let latestJSON = try loadFixture("github/latest-release.json")
        let expectedEtag = #"W/"abc123""#

        let transport = RecordingHTTPTransport { url, headers in
            if headers["If-None-Match"] == expectedEtag {
                return HTTPResponse(
                    statusCode: 304,
                    headers: [
                        "ETag": expectedEtag,
                        "X-RateLimit-Limit": "60",
                        "X-RateLimit-Remaining": "59",
                    ]
                )
            }
            if url.path == "/repos/teleporter-studio/fixture-app/releases/latest" {
                return HTTPResponse(
                    statusCode: 200,
                    headers: [
                        "ETag": expectedEtag,
                        "X-RateLimit-Limit": "60",
                        "X-RateLimit-Remaining": "59",
                        "X-RateLimit-Reset": "1800000000",
                    ],
                    body: latestJSON
                )
            }
            return HTTPResponse(statusCode: 404)
        }

        let provider = GitHubReleaseProvider(transport: transport, tokenStore: InMemoryTokenStore())
        let first = try await provider.fetchReleases(
            owner: "teleporter-studio",
            repo: "fixture-app",
            includePrereleases: false,
            etag: nil
        )

        guard case let .releases(releases, etag, rateLimit) = first else {
            Issue.record("Expected .releases result")
            return
        }
        #expect(etag == expectedEtag)
        #expect(rateLimit?.limit == 60)
        #expect(rateLimit?.remaining == 59)
        #expect(rateLimit?.resetAt == Date(timeIntervalSince1970: 1_800_000_000))
        #expect(releases.count == 1)
        #expect(releases[0].tagName == "v1.1.0")
        #expect(releases[0].apkAssets.count == 3)
        #expect(releases[0].apkAssets[0].sha256Digest?.count == 64)
        #expect(transport.requests[0].headers["Authorization"] == nil)

        // Second call with ETag sends If-None-Match and receives .notModified.
        let second = try await provider.fetchReleases(
            owner: "teleporter-studio",
            repo: "fixture-app",
            includePrereleases: false,
            etag: etag
        )
        guard case let .notModified(returnedEtag, _) = second else {
            Issue.record("Expected .notModified result")
            return
        }
        #expect(returnedEtag == expectedEtag)
        #expect(transport.requests[1].headers["If-None-Match"] == expectedEtag)
    }

    @Test("GitHubReleaseProvider attaches optional PAT from TokenStore and supports prereleases")
    func patAuthAndPrereleases() async throws {
        let releasesListJSON = try loadFixture("github/releases-list.json")
        let transport = RecordingHTTPTransport { url, _ in
            if url.path == "/repos/teleporter-studio/fixture-app/releases" {
                return HTTPResponse(statusCode: 200, headers: ["ETag": "\"list-etag\""], body: releasesListJSON)
            }
            return HTTPResponse(statusCode: 404)
        }
        let tokens = InMemoryTokenStore(tokens: [GitHubReleaseProvider.tokenAccount: "ghp_test_secret_123"])
        let provider = GitHubReleaseProvider(transport: transport, tokenStore: tokens)

        let result = try await provider.latestCompatibleRelease(
            owner: "teleporter-studio",
            repo: "fixture-app",
            includePrereleases: true,
            etag: nil,
            supportedABIs: ["arm64-v8a"]
        )

        guard case let .found(release, asset, etag, _) = result else {
            Issue.record("Expected prerelease to be found")
            return
        }
        #expect(release.tagName == "v1.2.0-beta.1")
        #expect(release.isPrerelease)
        #expect(asset.name == "fixture-app-v1.2.0-beta.1-arm64-v8a.apk")
        #expect(etag == "\"list-etag\"")
        #expect(transport.requests[0].headers["Authorization"] == "Bearer ghp_test_secret_123")

        // fetchRecentReleases returns multiple releases while filtering prereleases when includePrereleases=false.
        let recentStable = try await provider.fetchRecentReleases(
            owner: "teleporter-studio",
            repo: "fixture-app",
            includePrereleases: false,
            limit: 10
        )
        guard case let .releases(stableItems, _, _) = recentStable else {
            Issue.record("Expected stable recent releases")
            return
        }
        #expect(stableItems.allSatisfy { !$0.isPrerelease && !$0.isDraft })
        #expect(stableItems.first?.tagName == "v1.1.0")
    }

    @Test("GitHubReleaseProvider falls back to releases list when latest release has no APK assets")
    func fallbackWhenLatestHasNoAPKs() async throws {
        let releasesListJSON = try loadFixture("github/releases-list.json")
        let docsOnlyLatest = Data("""
        {
          "id": 9999999,
          "tag_name": "docs-2026",
          "name": "Docs Only",
          "draft": false,
          "prerelease": false,
          "assets": [
            {
              "id": 1,
              "name": "manual.pdf",
              "size": 1024,
              "browser_download_url": "https://example.com/manual.pdf"
            }
          ]
        }
        """.utf8)

        let transport = RecordingHTTPTransport { url, _ in
            if url.path.hasSuffix("/releases/latest") {
                return HTTPResponse(statusCode: 200, body: docsOnlyLatest)
            }
            if url.path.hasSuffix("/releases") {
                return HTTPResponse(statusCode: 200, body: releasesListJSON)
            }
            return HTTPResponse(statusCode: 404)
        }
        let provider = GitHubReleaseProvider(transport: transport, tokenStore: InMemoryTokenStore())
        let result = try await provider.latestCompatibleRelease(
            owner: "teleporter-studio",
            repo: "fixture-app",
            includePrereleases: false,
            etag: nil,
            supportedABIs: ["arm64-v8a"]
        )

        guard case let .found(release, asset, _, _) = result else {
            Issue.record("Expected fallback to newest stable release with APK")
            return
        }
        // Should skip prerelease v1.2.0-beta.1 and select stable v1.1.0.
        #expect(release.tagName == "v1.1.0")
        #expect(!release.isPrerelease)
        #expect(asset.name == "fixture-app-v1.1.0-arm64-v8a.apk")
    }

    @Test("GitHubReleaseProvider maps 403/429 rate-limit and 401 unauthorized responses")
    func rateLimitAndUnauthorizedErrors() async throws {
        let rateLimitedTransport = RecordingHTTPTransport { _, _ in
            HTTPResponse(
                statusCode: 403,
                headers: [
                    "X-RateLimit-Remaining": "0",
                    "X-RateLimit-Reset": "1800001234",
                ],
                body: Data(#"{"message":"API rate limit exceeded"}"#.utf8)
            )
        }
        let provider = GitHubReleaseProvider(transport: rateLimitedTransport, tokenStore: InMemoryTokenStore())

        do {
            _ = try await provider.fetchReleases(owner: "a", repo: "b", includePrereleases: false)
            Issue.record("Expected rateLimited error")
        } catch let error as GitReleaseError {
            guard case let .rateLimited(resetAt, message) = error else {
                Issue.record("Expected .rateLimited, got \(error)")
                return
            }
            #expect(resetAt == Date(timeIntervalSince1970: 1_800_001_234))
            #expect(message == "API rate limit exceeded")
        }

        let unauthorizedTransport = RecordingHTTPTransport { _, _ in
            HTTPResponse(statusCode: 401)
        }
        let authProvider = GitHubReleaseProvider(transport: unauthorizedTransport, tokenStore: InMemoryTokenStore())
        await #expect(throws: GitReleaseError.unauthorized) {
            _ = try await authProvider.fetchReleases(owner: "a", repo: "b", includePrereleases: false)
        }
    }

    @Test("APKAssetResolver strictly excludes 32-bit APKs on 64-bit-only devices and ranks ABIs & regexes")
    func apkAssetResolverRankingAndFiltering() throws {
        let url = URL(string: "https://example.com/app.apk")!
        let assets = [
            GitReleaseAsset(id: "1", name: "app-v1.0-armeabi-v7a.apk", size: 100, downloadURL: url),
            GitReleaseAsset(id: "2", name: "app-v1.0-x86_64.apk", size: 100, downloadURL: url),
            GitReleaseAsset(id: "3", name: "app-v1.0-universal-debug.apk", size: 100, downloadURL: url),
            GitReleaseAsset(id: "4", name: "app-v1.0-universal.apk", size: 100, downloadURL: url),
            GitReleaseAsset(id: "5", name: "app-v1.0-arm64-v8a.apk", size: 100, downloadURL: url),
            GitReleaseAsset(id: "6", name: "app-v1.0-arm64-v8a.apk.sha256", size: 64, downloadURL: url),
        ]

        // Pixel 11 Pro XL (64-bit-only: arm64-v8a) -> must exclude armeabi-v7a & x86_64, ignore .sha256,
        // rank arm64-v8a > universal > universal-debug.
        let ranked64 = try APKAssetResolver.rankedCandidates(from: assets, supportedABIs: ["arm64-v8a"])
        #expect(ranked64.map(\.asset.name) == [
            "app-v1.0-arm64-v8a.apk",
            "app-v1.0-universal.apk",
            "app-v1.0-universal-debug.apk",
        ])

        // If only 32-bit APK exists on a 64-bit-only device, selectBest returns nil (no unsafe fallback).
        let only32Bit = [GitReleaseAsset(id: "1", name: "legacy-armeabi-v7a.apk", size: 100, downloadURL: url)]
        #expect(try APKAssetResolver.selectBest(from: only32Bit, supportedABIs: ["arm64-v8a"]) == nil)

        // On a 32+64-bit device, armeabi-v7a IS eligible.
        #expect(try APKAssetResolver.selectBest(from: only32Bit, supportedABIs: ["arm64-v8a", "armeabi-v7a"])?.name == "legacy-armeabi-v7a.apk")

        // Custom regex filter picks specific flavor.
        let filtered = try APKAssetResolver.selectBest(
            from: assets,
            supportedABIs: ["arm64-v8a"],
            assetFilterRegex: #".*-universal\.apk$"#
        )
        #expect(filtered?.name == "app-v1.0-universal.apk")

        // Invalid regex throws structured error.
        #expect(throws: GitReleaseError.self) {
            _ = try APKAssetResolver.selectBest(from: assets, supportedABIs: ["arm64-v8a"], assetFilterRegex: "[unclosed")
        }
    }

    @Test("GitHubReleaseProvider handles 404 latest fallback, 429 Retry-After, draft filtering, and noCompatibleRelease")
    func githubEdgeCases() async throws {
        // 1. /releases/latest returns 404 -> falls back to /releases, skips drafts, and returns noCompatibleRelease when only 32-bit APK exists.
        let listPayload = Data("""
        [
          {
            "id": 100,
            "tag_name": "v2.0.0-draft",
            "draft": true,
            "prerelease": false,
            "assets": [{"id": 1, "name": "app-arm64-v8a.apk", "size": 10, "browser_download_url": "https://example.com/a.apk"}]
          },
          {
            "id": 101,
            "tag_name": "v1.0.0",
            "draft": false,
            "prerelease": false,
            "assets": [{"id": 2, "name": "app-armeabi-v7a.apk", "size": 10, "browser_download_url": "https://example.com/b.apk"}]
          }
        ]
        """.utf8)
        let fallbackTransport = RecordingHTTPTransport { url, _ in
            if url.path.hasSuffix("/releases/latest") { return HTTPResponse(statusCode: 404) }
            return HTTPResponse(statusCode: 200, headers: ["ETag": "\"e1\""], body: listPayload)
        }
        let provider = GitHubReleaseProvider(transport: fallbackTransport, tokenStore: InMemoryTokenStore())
        let res = try await provider.latestCompatibleRelease(
            owner: "o",
            repo: "r",
            includePrereleases: false,
            etag: nil,
            supportedABIs: ["arm64-v8a"]
        )
        guard case .noCompatibleRelease = res else {
            Issue.record("Expected .noCompatibleRelease, got \(res)")
            return
        }

        // 2. 429 Too Many Requests with Retry-After maps to .rateLimited with future resetAt.
        let throttleTransport = RecordingHTTPTransport { _, _ in
            HTTPResponse(statusCode: 429, headers: ["Retry-After": "120"])
        }
        let throttled = GitHubReleaseProvider(transport: throttleTransport, tokenStore: InMemoryTokenStore())
        do {
            _ = try await throttled.fetchReleases(owner: "o", repo: "r", includePrereleases: false)
            Issue.record("Expected .rateLimited on 429")
        } catch let error as GitReleaseError {
            guard case let .rateLimited(resetAt, _) = error else {
                Issue.record("Expected .rateLimited, got \(error)")
                return
            }
            #expect(resetAt != nil)
        }
    }
}
