import SwiftUI
import CaffeinateCore

/// Native menu-bar controls live directly in the system popover material.
/// Only the user's optional modules scroll, keeping Lock and Dashboard available.
struct MenuBarPopoverView: View {
    static let width: CGFloat = 376
    @Bindable var appState: AppState
    let onOpenDashboard: () -> Void
    var maximumHeight: CGFloat?
    var onHeightChange: (CGFloat) -> Void = { _ in }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var draft: WorkspaceLayout?
    @State private var timerVisibilityOverride: Bool?

    private var displayedLayout: WorkspaceLayout {
        var panel = appState.layouts.panel
        if let visible = timerVisibilityOverride, appState.expiresAt != nil {
            if visible && panel.hidden.contains(.timer) {
                panel.add(.timer)
                if let first = panel.items.first?.id, first != .timer {
                    panel.move(.timer, to: first)
                }
            } else if !visible {
                panel.hide(.timer)
            }
        }
        return panel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            header
            controls
            if let issue = powerIssue ?? appState.configuration?.problem ?? appState.trustWarning ?? appState.lastErrorMessage {
                Label(issue, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.primary, CaffeinateTheme.lockCrimson)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let first = appState.activity.alerts.first(where: { !$0.isPowerAlert }) {
                Label(first.title, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.primary, CaffeinateTheme.warningOrange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if draft != nil || !displayedLayout.items.isEmpty {
                Divider()
                if draft != nil {
                    WorkspaceEditorBar(layouts: appState.layouts, draft: $draft)
                }
                ViewThatFits(in: .vertical) {
                    modules.fixedSize(horizontal: false, vertical: true)
                    ScrollView { modules.padding(.trailing, 8) }
                }
            }
            Divider()
            footer
        }
        .padding(16)
        .frame(width: Self.width)
        // Limit the entire panel. SwiftUI gives the modules whatever space
        // remains after measuring the controls, warnings and footer.
        .frame(maxHeight: maximumHeight)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onHeightChange($0) }
        .onDisappear {
            draft = nil
            timerVisibilityOverride = nil
        }
        .onChange(of: appState.expiresAt) { timerVisibilityOverride = nil }
    }

    private var powerIssue: String? {
        appState.sleepError ?? appState.displayError ?? appState.assertionError
    }

    private var header: some View {
        let mode = appState.awakeMode
        return HStack(spacing: 10) {
            Image(systemName: MenuBarIcon.symbol(for: mode))
                .font(.system(size: mode == .clamshellShield ? 18 : 16, weight: .medium))
                .foregroundStyle(mode == .off ? Color.secondary : .white)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 34, height: 34)
                .background((mode == .off ? Color.secondary.opacity(0.12) : CaffeinateTheme.accent(for: mode)).gradient, in: Circle())
                .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: mode)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "Caffeinate").font(.title3.weight(.semibold))
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) { modeSummary }
                    VStack(alignment: .leading, spacing: 2) { modeSummary }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if let expiry = appState.expiresAt {
                Button {
                    timerVisibilityOverride = displayedLayout.hidden.contains(.timer)
                } label: {
                    VStack(alignment: .trailing, spacing: 2) {
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            let remaining = DurationFormatter.formatRemaining(until: expiry, now: context.date)
                            HStack(spacing: 5) {
                                Image(systemName: "timer").font(.body.weight(.medium))
                                Text(remaining).font(.title3.weight(.semibold).monospacedDigit())
                            }
                            .accessibilityLabel(String(localized: "\(remaining) left"))
                        }
                        TimerDeadline(date: expiry)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .fixedSize()
                .disabled(draft != nil)
                .help(String(localized: "Show or hide timer controls"))
            }
        }
    }

    @ViewBuilder
    private var modeSummary: some View {
        Text(appState.awakeMode.displayName)
        if appState.telemetry.lidStateKnown && appState.telemetry.isClamshellClosed {
            HStack(spacing: 4) {
                Image(systemName: "laptopcomputer.slash")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(appState.isVirtualDisplayActive || appState.telemetry.systemSleepDisabled == true
                        ? CaffeinateTheme.secureGreen : CaffeinateTheme.warningOrange)
                    .accessibilityHidden(true)
                Text(String(localized: "Lid closed"))
            }
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker(String(localized: "Mode"), selection: Binding(
                get: { appState.awakeMode },
                set: { appState.setAwakeMode($0) }
            )) {
                ForEach(AwakeMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.large)
            .frame(maxWidth: .infinity)

            if let rule = appState.ruleSources["mode"] { ModeRuleLabel(rule: rule) }

            HStack(spacing: 9) {
                glyph("sun.max.fill", tint: .orange)
                Toggle(isOn: Binding(
                    get: { appState.keepDisplayAwake },
                    set: { appState.setKeepDisplayAwake($0) }
                )) {
                    Text(String(localized: "Keep Display On"))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .toggleStyle(.switch)
                .controlSize(.small)
            }
            .disabled(appState.awakeMode == .off)
            .help(String(localized: "Turn off to let the display sleep while your Mac stays awake."))

            if appState.awakeMode == .clamshellShield { protection }
        }
    }

    private func glyph(_ name: String, tint: Color) -> some View {
        Image(systemName: name)
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(tint)
            .frame(width: 18, height: 16)
            .accessibilityHidden(true)
    }

    private var protection: some View {
        let strategy = appState.clamshellStrategy
        return HStack(spacing: 9) {
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                glyph("shield.lefthalf.filled", tint: .blue)
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(localized: "Clamshell Protection"))
                    if strategy.usesVirtualDisplay {
                        Text(appState.virtualDisplayStatus)
                            .font(.caption)
                            .foregroundStyle(appState.isVirtualDisplayActive ? CaffeinateTheme.secureGreen : .secondary)
                    }
                    if strategy.usesSystemDisableSleep {
                        Text(appState.isChangingSleep ? String(localized: "Waiting for macOS…") : appState.sleepStatus)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if strategy.usesSystemDisableSleep {
                Text(strategy.displayName).font(.callout).foregroundStyle(.secondary)
            } else {
                Picker(String(localized: "Strategy"), selection: Binding(
                    get: { appState.clamshellStrategy },
                    set: { appState.setClamshellStrategy($0) }
                )) {
                    Text(String(localized: "On Lock")).tag(ClamshellStrategy.virtualDisplayOnLock)
                    Text(ClamshellStrategy.virtualDisplayAlways.displayName).tag(ClamshellStrategy.virtualDisplayAlways)
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
                .help(strategy.detailDescription)
            }
        }
    }

    private var modules: some View {
        WorkspaceModulesView(appState: appState, saved: displayedLayout, draft: $draft) { module in
            switch module {
            case .timer: durationSection
            case .telemetry: telemetrySection
            default: EmptyView()
            }
        }
    }

    private var durationSection: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 9) {
                glyph("timer", tint: .orange)
                Text(String(localized: "Duration"))
                Spacer()
                if appState.expiresAt != nil {
                    Button(String(localized: "Cancel Timer")) { appState.cancelTimer() }
                        .buttonStyle(.link)
                        .font(.callout)
                }
            }

            // Buttons (unlike picker segments) can re-start the same duration.
            HStack(spacing: 6) {
                ForEach([AwakeDuration.indefinite, .minutes(30), .minutes(60), .minutes(120), .minutes(240)], id: \.self) { duration in
                    let selected = appState.awakeMode != .off && appState.selectedDuration == duration
                    Button {
                        appState.setDuration(duration)
                    } label: {
                        Text(duration.displayName)
                            .font(.callout.weight(selected ? .semibold : .regular))
                            .foregroundStyle(selected ? Color.accentColor : .primary)
                            .fixedSize()
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .frame(minWidth: duration == .indefinite ? 74 : nil, maxWidth: .infinity)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            if appState.expiresAt != nil, appState.configuration?.preferences != nil {
                Text(String(localized: "After the timer: \(appState.modeAfterTimer.displayName)"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var telemetrySection: some View {
        let sample = appState.telemetry
        let screen = sample.lockStateKnown
            ? (sample.isScreenLocked ? String(localized: "Locked") : String(localized: "Unlocked")) : String(localized: "Unknown")
        return HStack(alignment: .top, spacing: 0) {
            reading("display", title: String(localized: "External Displays"),
                    value: sample.externalDisplays.map { String($0.count) } ?? String(localized: "Unknown"))
            reading("display.2", title: String(localized: "Work Displays"), value: String(appState.workDisplays.onlineCount))
            reading(sample.powerSourceKnown ? (sample.isOnACPower ? "powerplug.fill" : "battery.75percent") : "questionmark.circle",
                    title: powerTitle, value: powerText)
            reading(sample.lockStateKnown ? (sample.isScreenLocked ? "lock.fill" : "lock.open") : "questionmark.circle",
                    title: String(localized: "Screen Lock"), value: screen)
        }
        .padding(.top, 3)
    }

    private func reading(_ symbol: String, title: String, value: String) -> some View {
        VStack(spacing: 4) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .medium))
                    .frame(height: 15)
                    .foregroundStyle(.secondary)
                Text(value).fontWeight(.medium).monospacedDigit()
            }
            .font(.callout)
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(value)
    }

    private var powerTitle: String {
        let sample = appState.telemetry
        guard sample.powerSourceKnown, sample.batteryPercent != nil else { return String(localized: "Power") }
        return sample.isOnACPower ? String(localized: "Power adapter") : String(localized: "Battery")
    }

    private var powerText: String {
        let sample = appState.telemetry
        guard sample.powerSourceKnown else { return String(localized: "Unknown") }
        if let percent = sample.batteryPercent { return "\(percent)%" }
        return sample.isOnACPower ? String(localized: "Power adapter") : String(localized: "Battery")
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Button {
                appState.lockScreen()
            } label: {
                Label(appState.isLockPending ? String(localized: "Lock Pending") : String(localized: "Lock Screen"),
                      systemImage: "lock.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(appState.isLockPending || (appState.telemetry.lockStateKnown && appState.telemetry.isScreenLocked))

            Button(action: onOpenDashboard) {
                Label(String(localized: "Dashboard"), systemImage: "sidebar.left")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)

            if draft == nil {
                Button {
                    timerVisibilityOverride = nil
                    draft = appState.layouts.panel
                } label: {
                    Label(String(localized: "Edit Panel"), systemImage: "square.and.pencil").labelStyle(.iconOnly)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.circle)
                .help(String(localized: "Edit Panel"))
            }
        }
        .controlSize(.large)
    }
}

struct ModeRuleLabel: View {
    let rule: String

    var body: some View {
        let source = String(localized: "Mode set by rule “\(rule)”")
        Label(source, systemImage: "switch.2")
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(source)
    }
}

struct TimerDeadline: View {
    let date: Date

    var body: some View {
        let end = date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .numeric,
                                 time: .shortened)
        Text(String(localized: "Until \(end)"))
            .font(.caption)
            .foregroundStyle(.secondary)
    }
}
