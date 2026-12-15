// Export the canonical Buildlume icon to the specified PNG (1024 × 1024).
// Run: swift scripts/render_icon.swift output.png
import AppKit
import Foundation

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let source = root.appendingPathComponent("docs/brand/buildlume-icon.png")
let output = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon_1024.png"
let process = Process()
process.executableURL = URL(fileURLWithPath: "/usr/bin/sips")
process.arguments = ["-z", "1024", "1024", source.path, "--out", output]
try process.run()
process.waitUntilExit()
exit(process.terminationStatus)
