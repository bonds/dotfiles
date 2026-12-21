// Render the macOS `apple.logo` SF Symbol as a white glyph on a transparent
// background, cropped to the glyph's alpha bounding box. The cropped PNG is
// what fastfetch displays; run from the dotfiles checkout with:
//
//   swift .config/nix/modules/home/fastfetch/make-apple-logo.swift \
//     .config/nix/modules/home/fastfetch/apple.png
//
// Requires macOS/AppKit (accismus-only asset).

import AppKit

guard CommandLine.arguments.count == 2 else {
  fputs("usage: make-apple-logo.swift <output.png>\n", stderr)
  exit(2)
}
let output = CommandLine.arguments[1]
let side: CGFloat = 512
let sideInt = Int(side)

guard
  let base = NSImage(systemSymbolName: "apple.logo", accessibilityDescription: "Apple logo"),
  let symbol = base.withSymbolConfiguration(
    NSImage.SymbolConfiguration(pointSize: 480, weight: .regular)
      .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
  )
else {
  fputs("apple.logo SF Symbol not available\n", stderr)
  exit(1)
}

guard
  let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: sideInt,
    pixelsHigh: sideInt,
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
  )
else {
  fputs("failed to create bitmap\n", stderr)
  exit(1)
}

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
NSColor.clear.setFill()
NSRect(x: 0, y: 0, width: side, height: side).fill(using: .copy)

let scale = min(side / symbol.size.width, side / symbol.size.height)
let w = symbol.size.width * scale
let h = symbol.size.height * scale
let rect = NSRect(x: (side - w) / 2, y: (side - h) / 2, width: w, height: h)
symbol.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
NSGraphicsContext.restoreGraphicsState()

var minX = sideInt
var minY = sideInt
var maxX = -1
var maxY = -1
for y in 0..<sideInt {
  for x in 0..<sideInt {
    guard let color = rep.colorAt(x: x, y: y), color.alphaComponent > 0.001 else {
      continue
    }
    minX = min(minX, x)
    maxX = max(maxX, x)
    minY = min(minY, y)
    maxY = max(maxY, y)
  }
}

guard maxX >= minX, maxY >= minY, let cg = rep.cgImage else {
  fputs("failed to find glyph bounds\n", stderr)
  exit(1)
}

// NSBitmapImageRep is bottom-up; CGImage cropping uses top-down pixels.
let cropRect = CGRect(
  x: minX,
  y: sideInt - 1 - maxY,
  width: maxX - minX + 1,
  height: maxY - minY + 1
)
guard let cropped = cg.cropping(to: cropRect) else {
  fputs("failed to crop glyph\n", stderr)
  exit(1)
}

let outRep = NSBitmapImageRep(cgImage: cropped)
guard let png = outRep.representation(using: .png, properties: [:]) else {
  fputs("failed to encode png\n", stderr)
  exit(1)
}
try png.write(to: URL(fileURLWithPath: output))
print("wrote \(cropped.width)x\(cropped.height) to \(output)")
