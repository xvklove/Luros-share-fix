import Darwin
import JavaScriptCore
import UIKit

// The test executable has no production store, notifications, grant UI or
// listener on the production socket. Only these inputs are fixtures.
final class PluginStore {
    static let shared = PluginStore()
    var nativeMasterEnabled = true
    var granted = false
    var enabled = true
    var otherGranted = false
    var otherEnabled = true

    struct Entry {
        let enabled: Bool
        let nativeGranted: Bool
    }

    struct State {
        let nativeMasterOn: Bool
        let entries: [String: Entry]
        func entry(for id: String) -> Entry? { entries[id] }
    }

    func readState() -> State {
        State(nativeMasterOn: nativeMasterEnabled, entries: [
            "fixture.native": Entry(enabled: enabled, nativeGranted: granted),
            "fixture.other": Entry(enabled: otherEnabled, nativeGranted: otherGranted),
        ])
    }

    func nativeGranted(pluginID: String) -> Bool {
        let entry = readState().entry(for: pluginID)
        return entry?.enabled == true && entry?.nativeGranted == true
    }
}

@MainActor enum PluginNativeGrantPrompt {
    static func request(pluginID: String) async -> Bool {
        guard pluginID == "fixture.native" else { return false }
        PluginStore.shared.granted = true
        return true
    }
}

final class PluginJSContext: @unchecked Sendable {
    let pluginID = "fixture.native"
    let queue = DispatchQueue(label: "native.fixture.js")
    var disposed = false
    var nativeEventHandlers: [String: JSValue] = [:]
    let onNativeExec: @Sendable (String, String, JSONValue) async throws -> JSONValue
    let onNativeGrant: @Sendable (String) async throws -> Bool

    init(bridge: PluginNativeBridge) {
        onNativeExec = { plugin, op, params in
            try await bridge.call(method: PluginNativeRPC.exec, params: .object([
                "pluginID": .string(plugin), "op": .string(op), "params": params,
            ]), timeout: 2)
        }
        onNativeGrant = { plugin in
            try await bridge.call(method: PluginNativeRPC.requestGrant, params: .object([
                "pluginID": .string(plugin),
            ]), timeout: 2).objectValue?["granted"] == .bool(true)
        }
    }

    func install(_ ctx: JSContext) {
        // FIXTURE_NATIVE_BINDINGS
    }

    // FIXTURE_NATIVE_HELPERS
}

// Tests check model and UIKit state; running headlessly never touches the home
// screen or the installed Luros app.
@objc(NativeSocketFixtureControl)
final class NativeSocketFixtureControl: UIView {
    private(set) var lastValue: NSString?
    @objc dynamic func recordFixtureValue(_ value: NSString) { lastValue = value }
    @objc dynamic func readFixtureValue() -> NSString? { lastValue }
}

