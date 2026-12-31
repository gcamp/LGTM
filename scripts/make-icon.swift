#!/usr/bin/env swift
// Renders the Octicon git-merge glyph on a gradient: Resources/AppIcon.icns as a rounded rect for the Mac, and a
// full-bleed square for the iPhone, which masks it itself. Run from the repo root.
import AppKit

if let option = CommandLine.arguments.dropFirst().first(where: { $0.hasPrefix("-") }) {
    print("usage: scripts/make-icon.swift [output.icns]\nWrites the Mac icon, Resources/AppIcon.icns by default, and the iPhone's.")
    exit(["-h", "--help"].contains(option) ? 0 : 2)
}

// Octicons' git-merge-24 (MIT, github.com/primer/octicons), filled white.
let glyph = NSImage(data: Data("""
    <svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="white">\
    <path d="M15 13.25a3.25 3.25 0 1 1 6.5 0 3.25 3.25 0 0 1-6.5 0Zm-12.5 6a3.25 3.25 0 1 1 6.5 0 3.25 3.25 0 0 1-6.5 0Zm0-14.5a3.25 3.25 0 1 1 6.5 0 3.25 3.25 0 0 1-6.5 0ZM5.75 6.5a1.75 1.75 0 1 0-.001-3.501A1.75 1.75 0 0 0 5.75 6.5Zm0 14.5a1.75 1.75 0 1 0-.001-3.501A1.75 1.75 0 0 0 5.75 21Zm12.5-6a1.75 1.75 0 1 0-.001-3.501A1.75 1.75 0 0 0 18.25 15Z"/>\
    <path d="M6.5 7.25c0 2.9 2.35 5.25 5.25 5.25h4.5V14h-4.5A6.75 6.75 0 0 1 5 7.25Z"/>\
    <path d="M5.75 16.75A.75.75 0 0 1 5 16V8a.75.75 0 0 1 1.5 0v8a.75.75 0 0 1-.75.75Z"/></svg>
    """.utf8))!

/// `fullBleed` fills the square with no alpha, as iOS wants; otherwise it draws the Mac's rounded body on its grid.
func renderIcon(pixels: Int, fullBleed: Bool = false) -> Data {
    let size = CGFloat(pixels)
    let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: fullBleed ? 3 : 4,
        hasAlpha: !fullBleed, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 32)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)

    // Apple's Mac icon grid: an 824/1024 body with a ~185/1024 corner radius.
    let inset = fullBleed ? 0 : size * 100 / 1024
    let body = NSRect(x: inset, y: inset, width: size - 2 * inset, height: size - 2 * inset)
    let radius = fullBleed ? 0 : size * 185 / 1024
    let shape = NSBezierPath(roundedRect: body, xRadius: radius, yRadius: radius)
    let gradient = NSGradient(
        starting: NSColor(srgbRed: 0.33, green: 0.42, blue: 0.98, alpha: 1),
        ending: NSColor(srgbRed: 0.55, green: 0.25, blue: 0.85, alpha: 1))!
    gradient.draw(in: shape, angle: -60)

    // The glyph's bounds are centred in its 24pt view box; nudge it right to balance its heavier left column.
    let glyphSize = size * (fullBleed ? 0.6 : 0.48), nudge = glyphSize * 0.75 / 24
    glyph.draw(in: NSRect(x: (size - glyphSize) / 2 + nudge, y: (size - glyphSize) / 2, width: glyphSize, height: glyphSize))
    NSGraphicsContext.restoreGraphicsState()
    return bitmap.representation(using: .png, properties: [:])!
}

let output = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Resources/AppIcon.icns")
let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon-\(UUID().uuidString).iconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    try renderIcon(pixels: points).write(to: iconset.appendingPathComponent("icon_\(points)x\(points).png"))
    try renderIcon(pixels: points * 2).write(to: iconset.appendingPathComponent("icon_\(points)x\(points)@2x.png"))
}
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", output.path]
try iconutil.run()
iconutil.waitUntilExit()
try? FileManager.default.removeItem(at: iconset)
guard iconutil.terminationStatus == 0 else { fatalError("iconutil failed") }
print("Wrote \(output.path)")

let phone = URL(fileURLWithPath: "iOS/LGTMPhone/Assets.xcassets/AppIcon.appiconset")
try FileManager.default.createDirectory(at: phone, withIntermediateDirectories: true)
try renderIcon(pixels: 1024, fullBleed: true).write(to: phone.appendingPathComponent("AppIcon.png"))
try Data("""
    {
      "images" : [{ "filename" : "AppIcon.png", "idiom" : "universal", "platform" : "ios", "size" : "1024x1024" }],
      "info" : { "author" : "make-icon.swift", "version" : 1 }
    }

    """.utf8).write(to: phone.appendingPathComponent("Contents.json"))
try Data(#"{ "info" : { "author" : "make-icon.swift", "version" : 1 } }\#n"#.utf8)
    .write(to: phone.deletingLastPathComponent().appendingPathComponent("Contents.json"))
print("Wrote \(phone.path)")
