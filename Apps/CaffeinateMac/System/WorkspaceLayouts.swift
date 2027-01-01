import Foundation
import Observation

/// A layout is only the ordered, optional part of a surface. The application
/// owns all controls and resources regardless of whether a module is visible.
struct WorkspaceLayout: Codable, Equatable {
    enum Module: String, Codable, CaseIterable {
        case timer, telemetry, power, devices, diagnostics, activity, automation, tools, performance, tasks
    }

    enum Surface: String, Codable, CaseIterable {
        case panel, dashboard

        var modules: [Module] {
            switch self {
            case .panel: [.timer, .telemetry, .devices, .diagnostics, .activity, .automation, .tools, .performance, .tasks]
            case .dashboard: [.power, .devices, .diagnostics, .activity, .automation, .tools, .performance, .tasks]
            }
        }
    }

    enum Preset: CaseIterable { case everyday, monitoring, development }

    struct Item: Codable, Equatable, Identifiable {
        let id: Module
        var fullWidth: Bool
    }

    let surface: Surface
    private(set) var items: [Item]

    init(_ surface: Surface, preset: Preset = .everyday) {
        self.surface = surface
        let modules: [Module]
        switch (surface, preset) {
        case (.panel, .everyday): modules = [.timer, .telemetry]
        case (.panel, .monitoring): modules = [.performance, .telemetry, .diagnostics, .activity]
        case (.panel, .development): modules = [.tasks, .timer, .tools, .automation]
        case (.dashboard, .everyday): modules = [.power, .devices]
        case (.dashboard, .monitoring): modules = [.performance, .diagnostics, .devices, .power, .activity]
        case (.dashboard, .development): modules = [.tasks, .performance, .tools, .automation, .devices, .diagnostics, .activity]
        }
        items = modules.map { Self.item($0, on: surface) }
    }

    private static func item(_ id: Module, on surface: Surface) -> Item {
        Item(id: id, fullWidth: surface == .panel || id == .activity)
    }

    var hidden: [Module] {
        surface.modules.filter { module in !items.contains { $0.id == module } }
    }

    var isValid: Bool {
        let ids = Set(items.map(\.id))
        return ids.count == items.count && ids.isSubset(of: surface.modules)
            && (surface == .dashboard || items.allSatisfy(\.fullWidth))
    }

    mutating func add(_ module: Module) {
        guard hidden.contains(module) else { return }
        items.append(Self.item(module, on: surface))
    }

    mutating func hide(_ module: Module) {
        items.removeAll { $0.id == module }
    }

    mutating func resize(_ module: Module) {
        guard surface == .dashboard, let index = items.firstIndex(where: { $0.id == module }) else { return }
        items[index].fullWidth.toggle()
    }

    mutating func move(_ module: Module, to target: Module) {
        guard let index = items.firstIndex(where: { $0.id == module }),
              let destination = items.firstIndex(where: { $0.id == target }), index != destination else { return }
        let item = items.remove(at: index)
        items.insert(item, at: destination)
    }

    /// Reflow narrow windows without writing the temporary width back to disk.
    func rows(compact: Bool) -> [[Item]] {
        var rows = [[Item]]()
        for item in items {
            if !compact, !item.fullWidth, let last = rows.last, last.count == 1, last.first?.fullWidth == false {
                rows[rows.count - 1].append(item)
            } else {
                rows.append([item])
            }
        }
        return rows
    }
}

@MainActor
@Observable
final class WorkspaceLayouts {
    private let defaults: UserDefaults
    private(set) var panel: WorkspaceLayout
    private(set) var dashboard: WorkspaceLayout

    init(defaults: UserDefaults) {
        self.defaults = defaults
        func read(_ surface: WorkspaceLayout.Surface) -> WorkspaceLayout {
            guard let data = defaults.data(forKey: Self.key(surface)),
                  let layout = try? JSONDecoder().decode(WorkspaceLayout.self, from: data),
                  layout.surface == surface, layout.isValid else { return WorkspaceLayout(surface) }
            return layout
        }
        panel = read(.panel)
        dashboard = read(.dashboard)
    }

    private static func key(_ surface: WorkspaceLayout.Surface) -> String {
        "caffeinate.layout.v1." + surface.rawValue
    }

    func save(_ layout: WorkspaceLayout) {
        guard layout.isValid, let data = try? JSONEncoder().encode(layout) else { return }
        defaults.set(data, forKey: Self.key(layout.surface))
        switch layout.surface {
        case .panel: panel = layout
        case .dashboard: dashboard = layout
        }
    }
}
