import JavaScriptCore
import UIKit

/// The plugin native codec's CG-typed layer properties, measured in pixels.
/// A `CAShapeLayer` whose `fillColor` went through KVC as a UIColor paints
/// nothing and raises nothing — that is how decorative overlays went invisible
/// while every op answered ok. This harness compiles the real
/// `PluginNativeValues.swift` and asserts what each assignment paints.
///
/// UIKit means it runs on the device: `python3 Scripts/test-plugin-native-layer.py`.

private let size = CGSize(width: 90, height: 36)
private let rectJSON = JSONValue.object(["x": .number(0), "y": .number(0), "w": .number(90), "h": .number(36)])
private let pathJSON = JSONValue.object(["commands": .array([
    .object(["op": .string("moveTo"), "args": .array([.number(4), .number(4)])]),
    .object(["op": .string("lineTo"), "args": .array([.number(86), .number(4)])]),
    .object(["op": .string("cubicTo"), "args": .array([.number(88), .number(18), .number(88), .number(18), .number(86), .number(32)])]),
    .object(["op": .string("lineTo"), "args": .array([.number(4), .number(32)])]),
    .object(["op": .string("close")]),
])])
private let redJSON = JSONValue.string("#ff0000")

/// How many pixels a layer paints, offscreen. `render(in:)` draws a layer in
/// its own space, so a transform is measured through a parent layer.
private func painted(_ layer: CALayer) -> Int {
    let format = UIGraphicsImageRendererFormat.default()
    format.opaque = false
    format.scale = 1
    let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
        layer.render(in: context.cgContext)
    }
    guard let cg = image.cgImage, let data = cg.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else {
        preconditionFailure("no bitmap to count")
    }
    let count = CFDataGetLength(data)
    var painted = 0
    var index = 3
    while index < count {
        if bytes[index] > 0 { painted += 1 }
        index += 4
    }
    return painted
}

/// The executor's own dispatch: the typed layer path first, KVC after. Answers
/// which route took the key, so a silent fallback shows up as a test failure.
private enum Route {
    case layer, kvc, refused
}

@discardableResult
private func set(_ object: NSObject, _ key: String, _ json: JSONValue, _ hint: String? = nil) -> Route {
    var key = key
    var target = object
    if key.hasPrefix("layer."), let view = object as? UIView {
        target = view.layer
        key = String(key.dropFirst("layer.".count))
    }
    if let layer = target as? CALayer {
        switch PluginNativeValues.applyLayerValue(layer, key: key, json: json, hint: hint) {
        case .applied: return .layer
        case .unavailable: return .refused
        case .notMine: break
        }
    }
    target.setValue(PluginNativeValues.decode(json, as: hint ?? PluginNativeValues.hint(forKey: key)), forKey: key)
    return .kvc
}

private func shape() -> CAShapeLayer {
    let layer = CAShapeLayer()
    set(layer, "frame", rectJSON, "rect")
    return layer
}

private func filledShape() -> CAShapeLayer {
    let layer = shape()
    set(layer, "path", pathJSON, "path")
    set(layer, "fillColor", redJSON, "color")
    return layer
}

// MARK: JS bridge regression

let js = JSContext()!
let input = PluginJSContext.jsValueToJSONValue(js.evaluateScript("""
    ({handle: 1, flags: [true, false], path: {commands: [
        {op: 'moveTo', args: [0, 1]}, {op: 'lineTo', args: [10, 10]}
    ]}})
    """)).objectValue!
precondition(input["handle"] == .number(1), "numeric handle 1 must cross JS as a number")
precondition(input["flags"] == .array([.bool(true), .bool(false)]), "real booleans stay booleans")
let commands = input["path"]?.objectValue?["commands"]?.arrayValue
precondition(commands?.first?.objectValue?["args"] == .array([.number(0), .number(1)]))
let fromJS = PluginNativeValues.describePath(PluginNativeValues.decodePath(input["path"]!)).objectValue!
precondition(fromJS["elements"] == .number(2) && fromJS["bounds"]?.objectValue?["x"] == .number(0))

