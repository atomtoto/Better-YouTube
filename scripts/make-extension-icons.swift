// Renders the Safari extension icons from the app icon, so both always match.
// App Store validation refuses a manifest without numeric `icons`, so these files
// must exist in the extension bundle.
//
// Usage: swift scripts/make-extension-icons.swift <path to a built BetterYouTube.app>

import AppKit

let sizes = [48, 96, 128, 256, 512]
let root = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "")
guard FileManager.default.fileExists(atPath: root.path) else {
    print("Usage: swift scripts/make-extension-icons.swift <path to a built BetterYouTube.app>")
    exit(1)
}

let output = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    .appending(path: "BetterYouTube/YouTubeLinksExtension/Resources/icons")
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

let icon = NSWorkspace.shared.icon(forFile: root.path)
for size in sizes {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                  isPlanar: false, colorSpaceName: .calibratedRGB,
                                  bytesPerRow: 0, bitsPerPixel: 0)!
    bitmap.size = NSSize(width: size, height: size)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    icon.draw(in: NSRect(x: 0, y: 0, width: size, height: size))
    NSGraphicsContext.restoreGraphicsState()
    try bitmap.representation(using: .png, properties: [:])!
        .write(to: output.appending(path: "icon-\(size).png"))
}
print("Wrote \(sizes.count) icons to \(output.path)")
