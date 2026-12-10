import AppKit
import Foundation

func render(_ source: URL, size: Int, output: URL) throws {
    guard let image = NSImage(contentsOf: source) else {
        throw NSError(domain: "DocksideIcons", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not load \(source.path)"])
    }
    image.size = NSSize(width: size, height: size)
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                     isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0) else { throw CocoaError(.fileWriteUnknown) }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    image.draw(in: NSRect(x: 0, y: 0, width: size, height: size), from: .zero, operation: .copy, fraction: 1)
    NSGraphicsContext.restoreGraphicsState()
    guard let data = rep.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
    try data.write(to: output)
}

let args = CommandLine.arguments
let resources = URL(fileURLWithPath: args[1], isDirectory: true)
let appResources = URL(fileURLWithPath: args[2], isDirectory: true)
let iconset = URL(fileURLWithPath: args[3], isDirectory: true)
try FileManager.default.createDirectory(at: appResources, withIntermediateDirectories: true)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
try render(resources.appendingPathComponent("DocksideMark.svg"), size: 36,
           output: appResources.appendingPathComponent("DocksideMark.png"))
let sizes = [("16", 16), ("16@2x", 32), ("32", 32), ("32@2x", 64),
             ("128", 128), ("128@2x", 256), ("256", 256), ("256@2x", 512),
             ("512", 512), ("512@2x", 1024)]
for (name, size) in sizes {
    try render(resources.appendingPathComponent("DocksideAppIcon.svg"), size: size,
               output: iconset.appendingPathComponent("icon_\(name).png"))
}
