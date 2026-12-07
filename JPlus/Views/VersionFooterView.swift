import SwiftUI

/// Compact lower-left version and build-date strip that compares this build
/// against the latest release on `sichx/jplus-releases`.
struct VersionFooterView: View {
    @Environment(ReleaseChecker.self) private var releaseChecker: ReleaseChecker?
    @Environment(\.openURL) private var openURL
    #if os(macOS)
    @Environment(AppUpdater.self) private var updater: AppUpdater?
    #endif

    /// True when overlaid in a corner (e.g. signed-out window) rather than
    /// filling the full sidebar width.
    var floating = false

    @State private var showPopover = false
    @State private var isHovering = false

    private var hasSparkleUpdate: Bool {
        #if os(macOS)
        return updater?.availableVersion != nil
        #else
        return false
        #endif
    }

    private var isUpdateAvailable: Bool {
        if hasSparkleUpdate { return true }
        if case .updateAvailable = releaseChecker?.status { return true }
        return false
    }

    private var dotColor: Color? {
        if isUpdateAvailable { return .orange }
        switch releaseChecker?.status {
        case .upToDate:
            return .green.opacity(0.85)
        case .ahead:
            return .blue.opacity(0.85)
        default:
            return nil
        }
    }

    private var tooltipText: String {
        let local = AppInfo.compactVersionWithBuildDate
        if hasSparkleUpdate {
            #if os(macOS)
            if let v = updater?.availableVersion {
                return "\(local) — Update v\(v) ready to install"
            }
            #endif
        }
        guard let status = releaseChecker?.status else { return local }
        switch status {
        case .updateAvailable(let release, .newerVersion):
            return "\(local) — Update available: v\(release.version) on GitHub"
        case .updateAvailable(let release, .newerBuildDate):
            return "\(local) — Newer build of v\(release.version) on GitHub"
        case .upToDate(let release):
            return "\(local) — Up to date with v\(release.version)"
        case .ahead(let release, .newerVersion):
            return "\(local) — Ahead of latest GitHub release (v\(release.version))"
        case .ahead(let release, .newerBuildDate):
            return "\(local) — Newer local build than v\(release.version) on GitHub"
        case .failed:
            return "\(local) — Couldn’t check GitHub releases"
        case .idle:
            return releaseChecker?.isChecking == true ? "\(local) — Checking GitHub releases…" : local
        }
    }

    var body: some View {
        Button {
            showPopover.toggle()
        } label: {
            HStack(spacing: 6) {
                if let dotColor {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 6, height: 6)
                }
                Text(AppInfo.compactVersionWithBuildDate)
                    .font(.system(size: 10.5))
                    .monospacedDigit()
                    .foregroundStyle(isUpdateAvailable ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if !floating {
                    Spacer(minLength: 4)
                }
                if isUpdateAvailable {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .frame(maxWidth: floating ? nil : .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.primary.opacity(isHovering ? 0.06 : 0))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .padding(.horizontal, 8)
        .padding(.bottom, 6)
        .help(tooltipText)
        .accessibilityLabel(tooltipText)
        .popover(isPresented: $showPopover, arrowEdge: .top) {
            VersionStatusPopover(
                releaseChecker: releaseChecker,
                hasSparkleUpdate: hasSparkleUpdate,
                onInstallUpdate: installUpdate,
                onOpenURL: { url in
                    showPopover = false
                    openURL(url)
                }
            )
        }
    }

    private func installUpdate() {
        showPopover = false
        #if os(macOS)
        if let updater {
            updater.installUpdate()
            return
        }
        #endif
        let url = releaseChecker?.latestRelease?.releaseURL ?? ReleaseChecker.releasesPageURL
        openURL(url)
    }
}

private struct VersionStatusPopover: View {
    let releaseChecker: ReleaseChecker?
    let hasSparkleUpdate: Bool
    let onInstallUpdate: () -> Void
    let onOpenURL: (URL) -> Void

    private var isUpdateAvailable: Bool {
        if hasSparkleUpdate { return true }
        if case .updateAvailable = releaseChecker?.status { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Local build
            row(
                title: "This build",
                version: "v\(AppInfo.version)",
                dateText: AppInfo.buildDate.map { "Built \(AppInfo.detailedDate($0))" }
            )

            // Latest GitHub release
            if let release = releaseChecker?.latestRelease {
                row(
                    title: "Latest release",
                    version: "v\(release.version)",
                    dateText: releaseDateLabel(for: release)
                )
            } else if releaseChecker?.isChecking == true {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Checking sichx/jplus-releases…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                row(
                    title: "Latest release",
                    version: "Unavailable",
                    dateText: "Couldn’t reach sichx/jplus-releases"
                )
            }

            Divider()

            statusLine

            HStack(spacing: 8) {
                if let releaseChecker {
                    Button {
                        Task { await releaseChecker.checkNow() }
                    } label: {
                        HStack(spacing: 5) {
                            if releaseChecker.isChecking {
                                ProgressView().controlSize(.mini)
                            }
                            Text(releaseChecker.isChecking ? "Checking…" : "Check Again")
                        }
                    }
                    .disabled(releaseChecker.isChecking)
                }

                Spacer(minLength: 8)

                if isUpdateAvailable {
                    Button("Update…", action: onInstallUpdate)
                        .buttonStyle(.borderedProminent)
                } else {
                    Button("Releases") {
                        onOpenURL(releaseChecker?.latestRelease?.releaseURL ?? ReleaseChecker.releasesPageURL)
                    }
                }
            }
            .controlSize(.small)
        }
        .padding(14)
        .frame(width: 290)
    }

    private func row(title: String, version: String, dateText: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Text(version)
                    .font(.callout.weight(.semibold))
                    .monospacedDigit()
            }
            if let dateText {
                Text(dateText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    private func releaseDateLabel(for release: PublishedRelease) -> String? {
        if let buildDate = release.buildDate {
            return "Built \(AppInfo.detailedDate(buildDate))"
        }
        if let publishedAt = release.publishedAt {
            return "Published \(AppInfo.detailedDate(publishedAt))"
        }
        return nil
    }

    @ViewBuilder
    private var statusLine: some View {
        if hasSparkleUpdate {
            statusBadge("Update ready to install", symbol: "arrow.up.circle.fill", color: .orange)
        } else if let status = releaseChecker?.status {
            switch status {
            case .updateAvailable(let release, .newerVersion):
                statusBadge("Update available: v\(release.version) is newer", symbol: "arrow.up.circle.fill", color: .orange)
            case .updateAvailable(let release, .newerBuildDate):
                statusBadge("Newer build of v\(release.version) on GitHub", symbol: "arrow.up.circle.fill", color: .orange)
            case .upToDate:
                statusBadge("Up to date with sichx/jplus-releases", symbol: "checkmark.circle.fill", color: .green)
            case .ahead(let release, .newerVersion):
                statusBadge("Ahead of latest release (v\(release.version))", symbol: "sparkles", color: .blue)
            case .ahead(let release, .newerBuildDate):
                statusBadge("Newer local build than v\(release.version)", symbol: "sparkles", color: .blue)
            case .failed(let message):
                statusBadge(message, symbol: "exclamationmark.triangle.fill", color: .secondary)
            case .idle:
                statusBadge("Checking sichx/jplus-releases…", symbol: "clock", color: .secondary)
            }
        }
    }

    private func statusBadge(_ text: String, symbol: String, color: Color) -> some View {
        Label {
            Text(text)
                .font(.caption)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol)
                .font(.caption)
                .foregroundStyle(color)
        }
    }
}
