import AppKit
import SwiftUI
import TeleporterCore
import TeleporterPresentation

/// Alias to SwiftUI's `State` property wrapper that avoids `SwiftUIMacros.StateMacro`
/// lookup failures when building with macOS Command Line Tools (without full Xcode).
typealias LocalState<Value> = SwiftUI.State<Value>

/// Readable, generously padded detail page wrapper that constrains content width on wide displays.
struct DetailPageContainer<Content: View>: View {
    var maxWidth: CGFloat = 820
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                content()
            }
            .frame(maxWidth: maxWidth, alignment: .leading)
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Clean macOS detail section with a typographic header and optional subtle card surface
/// for high-attention technical/security blocks (APK pickers, signing certificates, etc.).
struct DetailSection<Trailing: View, Content: View>: View {
    let title: String
    var boxed: Bool = false
    @ViewBuilder let trailing: () -> Trailing
    @ViewBuilder let content: () -> Content

    init(
        _ title: String,
        boxed: Bool = false,
        @ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() },
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.boxed = boxed
        self.trailing = trailing
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(.headline)
                Spacer()
                trailing()
            }

            if boxed {
                VStack(alignment: .leading, spacing: 10) {
                    content()
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.secondary.opacity(0.14), lineWidth: 1)
                )
            } else {
                content()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

/// Continuous rounded-square SF Symbol icon for rows and detail headers without remote app icons.
struct SourceGlyphIcon: View {
    let systemImage: String
    var tint: Color = .accentColor
    var size: CGFloat = 34

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
                .fill(tint.opacity(0.14))
            Image(systemName: systemImage)
                .font(.system(size: size * 0.45, weight: .medium))
                .foregroundStyle(tint)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Floating translucent toast pill overlaid at the bottom of the main window.
/// Auto-dismisses transient status messages; keeps error messages interactive and expandable.
struct FloatingToastBanner: View {
    let message: String
    let isError: Bool
    let onDismiss: () -> Void

    @LocalState private var isExpanded = false

    var body: some View {
        HStack(alignment: isExpanded ? .top : .center, spacing: 10) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .foregroundStyle(isError ? .orange : Color.accentColor)
                .padding(.top, isExpanded ? 2 : 0)

            Text(message)
                .font(.callout)
                .lineLimit(isExpanded ? nil : 2)
                .textSelection(.enabled)
                .frame(maxWidth: 520, alignment: .leading)

            if isError {
                CopyButton(text: message, label: "error", iconOnly: true)
            }

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("Dismiss")
            .accessibilityLabel("Dismiss notification")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(isError ? Color.orange.opacity(0.35) : Color.secondary.opacity(0.22), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.16), radius: 12, y: 4)
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onTapGesture {
            if isError {
                withAnimation(.easeInOut(duration: 0.15)) {
                    isExpanded.toggle()
                }
            }
        }
        .task(id: "\(isError):\(message)") {
            isExpanded = false
            guard !isError else { return }
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            onDismiss()
        }
    }
}

/// Full-size lightbox sheet for inspecting F-Droid app screenshots with keyboard navigation.
struct ScreenshotLightboxSheet: View {
    let urls: [URL]
    let loader: ImageLoader
    @LocalState private var currentIndex: Int
    @Environment(\.dismiss) private var dismiss

    init(urls: [URL], initialIndex: Int, loader: ImageLoader) {
        self.urls = urls
        self.loader = loader
        let clamped = min(max(initialIndex, 0), max(urls.count - 1, 0))
        _currentIndex = LocalState(initialValue: clamped)
    }

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Text("Screenshot \(currentIndex + 1) of \(urls.count)")
                    .font(.headline)
                Spacer()
                if urls.count > 1 {
                    HStack(spacing: 6) {
                        Button {
                            currentIndex = max(0, currentIndex - 1)
                        } label: {
                            Image(systemName: "chevron.left")
                        }
                        .disabled(currentIndex == 0)
                        .keyboardShortcut(.leftArrow, modifiers: [])
                        .accessibilityLabel("Previous screenshot")

                        Button {
                            currentIndex = min(urls.count - 1, currentIndex + 1)
                        } label: {
                            Image(systemName: "chevron.right")
                        }
                        .disabled(currentIndex >= urls.count - 1)
                        .keyboardShortcut(.rightArrow, modifiers: [])
                        .accessibilityLabel("Next screenshot")
                    }
                }
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }

            if urls.indices.contains(currentIndex) {
                RemoteScreenshotView(url: urls[currentIndex], loader: loader, height: 560)
                    .id(urls[currentIndex])
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(20)
        .frame(minWidth: 520, idealWidth: 720, minHeight: 620)
    }
}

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

