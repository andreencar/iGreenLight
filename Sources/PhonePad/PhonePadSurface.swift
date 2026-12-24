#if os(iOS)
import SwiftUI
import UIKit
import simd

/// The controller the phone turns into, made to be played without looking at it.
///
/// Nothing on the glass is dead: a touch goes to the nearest thing that makes sense there. The left half is the left
/// stick except for the D-pad and the shoulder row, the right half the right stick except for the face buttons. The
/// sticks start where the thumb lands; the face buttons follow the thumb's own idea of where they are, a little with
/// every press. Drawn with layers, so that a touch never waits for a redraw.
final class PhonePadSurface: UIView {
    let composer: PadComposer
    let haptics: PadHaptics

    private enum Key: Int, CaseIterable {
        case a, b, x, y, lt, lb, rt, rb, view, nexus, menu, l3, r3
        var isFace: Bool { rawValue <= Key.y.rawValue }
        var isTrigger: Bool { self == .lt || self == .rt }
        var path: WritableKeyPath<GamepadFrame, Bool>? {
            switch self {
            case .a: \.a; case .b: \.b; case .x: \.x; case .y: \.y
            case .lb: \.leftShoulder; case .rb: \.rightShoulder
            case .view: \.view; case .nexus: \.nexus; case .menu: \.menu
            case .l3: \.leftThumb; case .r3: \.rightThumb
            case .lt, .rt: nil
            }
        }
        var tick: PadHaptics.Tick { isTrigger ? .trigger : self == .lb || self == .rb ? .shoulder : .press }
    }

    private enum Owner: Equatable { case face, key(Key), dpad, left, right }
    private struct Finger {
        var owner: Owner
        var start: CGPoint, at: CGPoint
        var began: TimeInterval
        /// Farthest the finger got from where it landed.
        var travel: CGFloat = 0
        var keys: Set<Key> = []
        /// This touch is the second of a double tap on a stick: the stick is clicked for as long as it lasts.
        var clicks = false
    }

    private var fingers: [ObjectIdentifier: Finger] = [:]
    private var leftStick = FloatingStick(), rightStick = FloatingStick(curve: 1.35)
    private var leftTexture = StickTexture(), rightTexture = StickTexture()
    private var dpad = SIMD2<Int>.zero   // x right, y up
    private var analog: [Key: Float] = [:]
    private var lastTap: [Bool: TimeInterval] = [:]   // by "is the left stick"
    /// Where the thumb presses the face buttons, against where they are drawn. Kept between sessions.
    private var faceDrift: CGPoint

    // Layout
    private var u: CGFloat = 1
    private var row: CGFloat = 0
    private var centers: [Key: CGPoint] = [:]
    private var radii: [Key: CGFloat] = [:]
    private var bars: [Key: CGRect] = [:]
    private var faceCenter = CGPoint.zero, dpadCenter = CGPoint.zero
    private var faceStep: CGFloat = 0, dpadRadius: CGFloat = 0
    private var stickHome: (left: CGPoint, right: CGPoint) = (.zero, .zero)

    // Drawing
    private var keyLayers: [Key: CAShapeLayer] = [:]
    private var inkLayers: [Key: CALayer] = [:]
    private let dpadLayer = CAShapeLayer()
    private var armLayers: [CAShapeLayer] = []
    private var rings: [CAShapeLayer] = [], knobs: [CAShapeLayer] = []

    init(composer: PadComposer, haptics: PadHaptics) {
        self.composer = composer
        self.haptics = haptics
        let d = UserDefaults.standard
        faceDrift = CGPoint(x: d.double(forKey: "padFaceDriftX"), y: d.double(forKey: "padFaceDriftY"))
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
        backgroundColor = .black
        isAccessibilityElement = true
        accessibilityLabel = "Game controller"
        accessibilityTraits = .allowsDirectInteraction
        build()
    }

