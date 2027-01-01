import Foundation
import XCTest
@testable import CaffeinateCore

final class LocalizationTests: XCTestCase {
    func testEventsAreRenderedFromFactsInTheReadersLanguage() throws {
        let local = DisplayEvent(.remoteCommandExecuted, context: .init(peerName: "Studio", mode: .standard))
        let source = DisplayEvent(kind: local.kind, title: "sender title", detail: "sender detail", context: local.context)
        let decoded = try JSONDecoder().decode(DisplayEvent.self, from: JSONEncoder().encode(source))
        XCTAssertEqual(decoded.localizedText.title, local.title)
        XCTAssertEqual(decoded.localizedText.detail, "Studio → " + AwakeMode.standard.displayName)
        XCTAssertEqual(decoded.title, source.title)
        XCTAssertEqual(decoded.detail, source.detail)

        let legacy = DisplayEvent(kind: .screenLocked, title: "legacy", detail: "")
        let older = try JSONDecoder().decode(DisplayEvent.self, from: JSONEncoder().encode(legacy))
        XCTAssertNil(older.context)
        XCTAssertEqual(older.localizedText.title, DisplayEvent(.screenLocked).title)
    }

    func testTranslatedLabelsAreIndependentOfWireValues() throws {
        XCTAssertEqual(String(decoding: try JSONEncoder().encode(AwakeMode.clamshellShield), as: UTF8.self), "\"clamshellShield\"")
        XCTAssertEqual(ClamshellStrategy.virtualDisplayOnLock.rawValue, "virtualDisplayOnLock")
        XCTAssertTrue(AwakeDuration.minutes(120).displayName.contains("2"))
        let display = DisplayInfo(id: 42, name: "#42", width: 100, height: 100, isBuiltin: false, isMain: false, isVirtual: false)
        XCTAssertTrue(display.displayName.contains("#42"))
        let text = DisplayEvent(.displayConnected, context: .init(externalCount: 2, displayNames: "Desk 100%")).localizedText
        XCTAssertTrue(text.detail.contains("Desk 100%"))
        XCTAssertTrue(text.detail.contains("2"))
    }
}
