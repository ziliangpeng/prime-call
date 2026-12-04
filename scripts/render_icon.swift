// Renders the app icon SVG into the PNGs of a macOS .iconset directory.
// Usage: swift scripts/render_icon.swift <input.svg> <output.iconset>
//
// The SVG is rasterized with NSImage (AppKit). NSImage ignores the SVG's
// feDropShadow filter, so the soft drop shadow from the design (dy 1, blur 1.2,
// 18% black in the 100x100 viewBox) is re-applied here with CoreGraphics.
import AppKit

let sizes: [(name: String, pixels: Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

let arguments = CommandLine.arguments
guard arguments.count == 3 else {
    FileHandle.standardError.write("usage: swift scripts/render_icon.swift <input.svg> <output.iconset>\n".data(using: .utf8)!)
    exit(2)
}
let svgURL = URL(fileURLWithPath: arguments[1])
let iconsetURL = URL(fileURLWithPath: arguments[2], isDirectory: true)

guard let icon = NSImage(contentsOfFile: svgURL.path) else {
    FileHandle.standardError.write("cannot load SVG: \(svgURL.path)\n".data(using: .utf8)!)
    exit(1)
}

func renderPNG(pixels: Int) -> CGImage? {
    guard let context = CGContext(
        data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    let appContext = NSGraphicsContext(cgContext: context, flipped: false)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = appContext
    // Shadow in the 100x100 design space, scaled to this render size.
    let scale = CGFloat(pixels) / 100.0
    context.setShadow(
        offset: CGSize(width: 0, height: -scale),
        blur: 1.2 * scale,
        color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.18))
    icon.draw(in: NSRect(x: 0, y: 0, width: CGFloat(pixels), height: CGFloat(pixels)))
    NSGraphicsContext.restoreGraphicsState()
    return context.makeImage()
}

try FileManager.default.createDirectory(at: iconsetURL, withIntermediateDirectories: true)
for size in sizes {
    guard let image = renderPNG(pixels: size.pixels) else {
        FileHandle.standardError.write("render failed at \(size.pixels)px\n".data(using: .utf8)!)
        exit(1)
    }
    let pngURL = iconsetURL.appendingPathComponent(size.name)
    guard let destination = CGImageDestinationCreateWithURL(
        pngURL as CFURL, "public.png" as CFString, 1, nil)
    else {
        FileHandle.standardError.write("cannot create PNG writer for \(size.name)\n".data(using: .utf8)!)
        exit(1)
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else {
        FileHandle.standardError.write("cannot write \(size.name)\n".data(using: .utf8)!)
        exit(1)
    }
}
print("wrote \(sizes.count) PNGs to \(iconsetURL.path)")
