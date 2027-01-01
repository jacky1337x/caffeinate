import CaffeinateCore
import SwiftUI

/// Screens sharing a Quartz frame form one button with a list of mirror members.
struct DisplayOverview: View {
    let appState: AppState
    let openDisplays: (() -> Void)?
    var arrangementHeight: CGFloat = 184
    @State private var selected: UInt32?
    @State private var hovered: UInt32?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct Desktop: Identifiable {
        let frame: CGRect
        var screens: [DisplayInfo]
        var id: UInt32 { screens[0].id }
        var primary: DisplayInfo { screens.first(where: \.isMain) ?? screens[0] }
    }

    private var desktops: [Desktop] {
        var result: [Desktop] = []
        for screen in appState.telemetry.displays {
            guard let frame = appState.telemetry.displayFrames[screen.id],
                  !frame.isEmpty, !frame.isInfinite, !frame.isNull else { continue }
            if let index = result.firstIndex(where: { $0.frame == frame }) {
                result[index].screens.append(screen)
            } else {
                result.append(Desktop(frame: frame, screens: [screen]))
            }
        }
        return result
    }

    private func role(_ screen: DisplayInfo) -> String {
        if screen.id == appState.keeperID { return String(localized: "Keep-alive Display") }
        if appState.workDisplays.profile(forDisplayID: screen.id) != nil { return String(localized: "Work") }
        if screen.isVirtual { return String(localized: "Virtual display") }
        return screen.isBuiltin ? String(localized: "Built-in Display") : String(localized: "External Display")
    }

