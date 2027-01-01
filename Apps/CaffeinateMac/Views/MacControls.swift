import CaffeinateCore
import SwiftUI

/// The same settings rows appear in the full app and the XPC client. Keep
/// their inputs value-only so displaying the service never creates AppState.
struct SessionControls: View {
    let mode: AwakeMode
    let strategy: ClamshellStrategy
    let keeper: String
    let rule: String?
    let deadline: Date?
    let afterTimer: AwakeMode?
    let displayOn: Bool
    let setMode: (AwakeMode) -> Void
    let setDuration: (AwakeDuration) -> Void
    let cancel: () -> Void
    let setDisplay: (Bool) -> Void
    let setStrategy: (ClamshellStrategy) -> Void
    @State private var compact = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var color: Color { mode == .off ? .secondary : CaffeinateTheme.accent(for: mode) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: CaffeinateTheme.symbol(for: mode))
                    .font(.system(size: 21, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 42, height: 42)
                    .background(color.gradient, in: Circle())
                    .contentTransition(.symbolEffect(.replace))
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: mode)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(mode.displayName).font(.title3.weight(.semibold))
                    if let rule { ModeRuleLabel(rule: rule) }
                    else {
                        Text(mode == .clamshellShield && strategy.usesVirtualDisplay ? keeper : mode.shortDescription)
                            .font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if compact {
                    modePicker.pickerStyle(.menu).fixedSize()
                } else {
                    modePicker.pickerStyle(.segmented).fixedSize()
                }
            }
            .padding(.vertical, 15)
            Divider()
            MacControlRow(String(localized: "Timer"), symbol: "timer", tint: .orange) {
                if let deadline {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(DurationFormatter.formatRemaining(until: deadline, now: context.date))
                            .monospacedDigit().fontWeight(.semibold)
                    }
                    TimerDeadline(date: deadline)
                    Button(String(localized: "Cancel Timer"), action: cancel)
                        .controlSize(.small)
                }
                Menu {
                    ForEach(AwakeDuration.presets, id: \.self) { value in
                        Button(value.displayName) { setDuration(value) }
                    }
                } label: {
                    if deadline == nil { Text(AwakeDuration.indefinite.displayName) }
                    else { Label(String(localized: "Quick Timer"), systemImage: "timer").labelStyle(.iconOnly) }
                }
                .accessibilityLabel(String(localized: "Quick Timer"))
                .fixedSize()
            }
            if deadline != nil, let afterTimer {
                Text(String(localized: "After the timer: \(afterTimer.displayName)"))
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .trailing).padding(.bottom, 9)
            }
            Divider().padding(.leading, 30)
            MacControlRow(String(localized: "Keep Display On"), symbol: "sun.max.fill", tint: .orange) {
                Toggle(String(localized: "Keep Display On"), isOn: Binding(get: { displayOn }, set: { setDisplay($0) }))
                    .labelsHidden().toggleStyle(.switch).controlSize(.small).disabled(mode == .off)
                    .help(String(localized: "When off, your Mac can stay awake while the display sleeps according to your system settings."))
            }
            if mode == .clamshellShield {
                Divider().padding(.leading, 30)
                MacControlRow(String(localized: "Clamshell Strategy"), symbol: "shield.lefthalf.filled", tint: .blue) {
                    if strategy.usesSystemDisableSleep {
                        Text(strategy.displayName).foregroundStyle(.secondary)
                    } else {
                        Picker(String(localized: "Clamshell Strategy"),
                               selection: Binding(get: { strategy }, set: { setStrategy($0) })) {
                            ForEach([ClamshellStrategy.virtualDisplayOnLock, .virtualDisplayAlways]) { option in
                                Text(option.displayName).tag(option)
                            }
                        }
                        .labelsHidden().pickerStyle(.menu).fixedSize()
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .onGeometryChange(for: Bool.self) { $0.size.width < 625 } action: { compact = $0 }
        .macGroupSurface()
    }

    private var modePicker: some View {
        Picker(String(localized: "Keep Awake Mode"), selection: Binding(get: { mode }, set: { setMode($0) })) {
            ForEach(AwakeMode.allCases) { option in Text(option.displayName).tag(option) }
        }
        .labelsHidden()
    }
}

struct MacControlRow<Control: View>: View {
    let title: String
    let symbol: String
    let tint: Color
    @ViewBuilder var control: Control

    init(_ title: String, symbol: String, tint: Color, @ViewBuilder control: () -> Control) {
        self.title = title
        self.symbol = symbol
        self.tint = tint
        self.control = control()
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).foregroundStyle(tint).font(.body.weight(.medium))
                .frame(width: 20).accessibilityHidden(true)
            Text(title).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            control
        }
        .padding(.vertical, 9).frame(minHeight: 42)
    }
}

struct MacObservationStrip: View {
    let power: String
    let onAC: Bool?
    let lid: String
    let lock: String
    let locked: Bool?
    var displays: String? = nil

    var body: some View {
        HStack(spacing: 8) {
            reading(onAC.map { $0 ? "powerplug.fill" : "battery.75percent" } ?? "questionmark.circle", String(localized: "Power Source"), power)
            Divider().frame(height: 24)
            reading("laptopcomputer", String(localized: "Lid"), lid)
            Divider().frame(height: 24)
            reading(locked.map { $0 ? "lock.fill" : "lock.open" } ?? "questionmark.circle", String(localized: "Screen Lock"), lock)
            if let displays {
                Divider().frame(height: 24)
                reading("display.2", String(localized: "External Displays"), displays)
            }
        }
    }

    private func reading(_ symbol: String, _ title: String, _ value: String) -> some View {
        HStack(spacing: 9) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .medium)).foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.caption).foregroundStyle(.secondary)
                Text(value).font(.callout.weight(.medium)).monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

/// Secondary panes use native section spacing with the same system surfaces
/// as the session controls. Never style the window sidebar or toolbar here.
struct MacSettingsGroupStyle: GroupBoxStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            configuration.label
                .labelStyle(.titleOnly).font(.headline)
                .padding(.horizontal, 2)
            configuration.content
                .padding(7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .macGroupSurface()
        }
    }
}

private struct MacGroupSurface: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        content
            .background(scheme == .light ? Color.primary.opacity(0.031) : Color.white.opacity(0.055), in: shape)
            .overlay { shape.strokeBorder(.primary.opacity(contrast == .increased ? 0.38 : 0.066), lineWidth: 1) }
    }
}

extension View {
    func macGroupSurface() -> some View { modifier(MacGroupSurface()) }
}

/// Keep the native switch and keyboard behavior while giving labels the
/// entire leading column, including multiline descriptions.
struct MacPreferenceSwitch: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Toggle(isOn: configuration.$isOn) {
            configuration.label.frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch).controlSize(.small)
    }
}

/// Keep warning text legible on both window and material backgrounds.
struct MacNoticeLabel: View {
    let message: String
    var symbol: String
    var tint: Color

    init(_ message: String, symbol: String = "exclamationmark.triangle.fill", tint: Color = CaffeinateTheme.warningOrange) {
        self.message = message
        self.symbol = symbol
        self.tint = tint
    }

    var body: some View {
        Label {
            Text(message).foregroundStyle(.primary)
        } icon: {
            Image(systemName: symbol).foregroundStyle(tint)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}
