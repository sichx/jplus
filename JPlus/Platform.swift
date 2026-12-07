import SwiftUI
#if os(macOS)
import AppKit

typealias PlatformImage = NSImage
typealias PlatformFont = NSFont
#else
import UIKit

typealias PlatformImage = UIImage
typealias PlatformFont = UIFont
#endif

/// The few places AppKit and UIKit differ, behind one name each, so views
/// don't need `#if os(macOS)` for everyday things.
enum Clipboard {
    static func copy(_ string: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
        #else
        UIPasteboard.general.string = string
        #endif
    }

    static func copy(_ image: PlatformImage) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([image])
        #else
        UIPasteboard.general.image = image
        #endif
    }
}

extension PlatformImage {
    /// The decoded image from a file, or nil if it isn't one.
    static func decoded(contentsOf url: URL) -> PlatformImage? {
        #if os(macOS)
        guard let image = NSImage(contentsOf: url), image.isValid else { return nil }
        return image
        #else
        guard let image = UIImage(contentsOfFile: url.path(percentEncoded: false)), image.cgImage != nil else { return nil }
        return image
        #endif
    }

    /// The decoded image from bytes, or nil if they aren't one.
    static func decoded(from data: Data) -> PlatformImage? {
        #if os(macOS)
        guard let image = NSImage(data: data), image.isValid else { return nil }
        return image
        #else
        guard let image = UIImage(data: data), image.cgImage != nil else { return nil }
        return image
        #endif
    }

    var cgImageValue: CGImage? {
        #if os(macOS)
        cgImage(forProposedRect: nil, context: nil, hints: nil)
        #else
        cgImage
        #endif
    }
}

extension Image {
    init(platformImage: PlatformImage) {
        #if os(macOS)
        self.init(nsImage: platformImage)
        #else
        self.init(uiImage: platformImage)
        #endif
    }
}

extension Color {
    /// The background of an editable text area.
    static var textBackground: Color {
        #if os(macOS)
        Color(nsColor: .textBackgroundColor)
        #else
        Color(uiColor: .secondarySystemBackground)
        #endif
    }

    /// The window's own background, for panels floating over content.
    static var windowBackground: Color {
        #if os(macOS)
        Color(nsColor: .windowBackgroundColor)
        #else
        Color(uiColor: .systemBackground)
        #endif
    }

    /// The background of a control such as a search field.
    static var controlBackground: Color {
        #if os(macOS)
        Color(nsColor: .controlBackgroundColor)
        #else
        Color(uiColor: .secondarySystemBackground)
        #endif
    }

    /// The gray of a text field's placeholder.
    static var placeholderText: Color {
        #if os(macOS)
        Color(nsColor: .placeholderTextColor)
        #else
        Color(uiColor: .placeholderText)
        #endif
    }

    /// The system's link color.
    static var link: Color {
        #if os(macOS)
        Color(nsColor: .linkColor)
        #else
        Color(uiColor: .link)
        #endif
    }
}

extension View {
    /// A checkbox on the Mac; a switch elsewhere.
    func checkboxToggleStyle() -> some View {
        #if os(macOS)
        toggleStyle(.checkbox)
        #else
        self
        #endif
    }

    /// A link-styled button on the Mac; a borderless one elsewhere.
    func linkButtonStyle() -> some View {
        #if os(macOS)
        buttonStyle(.link)
        #else
        buttonStyle(.borderless)
        #endif
    }

    /// The window subtitle on the Mac; dropped where the title bar has none.
    func navigationSubtitleIfAvailable(_ subtitle: String) -> some View {
        #if os(macOS)
        navigationSubtitle(subtitle)
        #else
        self
        #endif
    }

    /// A trailing inspector column on the Mac; a half-height sheet on iPhone
    /// and iPad. On iPhone `.inspector` hides the navigation bar's title and
    /// buttons, and on iPad an inspector on the first screen of a split
    /// view's detail column lays the screen out again and again, forever.
    func adaptiveInspector<Inspector: View>(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Inspector) -> some View {
        modifier(AdaptiveInspector(isPresented: isPresented, inspector: content))
    }

    /// Esc: the Mac's exit command; a hardware keyboard's Escape key on iOS.
    func onEscape(perform action: @escaping () -> Void) -> some View {
        #if os(macOS)
        onExitCommand(perform: action)
        #else
        onKeyPress(.escape) {
            action()
            return .handled
        }
        #endif
    }

