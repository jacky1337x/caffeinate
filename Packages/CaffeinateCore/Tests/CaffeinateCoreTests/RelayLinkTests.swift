import Foundation
import XCTest
@testable import CaffeinateCore

final class RelayLinkTests: XCTestCase {
    private let endpoint = "wss://relay.example:8443/v1/relay"
    private let token = String(repeating: "test_01-", count: 4)
    private let secret = RelayConfiguration.generateSecret()
    private let channel = String(repeating: "ab", count: 16)

    private func config() throws -> RelayConfiguration {
        try RelayConfiguration(endpoint: endpoint, token: token, secret: secret)
    }

    private func pin(_ identity: DeviceIdentity) -> PairedPeer {
        PairedPeer(id: identity.deviceId, name: "A device", identityPublicKey: identity.publicKeyData)
    }

    func testAutomaticEnrollmentIsBoundToTheBuiltInServiceAndCannotBecomeABearer() throws {
        let route = RelayConfiguration.automaticHosted()
        XCTAssertTrue(route.isHosted && route.isAutomaticHosted && route.token.isEmpty)
        let data = try JSONEncoder().encode(route)
        let decoded = try JSONDecoder().decode(RelayConfiguration.self, from: data)
        XCTAssertEqual(route, decoded)
        let key = try XCTUnwrap(decoded.enrollment)
        XCTAssertEqual(Set([key, decoded.route, decoded.secret, decoded.watchIdentifier]).count, 4)
        XCTAssertNotEqual(decoded.route, RelayConfiguration.automaticHosted().route)
        XCTAssertFalse(String(describing: route).contains(key))
        XCTAssertThrowsError(try route.hostedSetupCode(mac: DeviceIdentity(), phone: pin(DeviceIdentity())))
        let fields = try JSONDecoder().decode([String: String].self, from: data)
        XCTAssertNil(fields["token"])
        for (field, value) in [("endpoint", endpoint), ("token", token), ("enrollment", decoded.secret),
                               ("enrollment", "invalid"), ("secret", "invalid")] {
            var altered = fields
            altered[field] = value
            let bytes = try JSONEncoder().encode(altered)
            XCTAssertThrowsError(try JSONDecoder().decode(RelayConfiguration.self, from: bytes))
        }
    }

    func testHostedSetupCodeRoundTripsOnlyTheFixedService() throws {
        let mac = DeviceIdentity(), phone = DeviceIdentity()
        let now = Date(timeIntervalSince1970: 1_800_000_000.125)
        XCTAssertEqual(RelayConfiguration.hostedEndpoint, "wss://caff.o.ke/v1/relay")
        for value in [token, String(repeating: "x", count: 128)] {
            let hosted = try RelayConfiguration(endpoint: RelayConfiguration.hostedEndpoint, token: value, secret: secret)
            XCTAssertTrue(hosted.isHosted)
            let code = try hosted.hostedSetupCode(mac: mac, phone: pin(phone), now: now)
            XCTAssertLessThanOrEqual(code.utf8.count, 384)
            XCTAssertThrowsError(try PairingPayload.parse(from: code))
            for delta in [0.0, 299.999] {
                let imported = try RelayConfiguration.fromHostedSetupCode(code, mac: pin(mac), phone: phone,
                                                                           now: now.addingTimeInterval(delta))
                XCTAssertEqual(imported, hosted)
            }
            for delta in [-1.0, 300.0, 301.0] {
                XCTAssertThrowsError(try RelayConfiguration.fromHostedSetupCode(code, mac: pin(mac), phone: phone,
                                                                                 now: now.addingTimeInterval(delta)))
            }
        }
        for url in [endpoint, "wss://caff.o.ke:8443/v1/relay", "wss://caff.o.ke.example/v1/relay"] {
            let other = try RelayConfiguration(endpoint: url, token: token, secret: secret)
            XCTAssertFalse(other.isHosted)
            XCTAssertThrowsError(try other.hostedSetupCode(mac: mac, phone: pin(phone)))
        }
    }

    func testRelayRouteIdentityPersistenceAndEndpointNormalization() throws {
        for host in ["caff.o.ke", "caff.o.ke:443", "CaFF.O.KE:443", "CAFF.O.KE"] {
            let url = "wss://\(host)/v1/relay"
            let config = try RelayConfiguration(endpoint: url, token: token, secret: secret)
            XCTAssertTrue(config.isHosted)
            XCTAssertEqual(config.endpointKey, RelayConfiguration.hostedEndpoint)
            XCTAssertEqual(RelayConfiguration.endpointKey(for: url), config.endpointKey)
        }
        XCTAssertNil(RelayConfiguration.endpointKey(for: "https://caff.o.ke/v1/relay"))
        XCTAssertNil(RelayConfiguration.endpointKey(for: "wss://caff.o.ke/v1/relay?redirect=true"))
        XCTAssertEqual(RelayConfiguration.endpointKey(for: "wss://Relay.EXAMPLE:8443/v1/relay"), endpoint)
        XCTAssertEqual(RelayConfiguration.endpointKey(for: "wss://[2001:DB8::1]:443/v1/relay"), "wss://[2001:db8::1]/v1/relay")
        let route = RelayRoute(configuration: try config())
        XCTAssertTrue(route.enabled)
        var disabled = route
        disabled.enabled = false
        let restored = try JSONDecoder().decode(RelayRoute.self, from: JSONEncoder().encode(disabled))
        XCTAssertEqual(restored, disabled)
        XCTAssertEqual(restored.id, route.id)
        XCTAssertFalse(String(reflecting: restored).contains(secret))
    }