    required init?(coder: NSCoder) { fatalError() }
    // Several fingers at once are the game's, not undo and copy.
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }

    // MARK: Layout
    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width, h = bounds.height
        guard w > 0, h > 0 else { return }
        u = min(1.3, max(0.8, min(h / 400, w / 840)))
        let left = max(safeAreaInsets.left * 0.6, 14), right = w - max(safeAreaInsets.right * 0.6, 14)
        let gap = 8 * u
        row = 84 * u
        // The shoulder row, along the top edge where the index fingers come over: triggers outermost, as on a pad.
        let trigger = (w * 0.2).rounded(), bumper = (w * 0.145).rounded()
        bars = [
            .lt: CGRect(x: left, y: gap, width: trigger - left, height: row - gap),
            .lb: CGRect(x: trigger + gap, y: gap, width: bumper, height: row - gap),
            .rt: CGRect(x: w - trigger, y: gap, width: right - (w - trigger), height: row - gap),
            .rb: CGRect(x: w - trigger - gap - bumper, y: gap, width: bumper, height: row - gap),
        ]
        for (key, dx) in [(Key.view, -1.0), (.nexus, 0), (.menu, 1)] {
            centers[key] = CGPoint(x: w / 2 + dx * 62 * u, y: 34 * u); radii[key] = 20 * u
        }
        for (key, dx) in [(Key.l3, -1.0), (.r3, 1)] {
            centers[key] = CGPoint(x: w / 2 + dx * 62 * u, y: 90 * u); radii[key] = 17 * u
        }
        faceStep = 58 * u
        faceCenter = CGPoint(x: right - 128 * u, y: row + (h - row) * 0.47)
        dpadRadius = 62 * u
        dpadCenter = CGPoint(x: min(w / 2 - 110 * u, left + 330 * u), y: h - 90 * u)
        stickHome = (CGPoint(x: left + 128 * u, y: row + (h - row) * 0.47), CGPoint(x: max(w / 2 + 110 * u, right - 330 * u), y: h - 90 * u))
        leftStick.radius = Double(54 * u); rightStick.radius = Double(54 * u)
        clampDrift()
        placeFace()
        draw()
    }

    private func placeFace() {
        let c = CGPoint(x: faceCenter.x + faceDrift.x, y: faceCenter.y + faceDrift.y)
        centers[.a] = CGPoint(x: c.x, y: c.y + faceStep); centers[.b] = CGPoint(x: c.x + faceStep, y: c.y)
        centers[.x] = CGPoint(x: c.x - faceStep, y: c.y); centers[.y] = CGPoint(x: c.x, y: c.y - faceStep)
        for k in [Key.a, .b, .x, .y] { radii[k] = 36 * u }
    }

    private func clampDrift() {
        let most = 22 * u
        faceDrift.x = min(most, max(-most, faceDrift.x)); faceDrift.y = min(most, max(-most, faceDrift.y))
    }

    // MARK: What a touch belongs to
    private func owner(at p: CGPoint) -> Owner? {
        for k in [Key.view, .nexus, .menu, .l3, .r3] where distance(p, centers[k]!) < radii[k]! * 1.45 { return .key(k) }
        if p.y < row + 6 * u {
            // The whole row counts, gaps and edges included.
            let near = bars.min { gapTo($0.value, p.x) < gapTo($1.value, p.x) }!
            if gapTo(near.value, p.x) < 24 * u { return .key(near.key) }
        }
        let face = CGPoint(x: faceCenter.x + faceDrift.x, y: faceCenter.y + faceDrift.y)
        if distance(p, face) < faceStep + 52 * u { return .face }
        if distance(p, dpadCenter) < dpadRadius * 1.3 { return .dpad }
        let side: Owner = p.x < bounds.midX ? .left : .right
        return fingers.values.contains { $0.owner == side } ? nil : side
    }

    private func gapTo(_ r: CGRect, _ x: CGFloat) -> CGFloat { max(0, r.minX - x, x - r.maxX) }
    private func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }

    /// The face button nearest the thumb. A thumb that slid (not one that just landed) and rests between two holds
    /// both: run on X, jump with A, without letting go.
    private func faceKeys(at p: CGPoint, slid: Bool) -> Set<Key> {
        let near = [Key.a, .b, .x, .y].map { ($0, distance(p, centers[$0]!)) }.sorted { $0.1 < $1.1 }
        return slid && near[1].1 - near[0].1 < 20 * u ? [near[0].0, near[1].0] : [near[0].0]
    }

    // MARK: Touches
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let now = ProcessInfo.processInfo.systemUptime
        for t in touches {
            let p = t.location(in: self)
            guard let owner = owner(at: p) else { continue }
            var f = Finger(owner: owner, start: p, at: p, began: now)
            switch owner {
            case .face:
                f.keys = faceKeys(at: p, slid: false)
                haptics.play(.press)
                learn(p, f.keys.first!)
            case .key(let k):
                f.keys = [k]
                if k.isTrigger { analog[k] = AppSettings.shared.padAnalogTriggers ? 0.3 : 1 }
                haptics.play(k.tick)
            case .dpad: steerDpad(p)
            case .left, .right:
                let isLeft = owner == .left
                if AppSettings.shared.padDoubleTapClick, let tap = lastTap[isLeft], now - tap < 0.25 {
                    f.clicks = true
                    haptics.play(.clickIn)
                } else if stickFeel > 0 { haptics.play(.stick) }
                lastTap[isLeft] = nil
                let s = SIMD2(Double(p.x), Double(p.y))
                if isLeft { leftStick.begin(s); leftTexture = StickTexture() } else { rightStick.begin(s); rightTexture = StickTexture() }
            }
            fingers[ObjectIdentifier(t)] = f
        }
        publish()
    }

    private var stickFeel: Float { Float(AppSettings.shared.padStickFeel) / 100 }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        let now = ProcessInfo.processInfo.systemUptime
        for t in touches {
            let id = ObjectIdentifier(t), p = t.location(in: self)
            guard var f = fingers[id] else { continue }
            f.at = p
            f.travel = max(f.travel, distance(p, f.start))
            switch f.owner {
            case .face:
                // A thumb settles as it presses: only a real slide changes the button.
                guard f.travel > 12 * u else { break }
                let keys = faceKeys(at: p, slid: true)
                if !keys.subtracting(f.keys).isEmpty { haptics.play(.press) }
                f.keys = keys
            case .key(let k) where k.isTrigger && AppSettings.shared.padAnalogTriggers:
                // Pulled by sliding down, as far as the row is high.
                let v = Float(min(1, max(0.05, 0.3 + (p.y - f.start.y) / (60 * u))))
                if v == 1, analog[k] != 1 { haptics.play(.rim) }
                analog[k] = v
            case .key: break
            case .dpad: steerDpad(p)
            case .left:
                leftStick.move(SIMD2(Double(p.x), Double(p.y)))
                if let b = leftTexture.move(offset: leftStick.offset, atRim: leftStick.atRim, now: now) { haptics.play(b, strength: stickFeel) }
            case .right:
                rightStick.move(SIMD2(Double(p.x), Double(p.y)))
                // Lighter on the aiming thumb, which is never still.
                if let b = rightTexture.move(offset: rightStick.offset, atRim: rightStick.atRim, now: now) { haptics.play(b, strength: stickFeel * 0.75) }
            }
            fingers[id] = f
        }
        publish()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { end(touches) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { end(touches) }

    private func end(_ touches: Set<UITouch>) {
        let now = ProcessInfo.processInfo.systemUptime
        for t in touches {
            guard let f = fingers.removeValue(forKey: ObjectIdentifier(t)) else { continue }
            switch f.owner {
            case .face: haptics.play(.release)
            case .key(let k):
                if k.isTrigger, !fingers.values.contains(where: { $0.keys.contains(k) }) { analog[k] = nil }
                haptics.play(.release)
            case .dpad: if !fingers.values.contains(where: { $0.owner == .dpad }) { dpad = .zero }
            case .left, .right:
                let isLeft = f.owner == .left
                if !f.clicks, now - f.began < 0.2, f.travel < 12 * u { lastTap[isLeft] = now }
                if f.clicks { haptics.play(.clickOut) }
                else { haptics.springBack(from: simd_length((isLeft ? leftStick : rightStick).offset), strength: stickFeel) }
                if isLeft { leftStick.end() } else { rightStick.end() }
            }
        }
        publish()
    }

    /// Lets go of everything, for when a panel comes up over the controller.
    func releaseAll() {
        fingers = [:]; analog = [:]; dpad = .zero; lastTap = [:]
        leftStick.end(); rightStick.end()
        publish()
    }

    private func steerDpad(_ p: CGPoint) {
        let v = CGPoint(x: (p.x - dpadCenter.x) / dpadRadius, y: (dpadCenter.y - p.y) / dpadRadius)
        var next = SIMD2<Int>.zero
        if hypot(v.x, v.y) > 0.24 {
            // Straight directions are wider than diagonals (54° against 36°): menus want one, and only one.
            let angle = atan2(abs(v.y), abs(v.x)) * 180 / .pi
            if angle < 63 { next.x = v.x > 0 ? 1 : -1 }
            if angle > 27 { next.y = v.y > 0 ? 1 : -1 }
        }
        if next != dpad, next != .zero { haptics.play(.dpad) }
        dpad = next
    }

    /// Thumbs wander on glass with no edges to feel. When a press clearly meant one button, the four of them move a
    /// little towards where it landed.
    private func learn(_ p: CGPoint, _ k: Key) {
        let c = centers[k]!
        guard distance(p, c) < faceStep * 0.5 else { return }
        faceDrift.x += (p.x - c.x) * 0.06; faceDrift.y += (p.y - c.y) * 0.06
        clampDrift()
        placeFace()
    }

    func saveDrift() {
        UserDefaults.standard.set(Double(faceDrift.x), forKey: "padFaceDriftX")
        UserDefaults.standard.set(Double(faceDrift.y), forKey: "padFaceDriftY")
    }

    // MARK: Out
    private func publish() {
        var t = PadComposer.Touch()
        for f in fingers.values {
            for k in f.keys { if let path = k.path { t.frame[keyPath: path] = true } }
            if f.clicks { if f.owner == .left { t.frame.leftThumb = true } else { t.frame.rightThumb = true } }
        }
        t.frame.leftTrigger = analog[.lt] ?? 0; t.frame.rightTrigger = analog[.rt] ?? 0
        t.frame.dpadLeft = dpad.x < 0; t.frame.dpadRight = dpad.x > 0
        t.frame.dpadUp = dpad.y > 0; t.frame.dpadDown = dpad.y < 0
        t.left = leftStick.value; t.right = rightStick.value
        composer.set(t)
        refresh(t.frame)
    }

    // MARK: Drawing
    private static func tint(_ k: Key) -> UIColor {
        switch k {
        case .a: UIColor(red: 0.42, green: 0.85, blue: 0.35, alpha: 1)
        case .b: UIColor(red: 0.95, green: 0.33, blue: 0.30, alpha: 1)
        case .x: UIColor(red: 0.30, green: 0.62, blue: 0.98, alpha: 1)
        case .y: UIColor(red: 0.98, green: 0.82, blue: 0.25, alpha: 1)
        default: .white
        }
    }

    private static let restFill = UIColor(white: 1, alpha: 0.07).cgColor
    private static let restLine = UIColor(white: 1, alpha: 0.28).cgColor

    private func build() {
        func shape(_ s: CAShapeLayer) { s.fillColor = Self.restFill; s.strokeColor = Self.restLine; s.lineWidth = 1.5; layer.addSublayer(s) }
        for _ in 0..<2 { let r = CAShapeLayer(); shape(r); rings.append(r) }
        shape(dpadLayer)
        for _ in 0..<4 { let a = CAShapeLayer(); a.fillColor = UIColor.white.cgColor; a.opacity = 0; layer.addSublayer(a); armLayers.append(a) }
        for k in Key.allCases {
            let s = CAShapeLayer(), ink = CALayer()
            shape(s)
            ink.contentsGravity = .center
            layer.addSublayer(ink)
            keyLayers[k] = s; inkLayers[k] = ink
        }
        for _ in 0..<2 { let k = CAShapeLayer(); shape(k); k.fillColor = UIColor(white: 1, alpha: 0.3).cgColor; knobs.append(k) }
    }

    private func ink(_ k: Key) -> UIImage? {
        let color = Self.tint(k).withAlphaComponent(0.9), size = (k.isFace ? 28 : 17) * u
        let symbol: String? = switch k {
        case .view: "rectangle.on.rectangle"; case .nexus: "xbox.logo"; case .menu: "line.3.horizontal"; default: nil
        }
        if let symbol {
            return UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: size, weight: .semibold))?
                .withTintColor(color, renderingMode: .alwaysOriginal).flattened
        }
        let text = NSAttributedString(string: "\(k)".uppercased(), attributes: [.font: UIFont.systemFont(ofSize: size, weight: .bold), .foregroundColor: color])
        let box = text.size()
        return UIGraphicsImageRenderer(size: box).image { _ in text.draw(at: .zero) }
    }

    /// Everything's place, after a change of size.
    private func draw() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for k in Key.allCases {
            if let bar = bars[k] {
                keyLayers[k]!.path = UIBezierPath(roundedRect: bar, cornerRadius: 20 * u).cgPath
            } else {
                let r = radii[k]!
                keyLayers[k]!.path = UIBezierPath(ovalIn: CGRect(x: -r, y: -r, width: 2 * r, height: 2 * r)).cgPath
            }
            let image = ink(k)
            inkLayers[k]!.contents = image?.cgImage
            inkLayers[k]!.contentsScale = image?.scale ?? 1
            inkLayers[k]!.bounds = CGRect(origin: .zero, size: image?.size ?? .zero)
        }
        let r = dpadRadius, arm = r * 0.64
        let cross = CGMutablePath()
        let a = arm / 2
        cross.addLines(between: [(-a, -r), (a, -r), (a, -a), (r, -a), (r, a), (a, a), (a, r), (-a, r), (-a, a), (-r, a), (-r, -a), (-a, -a)]
            .map { CGPoint(x: $0.0, y: $0.1) })
        cross.closeSubpath()
        dpadLayer.path = cross
        dpadLayer.lineJoin = .round
        dpadLayer.position = dpadCenter
        for (i, d) in [(0.0, -1.0), (0.0, 1.0), (-1.0, 0.0), (1.0, 0.0)].enumerated() {
            let s = arm * 0.8
            armLayers[i].path = UIBezierPath(roundedRect: CGRect(x: d.0 * (r - a) - s / 2, y: d.1 * (r - a) - s / 2, width: s, height: s), cornerRadius: 7 * u).cgPath
            armLayers[i].position = dpadCenter
        }
        for i in 0..<2 {
            let ring = CGFloat(leftStick.radius), knob = 27 * u
            rings[i].path = UIBezierPath(ovalIn: CGRect(x: -ring, y: -ring, width: 2 * ring, height: 2 * ring)).cgPath
            knobs[i].path = UIBezierPath(ovalIn: CGRect(x: -knob, y: -knob, width: 2 * knob, height: 2 * knob)).cgPath
        }
        CATransaction.commit()
        refresh(GamepadFrame())
    }

    /// What is pressed, and where the sticks are. Only layer properties: nothing is drawn again.
    private func refresh(_ f: GamepadFrame) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for k in Key.allCases {
            guard let s = keyLayers[k], let ink = inkLayers[k] else { continue }
            let amount: CGFloat = switch k {
            case .lt: CGFloat(f.leftTrigger)
            case .rt: CGFloat(f.rightTrigger)
            default: k.path.map { f[keyPath: $0] ? 1 : 0 } ?? 0
            }
            s.fillColor = amount > 0 ? Self.tint(k).withAlphaComponent(0.2 + 0.35 * amount).cgColor : Self.restFill
            s.strokeColor = amount > 0 ? Self.tint(k).cgColor : Self.restLine
            if let bar = bars[k] { ink.position = CGPoint(x: bar.midX, y: bar.midY) }
            else if let c = centers[k] { s.position = c; ink.position = c }
        }
        for (i, on) in [f.dpadUp, f.dpadDown, f.dpadLeft, f.dpadRight].enumerated() { armLayers[i].opacity = on ? 0.6 : 0 }
        for (i, stick) in [leftStick, rightStick].enumerated() {
            let c = stick.active ? CGPoint(x: stick.center.x, y: stick.center.y) : i == 0 ? stickHome.left : stickHome.right
            let o = stick.offset * stick.radius
            rings[i].position = c
            knobs[i].position = CGPoint(x: c.x + o.x, y: c.y + o.y)
            rings[i].strokeColor = stick.active ? UIColor(white: 1, alpha: 0.7).cgColor : Self.restLine
            knobs[i].opacity = stick.active ? 1 : 0.45
        }
        CATransaction.commit()
    }
}

private extension UIImage {
    /// A tinted symbol as plain pixels: its `cgImage` alone would come without the colour.
    var flattened: UIImage { UIGraphicsImageRenderer(size: size).image { _ in draw(at: .zero) } }
}
#endif
