#!/usr/bin/env python3
"""Writes Packages/LurosKit/Obfusheader/obfusheader.h into LurosBuild as a Swift raw string.

luros-build ships no separate SwiftPM resource bundle beside the worker binary,
so the iOS-adapted obfusheader.h is embedded directly and staged on demand
when `cxxObfusheader: true` is configured.
"""

from pathlib import Path

REPOSITORY = Path(__file__).resolve().parents[3]
SOURCE = REPOSITORY / "Packages/LurosKit/Obfusheader/obfusheader.h"
TARGET = REPOSITORY / "Packages/LurosKit/Sources/LurosBuild/Pipeline/EmbeddedObfusheader.swift"

text = SOURCE.read_text(encoding="utf-8")
delimiter = "#"
while f'"""{delimiter}' in text or f"\\{delimiter}" in text:
    delimiter += "#"

lines = [
    "// Generated from Packages/LurosKit/Obfusheader/obfusheader.h; do not edit.",
    "// Regenerate with: Packages/LurosKit/Scripts/embed-obfusheader.py",
    "",
    "enum EmbeddedObfusheader {",
    f'    static let header = {delimiter}"""',
    text.rstrip("\n"),
    f'"""{delimiter}',
    "}",
]
TARGET.write_text("\n".join(lines) + "\n", encoding="utf-8")
print(f"wrote {TARGET.relative_to(REPOSITORY)}")