    func testHostedSetupRequiresBothIDsAndCompletePins() throws {
        let mac = DeviceIdentity(), phone = DeviceIdentity()
        let hosted = try RelayConfiguration(endpoint: RelayConfiguration.hostedEndpoint, token: token, secret: secret)
        let code = try hosted.hostedSetupCode(mac: mac, phone: pin(phone))
        let wrongMacID = DeviceIdentity(signingPrivateKey: mac.signingPrivateKey)
        let wrongMacKey = DeviceIdentity(deviceId: mac.deviceId)
        let wrongPhoneID = DeviceIdentity(signingPrivateKey: phone.signingPrivateKey)
        let wrongPhoneKey = DeviceIdentity(deviceId: phone.deviceId)
        for other in [wrongMacID, wrongMacKey] {
            XCTAssertThrowsError(try RelayConfiguration.fromHostedSetupCode(code, mac: pin(other), phone: phone))
        }
        for other in [wrongPhoneID, wrongPhoneKey] {
            XCTAssertThrowsError(try RelayConfiguration.fromHostedSetupCode(code, mac: pin(mac), phone: other))
        }
        let shortPin = PairedPeer(id: phone.deviceId, name: "Phone", identityPublicKey: phone.publicKeyData.dropLast())
        XCTAssertThrowsError(try hosted.hostedSetupCode(mac: mac, phone: shortPin))
    }

    func testHostedSetupRejectsMalformedVersionsTimesAndCredentials() throws {
        let mac = DeviceIdentity(), phone = DeviceIdentity()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let hosted = try RelayConfiguration(endpoint: RelayConfiguration.hostedEndpoint, token: token, secret: secret)
        let code = try hosted.hostedSetupCode(mac: mac, phone: pin(phone), now: now)
        let parts = code.components(separatedBy: ".")
        let prefix = parts[0] + "." + parts[1] + "."
        let payload = try XCTUnwrap(Data(base64Encoded: parts[2]))
        let base = payload.dropLast(token.utf8.count)
        let invalid = [
            "", code + "\n", " " + code, code + ".extra", code + String(repeating: "A", count: 385),
            "CAFF-RELAY-2." + parts[1] + "." + parts[2], parts[0] + ".0" + parts[1] + "." + parts[2],
            parts[0] + ".18446744073709551615." + parts[2], prefix + "AA==",
            prefix + payload.dropLast().base64EncodedString(),
            prefix + (base + Data(secret.utf8)).base64EncodedString(),
            prefix + (base + Data(repeating: 255, count: 32)).base64EncodedString(),
            prefix + (base + Data(repeating: 65, count: 129)).base64EncodedString()
        ]
        for candidate in invalid {
            XCTAssertThrowsError(try RelayConfiguration.fromHostedSetupCode(candidate, mac: pin(mac), phone: phone, now: now)) {
                XCTAssertEqual($0 as? RelayError, .invalidConfiguration)
            }
        }
    }

    func testProductionAndPersistenceRequireAnExplicitWSSRoute() throws {
        let current = try config()
        let decoded = try JSONDecoder().decode(RelayConfiguration.self, from: JSONEncoder().encode(current))
        XCTAssertEqual(decoded, current)
        XCTAssertEqual(current.endpoint.absoluteString, endpoint)
        for host in ["example.org", "localhost:443", "[::1]:8443", "127.0.0.1:65535"] {
            XCTAssertNoThrow(try RelayConfiguration(endpoint: "wss://\(host)/v1/relay", token: token, secret: secret))
        }
        for value in [
            "https://relay.example/v1/relay", "ws://localhost/v1/relay",
            "wss://relay.example", "wss://relay.example/v1/relay/",
            "wss://name:password@relay.example/v1/relay", "wss://@relay.example/v1/relay",
            "wss://relay.example/v1/relay?", "wss://relay.example/v1/relay?token=value",
            "wss://relay.example/v1/relay#private", "wss:///v1/relay",
            "wss://%72elay.example/v1/relay", "wss://relay.example/v1/%72elay",
            "wss://relay.example:0/v1/relay", "wss://relay.example:/v1/relay",
            "wss://relay.example:65536/v1/relay", "wss://relay..example/v1/relay", endpoint + "\n"
        ] {
            XCTAssertThrowsError(try RelayConfiguration(endpoint: value, token: token, secret: secret))
        }
        let local = try RelayConfiguration(loopbackPort: 8001, token: token, secret: secret)
        XCTAssertEqual(local.endpoint.absoluteString, "ws://127.0.0.1:8001/v1/relay")
        XCTAssertThrowsError(try JSONDecoder().decode(RelayConfiguration.self, from: JSONEncoder().encode(local)))
    }

