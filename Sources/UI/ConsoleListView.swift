import SwiftUI

struct ConsoleListView: View {
    @EnvironmentObject var auth: AuthManager
    @EnvironmentObject var library: LibraryModel
    @Environment(\.startStream) private var startStream
    @Environment(\.verticalSizeClass) private var heightClass

    var body: some View {
        // Not a Group: its modifiers go to whichever branch is showing, so every change between loading, error and
        // content would cancel `.task` and start the load again, without end.
        ZStack {
            if library.loadingConsoles && library.consoles.isEmpty {
                ProgressView("Finding consoles…")
            } else if let error = library.consolesError {
                ContentUnavailableView("Couldn’t load consoles", systemImage: "exclamationmark.triangle", description: Text(error))
            } else if library.consoles.isEmpty {
                ContentUnavailableView("No consoles", systemImage: "tv.slash",
                                       description: Text("On your Xbox, enable Remote Play in Settings → Devices & connections → Remote features."))
            } else {
                ConsolePicker(consoles: library.consoles) { console in
                    startStream(StreamTarget(kind: .home, id: console.id, name: console.name))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .toolbar {
            if heightClass != .compact {
                LibraryRefresh(id: "consoles-refresh", loading: library.loadingConsoles) {
                    Task { await library.loadConsoles(auth) }
                }
            }
        }
        .task { if library.consoles.isEmpty { await library.loadConsoles(auth) } }
    }
}

private struct ConsolePicker: View {
    let consoles: [XboxConsole]
    let onPlay: (XboxConsole) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        GeometryReader { proxy in
            let inset: CGFloat = proxy.size.width < 600 || proxy.size.height < 440 ? 14 : 22
            let width = max(0, proxy.size.width - 2 * inset)
            let height = max(0, proxy.size.height - 2 * inset)
            let count = CGFloat(max(1, consoles.count))
            let single = consoles.count == 1
            let gap: CGFloat = 14
            let columnWidth = (width - gap * (count - 1)) / count
            let upright = count <= 3 && columnWidth >= 192 && height >= 270
                && (single || !typeSize.isAccessibilitySize)
            let layout = upright ? AnyLayout(HStackLayout(spacing: gap)) : AnyLayout(VStackLayout(spacing: gap))
            let rowHeight = (height - gap * (count - 1)) / count
            let cardHeight = upright ? min(height, single ? 640 : 530)
                                     : min(244, max(110, rowHeight))
            let cardWidth = upright ? min(columnWidth, single ? 850 : 410) : min(width, 850)

            PadScrollView {
                layout {
                    ForEach(consoles) { console in
                        ConsoleCard(console: console, upright: upright, single: single,
                                    size: CGSize(width: cardWidth, height: cardHeight)) {
                            onPlay(console)
                        }
                    }
                }
                .frame(maxWidth: .infinity, minHeight: height)
                .padding(inset)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }
}

private struct ConsoleCard: View {
    let console: XboxConsole
    let upright: Bool
    let single: Bool
    let size: CGSize
    private var height: CGFloat { size.height }
    let onPlay: () -> Void

    var body: some View {
        PadButton(id: "console-\(console.id)", priority: 1, corner: 26, scale: 1.02, action: onPlay) { _ in
            Group {
                if upright {
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        hardware
                            .frame(height: min(height * 0.55, height - 172))
                        Spacer(minLength: 12)
                        details
                        Spacer(minLength: 0)
                    }
                    .multilineTextAlignment(.center)
                    .padding(16)
                } else {
                    HStack(spacing: 12) {
                        details.frame(maxWidth: .infinity, alignment: .leading)
                        hardware.frame(width: min(154, height * 0.78, size.width * 0.34), height: height * 0.8)
                    }
                    .multilineTextAlignment(.leading)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                }
            }
            .frame(width: size.width)
            .frame(minHeight: height)
            .foregroundStyle(.white)
            .background {
                ConsoleBackdrop(blue: ["XboxSeriesS", "XboxOneS"].contains(console.consoleType), centered: upright)
            }
            .environment(\.colorScheme, .dark)
            .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        }
        .accessibilityLabel("Start Remote Play on \(console.name)")
        .accessibilityValue("\(console.typeLabel), \(console.powerLabel)")
    }

    private var hardware: some View {
        ConsoleIllustration(model: console.consoleType, powered: console.isOn)
    }

    private var power: some View {
        HStack(spacing: 5) {
            Circle().fill(console.isOn ? Xbox.brightGreen : Color.white.opacity(0.6))
                .frame(width: 6, height: 6)
            Text(console.powerLabel)
        }
    }

    private var details: some View {
        let compact = !upright && (height < 170 || size.width < 345)
        return VStack(alignment: upright ? .center : .leading, spacing: 6) {
            Text(console.name)
                .font(upright && single ? .largeTitle.bold() : compact ? .headline : .title2.bold())
                .lineLimit(2).minimumScaleFactor(0.8)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    Text(console.typeLabel)
                    power
                }
                VStack(alignment: upright ? .center : .leading, spacing: 4) {
                    Text(console.typeLabel)
                    power
                }
            }
            .font(.subheadline)
            .foregroundStyle(.white.opacity(0.84))
            .fixedSize(horizontal: false, vertical: true)
            Label("Remote Play", systemImage: "play.fill")
                .font(.headline)
                .padding(.horizontal, upright && single ? 28 : 16)
                .padding(.vertical, compact ? 8 : 12)
                .streamControlsGlass()
                .padding(.top, compact ? 4 : upright ? 16 : 10)
        }
    }
}

/// A static light sweep behind the hardware. Scales with the card and the sign-in window.
struct ConsoleBackdrop: View {
    var blue = false
    var centered = false

