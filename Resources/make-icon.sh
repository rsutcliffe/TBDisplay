#!/bin/zsh
# Puts AppIcon-source.jpg (square artwork) on the macOS icon tile and writes AppIcon.icns next to this
# script. build.sh copies it into the apps. Re-run only when changing the artwork.
set -euo pipefail
cd "$(dirname "$0")"

WORK="$(mktemp -d)"
cat > "$WORK/draw.swift" <<'SWIFT'
import AppKit

let size = 1024
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

// Tile: macOS icon grid, 824 pt rounded square centred on the 1024 canvas.
let tile = NSRect(x: 100, y: 100, width: 824, height: 824)
NSBezierPath(roundedRect: tile, xRadius: 185, yRadius: 185).addClip()
NSGraphicsContext.current?.imageInterpolation = .high
// Crop to the central 1640 px square of the 2000 px artwork, so the emblem stays legible when small.
let art = NSImage(contentsOfFile: CommandLine.arguments[2])!
art.size = NSSize(width: 2000, height: 2000)
art.draw(in: tile, from: NSRect(x: 157, y: 178, width: 1640, height: 1640), operation: .sourceOver, fraction: 1)

NSGraphicsContext.restoreGraphicsState()
let data = rep.representation(using: .png, properties: [:])!
try! data.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
SWIFT

swiftc -O "$WORK/draw.swift" -o "$WORK/draw"
"$WORK/draw" "$WORK/icon_1024.png" "$PWD/AppIcon-source.jpg"

SET="$WORK/AppIcon.iconset"
mkdir -p "$SET"
for s in 16 32 128 256 512; do
    sips -z $s $s "$WORK/icon_1024.png" --out "$SET/icon_${s}x${s}.png" >/dev/null
    d=$((s * 2))
    sips -z $d $d "$WORK/icon_1024.png" --out "$SET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$SET" -o AppIcon.icns
cp "$WORK/icon_1024.png" AppIcon-preview.png
echo "Wrote Resources/AppIcon.icns"
