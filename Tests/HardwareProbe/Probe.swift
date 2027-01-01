import CoreGraphics
import Foundation
import CaffeinateCore

/// Export an explicit allowlist. Raw SystemTelemetry and DisplayEvent include
/// display names, IDs, coordinates and other data that must stay in memory.
private struct Reading: Encodable, Equatable {
    let acPower: Bool?
    let batteryPercent: Int?
    let lidClosed: Bool?
    let locked: Bool?
    let systemSleepDisabled: Bool?
    let displayListKnown: Bool
    let externalDisplayCount: Int?
    let virtualDisplayCount: Int?
    let keeperCount: Int?
    let workDisplayCount: Int?
    let externalDisconnects: Int

    init(_ telemetry: SystemTelemetry, disconnects: Int) {
        acPower = telemetry.powerSourceKnown ? telemetry.isOnACPower : nil
        batteryPercent = telemetry.batteryPercent
        lidClosed = telemetry.lidStateKnown ? telemetry.isClamshellClosed : nil
        locked = telemetry.lockStateKnown ? telemetry.isScreenLocked : nil
        systemSleepDisabled = telemetry.systemSleepDisabled
        displayListKnown = telemetry.displayListKnown
        externalDisplayCount = telemetry.externalDisplays?.count
        externalDisconnects = disconnects
        // The monitor recognizes vendor 0xCAFE. Model 1 is the keeper,
        // model 2 a workspace. This does not establish process ownership.
        let models = displayListKnown ? telemetry.displays.filter(\.isVirtual).map { CGDisplayModelNumber($0.id) } : nil
        virtualDisplayCount = models?.count
        keeperCount = models?.filter { $0 == 1 }.count
        workDisplayCount = models?.filter { $0 == 2 }.count
    }
}

private struct Report: Encodable {
    struct Sample: Encodable {
        let timestamp: Date
        let elapsedMilliseconds: Int
        let observationGapMilliseconds: Int?
        let state: Reading
    }

    let version = 1
    let requestedSeconds: Int
    var samples = [Sample]()
}

@main @MainActor
struct HardwareProbe {
    static func main() {
        let args = CommandLine.arguments.dropFirst()
        let seconds: Int
        if args.isEmpty {
            seconds = 0
        } else if args.count == 2, args.first == "--seconds",
                  let value = args.last.flatMap(Int.init), (1...300).contains(value) {
            seconds = value
        } else {
            FileHandle.standardError.write(Data("Usage: scripts/check-hardware.sh [--seconds 1..300]\n".utf8))
            exit(2)
        }

        let report = observe(seconds: seconds)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try encoder.encode(report)
            try FileHandle.standardOutput.write(contentsOf: data + Data([0x0a]))
        } catch {
            FileHandle.standardError.write(Data("Could not write the hardware report.\n".utf8))
            exit(1)
        }
    }

    private static func observe(seconds: Int) -> Report {
        let monitor = SystemMonitor()
        var report = Report(requestedSeconds: seconds)
        let start = ContinuousClock.now
        let deadline = start.advanced(by: .seconds(seconds))
        monitor.onTelemetryChanged = { [weak monitor] telemetry in
            guard let monitor else { return }
            let state = Reading(telemetry, disconnects: monitor.displayDropoutCount)
            let elapsed = Int(start.duration(to: .now) / .milliseconds(1))
            let previous = report.samples.last
            let interval = elapsed - (previous?.elapsedMilliseconds ?? 0)
            guard state != previous?.state || interval >= 1000 || elapsed >= seconds * 1000 else { return }
            report.samples.append(.init(timestamp: Date(), elapsedMilliseconds: elapsed,
                                        observationGapMilliseconds: interval >= 5000 ? interval : nil, state: state))
        }
        monitor.start()
        defer { monitor.stop() }
        // Keep the main run loop processing power, lock and display callbacks
        // between heartbeats. Never request an assertion to keep this probe awake.
        while ContinuousClock.now < deadline {
            let remaining = ContinuousClock.now.duration(to: deadline) / .seconds(1)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: min(1, remaining)))
            monitor.refreshNow(force: true)
        }
        return report
    }
}
