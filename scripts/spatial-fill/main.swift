// Spatial Fill comparison harness (milestone 0).
//
// Renders each test frame at 21:9 (2560×1080) and 32:9 (5120×1440) with the four layouts the app can draw:
// Fit, Zoom, Stretch and the Panoramic warp, using the CPU reference in Sources/Render/SpatialFill.swift
// (the same mapping as the present shader), and writes the pictures, a contact sheet per frame and ratio,
// and a Markdown report with the numbers that say how each layout treats the picture.
//
// Build and run with scripts/spatial-fill/run.sh; see docs/SPATIAL_FILL.md.

import CoreGraphics
import Foundation

struct Screen { let name: String, width: Int, height: Int }
let screens = [Screen(name: "21x9", width: 2560, height: 1080), Screen(name: "32x9", width: 5120, height: 1440)]

// MARK: Arguments

var framesDir: URL?
var outDir = URL(fileURLWithPath: "build/spatial-fill", isDirectory: true)
var includeSynthetic = true
var fullSize = true
var args = CommandLine.arguments.dropFirst()
while let a = args.popFirst() {
    switch a {
    case "--frames": if let v = args.popFirst() { framesDir = URL(fileURLWithPath: (v as NSString).expandingTildeInPath, isDirectory: true) }
    case "--out": if let v = args.popFirst() { outDir = URL(fileURLWithPath: (v as NSString).expandingTildeInPath, isDirectory: true) }
    case "--no-synthetic": includeSynthetic = false
    case "--sheets-only": fullSize = false
    case "-h", "--help":
        print("""
        usage: run.sh [--frames DIR] [--out DIR] [--no-synthetic] [--sheets-only]
          --frames DIR    PNG/JPEG test frames (default: the app's Spatial Fill/Frames folder, if it exists)
          --out DIR       where to write (default: build/spatial-fill)
          --no-synthetic  skip the generated test card
          --sheets-only   write only the contact sheets, not every full-size picture
        """)
        exit(0)
    default:
        FileHandle.standardError.write("unknown argument \(a)\n".data(using: .utf8)!)
        exit(2)
    }
}
if framesDir == nil {
    // The sandboxed Mac app's data directory (Platform.dataDirectory).
    let container = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Containers/app.igreenlight.iGreenLight/Data/Library/Application Support/iGreenLight/Spatial Fill/Frames", isDirectory: true)
    if FileManager.default.fileExists(atPath: container.path) { framesDir = container }
}

// MARK: Synthetic test card

/// 1920×1080: a grid of circles (any stretch shows as ellipses), a centre cross, a face-sized disc in the
/// middle, and HUD-like panels in the corners and along the bottom, which a good fill should leave alone.
func testCard() -> RGBAImage {
    let w = 1920, h = 1080
    var img = RGBAImage(width: w, height: h)
    func fill(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int, _ c: SIMD4<Double>) {
        for y in max(y0, 0)..<min(y1, h) { for x in max(x0, 0)..<min(x1, w) { img.set(x, y, c) } }
    }
    for y in 0..<h { for x in 0..<w {
        // A soft sky-to-ground gradient with a checker, so stretching and smearing are both visible.
        let t = Double(y) / Double(h)
        let check = ((x / 60) + (y / 60)) % 2 == 0 ? 1.0 : 0.88
        img.set(x, y, SIMD4(40 + 90 * (1 - t), 70 + 80 * (1 - t), 120 + 100 * (1 - t), 255) * check)
    } }
    // Circles of radius 50 every 160 px: they should stay round where the picture keeps its shape.
    for cy in stride(from: 100, to: h, by: 160) { for cx in stride(from: 80, to: w, by: 160) {
        for y in (cy - 52)...(cy + 52) { for x in (cx - 52)...(cx + 52) where x >= 0 && x < w && y >= 0 && y < h {
            let d = (Double(x - cx) * Double(x - cx) + Double(y - cy) * Double(y - cy)).squareRoot()
            if abs(d - 50) < 2.5 { img.set(x, y, SIMD4(250, 250, 250, 255)) }
        } }
    } }
    // Centre: a disc and a cross.
    for y in 390..<690 { for x in 810..<1110 {
        let d = (Double(x - 960) * Double(x - 960) + Double(y - 540) * Double(y - 540)).squareRoot()
        if d < 150 { img.set(x, y, SIMD4(230, 170, 120, 255)) }
    } }
    fill(956, 340, 964, 740, SIMD4(20, 20, 20, 255)); fill(760, 536, 1160, 544, SIMD4(20, 20, 20, 255))
    // HUD: minimap top left, ammo bottom right, health bar bottom left, score top right.
    let hud = SIMD4<Double>(15, 15, 15, 255), hudText = SIMD4<Double>(240, 240, 90, 255)
    fill(40, 40, 300, 300, hud); for r in stride(from: 60, to: 280, by: 22) { fill(60, r, 280, r + 4, SIMD4(90, 200, 90, 255)) }
    fill(1640, 940, 1880, 1040, hud); for c in stride(from: 1660, to: 1860, by: 30) { fill(c, 960, c + 18, 1020, hudText) }
    fill(40, 990, 520, 1030, hud); fill(48, 998, 420, 1022, SIMD4(220, 50, 50, 255))
    fill(1600, 40, 1880, 100, hud); for c in stride(from: 1615, to: 1870, by: 28) { fill(c, 52, c + 16, 88, hudText) }
    return img
}

