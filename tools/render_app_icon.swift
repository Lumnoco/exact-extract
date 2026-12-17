// Renders the app icon sources in App/AppIcon/ to the 1024 px PNGs the asset
// catalog ships. Run from the repo root after editing an SVG:
//
//     swift tools/render_app_icon.swift
//
// AppKit reads SVG natively, so this needs nothing installed. The sources are
// full-bleed squares because iOS applies the rounded mask itself, and the PNGs
// are drawn without an alpha channel because App Store Connect rejects an app
// icon that has one.
import AppKit
import UniformTypeIdentifiers

let size = 1024
let sources = URL(fileURLWithPath: "App/AppIcon")
let output = URL(fileURLWithPath: "App/ExactExtract/Assets.xcassets/AppIcon.appiconset")

for name in ["AppIcon", "AppIcon-Dark", "AppIcon-Tinted"] {
    let svg = sources.appendingPathComponent("\(name).svg")
    guard let image = NSImage(contentsOf: svg) else { fatalError("could not read \(svg.path)") }
    guard let context = CGContext(
        data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ) else { fatalError("could not create a \(size) px context") }

    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    image.draw(in: NSRect(x: 0, y: 0, width: size, height: size))
    NSGraphicsContext.current = nil

    let png = output.appendingPathComponent("\(name).png")
    guard let rendered = context.makeImage(),
          let destination = CGImageDestinationCreateWithURL(
              png as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { fatalError("could not write \(png.path)") }
    CGImageDestinationAddImage(destination, rendered, nil)
    guard CGImageDestinationFinalize(destination) else { fatalError("could not write \(png.path)") }
    print("wrote \(png.path)")
}