@MainActor final class Fixture {
    var outcome: String?
    var dispatchedEvents = 0
    private var valueAtHook: String?
    let notification = "native.fixture.event"
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 300, height: 500))
    let chat = UIView(frame: CGRect(x: 0, y: 0, width: 300, height: 100))
    let field = UITextField(frame: CGRect(x: 10, y: 10, width: 100, height: 30))
    let settings = UIView(frame: CGRect(x: 0, y: 100, width: 300, height: 100))
    let hookView = NativeSocketFixtureControl(frame: CGRect(x: 0, y: 200, width: 300, height: 100))

    init() {
        field.accessibilityIdentifier = "fixture-composer-input"
        chat.accessibilityIdentifier = "fixture-chat"
        chat.addSubview(field)
        window.addSubview(chat)
        settings.accessibilityIdentifier = "fixture-settings"
        window.addSubview(settings)
        window.addSubview(hookView)
    }

    func recordEvent(_ id: String) {
        dispatchedEvents += 1
        if id.hasPrefix("fixture-hook-") { valueAtHook = hookView.lastValue as String? }
    }

    func triggerHook(_ value: String) -> String {
        valueAtHook = nil
        hookView.recordFixtureValue(value as NSString)
        return "\(hookView.readFixtureValue() as String? ?? "<nil>")|\(valueAtHook ?? "<nil>")"
    }

    func verifyIsolation(over bridge: PluginNativeBridge) async throws {
        let store = PluginStore.shared
        let a = "fixture.native", b = "fixture.other"
        let shape = CAShapeLayer()
        let original = CGMutablePath()
        original.move(to: CGPoint(x: 2, y: 3))
        original.addQuadCurve(to: CGPoint(x: 7, y: 9), control: CGPoint(x: 5, y: 8))
        shape.path = original
        settings.layer.addSublayer(shape)
        defer { shape.removeFromSuperlayer(); PluginNativeExecutor.shared.restoreAll() }
        func call(_ plugin: String, _ op: String, _ fields: [String: JSONValue] = [:]) async throws -> JSONValue {
            try await bridge.call(method: PluginNativeRPC.exec, params: .object([
                "pluginID": .string(plugin), "op": .string(op), "params": .object(fields),
            ]), timeout: 2)
        }
        func require(_ passed: Bool, _ label: String) throws {
            if !passed { throw LurosError(.internal, "isolation assertion: \(label)") }
        }
        func rejects(_ reason: String, _ body: () async throws -> JSONValue) async throws {
            do { _ = try await body() }
            catch { try require(error.localizedDescription.contains(reason), error.localizedDescription); return }
            try require(false, "missing refusal: \(reason)")
        }
        func view(_ plugin: String) async throws -> JSONValue {
            try await call(plugin, "query", ["match": .object(["identifier": .string("fixture-settings")])])
                .objectValue?["views"]?.arrayValue?.first?.objectValue?["handle"] ?? .null
        }
        func set(_ plugin: String, _ handle: JSONValue, _ key: String, _ value: JSONValue) async throws -> JSONValue {
            try await call(plugin, "set", ["handle": handle, "key": .string(key), "value": value])
        }
        for first in [a, b] {
            store.granted = true
            store.otherGranted = true
            store.otherEnabled = true
            let handleA = try await view(a), handleB = try await view(b)
            try require(handleA != .null && handleB != .null && handleA != handleB, "private query handles")
            try await rejects("not live") { try await set(b, handleA, "alpha", .number(0.2)) }
            try await rejects("not live") { try await call(b, "tree", ["handle": handleA]) }
            let released = try await call(b, "release", ["handle": handleA])
            try require(released.objectValue?["ok"] == .bool(false), "other plugin cannot release handle")
            let layer = try await call(a, "layerTree", ["handle": handleA, "depth": .number(1)])
            let shapeHandle = layer.objectValue?["layer"]?.objectValue?["children"]?.arrayValue?.first(where: {
                $0.objectValue?["class"] == .string("CAShapeLayer")
            })?.objectValue?["handle"] ?? .null
            _ = try await set(a, shapeHandle, "path", .object(["commands": .array([])]))
            _ = try await set(a, handleA, "alpha", .number(0.4))
            _ = try await set(a, handleA, "alpha", .number(0.5))
            try await rejects("already edited") { try await set(b, handleB, "alpha", .number(0.3)) }
            _ = try await set(b, handleB, "hidden", .bool(true))
            try require(settings.alpha == 0.5 && settings.isHidden && shape.path?.isEmpty == true, "both edits applied")
            if first == a { store.granted = false } else { store.otherEnabled = false }
            PluginNativeExecutor.shared.sweepRestores()
            if first == a {
                try require(settings.alpha == 1 && settings.isHidden && shape.path == original, "A revoke preserves B")
                store.otherEnabled = false
            } else {
                try require(settings.alpha == 0.5 && !settings.isHidden && shape.path?.isEmpty == true, "B disable preserves A")
                store.granted = false
            }
            PluginNativeExecutor.shared.sweepRestores()
            try require(settings.alpha == 1 && !settings.isHidden && shape.path == original, "exact original restored")
            store.granted = true
            store.otherEnabled = true
            try await rejects("not live") { try await set(a, handleA, "alpha", .number(0.2)) }
            try await rejects("not live") { try await set(b, handleB, "hidden", .bool(true)) }
        }
        let handle = try await view(a)
        _ = try await set(a, handle, "hidden", .bool(true))
        store.nativeMasterEnabled = false
        PluginNativeExecutor.shared.sweepRestores()
        try require(!settings.isHidden, "master off rolls back existing views")
        try await rejects("turned off") { try await view(a) }
    }

    func check(_ step: String) -> Bool {
        switch step {
        case "chat":
            guard let hit = chat.hitTest(CGPoint(x: 20, y: 20), with: nil) else { return false }
            return chat.layer.sublayers?.contains { $0 is CAShapeLayer } == true
                && (hit === field || hit.isDescendant(of: field))
        case "settings": return settings.subviews.contains { $0 is UILabel }
        case "constraint": return settings.constraints.contains { $0.firstItem is UILabel && $0.isActive }
        case "settingsRemoved": return settings.subviews.isEmpty && !settings.constraints.contains { $0.firstItem is UILabel }
        case "observersRemoved":
            let before = dispatchedEvents
            NotificationCenter.default.post(name: .init(notification), object: nil)
            return dispatchedEvents == before
        case "revoke":
            PluginStore.shared.granted = false
            PluginNativeExecutor.shared.sweepRestores()
            return chat.layer.sublayers?.contains { $0 is CAShapeLayer } != true && settings.subviews.isEmpty
        default: return false
        }
    }
}

