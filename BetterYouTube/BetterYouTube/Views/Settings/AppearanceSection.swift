import SwiftUI
#if os(iOS)
import UIKit
#endif

/// The home screen icon style. The system stores the choice as the name of an alternate
/// icon in the build settings; nil is the primary icon.
#if os(iOS)
enum AppIconChoice: String, CaseIterable, Identifiable {
    /// The primary icon: a light page with the red play button.
    case light
    /// The alternate icon: the play button on a red page.
    case red

    var id: String { rawValue }

    /// The alternate icon's name in the build settings, nil for the primary icon.
    var alternateIconName: String? {
        switch self {
        case .light: nil
        case .red: "BetterYouTubeSecond"
        }
    }

    var title: String {
        switch self {
        case .light: return String(localized: "Light")
        case .red: return String(localized: "Red")
        }
    }

    var preview: ImageResource {
        switch self {
        case .light: .appIconPreview
        case .red: .appIconSecondPreview
        }
    }

    /// The style of the icon in use, from its name.
    @MainActor
    static var current: Self {
        UIApplication.shared.alternateIconName == "BetterYouTubeSecond" ? .red : .light
    }
}
#endif

/// Appearance: the warm background in light mode and — on iPhone and iPad, where the system
/// offers alternate icons — the home screen icon.
struct AppearanceSection: View {
    @AppStorage(WarmBackgroundSetting.storageKey) private var warmBackground = true
    #if os(iOS)
    @State private var icon = AppIconChoice.current
    @State private var iconError: String?
    /// The size of the icon previews, scaled with the text like in the other apps.
    @ScaledMetric(relativeTo: .body) private var iconSize: CGFloat = 40
    /// From iOS 26, the grouped list rows have a 26 pt continuous corner, but the inline
    /// picker rows inset their content by 12 pt only. The row content pads the rest of the
    /// corner radius minus the icon's own corner radius, so the end of the icon's rounding
    /// aligns with the end of the row's rounding, keeping the label's gap to its name.
    private var appIconLeadingPadding: CGFloat {
        guard #available(iOS 26, *) else { return 0 }
        let rowCornerRadius: CGFloat = 26
        let pickerRowInset: CGFloat = 12
        return max(0, rowCornerRadius - pickerRowInset - iconSize * 0.225)
    }
    #endif

    var body: some View {
        Section {
            Toggle("Warm Background", isOn: $warmBackground)
        } footer: {
            Text("In light mode, the app's pages take a warm cream background. Dark mode is unchanged.")
        }
        #if os(iOS)
        iconSection
        #endif
    }

    #if os(iOS)
    /// The system shows its own confirmation when the icon changes.
    private var iconSelection: Binding<AppIconChoice> {
        Binding {
            icon
        } set: { choice in
            let previous = icon
            icon = choice
            updateIcon(restoring: previous)
        }
    }

    /// Gives the app the icon of the chosen style, unless it already has it.
    /// A refused change puts the style back when `previous` is given.
    private func updateIcon(restoring previous: AppIconChoice? = nil) {
        let name = icon.alternateIconName
        guard UIApplication.shared.supportsAlternateIcons,
              UIApplication.shared.alternateIconName != name else { return }
        iconError = nil
        Task {
            do {
                try await UIApplication.shared.setAlternateIconName(name)
            } catch {
                if let previous { icon = previous }
                iconError = String(localized: "The icon could not be changed.")
            }
        }
    }

    private var iconSection: some View {
        Section {
            Picker("App Icon", selection: iconSelection) {
                ForEach(AppIconChoice.allCases) { choice in
                    Label {
                        Text(choice.title)
                    } icon: {
                        // App icon sets cannot be drawn in the app, so each has a small
                        // copy here, masked with the Home Screen's continuous corner radius.
                        Image(choice.preview)
                            .resizable()
                            .frame(width: iconSize, height: iconSize)
                            .clipShape(.rect(cornerRadius: iconSize * 0.225, style: .continuous))
                            .accessibilityHidden(true)
                    }
                    .padding(.leading, appIconLeadingPadding)
                    .tag(choice)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } header: {
            Text("App Icon")
        } footer: {
            if let iconError {
                Text(iconError).foregroundStyle(.red)
            }
        }
        .disabled(!UIApplication.shared.supportsAlternateIcons)
    }
    #endif
}

