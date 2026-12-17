// Draws glue's icons: a blob with a smaller one melted onto it and a last drop hanging by a thread,
// in black and white. Writes AppIcon.icns and the menu bar template MenuBarIcon(@2x).png.
// Usage: swift scripts/icon.swift Resources
import AppKit

// Signed distances in a 64-unit mark space; negative is inside.
func circle(_ x: Double, _ y: Double, _ cx: Double, _ cy: Double, _ r: Double) -> Double {
    hypot(x - cx, y - cy) - r
}

func roundedBox(_ x: Double, _ y: Double, half: Double, radius: Double) -> Double {
    let qx = abs(x - 32) - half + radius, qy = abs(y - 32) - half + radius
    return hypot(max(qx, 0), max(qy, 0)) + min(max(qx, qy), 0) - radius
}

func capsule(_ x: Double, _ y: Double, from a: Double, to b: Double, at cy: Double, _ r: Double) -> Double {
    hypot(x - min(max(x, a), b), y - cy) - r
}

// Smooth minimum: the larger k, the further two shapes melt into each other.
func smin(_ a: Double, _ b: Double, _ k: Double) -> Double {
    let h = max(k - abs(a - b), 0) / k
    return min(a, b) - h * h * k * 0.25
}

func mark(_ x: Double, _ y: Double, thread: Double) -> Double {
    let body = smin(circle(x, y, 17.5, 32, 8.5), circle(x, y, 36.5, 32, 5.6), 12.5)
    let strand = smin(body, capsule(x, y, from: 41, to: 47.5, at: 32, thread), 3)
    return smin(strand, circle(x, y, 50.5, 32, 3.3), 2)
}

func coverage(_ distance: Double, _ unitsPerPixel: Double) -> Double {
    min(max(0.5 - distance / unitsPerPixel, 0), 1)
}

func bitmap(_ width: Int, _ height: Int) -> NSBitmapImageRep {
    NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                     bytesPerRow: 0, bitsPerPixel: 0)!
}

// The app icon sits on the standard macOS tile: 824 of 1024, corner radius 185.
func appIcon(_ pixels: Int) -> NSBitmapImageRep {
    let rep = bitmap(pixels, pixels)
    let inset = 100.0 / 1024, span = 1 - 2 * inset
    let unit = 64.0 / (Double(pixels) * span)
    // Keep the thread at least about 0.6 px wide so it survives the small sizes.
    let thread = max(0.8, 0.6 * unit)
    let paper: [Double] = [0xF4, 0xF3, 0xEE], ink: [Double] = [0x2A, 0x2B, 0x29]
    for py in 0..<pixels {
        for px in 0..<pixels {
            let x = ((Double(px) + 0.5) / Double(pixels) - inset) / span * 64
            let y = ((Double(py) + 0.5) / Double(pixels) - inset) / span * 64
            let tile = coverage(roundedBox(x, y, half: 32, radius: 185.0 / 824 * 64), unit)
            let inked = coverage(mark(x, y, thread: thread), unit)
            let p = rep.bitmapData! + (py * rep.bytesPerRow + px * 4)
            for c in 0..<3 { p[c] = UInt8((paper[c] * (1 - inked) + ink[c] * inked) * tile) }
            p[3] = UInt8(255 * tile)
        }
    }
    return rep
}

// The menu bar icon is the mark alone, 18 pt wide, black with coverage as alpha (a template image).
func menuBarIcon(scale: Double) -> NSBitmapImageRep {
    let x0 = 8.0, x1 = 54.5, y0 = 23.0, y1 = 41.0, widthPoints = 18.0
    let width = Int((widthPoints * scale).rounded())
    let height = Int((widthPoints * (y1 - y0) / (x1 - x0) * scale).rounded())
    let unit = (x1 - x0) / Double(width)
    let thread = max(0.8, 0.7 * unit)
    let rep = bitmap(width, height)
    for py in 0..<height {
        for px in 0..<width {
            let inked = coverage(mark(x0 + (Double(px) + 0.5) * unit, y0 + (Double(py) + 0.5) * unit, thread: thread), unit)
            let p = rep.bitmapData! + (py * rep.bytesPerRow + px * 4)
            p[0] = 0; p[1] = 0; p[2] = 0; p[3] = UInt8(255 * inked)
        }
    }
    return rep
}

func write(_ rep: NSBitmapImageRep, to url: URL) {
    try! rep.representation(using: .png, properties: [:])!.write(to: url)
}

let out = URL(fileURLWithPath: CommandLine.arguments[1])
let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try! FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        write(appIcon(points * scale), to: iconset.appendingPathComponent(name))
    }
}
let task = Process()
task.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
task.arguments = ["-c", "icns", iconset.path, "-o", out.appendingPathComponent("AppIcon.icns").path]
try! task.run()
task.waitUntilExit()
write(menuBarIcon(scale: 1), to: out.appendingPathComponent("MenuBarIcon.png"))
write(menuBarIcon(scale: 2), to: out.appendingPathComponent("MenuBarIcon@2x.png"))
