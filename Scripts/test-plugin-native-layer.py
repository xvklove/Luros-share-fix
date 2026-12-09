#!/usr/bin/env python3
"""Measure the plugin native codec's layer properties in pixels, on the device.

Run in the repository: python3 Scripts/test-plugin-native-layer.py
Requires the Luros toolchain environment (SDKROOT) and ldid. Generated files
stay in .build/plugin-native-layer; no app or package is installed.

It compiles the repository codec, JS conversion functions, and LurosCore's
JSONValue with the app's accessors, flattening module imports and Swift 6
trailing argument commas for this device's Swift 5.10 parser. It exercises
JavaScriptCore → native values and renders layer assignments offscreen.
UIKit means this runs on the device only: it is not part of `make check`, whose
harnesses build for macOS. Full XCTest runs on CI.
"""
import re
import subprocess
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
OUT = ".build/plugin-native-layer"
ENTITLEMENTS = "Extensions/Development/com.fluoxetine.luros.dev.cli/templates/c/Packaging/Tool.entitlements"


def run(argv, cwd=None):
    result = subprocess.run(argv, cwd=cwd or REPO, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if result.returncode:
        raise RuntimeError("{} exited {}\n{}".format(argv[0], result.returncode, result.stdout))
    return result.stdout


def flattened(text):
    text = re.sub(r"^import Luros\w+\n", "", text, flags=re.M)
    return re.sub(r",(\s*[)\]])", r"\1", text)


def main():
    (REPO / OUT).mkdir(parents=True, exist_ok=True)
    core = (REPO / "Packages/LurosKit/Sources/LurosCore/JSON.swift").read_text()
    codec = (REPO / "Luros/Plugins/Native/PluginNativeValues.swift").read_text()
    store = (REPO / "Luros/Plugins/Runtime/PluginStore.swift").read_text()
    accessors = store[store.index("extension JSONValue {"):store.index("\nenum PluginStoreError")]
    js_context = (REPO / "Luros/Plugins/Runtime/PluginJSContext.swift").read_text()
    conversion = js_context[js_context.index("    static func jsValueToJSONValue("):].rsplit("\n}", 1)[0]
    protocol = (REPO / "Packages/LurosKit/Sources/LurosProtocol/Operations/Plugins.swift").read_text()
    rpc = protocol[protocol.index("public struct PluginRPCResponse:"):protocol.index("// MARK: - Native capability reverse channel")]
    harness = (REPO / "Tests/PluginNativeLayer/main.swift").read_text()
    (REPO / OUT / "main.swift").write_text("\n".join(flattened(part) for part in (
        core, accessors, codec, rpc, "import JavaScriptCore\nenum PluginJSContext {\n" + conversion + "\n}", harness,
    )))
    run(["swiftc", "-target", "arm64-apple-ios16.0",
         "-module-cache-path", OUT + "/cache", OUT + "/main.swift", "-o", OUT + "/check"])
    run(["ldid", "-S" + ENTITLEMENTS, OUT + "/check"])
    print(run(["./check"], cwd=REPO / OUT), end="")


if __name__ == "__main__":
    main()