import ServiceManagement
import SwiftUI

import MoongladeCore

/// A pane's body: its title and summary sit above the grouped form,
/// aligned with the rows' text, so every pane reads the same way from the
/// top and the first section keeps its own header.
private struct SettingsPaneForm<Content: View>: View {
    let pane: SettingsPane
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text(pane.title)
                    .font(.title3.weight(.semibold))
                Text(pane.summary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 30)
            .padding(.top, 18)
            Form {
                content
            }
            .formStyle(.grouped)
        }
    }
}

struct GeneralSettingsPane: View {
    @AppStorage("hideWhenEmpty") private var hideWhenEmpty = false
    @AppStorage("screenSelectionMode") private var screenSelectionMode = ScreenSelectionMode.pointer.rawValue
    @State private var loginItemEnabled = SMAppService.mainApp.status == .enabled
    @State private var errorMessage: String?

    var body: some View {
        SettingsPaneForm(pane: .general) {
            Section {
                Toggle("Launch Moonglade at login", isOn: Binding(
                    get: { loginItemEnabled },
                    set: updateLoginItem
                ))
                Picker("Show the notch on", selection: $screenSelectionMode) {
                    Text("Screen with pointer").tag(ScreenSelectionMode.pointer.rawValue)
                    Text("Screen with focused window").tag(ScreenSelectionMode.focusedWindow.rawValue)
                    Text("All displays").tag(ScreenSelectionMode.allDisplays.rawValue)
                }
                Toggle("Hide when no sessions are active", isOn: $hideWhenEmpty)
            } footer: {
                if let errorMessage {
                    Text(errorMessage)
                        .foregroundStyle(.red)
                }
            }
            Section {
                Button("Quit Moonglade") {
                    NSApp.terminate(nil)
                }
            }
        }
    }

    private func updateLoginItem(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            loginItemEnabled = enabled
            errorMessage = nil
        } catch {
            loginItemEnabled = SMAppService.mainApp.status == .enabled
            errorMessage = "Could not update the login item."
        }
    }
}

struct SoundsSettingsPane: View {
    @AppStorage("attentionSoundEnabled") private var attentionSoundEnabled = true
    @AppStorage("turnCompleteSoundEnabled") private var turnCompleteSoundEnabled = true

    var body: some View {
        SettingsPaneForm(pane: .sounds) {
            Section {
                Toggle("Play the alert sound when a session needs you", isOn: $attentionSoundEnabled)
                Toggle("Play a soft sound when a session finishes its turn", isOn: $turnCompleteSoundEnabled)
            }
        }
    }
}

struct AppearanceSettingsPane: View {
    @AppStorage("glassFrostRadiusNotch") private var notchFrostRadius = NotchGlassStyle.defaultFrostRadius
    @AppStorage("glassTintOpacityNotch") private var notchTintOpacity = NotchGlassStyle.defaultTintOpacity
    @AppStorage("glassFrostRadiusPill") private var pillFrostRadius = NotchGlassStyle.defaultFrostRadius
    @AppStorage("glassTintOpacityPill") private var pillTintOpacity = NotchGlassStyle.defaultTintOpacity

    var body: some View {
        SettingsPaneForm(pane: .appearance) {
            Section {
                GlassAppearanceControls(frost: $notchFrostRadius, tint: $notchTintOpacity)
            } header: {
                Text("Notch display")
            } footer: {
                Text("The band beside the camera always stays black; Tint sets how dark the glass below it fades.")
            }
            Section {
                GlassAppearanceControls(frost: $pillFrostRadius, tint: $pillTintOpacity)
            } header: {
                Text("External displays")
            } footer: {
                Text("Frosted diffuses what shows through the glass; Tint darkens its base. Each kind of display keeps its own values.")
            }
        }
    }
}

/// One pair of appearance sliders; each display kind gets its own pair
/// bound to its own stored values, plus a reset that appears only once
/// that pair leaves the hand-tuned defaults.
private struct GlassAppearanceControls: View {
    @Binding var frost: Double
    @Binding var tint: Double

    var body: some View {
        Slider(value: $frost, in: NotchGlassStyle.frostRadiusRange) {
            Text("Frosted")
        } minimumValueLabel: {
            sliderEnd("circle", label: "Clear glass")
        } maximumValueLabel: {
            sliderEnd("circle.fill", label: "Frosted glass")
        }
        Slider(value: $tint, in: NotchGlassStyle.tintOpacityRange) {
            Text("Tint")
        } minimumValueLabel: {
            sliderEnd("sun.max", label: "Transparent tint")
        } maximumValueLabel: {
            sliderEnd("moon.fill", label: "Dark tint")
        }
        if frost != NotchGlassStyle.defaultFrostRadius || tint != NotchGlassStyle.defaultTintOpacity {
            Button("Reset to default appearance") {
                frost = NotchGlassStyle.defaultFrostRadius
                tint = NotchGlassStyle.defaultTintOpacity
            }
        }
    }

    private func sliderEnd(_ symbol: String, label: String) -> some View {
        Image(systemName: symbol)
            .foregroundStyle(.secondary)
            .accessibilityLabel(label)
    }
}

struct SessionsSettingsPane: View {
    let store: StateStore?

    var body: some View {
        SettingsPaneForm(pane: .sessions) {
            Section {
                Button("Reset custom session names") {
                    store?.clearAllSessionNames()
                }
                .disabled(store == nil)
            } footer: {
                Text("Sessions renamed from the notch menu go back to their live tab titles.")
            }
        }
    }
}