    var body: some View {
        let glow = blue ? Color(red: 0.35, green: 0.6, blue: 1) : Color(red: 0.12, green: 0.94, blue: 0.62)
        let base = blue ? Color(red: 0.09, green: 0.13, blue: 0.26) : Color(red: 0.02, green: 0.16, blue: 0.15)
        Canvas { context, size in
            let w = size.width, h = size.height
            let bounds = Path(CGRect(origin: .zero, size: size))
            context.fill(bounds, with: .linearGradient(Gradient(colors: [base, .black]), startPoint: .zero, endPoint: CGPoint(x: w, y: h)))
            context.fill(bounds, with: .radialGradient(Gradient(colors: [glow.opacity(0.78), glow.opacity(0.24), .clear]),
                                                       center: CGPoint(x: w * (centered ? 0.5 : 0.84), y: h * (centered ? 0.32 : 0.44)),
                                                       startRadius: 0, endRadius: centered ? max(w * 0.56, h * 0.58) : w * 0.62))
            if centered {
                context.translateBy(x: 0, y: -h * 0.08)
                context.scaleBy(x: 1, y: 0.66)
            }
            for i in 0..<62 {
                let t = CGFloat(i) / 61
                var curve = Path()
                curve.move(to: CGPoint(x: 0, y: h * (1.15 - t * 0.28)))
                curve.addCurve(to: CGPoint(x: w, y: h * (0.7 - t * 0.85)),
                               control1: CGPoint(x: w * 0.48, y: h * (1.16 - t * 0.94)),
                               control2: CGPoint(x: w * 0.57, y: h * (0.23 + t * 0.85)))
                context.stroke(curve, with: .linearGradient(Gradient(colors: [.clear, glow.opacity(0.16), .white.opacity(0.32)]),
                                                            startPoint: CGPoint(x: w * 0.2, y: h), endPoint: CGPoint(x: w, y: 0)), lineWidth: 0.65)
            }
        }
        .accessibilityHidden(true)
    }
}

/// Keep the two generations recognizable even when their device names are similar.
private struct ConsoleIllustration: View {
    let model: String
    let powered: Bool

    var body: some View {
        let xboxOne = ["XboxOne", "XboxOneS", "XboxOneX"].contains(model)
        if xboxOne || model == "XboxSeriesX" || model == "XboxSeriesS" {
            Canvas { context, size in
                let height: CGFloat = xboxOne ? 112 : 220
                let scale = min(size.width / 174, size.height / height)
                context.translateBy(x: (size.width - 174 * scale) / 2, y: (size.height - height * scale) / 2)
                context.scaleBy(x: scale, y: scale)
                draw(&context, xboxOne: xboxOne, light: model == "XboxSeriesS" || model == "XboxOneS")
            }
            .shadow(color: .black.opacity(0.4), radius: 14, y: 12)
            .accessibilityHidden(true)
        } else {
            Image(systemName: "gamecontroller.fill").resizable().scaledToFit().padding(24)
                .foregroundStyle(.white.opacity(0.9)).accessibilityHidden(true)
        }
    }