    var body: some View {
        let items = desktops
        let known = appState.telemetry.displayListKnown
        VStack(spacing: 12) {
            if known && !items.isEmpty {
                arrangement(items)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: known ? "display" : "questionmark.square.dashed")
                        .font(.system(size: 34, weight: .light))
                    Text(known && appState.telemetry.displays.isEmpty
                         ? String(localized: "No displays detected")
                         : String(localized: "Display list unavailable"))
                }
                .foregroundStyle(.secondary)
                .frame(minHeight: 96)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) {
                    if known && !appState.telemetry.displays.isEmpty {
                        counts
                        if openDisplays != nil { Divider().frame(height: 12) }
                    }
                    manageButton
                }.fixedSize()
                VStack(spacing: 8) {
                    if known && !appState.telemetry.displays.isEmpty { counts }
                    manageButton
                }
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "Display Arrangement"))
    }

    private var counts: some View {
        HStack(spacing: 14) {
            metric(String(localized: "External Displays"), count: appState.telemetry.externalDisplays?.count ?? 0)
            metric(String(localized: "Work"), count: appState.workDisplays.onlineCount)
            metric(String(localized: "Keep-alive Display"), count: appState.isVirtualDisplayActive ? 1 : 0)
        }
        .font(.callout)
    }

    private func metric(_ title: String, count: Int) -> some View {
        HStack(spacing: 5) {
            Text(title).foregroundStyle(.secondary)
            Text(count, format: .number).fontWeight(.medium).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var manageButton: some View {
        if let openDisplays {
            Button(action: openDisplays) {
                HStack(spacing: 3) {
                    Text(String(localized: "Manage Displays"))
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                }
            }
            .font(.callout).buttonStyle(.link)
        }
    }

    private func arrangement(_ items: [Desktop]) -> some View {
        let bounds = items.reduce(CGRect.null) { $0.union($1.frame) }
        return GeometryReader { proxy in
            // Preserve desktop coordinates, including portrait and negative
            // origins. Leave space for the bases below the bottommost screens.
            let scale = min(proxy.size.width / bounds.width, proxy.size.height * 0.87 / bounds.height)
            ForEach(items) { item in
                let width = max(6, item.frame.width * scale - 6)
                let height = max(6, item.frame.height * scale - 4)
                let base = baseHeight(for: item, among: items, width: width, height: height)
                screenButton(item, width: width, height: height, base: base)
                    .position(x: proxy.size.width / 2 + (item.frame.midX - bounds.midX) * scale,
                              y: proxy.size.height * 0.435 + (item.frame.midY - bounds.midY) * scale + base / 2)
            }
        }
        .frame(height: arrangementHeight)
        .padding(.horizontal, 6)
    }

    private func baseHeight(for item: Desktop, among items: [Desktop], width: CGFloat, height: CGFloat) -> CGFloat {
        // Do not let a stand overlap a second desktop stacked underneath.
        guard !item.primary.isVirtual, !items.contains(where: {
            $0.frame.minY >= item.frame.maxY && $0.frame.minX < item.frame.maxX && $0.frame.maxX > item.frame.minX
        }) else { return 0 }
        return MacDisplayArtwork.baseHeight(width: width, height: height, laptop: item.primary.isBuiltin)
    }

    private func screenButton(_ item: Desktop, width: CGFloat, height: CGFloat, base: CGFloat) -> some View {
        let screen = item.primary
        let name = appState.screenName(screen)
        let focused = hovered == item.id || selected == item.id
        let description = item.screens.map { screen in
            [appState.screenName(screen), role(screen), screen.resolutionText].joined(separator: " · ")
        }.joined(separator: ", ")
        return Button { selected = item.id } label: {
            MacDisplayArtwork(isBuiltin: screen.isBuiltin, isMain: screen.isMain,
                              isVirtual: screen.isVirtual, variant: screen.isMain ? 0 : 1, showsBase: base > 0)
                .frame(width: width, height: height + base)
                .overlay(alignment: .top) {
                    if focused && width > 84 && height > 42 {
                        VStack(spacing: 3) {
                            Text(name).font(.callout.weight(.semibold)).truncationMode(.middle)
                            Text(screen.resolutionText).font(.caption.monospacedDigit())
                        }
                        .lineLimit(1).foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 4)
                        .background(.black.opacity(0.58), in: RoundedRectangle(cornerRadius: 7))
                        .frame(width: width * 0.88, height: height)
                    } else if (item.screens.count > 1 || screen.isVirtual) && min(width, height) > 26 {
                        Image(systemName: item.screens.count > 1 ? "square.stack" :
                                (screen.id == appState.keeperID ? "shield" : "rectangle.on.rectangle"))
                            .font(.headline).foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
                            .frame(height: height)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { over in
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                if over { hovered = item.id }
                else if hovered == item.id { hovered = nil }
            }
        }
        .accessibilityLabel(description)
        .popover(isPresented: Binding(get: { selected == item.id }, set: { if !$0 { selected = nil } })) {
            details(item)
        }
    }

    private func details(_ item: Desktop) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(item.screens) { member in
                VStack(alignment: .leading, spacing: 4) {
                    Text(appState.screenName(member)).font(.headline)
                    Text(member.isMain ? role(member) + " · " + String(localized: "Main") : role(member))
                    Text(String(localized: "Display ID #\(String(member.id)) · \(member.resolutionText)"))
                        .monospacedDigit().foregroundStyle(.secondary)
                }
            }
            if let openDisplays {
                Button(String(localized: "Manage Displays")) { selected = nil; openDisplays() }
            }
        }
        .padding(16)
        .frame(maxWidth: 320, alignment: .leading)
    }
}

/// A schematic device, not a screenshot. Never reads the user's desktop.
struct MacDisplayArtwork: View {
    var isBuiltin = false
    var isMain = true
    var isVirtual = false
    var variant = 0
    var showsBase = true

    static func baseHeight(width: CGFloat, height: CGFloat, laptop: Bool) -> CGFloat {
        min(width * 0.095, height * (laptop ? 0.055 : 0.145))
    }