/// Standard full-pane renderer for `AsyncLoadState<Value>`.
/// Shows initial/loading/error placeholders when no value is cached, or renders `content`
/// with an inline `AsyncErrorBanner` when cached data is available.
struct AsyncStateView<Value, InitialContent: View, Content: View>: View {
    let state: AsyncLoadState<Value>
    let loadingTitle: String
    var loadingSubtitle: String? = nil
    let errorTitle: String
    let onRetry: () -> Void
    @ViewBuilder let initialContent: () -> InitialContent
    @ViewBuilder let content: (Value) -> Content

    var body: some View {
        switch state {
        case .initial:
            initialContent()
        case .loading(previous: nil):
            AsyncLoadingView(title: loadingTitle, subtitle: loadingSubtitle)
        case let .error(message, previous: nil):
            ContentUnavailableView {
                Label(errorTitle, systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Retry", action: onRetry)
                    .buttonStyle(.borderedProminent)
            }
        case let .loading(previous: .some(value)):
            content(value)
        case let .error(message, previous: .some(value)):
            VStack(spacing: 0) {
                AsyncErrorBanner(message: message, onRetry: onRetry)
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                content(value)
            }
        case let .success(value):
            content(value)
        }
    }
}

/// Compact inline renderer for `AsyncLoadState<Value>` inside detail cards and settings groups.
struct InlineAsyncStateView<Value, Content: View>: View {
    let state: AsyncLoadState<Value>
    let initialMessage: String
    let loadingMessage: String
    let onRetry: () -> Void
    @ViewBuilder let content: (Value) -> Content

    var body: some View {
        switch state {
        case .initial:
            Text(initialMessage)
                .font(.caption)
                .foregroundStyle(.secondary)
        case .loading(previous: nil):
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(loadingMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case let .error(message, previous: nil):
            AsyncErrorBanner(message: message, onRetry: onRetry)
        case let .loading(previous: .some(value)):
            content(value)
        case let .error(message, previous: .some(value)):
            VStack(alignment: .leading, spacing: 8) {
                AsyncErrorBanner(message: message, onRetry: onRetry)
                content(value)
            }
        case let .success(value):
            content(value)
        }
    }
}

/// Reusable pill/tag badge for app states, sources, versions, and ABIs.
struct StatusBadge: View {
    enum Size {
        case compact
        case regular
    }

    let text: String
    var systemImage: String? = nil
    var tint: Color = .secondary
    var monospaced: Bool = false
    var size: Size = .compact
    var roundedRect: Bool = false

    var body: some View {
        let baseFont: Font = size == .compact ? .caption2 : .caption
        let styledFont: Font = monospaced ? baseFont.monospaced() : baseFont.weight(.medium)
        let hPad: CGFloat = size == .compact ? 5 : 6
        let vPad: CGFloat = size == .compact ? 1 : 2

        Group {
            if let systemImage {
                Label(text, systemImage: systemImage)
            } else {
                Text(text)
            }
        }
        .font(styledFont)
        .foregroundStyle(tint)
        .lineLimit(1)
        .padding(.horizontal, hPad)
        .padding(.vertical, vPad)
        .background {
            if roundedRect {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(tint.opacity(0.15))
            } else {
                Capsule()
                    .fill(tint.opacity(0.15))
            }
        }
    }

    static func installed(_ label: String = "Installed") -> StatusBadge {
        StatusBadge(text: label, tint: .green)
    }

    static func disabled(_ label: String = "Disabled", size: Size = .compact) -> StatusBadge {
        StatusBadge(text: label, tint: .secondary, size: size)
    }

    static func ignored() -> StatusBadge {
        StatusBadge(text: "Ignored", tint: .orange)
    }

    static func prerelease(size: Size = .compact) -> StatusBadge {
        StatusBadge(text: "Pre-release", tint: .orange, size: size)
    }

    static func source(_ label: String, tint: Color = .secondary, size: Size = .compact) -> StatusBadge {
        StatusBadge(text: label, tint: tint, size: size)
    }

    static func tag(_ label: String, size: Size = .compact) -> StatusBadge {
        StatusBadge(text: label, tint: .accentColor, monospaced: true, size: size)
    }

