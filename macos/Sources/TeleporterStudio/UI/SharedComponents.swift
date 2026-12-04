import AppKit
import SwiftUI
import TeleporterCore

/// Alias to SwiftUI's `State` property wrapper that avoids `SwiftUIMacros.StateMacro`
/// lookup failures when building with macOS Command Line Tools (without full Xcode).
typealias LocalState<Value> = SwiftUI.State<Value>

struct RemoteIconView: View {
    let url: URL?
    let cache: IconCache
    let fallbackSymbol: String
    var size: CGFloat = 36

    @LocalState private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
            } else {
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
            image = nil
            guard let url else { return }
            if let data = try? await cache.iconData(for: url),
               !Task.isCancelled,
               let loaded = NSImage(data: data) {
                image = loaded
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