    private func draw(_ context: inout GraphicsContext, xboxOne: Bool, light: Bool) {
        func face(_ points: [CGPoint], _ shades: [Double]) {
            var path = Path()
            path.addLines(points)
            path.closeSubpath()
            context.fill(path, with: .linearGradient(Gradient(colors: shades.map { Color(white: $0) }),
                                                     startPoint: points[0], endPoint: points[2]))
            context.stroke(path, with: .color(.white.opacity(0.12)), lineWidth: 0.7)
        }
        var logo = context.resolve(Image(systemName: "xbox.logo").symbolRenderingMode(.monochrome))
        logo.shading = .color(light ? .black.opacity(0.8) : .white)
        if xboxOne {
            let a = CGPoint(x: 4, y: 48), b = CGPoint(x: 112, y: 69)
            let c = CGPoint(x: 170, y: 34), d = CGPoint(x: 67, y: 16)
            let e = CGPoint(x: 4, y: 74), f = CGPoint(x: 112, y: 97), g = CGPoint(x: 170, y: 61)
            face([a, d, c, b], light ? [1, 0.81] : [0.32, 0.14])
            face([b, c, g, f], light ? [0.73, 0.58] : [0.1, 0.02])
            face([a, b, f, e], light ? [1, 0.82] : [0.2, 0.055])
            for i in 0..<18 {
                let t = CGFloat(i) / 18
                var vent = Path()
                vent.move(to: CGPoint(x: 117 + 51 * t, y: 70 - 31 * t))
                vent.addLine(to: CGPoint(x: 117 + 51 * t, y: 89 - 31 * t))
                context.stroke(vent, with: .color(.black.opacity(0.55)), lineWidth: 1.4)
            }
            context.translateBy(x: 4, y: 48)
            context.concatenate(CGAffineTransform(a: 1, b: 0.2, c: 0, d: 1, tx: 0, ty: 0))
            context.fill(Path(roundedRect: CGRect(x: 5, y: 9, width: 49, height: 2), cornerRadius: 1), with: .color(.black))
            context.draw(logo, in: CGRect(x: 93, y: 8, width: 9, height: 9))
            return
        }

        let width: CGFloat = light ? 42 : 92
        let depth: CGFloat = light ? 102 : 60
        let x = (174 - width - depth) / 2
        let joint = x + width
        let right = joint + depth
        let y: CGFloat = 26
        let bottom: CGFloat = 209
        face([CGPoint(x: x, y: 15), CGPoint(x: x + depth, y: 3), CGPoint(x: right, y: 14), CGPoint(x: joint, y: y)],
             light ? [1, 0.88] : [0.26, 0.1])
        face([CGPoint(x: x, y: 15), CGPoint(x: joint, y: y), CGPoint(x: joint, y: bottom), CGPoint(x: x, y: 193)],
             light ? [1, 0.82] : [0.22, 0.1, 0.055])
        face([CGPoint(x: joint, y: y), CGPoint(x: right, y: 14), CGPoint(x: right, y: 191), CGPoint(x: joint, y: bottom)],
             light ? [0.84, 0.62] : [0.09, 0.025])
        if light {
            let vent = CGRect(x: joint + 9, y: 32, width: 83, height: 89)
            context.fill(Path(ellipseIn: vent), with: .color(Color(white: 0.095)))
            let grille = Path(ellipseIn: vent.insetBy(dx: 2, dy: 2))
            for row in 0..<27 {
                for col in 0..<25 {
                    let p = CGPoint(x: vent.minX + 3 + CGFloat(col) * 3.2, y: vent.minY + 3 + CGFloat(row) * 3.2)
                    if grille.contains(p) {
                        context.fill(Path(ellipseIn: CGRect(origin: p, size: CGSize(width: 1.8, height: 1.8))), with: .color(.black))
                    }
                }
            }
        } else {
            for row in 0..<12 {
                for col in 0..<12 {
                    let u = (CGFloat(col) + 0.5) / 12, v = (CGFloat(row) + 0.5) / 12
                    let center = CGPoint(x: x + width * u + depth * v, y: 15 + u * 11 - v * 12)
                    let hole = CGRect(x: center.x - 2.8, y: center.y - 0.9, width: 5.6, height: 1.8)
                    context.fill(Path(ellipseIn: hole), with: .color(.black))
                    if powered {
                        let intensity = max(0, 1 - 4 * (pow(u - 0.5, 2) + pow(v - 0.5, 2)))
                        context.fill(Path(ellipseIn: hole.offsetBy(dx: 0, dy: 0.5)), with: .color(.green.opacity(intensity)))
                    }
                }
            }
            context.fill(Path(roundedRect: CGRect(x: x + 10, y: 111, width: 2, height: 64), cornerRadius: 1), with: .color(.black))
        }
        context.draw(logo, in: CGRect(x: x + 8, y: 27, width: 11, height: 11))
        context.fill(Path(roundedRect: CGRect(x: joint - 14, y: 176, width: 4, height: 11), cornerRadius: 1), with: .color(.black.opacity(0.8)))
    }
}