// MARK: Helpers

/// Box downscale by an integer factor, for the contact sheets.
func shrink(_ img: RGBAImage, by f: Int) -> RGBAImage {
    guard f > 1 else { return img }
    let w = img.width / f, h = img.height / f
    var out = RGBAImage(width: w, height: h)
    for y in 0..<h { for x in 0..<w {
        var sum = SIMD4<Double>(repeating: 0)
        for dy in 0..<f { for dx in 0..<f {
            let i = ((y * f + dy) * img.width + x * f + dx) * 4
            sum += SIMD4(Double(img.pixels[i]), Double(img.pixels[i + 1]), Double(img.pixels[i + 2]), 255)
        } }
        out.set(x, y, sum / Double(f * f))
    } }
    return out
}

/// The pictures one above the other with a grey gap.
func stack(_ images: [RGBAImage], gap: Int = 8) -> RGBAImage {
    let w = images.map(\.width).max() ?? 1
    let h = images.map(\.height).reduce(0, +) + gap * max(images.count - 1, 0)
    var out = RGBAImage(width: w, height: h, pixels: [UInt8](repeating: 60, count: w * h * 4))
    var top = 0
    for img in images {
        for y in 0..<img.height {
            let src = y * img.width * 4, dst = ((top + y) * w) * 4
            out.pixels.replaceSubrange(dst..<(dst + img.width * 4), with: img.pixels[src..<(src + img.width * 4)])
        }
        top += img.height + gap
    }
    return out
}

func loadFrames() -> [(String, RGBAImage)] {
    var frames: [(String, RGBAImage)] = []
    if includeSynthetic { frames.append(("testcard", testCard())) }
    guard let dir = framesDir else { return frames }
    let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
    for url in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
    where ["png", "jpg", "jpeg"].contains(url.pathExtension.lowercased()) {
        if let img = RGBAImage(png: url) { frames.append((url.deletingPathExtension().lastPathComponent, img)) }
        else { print("skipped \(url.lastPathComponent): not readable") }
    }
    return frames
}

// MARK: Run

let started = Date()
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
let frames = loadFrames()
print("frames: \(frames.count) (\(framesDir.map { "from \($0.path)" } ?? "no frames folder") \(includeSynthetic ? "+ test card" : ""))")

var report = """
# Spatial Fill baselines (milestone 0)

Generated \(ISO8601DateFormatter().string(from: started)) by `scripts/spatial-fill/run.sh`.
Layouts: **Fit** (bars), **Zoom** (crop), **Stretch** (uniform), **Panoramic** (fixed warp, `PanoramicWarp`).
Stretch is horizontal over vertical scale: 1 is the picture's true shape. "Middle" is the stretch at the
centre of the screen, "centre" the largest over the middle half of its width.


"""

for screen in screens {
    report += "## \(screen.name) (\(screen.width)×\(screen.height))\n\n"
    report += "Metrics for a 16:9 source:\n\n"
    report += "| layout | middle | centre stretch | max stretch | max stretch change per 1 % width | picture shown | screen covered |\n|---|---|---|---|---|---|---|\n"
    for b in SpatialFillBaseline.allCases {
        let m = SpatialFillReference.metrics(sourceAspect: 16.0 / 9, screenAspect: Double(screen.width) / Double(screen.height), baseline: b)
        report += String(format: "| %@ | %.2f | %.2f | %.2f | %.3f | %.0f %% | %.0f %% |\n", b.rawValue, m.middleStretch, m.centreStretch, m.maxStretch,
                         m.maxStretchSlope, m.visibleFraction * 100, m.screenCoverage * 100)
    }
    report += "\nFrames (contact sheets, top to bottom: \(SpatialFillBaseline.allCases.map(\.rawValue).joined(separator: ", "))):\n\n"
    for (name, img) in frames {
        let rendered = SpatialFillBaseline.allCases.map { SpatialFillReference.render(img, width: screen.width, height: screen.height, baseline: $0) }
        if fullSize {
            for (b, r) in zip(SpatialFillBaseline.allCases, rendered) {
                try r.writePNG(to: outDir.appendingPathComponent("\(name)-\(screen.name)-\(b.rawValue).png"))
            }
        }
        let sheetName = "\(name)-\(screen.name)-sheet.png"
        try stack(rendered.map { shrink($0, by: screen.width > 2560 ? 4 : 2) }).writePNG(to: outDir.appendingPathComponent(sheetName))
        report += "- `\(name)` (\(img.width)×\(img.height)): [\(sheetName)](\(sheetName))\n"
        print("  \(name) \(screen.name) done")
    }
    report += "\n"
}

report += """
## Reading the numbers

- Fit keeps the shape but leaves \(String(format: "%.0f", (1 - (16.0 / 9) / (2560.0 / 1080)) * 100)) % of a 2560×1080 screen and 50 % of a 32:9 screen black.
- Zoom fills the screen by cropping the top and bottom: HUD at the top and bottom edges is lost.
- Stretch fills it by widening everything uniformly: every circle becomes an ellipse.
- Panoramic shares the stretch: a little in the middle, more at the sides. It knows nothing about the picture,
  so HUD at the sides is stretched most; milestones 1 to 3 replace it with a content-aware table.

"""
try report.write(to: outDir.appendingPathComponent("report.md"), atomically: true, encoding: .utf8)
print("wrote \(outDir.path)/report.md in \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