    static func abi(_ label: String) -> StatusBadge {
        StatusBadge(text: label, tint: .secondary, monospaced: true, roundedRect: true)
    }
}

/// Copies text to the macOS pasteboard with brief checkmark confirmation that auto-resets.
struct CopyButton: View {
    let text: String
    var label: String = "Copy"
    var copiedLabel: String = "Copied"
    var iconOnly: Bool = false
    var prominent: Bool = false
    var controlSize: ControlSize = .small

    @LocalState private var copied = false
    @LocalState private var resetTask: Task<Void, Never>?

    var body: some View {
        Group {
            if iconOnly {
                Button(action: copyToPasteboard) {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption2)
                        .foregroundStyle(copied ? .green : .secondary)
                }
                .buttonStyle(.borderless)
                .help(copied ? copiedLabel : "Copy \(label)")
                .accessibilityLabel(copied ? copiedLabel : "Copy \(label)")
            } else if prominent {
                Button(action: copyToPasteboard) {
                    Label(copied ? copiedLabel : label, systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(controlSize)
            } else {
                Button(action: copyToPasteboard) {
                    Label(copied ? copiedLabel : label, systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .controlSize(controlSize)
            }
        }
        .onDisappear {
            resetTask?.cancel()
            resetTask = nil
        }
    }

    private func copyToPasteboard() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = true
        resetTask?.cancel()
        resetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            copied = false
        }
    }
}

/// Selectable APK candidate card shared between `GitAppDetailView` and `AddGitRepoSheet`.
struct APKAssetRowView: View {
    let candidate: RankedAPKAsset
    let isSelected: Bool
    var compact: Bool = false
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: compact ? 8 : 10) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)

                VStack(alignment: .leading, spacing: 2) {
                    Text(candidate.asset.name)
                        .font(compact ? .caption.monospaced() : .callout.monospaced())
                        .foregroundStyle(.primary)
                    HStack(spacing: 8) {
                        StatusBadge.abi(candidate.detectedABI.rawValue)
                        Text(ByteCountFormatter.string(fromByteCount: candidate.asset.size, countStyle: .file))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        if let digest = candidate.asset.sha256Digest {
                            if compact {
                                Label("SHA-256", systemImage: "checkmark.seal")
                                    .font(.caption2)
                                    .foregroundStyle(.green)
                            } else {
                                Text("SHA-256: \(digest.prefix(12))…")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if candidate.isDebugBuild {
                            StatusBadge(text: "Debug", tint: .orange)
                        }
                    }
                }
                Spacer()
            }
            .padding(compact ? 6 : 8)
            .background(
                isSelected ? Color.accentColor.opacity(0.10) : Color.secondary.opacity(0.05),
                in: RoundedRectangle(cornerRadius: compact ? 6 : 8)
            )
        }
        .buttonStyle(.plain)
    }
}

/// Shared detail-header install/uninstall action cluster + stage progress & USB setup prompt.
struct AppInstallActionBar<LeadingActions: View>: View {
    let primaryTitle: String
    let isDeviceReady: Bool
    let canInstall: Bool
    let canUninstall: Bool
    let activeStage: APKInstallStage?
    let onInstall: () -> Void
    let onUninstall: () -> Void
    let onOpenUSBGuide: () -> Void
    @ViewBuilder let leadingActions: () -> LeadingActions

    init(
        primaryTitle: String,
        isDeviceReady: Bool,
        canInstall: Bool,
        canUninstall: Bool,
        activeStage: APKInstallStage?,
        onInstall: @escaping () -> Void,
        onUninstall: @escaping () -> Void,
        onOpenUSBGuide: @escaping () -> Void,
        @ViewBuilder leadingActions: @escaping () -> LeadingActions = { EmptyView() }
    ) {
        self.primaryTitle = primaryTitle
        self.isDeviceReady = isDeviceReady
        self.canInstall = canInstall
        self.canUninstall = canUninstall
        self.activeStage = activeStage
        self.onInstall = onInstall
        self.onUninstall = onUninstall
        self.onOpenUSBGuide = onOpenUSBGuide
        self.leadingActions = leadingActions
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            HStack(spacing: 8) {
                leadingActions()

                if canUninstall {
                    Button("Uninstall", role: .destructive, action: onUninstall)
                        .disabled(!isDeviceReady || activeStage != nil)
                }

                Button(primaryTitle, action: onInstall)
                    .buttonStyle(.borderedProminent)
                    .disabled(!isDeviceReady || !canInstall || activeStage != nil)
            }

            if let activeStage {
                InstallStageProgressView(stage: activeStage)
            } else if !isDeviceReady {
                Button("Connect device to install…", action: onOpenUSBGuide)
                    .buttonStyle(.link)
                    .font(.caption2)
            }
        }
    }
}