let nonNilEmpty = PluginNativeValues.decodePath(.object(["commands": .array([])]))!
precondition(nonNilEmpty.boundingBox.isNull)
let encodedEmpty = try JSONEncoder().encode(PluginNativeValues.describePath(nonNilEmpty))
let decodedEmpty = try JSONDecoder().decode(JSONValue.self, from: encodedEmpty).objectValue!
precondition(decodedEmpty["empty"] == .bool(true) && decodedEmpty["elements"] == .number(0))
precondition(decodedEmpty["bounds"] == nil, "an empty path has no finite bounds")
let invalidReply = PluginRPCResponse(id: "request-1", result: .object(["nested": .number(.infinity)]))
let fallbackReply = try JSONDecoder().decode(PluginRPCResponse.self, from: invalidReply.encodedReply())
precondition(fallbackReply.id == invalidReply.id && fallbackReply.result == nil)
precondition(fallbackReply.error == "Unable to encode plugin RPC result")
let validReply = PluginRPCResponse(id: "request-2", result: .object(decodedEmpty))
let roundTrip = try JSONDecoder().decode(PluginRPCResponse.self, from: validReply.encodedReply())
precondition(roundTrip.id == validReply.id && roundTrip.result == validReply.result && roundTrip.error == nil)

// MARK: Hint inference

precondition(PluginNativeValues.hint(forKey: "fillColor") == "color")
precondition(PluginNativeValues.hint(forKey: "strokeColor") == "color")
precondition(PluginNativeValues.hint(forKey: "backgroundColor") == "color")
precondition(PluginNativeValues.hint(forKey: "colors") == "color")
precondition(PluginNativeValues.hint(forKey: "path") == "path")
precondition(PluginNativeValues.hint(forKey: "shadowPath") == "path")
precondition(PluginNativeValues.hint(forKey: "frame") == "rect")
precondition(PluginNativeValues.hint(forKey: "position") == "point")
precondition(PluginNativeValues.hint(forKey: "shadowOffset") == "size")
precondition(PluginNativeValues.hint(forKey: "transform") == "transform")
precondition(PluginNativeValues.hint(forKey: "lineWidth") == nil, "a scalar needs no codec")
precondition(PluginNativeValues.hint(forKey: "opacity") == nil)

// MARK: The bug, and the fix

let control = shape()
control.path = PluginNativeValues.decodePath(pathJSON)
control.setValue(UIColor.red, forKey: "fillColor")
precondition(painted(control) == 0, "KVC with a UIColor is the invisible path this fix replaces")

let explicit = filledShape()
precondition(painted(explicit) > 2000, "a filled path paints with explicit hints")
let inferred = shape()
precondition(set(inferred, "path", pathJSON) == .layer, "path is taken by the typed setter")
precondition(set(inferred, "fillColor", redJSON) == .layer, "fillColor is taken by the typed setter")
set(inferred, "lineWidth", .number(2))
precondition(painted(inferred) == painted(explicit), "an inferred hint paints the same as an explicit one")

let cleared = filledShape()
set(cleared, "fillColor", .null, "color")
precondition(painted(cleared) == 0, "null clears a CGColor property")

let stroked = shape()
set(stroked, "path", pathJSON, "path")
set(stroked, "fillColor", .string("clear"), "color")
set(stroked, "strokeColor", redJSON, "color")
set(stroked, "lineWidth", .number(4))
let strokePixels = painted(stroked)
precondition(strokePixels > 200 && strokePixels < painted(explicit), "a stroke paints its outline, not the fill")

let background = CALayer()
set(background, "frame", rectJSON, "rect")
precondition(set(background, "backgroundColor", JSONValue.string("#0000ff"), "color") == .layer)
precondition(painted(background) == Int(size.width * size.height), "a layer background fills its bounds")

let gradient = CAGradientLayer()
set(gradient, "frame", rectJSON, "rect")
precondition(set(gradient, "colors", .array([.string("#ff0000"), .string("#0000ff")]), "color") == .layer)
precondition(painted(gradient) == Int(size.width * size.height), "gradient colors are CGColors too")

// A CG-typed key the class does not have is refused with a reason, not a KVC
// exception: `path` on a plain CALayer is the case that used to be silent.
let plain = CALayer()
precondition(set(plain, "path", pathJSON, "path") == .refused, "path is refused on a CALayer")
precondition(set(plain, "fillColor", redJSON, "color") == .refused, "fillColor is refused on a CALayer")
precondition(set(plain, "shadowPath", pathJSON, "path") == .layer, "shadowPath belongs to every layer")

// MARK: Geometry the codec still hands to KVC