func makeListener(_ path: String) -> Int32 {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    precondition(fd >= 0)
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &addr.sun_path) { bytes in
        for (i, byte) in path.utf8.enumerated() { bytes[i] = byte }
    }
    let bound = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    precondition(bound == 0 && listen(fd, 1) == 0, "fixture socket bind/listen failed: \(errno)")
    return fd
}

@MainActor func exercise() -> Int32 {
    let path = "fixture-\(UUID().uuidString).sock"
    let listener = makeListener(path)
    defer { close(listener); unlink(path) }
    let fixture = Fixture()
    let bridge = PluginNativeBridge()
    let client = PluginAppExecutorClient(socketPath: path)
    let js = PluginJSContext(bridge: bridge)
    PluginNativeExecutor.shared.windows = { [fixture] in [fixture.window] }
    PluginNativeExecutor.shared.onEvent = { plugin, id, payload in
        fixture.recordEvent(id)
        client.pushEvent(pluginID: plugin, subID: id, payload: payload)
    }
    bridge.onEvent = { [weak js] plugin, id, data in
        guard plugin == js?.pluginID else { return }
        js?.notifyNativeEvent(subID: id, payload: data)
    }
    client.start()
    DispatchQueue.global().async {
        let fd = accept(listener, nil, nil)
        guard fd >= 0, let data = PluginHostServer.readFrame(fd: fd),
              let register = try? JSONDecoder().decode(PluginRPCRequest.self, from: data),
              register.method == PluginNativeRPC.registerAppExecutor,
              let ack = try? PluginRPCResponse(id: register.id, result: .bool(true)).encodedReply(),
              PluginHostServer.writeFrame(fd: fd, payload: ack)
        else { if fd >= 0 { close(fd) }; return }
        bridge.attach(fd: fd)
        js.queue.async {
            let ctx = JSContext()!
            // Retain the JS context through its callbacks until this one-shot executable ends.
            let finish: @convention(block) (String) -> Void = { [ctx] result in
                _ = ctx
                DispatchQueue.main.async { fixture.outcome = result }
            }
            let check: @convention(block) (String) -> Bool = { step in
                DispatchQueue.main.sync { MainActor.assumeIsolated { fixture.check(step) } }
            }
            let fire: @convention(block) () -> Void = {
                DispatchQueue.main.sync { NotificationCenter.default.post(name: .init(fixture.notification), object: nil) }
            }
            let trigger: @convention(block) (String) -> String = { value in
                DispatchQueue.main.sync { MainActor.assumeIsolated { fixture.triggerHook(value) } }
            }
            ctx.setObject(trigger, forKeyedSubscript: "triggerHook" as NSString)
            ctx.exceptionHandler = { _, error in finish(error?.toString() ?? "JS exception") }
            ctx.setObject(finish, forKeyedSubscript: "finish" as NSString)
            ctx.setObject(check, forKeyedSubscript: "check" as NSString)
            ctx.setObject(fire, forKeyedSubscript: "fireEvent" as NSString)
            js.install(ctx)
            ctx.evaluateScript("""
                var ctx = { FIXTURE_NATIVE_JS_OBJECT };
                function assert(ok, name) { if (!ok) throw new Error(name); }
                async function rejects(p, reason) {
                    try { await p; } catch (err) { assert(String(err).includes(reason), String(err)); return; }
                    throw new Error('expected rejection: ' + reason);
                }
                (async function() {
                    var n = ctx.native;
                    await rejects(n.query({}), 'not been granted');
                    assert(await n.requestGrant(), 'grant reply');
                    var shape = (await n.create({class:'CAShapeLayer'})).handle;
                    assert(shape === 1, 'first handle is numeric 1');
                    var path = await n.set(shape, 'path', {commands:[{op:'moveTo',args:[0,1]},{op:'lineTo',args:[10,10]}]});
                    assert(path.value.elements === 2 && path.value.bounds.x === 0, 'zero and one coordinates');
                    var empty = await n.set(shape, 'path', {commands:[]});
                    assert(empty.value.empty && !('bounds' in empty.value), 'empty path reply');
                    var input = (await n.query({identifier:'fixture-composer-input'})).views[0];
                    assert(input.text === '' || input.class === 'UITextField', 'select composer input');
                    var chat = (await n.query({identifier:'fixture-chat'})).views[0];
                    await n.add(chat.handle, shape);
                    assert(check('chat'), 'shape attached without intercepting hit test');
                    var row = (await n.create({class:'UILabel'})).handle;
                    var settings = (await n.query({identifier:'fixture-settings'})).views[0].handle;
                    await n.add(settings, row);
                    assert(check('settings'), 'settings row attached');
                    await n.constrain({handle:row,anchor:'width',toHandle:settings,toAnchor:'width'});
                    assert(check('constraint'), 'settings width constraint active');
                    await n.remove(row, true);
                    assert(check('settingsRemoved'), 'settings row detached');
                    await rejects(n.set(row, 'text', 'gone'), 'not live');
                    var event;
                    var received = new Promise(function(resolve) { event = resolve; });
                    await n.subscribe({event:'notification',name:'native.fixture.event'}, event);
                    fireEvent();
                    assert((await received).name === 'native.fixture.event', 'real event back to JS');
                    var spec = {class:'NativeSocketFixtureControl', selector:'recordFixtureValue:', signature:'vo'};
                    await rejects(n.hook(Object.assign({}, spec, {signature:'v'})), 'does not match');
                    for (var mode of ['before', 'after', 'replace']) {
                        var result = new Promise(function(resolve) { event = resolve; });
                        var hook = await n.hook(Object.assign({}, spec, {mode:mode, id:'fixture-hook-' + mode}), event);
                        var observed = triggerHook(mode);
                        var expected = {before:'before|<nil>', after:'after|after', replace:'after|after'};
                        assert(observed === expected[mode], 'original behavior/order: ' + mode + ' ' + observed);
                        assert((await result).args[0] === mode, 'hook argument: ' + mode);
                        if (mode !== 'replace') await n.unhook(hook);
                    }
                    assert(check('revoke'), 'revocation removed layer');
                    assert(check('observersRemoved'), 'revocation removed notification observer');
                    assert(triggerHook('restored') === 'restored|<nil>', 'revocation restored original method');
                    await rejects(n.tree(), 'not been granted');
                    finish('PASS');
                })().catch(function(err) { finish(String(err)); });
                """)
        }
    }
    let end = Date().addingTimeInterval(15)
    while fixture.outcome == nil && Date() < end {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    guard fixture.outcome == "PASS" else {
        print("FAIL plugin native socket: \(fixture.outcome ?? "fixture timed out")")
        return 1
    }
    fixture.outcome = nil
    Task { @MainActor in
        do { try await fixture.verifyIsolation(over: bridge); fixture.outcome = "PASS" }
        catch { fixture.outcome = error.localizedDescription }
    }
    let isolationEnd = Date().addingTimeInterval(15)
    while fixture.outcome == nil && Date() < isolationEnd {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    guard fixture.outcome == "PASS" else {
        print("FAIL plugin native isolation: \(fixture.outcome ?? "fixture timed out")")
        return 1
    }
    print("PASS plugin native socket: JS promises, real Unix frames, UIKit effects, events, and two-plugin rollback")
    return 0
}

exit(MainActor.assumeIsolated { exercise() })
