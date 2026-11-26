// Renders Cloud's app icon in Liam's v7 "matte soft-3D tile" style
// (~/Dock App Folders/_icons/v7/STYLE-BRIEF.md): 824 px squircle tile on a transparent
// 1024 canvas, radius ~22%, solid matte sky tile (#4DAEEE, OKLCH L0.72 C0.13), one
// off-white (#FAF7F2) soft-3D cloud glyph at ~55% of the tile width. Key light from the
// upper left, short contact shadow down-right, faint tile drop shadow. No gradients,
// gloss or metal: the bevel and puffiness come only from soft blurred shading.
// Usage: swift scripts/make-cloud-icon.swift <out-dir>
import AppKit

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "."

func rgb(_ hex: Int, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}
let tileColor = rgb(0x4DAEEE)
let tileShade = rgb(0x1F6FA8)   // tile hue, darker: shading tint
let glyphColor = rgb(0xFAF7F2)

/// Cloud silhouette, ~453 px wide (55% of 824), centred on the tile.
func cloudPath(dx: CGFloat = 0, dy: CGFloat = 0) -> NSBezierPath {
    let p = NSBezierPath()
    let x0: CGFloat = 512 - 226 + dx, y0: CGFloat = 350 + dy
    p.appendRoundedRect(CGRect(x: x0, y: y0, width: 453, height: 170), xRadius: 85, yRadius: 85)
    p.appendOval(in: CGRect(x: x0 + 45, y: y0 + 55, width: 190, height: 190))
    p.appendOval(in: CGRect(x: x0 + 150, y: y0 + 80, width: 250, height: 250))
    p.appendOval(in: CGRect(x: x0 + 300, y: y0 + 40, width: 150, height: 150))
    p.windingRule = .nonZero
    return p
}

func render(size: Int) -> Data {
    let s = CGFloat(size)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    ctx.scaleBy(x: s / 1024, y: s / 1024)

    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let tile = NSBezierPath(roundedRect: body, xRadius: 181, yRadius: 181)

    // Faint tile drop shadow (~3% of tile), down-right.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 10, height: -18), blur: 26, color: NSColor(white: 0, alpha: 0.20).cgColor)
    tileColor.setFill(); tile.fill()
    ctx.restoreGState()

    // Puffy soft bevel: blurred inner shade on the lower-right rim, inner light on the upper-left rim.
    func innerRim(color: NSColor, offset: CGSize, blur: CGFloat) {
        ctx.saveGState()
        tile.addClip()
        let ring = NSBezierPath(rect: body.insetBy(dx: -200, dy: -200))
        ring.append(tile.copy() as! NSBezierPath)
        ring.windingRule = .evenOdd
        ctx.setShadow(offset: offset, blur: blur, color: color.cgColor)
        NSColor.black.setFill(); ring.fill()
        ctx.restoreGState()
    }
    innerRim(color: tileShade.withAlphaComponent(0.45), offset: CGSize(width: -14, height: 16), blur: 40)
    innerRim(color: NSColor(white: 1, alpha: 0.28), offset: CGSize(width: 12, height: -14), blur: 34)

    // Contact shadow under the glyph, tinted with the tile hue, falling down-right.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 16, height: -22), blur: 30, color: tileShade.withAlphaComponent(0.55).cgColor)
    glyphColor.setFill(); cloudPath().fill()
    ctx.restoreGState()

    // Soft extrusion: the glyph's own darker side peeking out down-right.
    ctx.saveGState()
    let side = cloudPath(dx: 6, dy: -9)
    rgb(0xD9E6EE).setFill(); side.fill()
    ctx.restoreGState()

    // Glyph face.
    let face = cloudPath()
    glyphColor.setFill(); face.fill()

    // Matte soft-3D modelling on the face: tile-tinted shade on the lower right, soft fill light upper left.
    ctx.saveGState()
    face.addClip()
    // Shadow cast inward by everything outside the (unioned) cloud: a layer that is solid
    // except where the cloud is cleared out, so overlapping puffs never punch holes.
    ctx.setShadow(offset: CGSize(width: -10, height: 12), blur: 26, color: tileShade.withAlphaComponent(0.22).cgColor)
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    NSColor.black.setFill(); NSBezierPath(rect: CGRect(x: 0, y: 0, width: 1024, height: 1024)).fill()
    ctx.setBlendMode(.clear); cloudPath().fill()
    ctx.endTransparencyLayer()
    ctx.restoreGState()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for size in [16, 32, 64, 128, 256, 512, 1024] {
    let url = URL(fileURLWithPath: outDir).appendingPathComponent("\(size).png")
    try! render(size: size).write(to: url)
}
print("wrote icons to \(outDir)")