let scaled = filledShape()
let host = CALayer()
host.frame = CGRect(origin: .zero, size: size)
host.addSublayer(scaled)
let full = painted(host)
precondition(set(scaled, "transform", .object(["scale": .number(0.5)]), "transform") == .layer, "a layer transform is a CATransform3D")
let quarter = painted(host)
precondition(quarter > 0 && quarter < full / 2, "scaling a layer halves each axis: \(full) → \(quarter)")
let matrix = PluginNativeValues.readLayerValue(scaled, key: "transform").objectValue
precondition(matrix?["m11"]?.doubleValue == 0.5 && matrix?["m22"]?.doubleValue == 0.5)
set(scaled, "transform", .object(["m11": .number(1), "m22": .number(1), "m33": .number(1), "m44": .number(1), "m34": .number(-0.002)]))
precondition(PluginNativeValues.readLayerValue(scaled, key: "transform").objectValue?["m34"]?.doubleValue == -0.002)

let positioned = shape()
precondition(set(positioned, "position", .object(["x": .number(45), "y": .number(18)]), "point") == .kvc, "a CGPoint stays on the KVC path")
precondition(positioned.position == CGPoint(x: 45, y: 18))
precondition(set(positioned, "opacity", .number(0.5)) == .kvc, "a scalar stays on the KVC path")
precondition(positioned.opacity == 0.5)

let view = UIView(frame: CGRect(origin: .zero, size: size))
precondition(set(view, "backgroundColor", redJSON, "color") == .kvc, "UIView.backgroundColor is a UIColor, not a CGColor")
precondition(painted(view.layer) == Int(size.width * size.height), "the view path is unchanged")

let keyed = UIView(frame: CGRect(origin: .zero, size: size))
precondition(set(keyed, "layer.backgroundColor", redJSON, "color") == .layer, "a layer key path on a view handle takes the typed path")
precondition(painted(keyed.layer) == Int(size.width * size.height), "layer.backgroundColor paints through the view's own layer")

// MARK: Read-back and description

let described = filledShape()
set(described, "strokeColor", JSONValue.string("#00ff00"), "color")
set(described, "lineWidth", .number(3))
let parent = CALayer()
parent.addSublayer(described)
let fields = PluginNativeValues.describeLayer(described)
precondition(fields["class"]?.stringValue == "CAShapeLayer")
precondition(fields["superlayer"]?.stringValue == "CALayer", "the description names the superlayer, so attachment is provable")
precondition(fields["sublayers"]?.doubleValue == 0)
precondition(fields["fillColor"]?.objectValue?["r"]?.doubleValue == 1)
precondition(fields["strokeColor"]?.objectValue?["g"]?.doubleValue == 1)
precondition(fields["lineWidth"]?.doubleValue == 3)
precondition(fields["path"]?.objectValue?["empty"]?.boolValue == false)
precondition(fields["path"]?.objectValue?["elements"]?.doubleValue == 5)
precondition(fields["frame"]?.objectValue?["w"]?.doubleValue == 90)
precondition(PluginNativeValues.describeLayer(CALayer())["superlayer"] == .null, "an unattached layer says so")

let readFill = PluginNativeValues.readLayerValue(described, key: "fillColor").objectValue
precondition(readFill?["r"]?.doubleValue == 1 && readFill?["g"]?.doubleValue == 0 && readFill?["a"]?.doubleValue == 1)
let readPath = PluginNativeValues.readLayerValue(described, key: "path").objectValue
precondition(readPath?["empty"]?.boolValue == false && readPath?["elements"]?.doubleValue == 5)
precondition(readPath?["bounds"]?.objectValue?["w"]?.doubleValue == 84)
let emptyPath = PluginNativeValues.describePath(nil).objectValue
precondition(emptyPath?["empty"]?.boolValue == true && emptyPath?["elements"]?.doubleValue == 0)
precondition(PluginNativeValues.readLayerValue(described, key: "shadowPath").objectValue?["empty"]?.boolValue == true)

let shadowed = filledShape()
set(shadowed, "shadowPath", pathJSON, "path")
precondition(PluginNativeValues.readLayerValue(shadowed, key: "shadowPath").objectValue?["elements"]?.doubleValue == 5)

print("PASS plugin native layer: CG-typed properties paint, KVC-with-UIColor does not, description and read-back agree")