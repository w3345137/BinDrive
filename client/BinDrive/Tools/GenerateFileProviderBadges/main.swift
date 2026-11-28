import AppKit
import Foundation

// Run with the FileProvider resources directory. The existing local badge is
// the visual reference; generated activity badges use its #4A4A4A fill.
let destination = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "Resources/FileProvider")
let fileManager = FileManager.default
let scratch = fileManager.temporaryDirectory.appendingPathComponent("bindrive-badges-" + UUID().uuidString)
try fileManager.createDirectory(at: scratch, withIntermediateDirectories: true)
defer { try? fileManager.removeItem(at: scratch) }
let variants = [("BinDriveSyncingBadge", "arrow.triangle.2.circlepath", 0.62),
                ("BinDriveWarningBadge", "exclamationmark", 0.62)]
let sizes = [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2),
             (256, 1), (256, 2), (512, 1), (512, 2)]
for (name, symbolName, fraction) in variants {
    let iconset = scratch.appendingPathComponent(name + ".iconset")
    try fileManager.createDirectory(at: iconset, withIntermediateDirectories: true)
    guard let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
        .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 64, weight: .bold)) else {
        fatalError("Missing system symbol: \(symbolName)")
    }
    for (points, scale) in sizes {
        let pixels = points * scale
        let side = CGFloat(pixels)
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        bitmap.size = NSSize(width: side, height: side)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        let full = NSRect(x: 0, y: 0, width: side, height: side)
        let aspect = symbol.size.width / symbol.size.height
        let height = side * fraction / max(aspect, 1)
        let width = height * aspect
        let rect = NSRect(x: (side - width) / 2, y: (side - height) / 2, width: width, height: height)
        symbol.draw(in: rect)
        NSColor.white.setFill()
        full.fill(using: .sourceIn)
        NSGraphicsContext.current?.compositingOperation = .destinationOver
        NSColor(srgbRed: 74.0/255, green: 74.0/255, blue: 74.0/255, alpha: 1).setFill()
        NSBezierPath(ovalIn: full.insetBy(dx: side * 0.04, dy: side * 0.04)).fill()
        NSGraphicsContext.restoreGraphicsState()
        let suffix = scale == 2 ? "@2x" : ""
        try bitmap.representation(using: .png, properties: [:])!.write(
            to: iconset.appendingPathComponent("icon_\(points)x\(points)\(suffix).png"))
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    process.arguments = ["-c", "icns", iconset.path, "-o", destination.appendingPathComponent(name + ".icns").path]
    try process.run(); process.waitUntilExit()
    guard process.terminationStatus == 0 else { fatalError("iconutil failed") }
    print("Generated \(name): #4A4A4A, centered, 10 resolutions")
}
