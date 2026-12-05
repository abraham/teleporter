import AppKit
import SwiftUI
import TeleporterCore
import TeleporterPresentation

/// Alias to SwiftUI's `State` property wrapper that avoids `SwiftUIMacros.StateMacro`
/// lookup failures when building with macOS Command Line Tools (without full Xcode).
typealias LocalState<Value> = SwiftUI.State<Value>

/// Consistent full-pane loading view for async content panes.
struct AsyncLoadingView: View {
    let title: String
    var subtitle: String? = nil

    var body: some View {
        VStack(spacing: 10) {
            ProgressView()
                .controlSize(.regular)
            Text(title)
                .font(.headline)
            if let subtitle {
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }
}

/// Compact inline error banner with a Retry action, displayed above cached data when a refresh fails.
struct AsyncErrorBanner: View {
    let message: String
    let onRetry: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.caption)
                .lineLimit(2)
            Spacer()
            Button("Retry", action: onRetry)
                .controlSize(.small)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct RemoteIconView: View {
    let url: URL?
    let cache: any ImageDataLoading
    let fallbackSymbol: String
    var size: CGFloat = 36

    @LocalState private var loadState: AsyncLoadState<NSImage> = .initial

    var body: some View {
        Group {
            switch loadState {
            case let .success(image):
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
            case .loading:
                ZStack {
                    RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
                        .fill(Color.secondary.opacity(0.14))
                    ProgressView()
                        .controlSize(.mini)
                }
            case .error:
                ZStack {
                    RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
                        .fill(Color.secondary.opacity(0.14))
                    Image(systemName: fallbackSymbol)
                        .font(.system(size: size * 0.45))
                        .foregroundStyle(.secondary)
                }
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: max(9, size * 0.28)))
                        .foregroundStyle(.orange)
                        .padding(2)
                }
            case .initial:
                ZStack {
                    RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
                        .fill(Color.secondary.opacity(0.14))
                    Image(systemName: fallbackSymbol)
                        .font(.system(size: size * 0.45))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
        .task(id: url) {
            guard let url else {
                loadState = .initial
                return
            }
            loadState = .loading(previous: nil)
            do {
                let data = try await cache.iconData(for: url)
                guard !Task.isCancelled else { return }
                if let loaded = NSImage(data: data) {
                    loadState = .success(loaded)
                } else {
                    loadState = .error("Invalid image data", previous: nil)
                }
            } catch {
                if !Task.isCancelled {
                    loadState = .error(error.localizedDescription, previous: nil)
                }
            }
        }
    }
}

struct RemoteScreenshotView: View {
    let url: URL
    let cache: any ImageDataLoading
    var height: CGFloat = 260

    @LocalState private var loadState: AsyncLoadState<NSImage> = .initial
    @LocalState private var reloadToken = UUID()

    var body: some View {
        Group {
            switch loadState {
            case let .success(image):
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(height: height)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
                    )
            case .error:
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.secondary.opacity(0.10))
                    VStack(spacing: 8) {
                        Image(systemName: "photo.badge.exclamationmark")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                        Text("Failed to load")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Button("Retry") {
                            reloadToken = UUID()
                        }
                        .controlSize(.mini)
                    }
                    .padding(8)
                }
                .frame(width: height * 0.56, height: height)
            case .loading:
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.secondary.opacity(0.10))
                    ProgressView().controlSize(.small)
                }
                .frame(width: height * 0.56, height: height)
            case .initial:
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.secondary.opacity(0.10))
                    Image(systemName: "photo")
                        .foregroundStyle(.secondary)
                }
                .frame(width: height * 0.56, height: height)
            }
        }
        .task(id: "\(url.absoluteString)#\(reloadToken.uuidString)") {
            loadState = .loading(previous: nil)
            do {
                let data = try await cache.iconData(for: url)
                guard !Task.isCancelled else { return }
                if let loaded = NSImage(data: data) {
                    loadState = .success(loaded)
                } else {
                    loadState = .error("Invalid screenshot data", previous: nil)
                }
            } catch {
                if !Task.isCancelled {
                    loadState = .error(error.localizedDescription, previous: nil)
                }
            }
        }
    }
}

/// Renders GitHub/F-Droid Markdown release notes natively with headings, bullet points, and inline formatting.
struct MarkdownNotesView: View {
    let markdown: String

    var body: some View {
        let blocks = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)

        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty {
                    Spacer().frame(height: 2)
                } else if trimmed.hasPrefix("### ") {
                    inlineText(String(trimmed.dropFirst(4)))
                        .font(.headline)
                        .padding(.top, 4)
                } else if trimmed.hasPrefix("## ") {
                    inlineText(String(trimmed.dropFirst(3)))
                        .font(.title3.bold())
                        .padding(.top, 6)
                } else if trimmed.hasPrefix("# ") {
                    inlineText(String(trimmed.dropFirst(2)))
                        .font(.title2.bold())
                        .padding(.top, 6)
                } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("•")
                            .foregroundStyle(.secondary)
                        inlineText(String(trimmed.dropFirst(2)))
                            .font(.body)
                    }
                } else {
                    inlineText(trimmed)
                        .font(.body)
                }
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func inlineText(_ text: String) -> Text {
        if let attributed = try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return Text(attributed)
        }
        return Text(text)
    }
}

struct InstallStageProgressView: View {
    let stage: APKInstallStage

    var body: some View {
        HStack(spacing: 8) {
            switch stage {
            case let .downloading(progress):
                if let fraction = progress.fractionCompleted {
                    ProgressView(value: fraction)
                        .frame(width: 110)
                    Text("Downloading \(Int(fraction * 100))%")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else {
                    ProgressView().controlSize(.small)
                    Text("Downloading…")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            case .verifying:
                ProgressView().controlSize(.small)
                Text("Verifying APK & signature…")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            case .awaitingTOFU:
                Image(systemName: "checkmark.shield")
                    .foregroundStyle(.blue)
                Text("Awaiting certificate approval…")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            case .installing:
                ProgressView().controlSize(.small)
                Text("Installing via USB ADB…")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            case .completed:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text("Installed")
                    .font(.caption2)
                    .foregroundStyle(.green)
            }
        }
    }
}
