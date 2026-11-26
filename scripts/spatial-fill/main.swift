// Spatial Fill harness.
//
// Renders test material through the CPU reference of the app's Spatial Fill (Sources/Render/SpatialFill*.swift,
// the same mapping as the present shader) and writes pictures, contact sheets and a Markdown report with the
// numbers each milestone is judged by. One section per milestone; `--only` picks some.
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
var fullSize = false
var only: Set<String>?
var videoFiles: [URL] = []
var args = CommandLine.arguments.dropFirst()
func path(_ v: String) -> URL { URL(fileURLWithPath: (v as NSString).expandingTildeInPath) }
while let a = args.popFirst() {
    switch a {
    case "--frames": if let v = args.popFirst() { framesDir = path(v) }
    case "--out": if let v = args.popFirst() { outDir = path(v) }
    case "--video": if let v = args.popFirst() { videoFiles.append(path(v)) }
    case "--only": if let v = args.popFirst() { only = Set(v.split(separator: ",").map(String.init)) }
    case "--no-synthetic": includeSynthetic = false
    case "--full-size": fullSize = true
    case "-h", "--help":
        print("""
        usage: run.sh [--only m0,m1,...] [--frames DIR] [--video FILE]... [--out DIR] [--no-synthetic] [--full-size]
          --only LIST     sections to run: m0 m1 m2 m3 m4 m5 m6 m7 alt gen steady (default: all)
          --frames DIR    PNG/JPEG test frames (default: the app's Spatial Fill/Frames folder, if it exists)
          --video FILE    a video file of your own to run through the live pipeline (section m6); repeatable
          --out DIR       where to write (default: build/spatial-fill)
          --no-synthetic  skip the generated test card in m0
          --full-size     also write every full-size picture, not only the contact sheets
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
func wants(_ section: String) -> Bool { only?.contains(section) ?? true }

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

func sheetScale(_ s: Screen) -> Int { s.width > 2560 ? 4 : 2 }

func f2(_ v: Double) -> String { String(format: "%.2f", v) }
func f3(_ v: Double) -> String { String(format: "%.3f", v) }
func pct(_ v: Double) -> String { String(format: "%.0f %%", v * 100) }

func loadCaptures() -> [(String, RGBAImage)] {
    guard let dir = framesDir else { return [] }
    let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
    var frames: [(String, RGBAImage)] = []
    for url in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
    where ["png", "jpg", "jpeg"].contains(url.pathExtension.lowercased()) {
        if let img = RGBAImage(png: url) { frames.append((url.deletingPathExtension().lastPathComponent, img)) }
        else { print("skipped \(url.lastPathComponent): not readable") }
    }
    return frames
}

/// Collects the report and the pass/fail lines of every milestone's "done when" criteria.
final class Report {
    var text = ""
    var verdicts: [(String, String, Bool?)] = []   // milestone, criterion, passed (nil: needs a person)
    /// Results reported as information, not pass/fail: what the criteria can't ask for (see the reason).
    var notes: [(String, String)] = []
    func add(_ s: String) { text += s }
    func check(_ m: String, _ criterion: String, _ ok: Bool?) {
        verdicts.append((m, criterion, ok))
        print("  [\(ok.map { $0 ? "PASS" : "FAIL" } ?? "NOT VERIFIED")] \(m): \(criterion)")
    }
    func note(_ m: String, _ text: String) {
        notes.append((m, text))
        print("  [NOTE] \(m): \(text)")
    }
}

// MARK: Run

let started = Date()
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
let report = Report()
report.add("""
# Spatial Fill harness report

Generated \(ISO8601DateFormatter().string(from: started)) by `scripts/spatial-fill/run.sh`.
Stretch is horizontal over vertical scale: 1 is the picture's true shape. "Centre" is the middle half of the screen width.


""")
let sections: [(String, (Report) throws -> Void)] = [
    ("m0", runBaselines), ("m1", runStills), ("m2", runTemporal), ("m3", runHUD), ("m4", runSeams),
    ("m5", runPerformance), ("m6", runVideo), ("m7", runGating), ("alt", runAlt), ("gen", runGenerated), ("steady", runSteadiness),
]
for (name, run) in sections where wants(name) {
    print("section \(name)")
    try run(report)
}
if !report.verdicts.isEmpty {
    report.add("## Done-when criteria\n\n| milestone | criterion | result |\n|---|---|---|\n")
    for (m, c, ok) in report.verdicts {
        report.add("| \(m) | \(c) | \(ok.map { $0 ? "pass" : "**fail**" } ?? "not verified (needs a person or hardware)") |\n")
    }
    for (m, n) in report.notes { report.add("| \(m) | \(n) | note |\n") }
}
try report.text.write(to: outDir.appendingPathComponent("report.md"), atomically: true, encoding: .utf8)
print("wrote \(outDir.path)/report.md in \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
if report.verdicts.contains(where: { $0.2 == false }) { exit(1) }