    func testIndependentCredentialsAndNoImplicitLogging() throws {
        let current = try config()
        XCTAssertEqual(secret.count, 64)
        XCTAssertEqual(current.route.count, 64)
        XCTAssertNotEqual(current.route, secret)
        XCTAssertEqual(try config().route, current.route)
        let rotated = try RelayConfiguration(endpoint: endpoint, token: token, secret: RelayConfiguration.generateSecret())
        XCTAssertNotEqual(rotated.route, current.route)
        let description = String(reflecting: current)
        for privateValue in [secret, token, current.route] {
            XCTAssertFalse(description.contains(privateValue))
        }
        for value in ["", String(token.dropLast()), token + "\n", token + "=", token + " ", String(repeating: "b", count: 129), secret] {
            XCTAssertThrowsError(try RelayConfiguration(endpoint: endpoint, token: value, secret: secret))
        }
        for value in ["", String(secret.dropLast()), secret + "0", String(repeating: "A", count: 64),
                      String(repeating: "/", count: 64), String(repeating: "🖥", count: 16)] {
            XCTAssertThrowsError(try RelayConfiguration(endpoint: endpoint, token: token, secret: value))
        }
        XCTAssertThrowsError(try RelayFrameCodec(configuration: current, host: true, channel: "invalid"))
    }

    func testBothDirectionsWrapEvenTheFirstHello() throws {
        let host = try RelayFrameCodec(configuration: config(), host: true, channel: channel)
        let phone = try RelayFrameCodec(configuration: config(), host: false, channel: channel)
        let hello = Data("Private phone name, device identity and public key".utf8)
        let handshake = try WireFraming.encodeFrame(type: .handshake, payload: hello)
        let first = try phone.seal(handshake)
        XCTAssertNil(first.range(of: hello))
        XCTAssertEqual(first.count, handshake.count + 28)
        let (type, data) = try host.open(first)
        XCTAssertEqual(type, .handshake)
        XCTAssertEqual(data, hello)
        let reverse = try host.seal(handshake)
        XCTAssertNotEqual(first, reverse)
        XCTAssertEqual(try phone.open(reverse).1, hello)
        let app = try WireFraming.encodeFrame(type: .encryptedApp, payload: Data([1, 2, 3]))
        XCTAssertEqual(try host.open(phone.seal(app)).0, .encryptedApp)
        XCTAssertEqual(try phone.open(host.seal(app)).1, Data([1, 2, 3]))
    }

    func testSequenceDirectionChannelAndIntegrityAreChecked() throws {
        let host = try RelayFrameCodec(configuration: config(), host: true, channel: channel)
        let phone = try RelayFrameCodec(configuration: config(), host: false, channel: channel)
        let other = try RelayFrameCodec(configuration: config(), host: true, channel: String(repeating: "cd", count: 16))
        let frame = try WireFraming.encodeFrame(type: .handshake, payload: Data([42]))
        let one = try phone.seal(frame)
        let two = try phone.seal(frame)
        XCTAssertThrowsError(try other.open(one))
        XCTAssertThrowsError(try phone.open(one))
        XCTAssertThrowsError(try host.open(two))
        var corrupted = one
        corrupted[corrupted.startIndex] ^= 1
        XCTAssertThrowsError(try host.open(corrupted))
        XCTAssertEqual(try host.open(one).1, Data([42]))
        XCTAssertThrowsError(try host.open(one))
        XCTAssertEqual(try host.open(two).1, Data([42]))
    }

    func testOneCompleteFramePerMessageIncludingLimits() throws {
        let host = try RelayFrameCodec(configuration: config(), host: true, channel: channel)
        let phone = try RelayFrameCodec(configuration: config(), host: false, channel: channel)
        let minimum = try WireFraming.encodeFrame(type: .handshake, payload: Data())
        let maximum = try WireFraming.encodeFrame(type: .encryptedApp,
                                                  payload: Data(repeating: 1, count: WireFraming.maxFrameBodyLength - 1))
        for bad in [Data(), Data([0, 0, 0, 0]), Data([0, 0, 0, 1, 0xff]),
                    Data(minimum.dropLast()), minimum + minimum, maximum + Data([1])] {
            XCTAssertThrowsError(try host.seal(bad))
        }
        let small = try host.seal(minimum)
        XCTAssertEqual(small.count, 33)
        XCTAssertTrue(try phone.open(small).1.isEmpty)
        let large = try host.seal(maximum)
        XCTAssertEqual(large.count, RelayFrameCodec.maximumSize)
        XCTAssertEqual(large.count, 1_048_608)
        XCTAssertThrowsError(try phone.open(large + Data([1])))
        XCTAssertEqual(try phone.open(large).1.count, WireFraming.maxFrameBodyLength - 1)
    }
}