    /// The pointing-hand cursor over a clickable thing, on the Mac.
    func linkPointer() -> some View {
        #if os(macOS)
        pointerStyle(.link)
        #else
        self
        #endif
    }
}

private struct AdaptiveInspector<Inspector: View>: ViewModifier {
    @Binding var isPresented: Bool
    let inspector: () -> Inspector

    func body(content: Content) -> some View {
        #if os(iOS)
        content.sheet(isPresented: $isPresented) {
            inspector()
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        #else
        content.inspector(isPresented: $isPresented, content: inspector)
        #endif
    }
}

/// Opens Settings: its own window on the Mac, a sheet on iOS. Call it like
/// `openSettings()`.
struct OpenAppSettingsAction {
    let action: () -> Void
    func callAsFunction() { action() }
}

extension EnvironmentValues {
    @Entry var openAppSettings = OpenAppSettingsAction {}
}

extension View {
    /// Provides `openAppSettings` to everything inside; on iOS, also hosts
    /// the Settings sheet. Apply after the environment Settings needs.
    func appSettings() -> some View { modifier(AppSettingsHost()) }
}

private struct AppSettingsHost: ViewModifier {
    #if os(macOS)
    @Environment(\.openSettings) private var openSettings

    func body(content: Content) -> some View {
        content.environment(\.openAppSettings, OpenAppSettingsAction { openSettings() })
    }
    #else
    @State private var isPresented = false

    func body(content: Content) -> some View {
        content
            .environment(\.openAppSettings, OpenAppSettingsAction { isPresented = true })
            .sheet(isPresented: $isPresented) {
                NavigationStack {
                    SettingsView()
                        .navigationTitle("Settings")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { isPresented = false }
                            }
                        }
                }
            }
    }
    #endif
}

enum AppInfo {
    /// Shown wherever the app names Jira or Confluence, so nobody takes it
    /// for an Atlassian product.
    static let trademarkNotice = "JPlus is an independent app, not affiliated with or endorsed by Atlassian. Jira and Confluence are trademarks of Atlassian."

    /// Marketing version string, e.g. "1.1.12".
    static var shortVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
    }

    /// "1.0.0 (41)" on iPhone and iPad. The Mac's build number is its version
    /// (Sparkle compares build numbers), so there it's just "1.0.0".
    static var version: String {
        let info = Bundle.main.infoDictionary
        let short = shortVersion
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return build == short ? short : "\(short) (\(build))"
    }

    /// UTC timestamp stamped into BuildInfo.json at build time, falling back
    /// to the app executable's modification date.
    static let buildDate: Date? = {
        struct BuildInfoPayload: Decodable { let builtAt: String }
        if let url = Bundle.main.url(forResource: "BuildInfo", withExtension: "json"),
           let data = try? Data(contentsOf: url),
           let payload = try? JSONDecoder().decode(BuildInfoPayload.self, from: data),
           let parsed = try? Date(payload.builtAt, strategy: .iso8601) {
            return parsed
        }
        if let execURL = Bundle.main.executableURL,
           let attrs = try? FileManager.default.attributesOfItem(atPath: execURL.path),
           let modified = attrs[.modificationDate] as? Date {
            return modified
        }
        return nil
    }()

    /// Compact date+time for the lower-left footer: "Dec 6, 4:05 PM"
    /// (adds the year when not in the current calendar year).
    static func compactDate(_ date: Date, relativeTo now: Date = .now) -> String {
        let calendar = Calendar.current
        if calendar.component(.year, from: date) == calendar.component(.year, from: now) {
            return date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
        }
        return date.formatted(.dateTime.year().month(.abbreviated).day().hour().minute())
    }

    /// Detailed date+time for popovers and Settings: "Dec 6, 2026 at 4:05 PM".
    static func detailedDate(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }

    /// Lower-left version label, e.g. "v1.1.12 · Dec 6, 4:05 PM".
    static var compactVersionWithBuildDate: String {
        if let buildDate {
            return "v\(version) · \(compactDate(buildDate))"
        }
        return "v\(version)"
    }
}

enum Device {
    /// "this Mac", "this iPhone" or "this iPad", for messages about what's
    /// stored locally.
    static var this: String {
        #if os(macOS)
        "this Mac"
        #else
        UIDevice.current.userInterfaceIdiom == .pad ? "this iPad" : "this iPhone"
        #endif
    }
}
