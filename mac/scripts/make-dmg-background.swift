// Draws the background for the installer window (the DMG), at 1x and 2x.
// Usage: swift scripts/make-dmg-background.swift <out-dir> "<App Name>"
// Writes <out-dir>/background.png and background@2x.png (640×400 points).
// Icon positions used by build-app.sh: app at (170, 200), Applications at (470, 200).
import AppKit

let args = CommandLine.arguments
let outDir = URL(fileURLWithPath: args.count > 1 ? args[1] : ".")
let appName = args.count > 2 ? args[2] : "Wemo Manager"
let W: CGFloat = 640, H: CGFloat = 400
// Centre of the icon-name text Finder draws under each icon (icons centred at y = 200).
let labelX = (app: CGFloat(170), applications: CGFloat(470))
var labelY: CGFloat = 281

func draw(scale: CGFloat) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(W * scale), pixelsHigh: Int(H * scale),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: W, height: H)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    // Work top-down like the Finder window: y = 0 at the top.
    ctx.translateBy(x: 0, y: H); ctx.scaleBy(x: 1, y: -1)
    let rgb = CGColorSpaceCreateDeviceRGB()

    // Deep blue background with a soft glow behind the title.
    let bg = CGGradient(colorsSpace: rgb, colors: [
        NSColor(red: 0.10, green: 0.14, blue: 0.34, alpha: 1).cgColor,
        NSColor(red: 0.05, green: 0.07, blue: 0.18, alpha: 1).cgColor] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(bg, start: .zero, end: CGPoint(x: 0, y: H), options: [])
    let glow = CGGradient(colorsSpace: rgb, colors: [
        NSColor(red: 0.30, green: 0.48, blue: 1.0, alpha: 0.35).cgColor,
        NSColor(red: 0.30, green: 0.48, blue: 1.0, alpha: 0).cgColor] as CFArray, locations: [0, 1])!
    ctx.drawRadialGradient(glow, startCenter: CGPoint(x: W / 2, y: 40), startRadius: 0,
                           endCenter: CGPoint(x: W / 2, y: 40), endRadius: 340, options: [])

    let titleColor = NSColor.white
    // Title: first word bold, the rest regular (e.g. "Wemo Manager").
    let words = appName.split(separator: " ", maxSplits: 1).map(String.init)
    let title = NSMutableAttributedString(string: words[0], attributes: [
        .font: NSFont.systemFont(ofSize: 40, weight: .bold), .foregroundColor: titleColor])
    if words.count > 1 {
        title.append(NSAttributedString(string: " " + words[1], attributes: [
            .font: NSFont.systemFont(ofSize: 40, weight: .light), .foregroundColor: titleColor]))
    }
    func drawCentered(_ s: NSAttributedString, y: CGFloat) {
        // AppKit text draws upright, so flip locally around the line.
        let size = s.size()
        ctx.saveGState()
        ctx.translateBy(x: 0, y: y + size.height); ctx.scaleBy(x: 1, y: -1)
        s.draw(at: CGPoint(x: (W - size.width) / 2, y: 0))
        ctx.restoreGState()
    }
    drawCentered(title, y: 42)

    // Curved arrow from the app icon toward Applications: amber (the "on" colour) into brand blue.
    let start = CGPoint(x: 252, y: 206), end = CGPoint(x: 382, y: 196)
    let path = CGMutablePath()
    path.move(to: start)
    path.addCurve(to: end, control1: CGPoint(x: 292, y: 150), control2: CGPoint(x: 322, y: 252))
    ctx.saveGState()
    ctx.setLineWidth(6); ctx.setLineCap(.round)
    ctx.addPath(path); ctx.replacePathWithStrokedPath(); ctx.clip()
    let stroke = CGGradient(colorsSpace: rgb, colors: [
        NSColor(red: 1.0, green: 0.78, blue: 0.30, alpha: 1).cgColor,
        NSColor(red: 0.98, green: 0.56, blue: 0.16, alpha: 1).cgColor,
        NSColor(red: 0.24, green: 0.42, blue: 0.95, alpha: 1).cgColor] as CFArray, locations: [0, 0.4, 1])!
    ctx.drawLinearGradient(stroke, start: start, end: end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    ctx.restoreGState()
    // Arrowhead pointing along the curve's last direction.
    let dir = CGPoint(x: end.x - 322, y: end.y - 252)
    let len = (dir.x * dir.x + dir.y * dir.y).squareRoot()
    let u = CGPoint(x: dir.x / len, y: dir.y / len), n = CGPoint(x: -u.y, y: u.x)
    let tip = CGPoint(x: end.x + u.x * 14, y: end.y + u.y * 14)
    let head = CGMutablePath()
    head.move(to: tip)
    head.addLine(to: CGPoint(x: end.x - u.x * 4 + n.x * 11, y: end.y - u.y * 4 + n.y * 11))
    head.addLine(to: CGPoint(x: end.x - u.x * 4 - n.x * 11, y: end.y - u.y * 4 - n.y * 11))
    head.closeSubpath()
    ctx.addPath(head)
    ctx.setFillColor(NSColor(red: 0.24, green: 0.42, blue: 0.95, alpha: 1).cgColor)
    ctx.fillPath()

    // Finder always draws icon names in dark text, which can't be changed,
    // so give each name a light rounded tag to sit on.
    for x in [labelX.app, labelX.applications] {
        let tag = CGRect(x: x - 78, y: labelY - 14, width: 156, height: 28)
        ctx.addPath(CGPath(roundedRect: tag, cornerWidth: 9, cornerHeight: 9, transform: nil))
        ctx.setFillColor(NSColor(white: 1, alpha: 0.88).cgColor)
        ctx.fillPath()
    }

    // Instruction at the bottom.
    drawCentered(NSAttributedString(string: "Drag \(appName) into Applications to install", attributes: [
        .font: NSFont.systemFont(ofSize: 13, weight: .medium),
        .foregroundColor: NSColor(white: 1, alpha: 0.6)]), y: 348)

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
try draw(scale: 1).write(to: outDir.appendingPathComponent("background.png"))
try draw(scale: 2).write(to: outDir.appendingPathComponent("background@2x.png"))
print("Wrote DMG background to \(outDir.path)")