    var body: some View {
        Canvas { context, size in
            guard min(size.width, size.height) > 2 else { return }
            let base = showsBase && !isVirtual
                ? Self.baseHeight(width: size.width, height: size.height / (isBuiltin ? 1.055 : 1.145), laptop: isBuiltin) : 0
            let inset = isBuiltin && base > 0 ? size.width * 0.068 : 0
            let shell = CGRect(x: inset, y: 0, width: size.width - inset * 2, height: size.height - base)
            let unit = min(shell.width, shell.height)
            let rim = max(0.7, unit * 0.033)
            let panel = shell.insetBy(dx: rim, dy: rim)
            let radius = unit * (isBuiltin ? 0.073 : 0.046)
            let bezel = Path(roundedRect: shell, cornerRadius: radius)
            if base > 0 { drawBase(&context, shell: shell, size: size, height: base) }
            context.fill(bezel, with: .color(Color(white: 0.065)))
            let edge = Path(roundedRect: shell.insetBy(dx: 0.33, dy: 0.33), cornerRadius: radius)
            context.stroke(edge, with: .linearGradient(Gradient(colors: [.white.opacity(0.57), .black, .white.opacity(0.33)]),
                startPoint: .zero, endPoint: CGPoint(x: 0, y: shell.height)), lineWidth: 0.65)
            let aperture = Path(roundedRect: panel, cornerRadius: max(0.5, radius - rim))
            context.clip(to: aperture)
            wallpaper(&context, in: panel)
            if isMain && !isVirtual { drawMenu(&context, in: panel) }
            if isVirtual {
                context.stroke(aperture, with: .color(.white.opacity(0.86)),
                               style: StrokeStyle(lineWidth: 2.5, dash: [4, 3]))
            }
        }
        .shadow(color: .black.opacity(0.16), radius: 3, y: 2)
        .accessibilityHidden(true)
    }

    private func drawBase(_ context: inout GraphicsContext, shell: CGRect, size: CGSize, height: CGFloat) {
        let width = isBuiltin ? size.width : min(size.width * 0.36, height * 3.6)
        let foot = CGRect(x: shell.midX - width / 2, y: size.height - (isBuiltin ? height : height * 0.19),
                          width: width, height: isBuiltin ? height : height * 0.19)
        if !isBuiltin {
            let stem = CGRect(x: shell.midX - width * 0.38, y: shell.maxY - 1, width: width * 0.76, height: height)
            context.fill(Path(stem), with: .linearGradient(Gradient(colors: [Color(white: 0.34), Color(white: 0.73),
                Color(white: 0.87), Color(white: 0.60)]), startPoint: CGPoint(x: 0, y: stem.minY),
                endPoint: CGPoint(x: 0, y: stem.maxY)))
        }
        context.fill(Path(roundedRect: foot, cornerRadius: foot.height / 2), with: .linearGradient(
            Gradient(colors: [Color(white: 0.86), Color(white: 0.54), Color(white: 0.34)]),
            startPoint: CGPoint(x: 0, y: foot.minY), endPoint: CGPoint(x: 0, y: foot.maxY)))
        if isBuiltin {
            context.fill(Path(roundedRect: CGRect(x: width * 0.425, y: foot.minY - 1, width: width * 0.15,
                                                  height: foot.height * 0.56), cornerRadius: 1.5), with: .color(.black.opacity(0.36)))
        }
    }

    private func drawMenu(_ context: inout GraphicsContext, in panel: CGRect) {
        let height = panel.height * 0.058
        let bar = CGRect(x: panel.minX, y: panel.minY, width: panel.width, height: height)
        context.fill(Path(bar), with: .color(.white.opacity(0.72)))
        guard panel.width > 48 else { return }
        for (x, w) in [(0.017, 0.012), (0.043, 0.066), (0.126, 0.044), (0.19, 0.043),
                       (0.81, 0.018), (0.84, 0.025), (0.88, 0.016), (0.91, 0.066)] {
            let mark = CGRect(x: panel.minX + panel.width * x, y: bar.minY + height * 0.31,
                              width: panel.width * w, height: height * 0.38)
            context.fill(Path(roundedRect: mark, cornerRadius: height * 0.16), with: .color(.black.opacity(0.44)))
        }
        if isBuiltin {
            let notch = CGRect(x: panel.midX - panel.width * 0.055, y: bar.minY - height / 2,
                               width: panel.width * 0.11, height: height * 1.55)
            context.fill(Path(roundedRect: notch, cornerRadius: height * 0.3), with: .color(Color(white: 0.065)))
        }
    }

