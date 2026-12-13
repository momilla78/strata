// Draws the BackupTool icon and writes Support/AppIcon.icns.
//
//   swift scripts/make-icon.swift
//
// Olive-drab rounded square (the macOS icon grid: 824 of 1024 points, corner radius
// 185), a mustard-yellow rounded "B", a soft shadow under the letter and a faint top
// highlight. Pure AppKit; iconutil builds the .icns from the rendered sizes.
import AppKit

let canvas: CGFloat = 1024
let body = NSRect(x: 100, y: 100, width: 824, height: 824)
let olive = (top: NSColor(srgbRed: 0.40, green: 0.45, blue: 0.22, alpha: 1),
             bottom: NSColor(srgbRed: 0.24, green: 0.28, blue: 0.12, alpha: 1))
let mustard = NSColor(srgbRed: 0.98, green: 0.78, blue: 0.20, alpha: 1)

func render(size: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let scale = CGFloat(size) / canvas
    NSGraphicsContext.current!.cgContext.scaleBy(x: scale, y: scale)

    // Drop shadow of the whole tile, as macOS icons have.
    let tile = NSBezierPath(roundedRect: body, xRadius: 185, yRadius: 185)
    NSGraphicsContext.saveGraphicsState()
    let tileShadow = NSShadow()
    tileShadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
    tileShadow.shadowOffset = NSSize(width: 0, height: -10)
    tileShadow.shadowBlurRadius = 24
    tileShadow.set()
    olive.bottom.setFill()
    tile.fill()
    NSGraphicsContext.restoreGraphicsState()

    // Background gradient and a faint highlight on the upper half.
    NSGradient(starting: olive.top, ending: olive.bottom)!.draw(in: tile, angle: -90)
    NSGraphicsContext.saveGraphicsState()
    tile.addClip()
    NSGradient(starting: NSColor.white.withAlphaComponent(0.10), ending: NSColor.white.withAlphaComponent(0))!
        .draw(in: NSRect(x: body.minX, y: body.midY - 40, width: body.width, height: body.height / 2 + 40), angle: -90)
    NSGraphicsContext.restoreGraphicsState()
    NSColor.white.withAlphaComponent(0.10).setStroke()
    let rim = NSBezierPath(roundedRect: body.insetBy(dx: 3, dy: 3), xRadius: 182, yRadius: 182)
    rim.lineWidth = 6
    rim.stroke()

    // The letter: rounded heavy system font, centred on its glyph bounds.
    let base = NSFont.systemFont(ofSize: 580, weight: .heavy)
    let font = base.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: 580) } ?? base
    let letter = NSAttributedString(string: "B", attributes: [.font: font, .foregroundColor: mustard])
    let line = CTLineCreateWithAttributedString(letter)
    let cg = NSGraphicsContext.current!.cgContext
    // Ink bounds relative to the baseline, so the visible letter is centred, not its line box.
    let glyphs = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
    let baseline = CGPoint(x: body.midX - glyphs.width / 2 - glyphs.minX,
                           y: body.midY - glyphs.height / 2 - glyphs.minY)
    NSGraphicsContext.saveGraphicsState()
    let letterShadow = NSShadow()
    letterShadow.shadowColor = NSColor.black.withAlphaComponent(0.40)
    letterShadow.shadowOffset = NSSize(width: 0, height: -14)
    letterShadow.shadowBlurRadius = 18
    letterShadow.set()
    cg.textPosition = baseline
    CTLineDraw(line, cg)
    NSGraphicsContext.restoreGraphicsState()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let root = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : FileManager.default.currentDirectoryPath)
let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon-\(UUID().uuidString).iconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: iconset) }
for points in [16, 32, 128, 256, 512] {
    try render(size: points).write(to: iconset.appendingPathComponent("icon_\(points)x\(points).png"))
    try render(size: points * 2).write(to: iconset.appendingPathComponent("icon_\(points)x\(points)@2x.png"))
}
try render(size: 1024).write(to: root.appendingPathComponent("Support/AppIcon-preview.png"))

let output = root.appendingPathComponent("Support/AppIcon.icns")
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", output.path]
try iconutil.run()
iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else { fatalError("iconutil failed") }
print("Wrote \(output.path)")