/// Formats an ISO-8601 sync timestamp as a human-readable relative string with the exact timestamp in `.help`.
struct RelativeSyncDateText: View {
    let isoTimestamp: String

    var body: some View {
        Text("Synced \(formattedRelativeDate)")
            .font(.caption2)
            .foregroundStyle(.secondary)
            .help("Last synced: \(isoTimestamp)")
    }

    private var formattedRelativeDate: String {
        let fractionalFormatter = ISO8601DateFormatter()
        fractionalFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let basicFormatter = ISO8601DateFormatter()
        basicFormatter.formatOptions = [.withInternetDateTime]

        guard let date = fractionalFormatter.date(from: isoTimestamp) ?? basicFormatter.date(from: isoTimestamp) else {
            return isoTimestamp
        }

        let relativeFormatter = RelativeDateTimeFormatter()
        relativeFormatter.unitsStyle = .abbreviated
        return relativeFormatter.localizedString(for: date, relativeTo: Date())
    }
}

/// Identifies what a remote image view should show, so it reloads when the URL or the display's scale changes.
private struct ImageRequest: Hashable {
    let url: URL?
    let size: ImagePixelSize
    var reloadToken: UUID?
}

struct RemoteIconView: View {
    let url: URL?
    let loader: ImageLoader
    let fallbackSymbol: String
    var size: CGFloat = 36

    @Environment(\.displayScale) private var displayScale
    @LocalState private var loadState: AsyncLoadState<CGImage> = .initial

