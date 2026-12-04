// Draws the DMG window background at 1x and 2x.
//
//   swift scripts/dmg/draw_background.swift <output-folder>
//
// writes background.png (640×360 px, 72 dpi) and background@2x.png
// (1280×720 px, 144 dpi). `scripts/release.sh --background` runs this and
// combines the two into scripts/dmg/background.tiff.
//
// The layout must match dmg_settings.py: a 640×360 pt window, 128 pt icons
// centred at (180, 170) and (460, 170), measured from the top left.
//
// Finder draws the icon labels black in light mode and white in dark mode,
// and the background cannot follow the appearance. So the band the labels
// sit on has a relative luminance near 0.18, which gives about 4.5:1
// against both. `checkLabelBand` fails the run if a change breaks that.

import AppKit

let size = NSSize(width: 640, height: 360)
let iconCentres = [NSPoint(x: 180, y: 170), NSPoint(x: 460, y: 170)]
let iconSize: CGFloat = 128

// Slate, darker at the top (behind the white caption), and close to 0.18
// luminance where the labels are.
let topColour = NSColor(srgbRed: 84 / 255, green: 90 / 255, blue: 110 / 255, alpha: 1)
let bottomColour = NSColor(srgbRed: 119 / 255, green: 126 / 255, blue: 145 / 255, alpha: 1)
// The purple of the app icon, for the arrow.
let accent = NSColor(srgbRed: 214 / 255, green: 150 / 255, blue: 232 / 255, alpha: 1)

/// Draws in points with a top-left origin, like Finder's coordinates.
func draw() {
    let bounds = NSRect(origin: .zero, size: size)
    NSGradient(starting: topColour, ending: bottomColour)!.draw(in: bounds, angle: -90)

    // A faint glow behind each icon slot.
    for centre in iconCentres {
        let glow = NSGradient(colors: [NSColor.white.withAlphaComponent(0.07), NSColor.white.withAlphaComponent(0)])!
        let flipped = NSPoint(x: centre.x, y: size.height - centre.y)
        glow.draw(fromCenter: flipped, radius: 0, toCenter: flipped, radius: iconSize * 0.85, options: [])
    }

    // The arrow from the app to Applications.
    let y = size.height - iconCentres[0].y
    let start = iconCentres[0].x + iconSize / 2 + 22
    let end = iconCentres[1].x - iconSize / 2 - 22
    let shaft = NSBezierPath()
    shaft.move(to: NSPoint(x: start, y: y))
    shaft.line(to: NSPoint(x: end - 4, y: y))
    shaft.lineWidth = 5
    shaft.lineCapStyle = .round
    accent.setStroke()
    shaft.stroke()
    let head = NSBezierPath()
    head.move(to: NSPoint(x: end - 18, y: y + 14))
    head.line(to: NSPoint(x: end, y: y))
    head.line(to: NSPoint(x: end - 18, y: y - 14))
    head.lineWidth = 5
    head.lineCapStyle = .round
    head.lineJoinStyle = .round
    head.stroke()

    // The caption.
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = .center
    let caption = NSAttributedString(string: "Drag TapEQ to Applications to install it", attributes: [
        .font: NSFont.systemFont(ofSize: 15, weight: .medium),
        .foregroundColor: NSColor.white,
        .paragraphStyle: paragraph,
    ])
    caption.draw(in: NSRect(x: 0, y: size.height - 52, width: size.width, height: 24))
}

func render(scale: CGFloat) -> NSBitmapImageRep {
    // Drawn in sRGB, so the colours above (and the luminance check) are
    // what ends up in the file.
    let context = CGContext(
        data: nil, width: Int(size.width * scale), height: Int(size.height * scale),
        bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    context.scaleBy(x: scale, y: scale)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    draw()
    NSGraphicsContext.restoreGraphicsState()
    let rep = NSBitmapImageRep(cgImage: context.makeImage()!)
    // Points, not pixels: this is what makes the 2x file say 144 dpi.
    rep.size = size
    return rep
}

/// The relative luminance of the pixel at (x, y), counted from the top
/// left. The bitmap holds sRGB values (see `render`); `colorAt` would tag
/// them as Generic RGB, so the raw values are read instead.
func relativeLuminance(_ rep: NSBitmapImageRep, x: Int, y: Int) -> CGFloat {
    func linear(_ value: Int) -> CGFloat {
        let c = CGFloat(value) / 255
        return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }
    var pixel = [Int](repeating: 0, count: 4)
    rep.getPixel(&pixel, atX: x, y: y)
    return 0.2126 * linear(pixel[0]) + 0.7152 * linear(pixel[1]) + 0.0722 * linear(pixel[2])
}

/// Contrast of Finder's black and white labels against the band under the
/// icons (from just below the icons to 30 pt lower).
func checkLabelBand(_ rep: NSBitmapImageRep, scale: CGFloat) {
    let top = iconCentres[0].y + iconSize / 2
    var worst: CGFloat = .infinity
    for yPoint in stride(from: top, through: top + 30, by: 2) {
        for centre in iconCentres {
            for xPoint in stride(from: centre.x - 60, through: centre.x + 60, by: 4) {
                let l = relativeLuminance(rep, x: Int(xPoint * scale), y: Int(yPoint * scale))
                worst = min(worst, (1.05) / (l + 0.05), (l + 0.05) / 0.05)
            }
        }
    }
    print(String(format: "Label band: worst contrast %.2f:1 (against black or white)", worst))
    if worst < 4.4 {
        FileHandle.standardError.write("The label band is too light or too dark for Finder's labels.\n".data(using: .utf8)!)
        exit(1)
    }
}

let arguments = CommandLine.arguments
guard arguments.count == 2 else {
    FileHandle.standardError.write("usage: draw_background.swift <output-folder>\n".data(using: .utf8)!)
    exit(2)
}
let folder = URL(fileURLWithPath: arguments[1], isDirectory: true)
for (scale, name) in [(CGFloat(1), "background.png"), (2, "background@2x.png")] {
    let rep = render(scale: scale)
    if scale == 2 { checkLabelBand(rep, scale: scale) }
    try! rep.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent(name))
}
