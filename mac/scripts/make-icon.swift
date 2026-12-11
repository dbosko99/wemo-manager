// Draws the app icon (1024x1024 PNG). Usage: swift scripts/make-icon.swift out.png
import AppKit

let size: CGFloat = 1024
let img = NSImage(size: NSSize(width: size, height: size))
img.lockFocus()
let ctx = NSGraphicsContext.current!.cgContext

// macOS icon grid: 824pt rounded square centred on a 1024 canvas.
let bg = CGRect(x: 100, y: 100, width: 824, height: 824)
let bgPath = CGPath(roundedRect: bg, cornerWidth: 185, cornerHeight: 185, transform: nil)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: NSColor.black.withAlphaComponent(0.28).cgColor)
ctx.addPath(bgPath); ctx.setFillColor(NSColor.black.cgColor); ctx.fillPath()
ctx.restoreGState()
ctx.saveGState()
ctx.addPath(bgPath); ctx.clip()
let blue = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [
    NSColor(red: 0.33, green: 0.52, blue: 1.00, alpha: 1).cgColor,
    NSColor(red: 0.16, green: 0.24, blue: 0.70, alpha: 1).cgColor] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(blue, start: CGPoint(x: 0, y: 924), end: CGPoint(x: 0, y: 100), options: [])
ctx.restoreGState()

// switch plate
let plate = CGRect(x: 512 - 190, y: 512 - 270, width: 380, height: 540)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 30, color: NSColor.black.withAlphaComponent(0.35).cgColor)
ctx.addPath(CGPath(roundedRect: plate, cornerWidth: 72, cornerHeight: 72, transform: nil))
ctx.setFillColor(NSColor(white: 0.98, alpha: 1).cgColor); ctx.fillPath()
ctx.restoreGState()

// rocker, lit
let rocker = CGRect(x: 512 - 92, y: 512 - 168, width: 184, height: 336)
ctx.saveGState()
ctx.setShadow(offset: .zero, blur: 40, color: NSColor(red: 1, green: 0.7, blue: 0.2, alpha: 0.8).cgColor)
ctx.addPath(CGPath(roundedRect: rocker, cornerWidth: 46, cornerHeight: 46, transform: nil))
ctx.setFillColor(NSColor(red: 1, green: 0.7, blue: 0.2, alpha: 1).cgColor); ctx.fillPath()
ctx.restoreGState()
ctx.saveGState()
ctx.addPath(CGPath(roundedRect: rocker, cornerWidth: 46, cornerHeight: 46, transform: nil)); ctx.clip()
let amber = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [
    NSColor(red: 1.0, green: 0.86, blue: 0.40, alpha: 1).cgColor,
    NSColor(red: 0.98, green: 0.56, blue: 0.14, alpha: 1).cgColor] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(amber, start: CGPoint(x: 0, y: rocker.maxY), end: CGPoint(x: 0, y: rocker.minY), options: [])
// top half highlight (pressed "on")
ctx.setFillColor(NSColor.white.withAlphaComponent(0.22).cgColor)
ctx.fill(CGRect(x: rocker.minX, y: rocker.midY, width: rocker.width, height: rocker.height / 2))
ctx.restoreGState()

img.unlockFocus()
let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