    var body: some View {
        Group {
            switch loadState {
            case let .success(image):
                Image(decorative: image, scale: displayScale)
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
        .task(id: ImageRequest(url: url, size: pixelSize)) {
            guard let url else {
                loadState = .initial
                return
            }
            if let cached = loader.cachedImage(for: url, size: pixelSize) {
                loadState = .success(cached)
                return
            }
            loadState = .loading(previous: nil)
            do {
                let image = try await loader.image(for: url, size: pixelSize)
                guard !Task.isCancelled else { return }
                loadState = .success(image)
            } catch {
                if !Task.isCancelled {
                    loadState = .error(error.localizedDescription, previous: nil)
                }
            }
        }
    }

    private var pixelSize: ImagePixelSize {
        .square(Int((size * displayScale).rounded(.up)))
    }
}

struct RemoteScreenshotView: View {
    let url: URL
    let loader: ImageLoader
    var height: CGFloat = 260

    @Environment(\.displayScale) private var displayScale
    @LocalState private var loadState: AsyncLoadState<CGImage> = .initial
    @LocalState private var reloadToken = UUID()

    var body: some View {
        Group {
            switch loadState {
            case let .success(image):
                Image(decorative: image, scale: displayScale)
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
        .task(id: ImageRequest(url: url, size: pixelSize, reloadToken: reloadToken)) {
            if let cached = loader.cachedImage(for: url, size: pixelSize) {
                loadState = .success(cached)
                return
            }
            loadState = .loading(previous: nil)
            do {
                let image = try await loader.image(for: url, size: pixelSize)
                guard !Task.isCancelled else { return }
                loadState = .success(image)
            } catch {
                if !Task.isCancelled {
                    loadState = .error(error.localizedDescription, previous: nil)
                }
            }
        }
    }

    private var pixelSize: ImagePixelSize {
        .height(Int((height * displayScale).rounded(.up)))
    }
}

/// Renders GitHub/F-Droid Markdown release notes natively with headings, bullet/numbered lists,
/// fenced code blocks, blockquotes, dividers, and inline formatting.
struct MarkdownNotesView: View {
    let markdown: String

    private enum Block {
        case heading(level: Int, text: String)
        case bullet(text: String)
        case ordered(number: String, text: String)
        case blockquote(text: String)
        case codeBlock(text: String)
        case divider
        case paragraph(text: String)
    }

    /// Laying out hundreds of blocks at once blocks the main thread for a noticeable time, so long notes build only
    /// the visible ones. Short notes stay eager because lazy stacks scroll less cheaply and estimate their height.
    private static let maxEagerBlocks = 50

    var body: some View {
        let blocks = Self.parseBlocks(from: markdown)

        Group {
            if blocks.count > Self.maxEagerBlocks {
                LazyVStack(alignment: .leading, spacing: 6) { rows(for: blocks) }
            } else {
                VStack(alignment: .leading, spacing: 6) { rows(for: blocks) }
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func rows(for blocks: [Block]) -> some View {
        ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
            switch block {
            case let .heading(level, text):
                inlineText(text)
                    .font(headingFont(for: level))
                    .padding(.top, level <= 2 ? 6 : 4)
            case let .bullet(text):
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("•")
                        .foregroundStyle(.secondary)
                    inlineText(text)
                        .font(.body)
                }
            case let .ordered(number, text):
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(number).")
                        .font(.body.monospacedDigit())
                        .foregroundStyle(.secondary)
                    inlineText(text)
                        .font(.body)
                }
            case let .blockquote(text):
                HStack(alignment: .top, spacing: 8) {
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(Color.secondary.opacity(0.4))
                        .frame(width: 3)
                    inlineText(text)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            case let .codeBlock(code):
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(code)
                        .font(.caption.monospaced())
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .background(Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
            case .divider:
                Divider()
                    .padding(.vertical, 2)
            case let .paragraph(text):
                inlineText(text)
                    .font(.body)
            }
        }
    }

    private func headingFont(for level: Int) -> Font {
        switch level {
        case 1: return .title2.bold()
        case 2: return .title3.bold()
        case 3: return .headline
        default: return .subheadline.weight(.semibold)
        }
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

    private static func parseBlocks(from markdown: String) -> [Block] {
        let lines = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)

        var blocks: [Block] = []
        var inCodeFence = false
        var codeLines: [String] = []
        var quoteLines: [String] = []

        func flushQuote() {
            if !quoteLines.isEmpty {
                blocks.append(.blockquote(text: quoteLines.joined(separator: "\n")))
                quoteLines.removeAll()
            }
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("```") {
                flushQuote()
                if inCodeFence {
                    blocks.append(.codeBlock(text: codeLines.joined(separator: "\n")))
                    codeLines.removeAll()
                    inCodeFence = false
                } else {
                    inCodeFence = true
                }
                continue
            }

            if inCodeFence {
                codeLines.append(line)
                continue
            }

            if trimmed.hasPrefix("> ") || trimmed == ">" {
                let content = trimmed == ">" ? "" : String(trimmed.dropFirst(2))
                quoteLines.append(content)
                continue
            } else {
                flushQuote()
            }

            if trimmed.isEmpty {
                continue
            } else if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                blocks.append(.divider)
            } else if trimmed.hasPrefix("#### ") {
                blocks.append(.heading(level: 4, text: String(trimmed.dropFirst(5))))
            } else if trimmed.hasPrefix("### ") {
                blocks.append(.heading(level: 3, text: String(trimmed.dropFirst(4))))
            } else if trimmed.hasPrefix("## ") {
                blocks.append(.heading(level: 2, text: String(trimmed.dropFirst(3))))
            } else if trimmed.hasPrefix("# ") {
                blocks.append(.heading(level: 1, text: String(trimmed.dropFirst(2))))
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") {
                blocks.append(.bullet(text: String(trimmed.dropFirst(2))))
            } else if let ordered = parseOrderedItem(trimmed) {
                blocks.append(.ordered(number: ordered.number, text: ordered.text))
            } else {
                blocks.append(.paragraph(text: trimmed))
            }
        }

        flushQuote()
        if inCodeFence && !codeLines.isEmpty {
            blocks.append(.codeBlock(text: codeLines.joined(separator: "\n")))
        }

        return blocks
    }

    private static func parseOrderedItem(_ line: String) -> (number: String, text: String)? {
        guard let dotIndex = line.firstIndex(of: ".") else { return nil }
        let prefix = line[..<dotIndex]
        guard !prefix.isEmpty, prefix.allSatisfy(\.isNumber) else { return nil }
        let afterDot = line.index(after: dotIndex)
        guard afterDot < line.endIndex, line[afterDot] == " " else { return nil }
        let textStart = line.index(after: afterDot)
        return (String(prefix), String(line[textStart...]))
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