    private func wallpaper(_ context: inout GraphicsContext, in panel: CGRect) {
        var art = context
        art.translateBy(x: panel.minX, y: panel.minY)
        art.scaleBy(x: panel.width, y: panel.height)
        let alternate = variant % 2 != 0
        let sky = Color(red: 0.44, green: 0.9, blue: 1)
        let cyan = Color(red: 0.04, green: 0.7, blue: 0.99)
        let blue = Color(red: 0.06, green: 0.24, blue: 0.95)
        let navy = Color(red: 0.025, green: 0.06, blue: 0.42)
        let iris = Color(red: 0.40, green: 0.28, blue: 1)
        let mist = Color(red: 0.89, green: 1, blue: 1)
        let glow = isVirtual ? iris : sky
        let screen = Path(CGRect(x: 0, y: 0, width: 1, height: 1))
        art.fill(screen, with: .linearGradient(
            Gradient(colors: alternate ? [navy, iris, cyan, glow] : [blue, cyan, glow, mist]),
            startPoint: CGPoint(x: 0.7, y: 0), endPoint: CGPoint(x: 0.26, y: 0.9)))
        // Each ribbon follows its own cubic edge and light direction.
        func fold(_ y: CGFloat, _ a: CGPoint, _ b: CGPoint, _ end: CGFloat, _ colors: [Color], _ from: CGPoint, _ to: CGPoint) {
            var path = Path()
            path.move(to: CGPoint(x: 0, y: y))
            path.addCurve(to: CGPoint(x: 1, y: end), control1: a, control2: b)
            path.addLine(to: CGPoint(x: 1, y: 1))
            path.addLine(to: CGPoint(x: 0, y: 1))
            path.closeSubpath()
            art.fill(path, with: .linearGradient(Gradient(colors: colors), startPoint: from, endPoint: to))
        }
        if alternate {
            fold(0.18, .init(x: 0.25, y: 0.55), .init(x: 0.71, y: 0.45), -0.21, [mist, glow, cyan, blue],
                 .init(x: 0.71, y: 0.19), .init(x: 0.93, y: 0.46))
            fold(0.56, .init(x: 0.34, y: 0.14), .init(x: 0.57, y: 0.67), 0.34, [blue, iris, navy],
                 .init(x: 0.22, y: 0.39), .init(x: 0.41, y: 0.86))
            fold(0.66, .init(x: 0.44, y: 0.80), .init(x: 0.48, y: 0.26), 0.35, [mist, glow, cyan, blue],
                 .init(x: 0.52, y: 0.36), .init(x: 0.68, y: 0.83))
            fold(0.65, .init(x: 0.26, y: 0.36), .init(x: 0.67, y: 1.12), 0.64, [glow, cyan, blue, navy],
                 .init(x: 0.16, y: 0.58), .init(x: 0.06, y: 1.12))
            fold(1.23, .init(x: 0.25, y: 0.57), .init(x: 0.47, y: 1.20), 0.57, [sky, iris, navy],
                 .init(x: 0.82, y: 0.90), .init(x: 0.31, y: 1.09))
            return
        }
        fold(0.62, .init(x: 0.33, y: 0.67), .init(x: 0.46, y: 0.04), -0.08, [mist, glow, cyan, blue],
             .init(x: 0.53, y: 0.11), .init(x: 0.72, y: 0.61))
        fold(0.59, .init(x: 0.27, y: 0.52), .init(x: 0.69, y: 0.65), 0.02, [sky, cyan, blue, navy],
             .init(x: 0.12, y: 0.58), .init(x: 0.84, y: 0.29))
        fold(0.98, .init(x: 0.32, y: 0.57), .init(x: 0.77, y: 0.46), 0.28, [mist, sky, cyan, iris],
             .init(x: 0.27, y: 0.56), .init(x: 0.7, y: 0.94))
        fold(0.84, .init(x: 0.43, y: 0.88), .init(x: 0.44, y: 0.05), 0.19, [cyan, blue, navy, iris],
             .init(x: 0.46, y: 0.44), .init(x: 0.80, y: 0.85))
        fold(1.14, .init(x: 0.34, y: 0.62), .init(x: 0.65, y: 0.98), 0.37, [mist, glow, blue, navy],
             .init(x: 0.84, y: 0.57), .init(x: 0.96, y: 1.03))
    }
}
