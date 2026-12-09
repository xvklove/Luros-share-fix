@testable import LurosProtocol
import XCTest

/// The native capability's wire contract: manifest declaration, per-plugin
/// grant, the global kill switch, and the reverse-channel frame round-trip.
final class PluginNativeProtocolTests: XCTestCase {
    func testManifestWithoutCapabilitiesDecodesAsDeclarativeOnly() throws {
        let json = """
        {"schemaVersion":1,"id":"demo","name":"Demo","version":"1.0.0"}
        """
        let manifest = try JSONDecoder().decode(PluginManifest.self, from: Data(json.utf8))
        XCTAssertNil(manifest.capabilities)
    }

    func testManifestDeclaresNativeCapability() throws {
        let manifest = PluginManifest(id: "demo", name: "Demo", capabilities: [PluginNativeCapability.native])
        let data = try JSONEncoder().encode(manifest)
        let decoded = try JSONDecoder().decode(PluginManifest.self, from: data)
        XCTAssertEqual(decoded.capabilities, [PluginNativeCapability.native])
    }

    func testOldStateWithoutGrantDecodesAsNotGranted() throws {
        let json = """
        {"plugins":{"items":[{"id":"demo","enabled":true}]},"sources":{"items":[]}}
        """
        let state = try JSONDecoder().decode(PluginRegistryState.self, from: Data(json.utf8))
        XCTAssertNil(state.entry(for: "demo")?.nativeGranted)
        XCTAssertTrue(state.nativeMasterOn, "master switch defaults on")
    }

    func testGrantAndMasterSwitchRoundTrip() throws {
        var state = PluginRegistryState()
        state.upsert(PluginStateEntry(id: "demo", enabled: true, nativeGranted: true))
        state.nativeMasterEnabled = false
        let data = try JSONEncoder().encode(state)
        let decoded = try JSONDecoder().decode(PluginRegistryState.self, from: data)
        XCTAssertEqual(decoded.entry(for: "demo")?.nativeGranted, true)
        XCTAssertFalse(decoded.nativeMasterOn)
    }

    func testReverseChannelRequestResponseRoundTrip() throws {
        let request = PluginRPCRequest(
            method: PluginNativeRPC.exec,
            params: .object([
                "pluginID": .string("demo"),
                "op": .string(PluginNativeOp.query),
                "params": .object(["match": .object(["className": .string("ComposerView")])]),
            ])
        )
        let requestData = try JSONEncoder().encode(request)
        let decodedRequest = try JSONDecoder().decode(PluginRPCRequest.self, from: requestData)
        XCTAssertEqual(decodedRequest.method, PluginNativeRPC.exec)
        XCTAssertEqual(decodedRequest.params?.objectValue?["op"]?.stringValue, PluginNativeOp.query)

        let response = PluginRPCResponse(id: decodedRequest.id, result: .object(["views": .array([])]))
        let responseData = try JSONEncoder().encode(response)
        let decodedResponse = try JSONDecoder().decode(PluginRPCResponse.self, from: responseData)
        XCTAssertEqual(decodedResponse.id, decodedRequest.id)
        XCTAssertNil(decodedResponse.error)
    }

    func testEventFrameIsDistinguishableFromResponse() throws {
        let event = PluginRPCRequest(
            method: PluginNativeRPC.event,
            params: .object(["pluginID": .string("demo"), "id": .string("sub-1"), "payload": .object(["state": .string("began")])])
        )
        let data = try JSONEncoder().encode(event)
        let json = try JSONDecoder().decode(JSONValue.self, from: data)
        XCTAssertNotNil(json.objectValue?["method"], "events carry a method; responses do not")
        let response = PluginRPCResponse(id: "x", result: .null)
        let responseJSON = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(response))
        XCTAssertNil(responseJSON.objectValue?["method"])
    }

    func testLayerTreeOpCarriesTheNameTheJSWrapperCalls() throws {
        // ctx.native.layerTree calls the literal 'layerTree'; the constant is
        // the contract between the prelude and the executor's switch.
        XCTAssertEqual(PluginNativeOp.layerTree, "layerTree")
        let request = PluginRPCRequest(
            method: PluginNativeRPC.exec,
            params: .object([
                "pluginID": .string("demo"),
                "op": .string(PluginNativeOp.layerTree),
                "params": .object(["handle": .number(7), "depth": .number(2)]),
            ])
        )
        let decoded = try JSONDecoder().decode(PluginRPCRequest.self, from: JSONEncoder().encode(request))
        XCTAssertEqual(decoded.params?.objectValue?["op"]?.stringValue, "layerTree")

        // The self-check answer: a shape layer whose path landed.
        let response = PluginRPCResponse(id: decoded.id, result: .object([
            "layer": .object([
                "class": .string("CAShapeLayer"),
                "superlayer": .string("CALayer"),
                "path": .object(["empty": .bool(false), "elements": .number(5)]),
            ]),
        ]))
        let json = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(response))
        let layer = json.objectValue?["result"]?.objectValue?["layer"]?.objectValue
        XCTAssertEqual(layer?["path"]?.objectValue?["elements"]?.doubleValue, 5)
        XCTAssertEqual(layer?["path"]?.objectValue?["empty"]?.boolValue, false)
    }
}