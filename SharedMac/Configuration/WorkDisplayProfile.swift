import Foundation

/// Persistent intent only. Neither a CGDirectDisplayID nor a request to
/// (re)connect a display belongs in the portable configuration.
struct WorkDisplayProfile: Codable, Identifiable, Equatable, Sendable {
    enum Placement: String, CaseIterable, Codable, Sendable {
        case automatic, left, right, above, below, mirrorMain
    }

    let id: UUID
    let serial: UInt32
    var name: String
    var width: Int
    var height: Int
    var refreshRate: Int
    var hiDPI: Bool
    var rotation: Int
    var placement: Placement

    static let rates = [30, 50, 60, 75, 90, 120, 144]
    static let rotations = [0, 90, 180, 270]
    static let capacity = 16

    var outputWidth: Int { rotation == 90 || rotation == 270 ? height : width }
    var outputHeight: Int { rotation == 90 || rotation == 270 ? width : height }
    var logicalWidth: Int { outputWidth / (hiDPI ? 2 : 1) }
    var logicalHeight: Int { outputHeight / (hiDPI ? 2 : 1) }

    static func validate(_ displays: [Self]) throws {
        func issue(_ path: String, _ reason: String) -> ConfigIssue {
            ConfigIssue(path: path, line: 1, column: 1, reason: reason)
        }
        guard displays.count <= capacity else {
            throw issue("workDisplays", String(localized: "Save up to 16 work displays."))
        }
        var ids = Set<UUID>()
        var serials = Set<UInt32>()
        for (index, display) in displays.enumerated() {
            let path = "workDisplays[\(index)]."
            guard display.id != UUID(uuidString: "00000000-0000-0000-0000-000000000000"),
                  ids.insert(display.id).inserted else {
                throw issue(path + "id", String(localized: "Each work display needs a unique UUID."))
            }
            guard display.serial > 1, serials.insert(display.serial).inserted else {
                throw issue(path + "serial", String(localized: "Each work display needs a unique serial number from 2 to 4294967295."))
            }
            guard display.name == display.name.trimmingCharacters(in: .whitespacesAndNewlines),
                  !display.name.isEmpty, display.name.utf8.count <= 120,
                  display.name.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw issue(path + "name", String(localized: "Enter a short display name without line breaks or surrounding spaces."))
            }
            for (key, dimension) in [("width", display.width), ("height", display.height)] {
                guard (480...8192).contains(dimension) else {
                    throw issue(path + key, String(localized: "Use 480–8192 pixels per side."))
                }
            }
            guard display.width * display.height <= 33_554_432 else {
                throw issue(path + "width", String(localized: "Use a resolution of up to 32 megapixels."))
            }
            guard !display.hiDPI || (display.width.isMultiple(of: 2) && display.height.isMultiple(of: 2)) else {
                throw issue(path + "hiDPI", String(localized: "HiDPI requires an even width and height."))
            }
            guard rates.contains(display.refreshRate) else {
                throw issue(path + "refreshRate", String(localized: "Choose a supported refresh rate."))
            }
            guard rotations.contains(display.rotation) else {
                throw issue(path + "rotation", String(localized: "Choose a rotation of 0, 90, 180 or 270 degrees."))
            }
        }
    }
}
