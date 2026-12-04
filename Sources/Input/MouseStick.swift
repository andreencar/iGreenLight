import Foundation

/// Mouse movement → analog stick, for games that only take a controller.
///
/// A mouse reports how far it moved; a stick reports how hard it is pushed, and the game turns the camera at a
/// speed that follows the push. So the stick is driven by the mouse's speed: the movement of the last few
/// milliseconds, divided by the speed that means "stick fully over". Every bit of movement counts for the same
/// amount of time, so (below full deflection) how far the camera turns follows how far the mouse went, however
/// the events happen to be spaced, and the stick is back at centre a few milliseconds after the mouse stops.
///
/// How long a movement counts follows the mouse: two of its reports, never less than `shortestWindow` or more
/// than `window`. A 1000 Hz mouse is averaged over 8 ms, a 125 Hz one over 16 ms; a fixed window long enough
/// for the slow mouse would hold the fast one's stick back by half its length for nothing. A movement fades in
/// and out of the average over half a report interval instead of all at once, so a report that arrives a little
/// early or late moves the stick a little instead of making it twitch; fading in the same way as out keeps the
/// stick steady between the reports of a steadily moving mouse.
///
/// Games ignore a stick that is barely off centre (the dead zone), which would swallow slow, precise movement.
/// `deadZone` lifts any movement past it: the output starts at the edge of the dead zone and grows from there.
///
/// The same recipe as Better xCloud's virtual controller and the XIM / Cronus adapters, and with the same limit:
/// the game caps how fast the camera turns at full deflection, so a flick is never as fast as on a PC. `carry`
/// softens that: what a flick asked for beyond full deflection is paid out when the mouse slows down.
struct MouseStick {
    /// Mouse speed, in the platform's units per second, that pushes the stick all the way.
    var fullSpeed: Float = 400
    /// 0..<1: the part of the stick's travel the game ignores.
    var deadZone: Float = 0.1
    /// Shapes the response: 1 is linear; below 1 pushes the stick further for slow movement, to undo the curve
    /// most games put on their sticks (little turn for a small push, a lot for a big one).
    var curve: Float = 1
    /// Longest time, in seconds, a movement counts for (a slow mouse, or a trackpad through the window's events).
    var window: Double = 0.032
    /// Shortest time a movement counts for, however fast the mouse reports.
    var shortestWindow: Double = 0.008
    /// Up-and-down movement against sideways: most games turn the camera more slowly vertically for the same
    /// push, and above 1 makes up for it.
    var verticalScale: Float = 1
    /// Seconds of full deflection that movement faster than the stick can show is remembered for and paid out
    /// once there is room again, so a quick flick turns as far as a slow one of the same length. 0: it is lost.
    var carry: Float = 0

    private struct Sample {
        var time: Double
        var dx: Float, dy: Float
        /// How long this movement counts, and how long it takes to fade in before that and out after it.
        var life: Double, fade: Double
    }
    private var samples: [Sample] = []
    /// The mouse's report interval, averaged; 125 Hz until it has been seen moving.
    private var interval = 0.008
    private var lastAdd: Double?
    /// Movement still owed to the game, in seconds of full deflection.
    private var owedX: Float = 0, owedY: Float = 0
    private var lastValue: Double?

    /// Written out: with a private stored property the memberwise initialiser is private too before Swift 6.3,
    /// and the tests set these.
    init(fullSpeed: Float = 400, deadZone: Float = 0.1, curve: Float = 1, window: Double = 0.032,
         shortestWindow: Double = 0.008, verticalScale: Float = 1, carry: Float = 0) {
        self.fullSpeed = fullSpeed
        self.deadZone = deadZone
        self.curve = curve
        self.window = window
        self.shortestWindow = shortestWindow
        self.verticalScale = verticalScale
        self.carry = carry
    }

    /// Below this the mouse counts as still (after the window's averaging, it's the tail of one small event).
    private static let stillness: Float = 0.004
    /// A gap longer than this is a pause of the hand, not the mouse's report rate.
    private static let longestInterval = 0.05

    mutating func add(dx: Float, dy: Float, at time: Double) {
        if let last = lastAdd {
            let gap = time - last
            if gap > 0.0002, gap < Self.longestInterval { interval += (gap - interval) * 0.1 }
        }
        lastAdd = time
        let life = min(max(window, shortestWindow), max(shortestWindow, 2 * interval))
        samples.append(Sample(time: time, dx: dx, dy: dy, life: life, fade: min(interval / 2, life / 4)))
    }

    mutating func reset() {
        samples.removeAll(keepingCapacity: true)
        owedX = 0; owedY = 0
        lastAdd = nil; lastValue = nil
    }

    /// The stick position at `time`: x and y in -1...1, in the mouse's own directions (+y is down).
    mutating func value(at time: Double) -> (x: Float, y: Float) {
        let dt = Float(min(0.02, max(0, time - (lastValue ?? time))))
        lastValue = time
        samples.removeAll { time - $0.time >= $0.life + $0.fade }
        guard fullSpeed > 0 else { return (0, 0) }
        // Each movement as a speed: its distance over the time it counts for (fading in and out add up to one
        // fade at full weight, so that time is `life`).
        var x: Float = 0, y: Float = 0
        for s in samples {
            let age = time - s.time
            let weight = Float(max(0, min(1, age / s.fade, (s.life + s.fade - age) / s.fade)) / s.life)
            x += s.dx * weight; y += s.dy * weight
        }
        x /= fullSpeed; y *= verticalScale / fullSpeed
        var length = (x * x + y * y).squareRoot()

        if carry > 0 {
            if length > 1 {
                // Turning the other way now: what the old flick was owed is of no use any more.
                if owedX * x + owedY * y < 0 { owedX = 0; owedY = 0 }
                owedX += x / length * (length - 1) * dt; owedY += y / length * (length - 1) * dt
                let owed = (owedX * owedX + owedY * owedY).squareRoot()
                if owed > carry { owedX *= carry / owed; owedY *= carry / owed }
            } else if owedX != 0 || owedY != 0 {
                let owed = (owedX * owedX + owedY * owedY).squareRoot()
                if owedX * x + owedY * y < 0 || owed < 1e-5 || dt == 0 {
                    if dt > 0 { owedX = 0; owedY = 0 }
                } else {
                    let extra = min(owed / dt, 1 - length)
                    x += owedX / owed * extra; y += owedY / owed * extra
                    let rest = owed - extra * dt
                    owedX *= rest / owed; owedY *= rest / owed
                    length = (x * x + y * y).squareRoot()
                }
            }
        } else {
            owedX = 0; owedY = 0
        }

        guard length > Self.stillness else { return (0, 0) }
        let lifted = min(1, deadZone + (1 - deadZone) * powf(min(1, length), curve))
        return (x / length * lifted, y / length * lifted)
    }

    /// The setting (1...10, 5 in the middle) as a full-deflection speed: each step is about 30% faster.
    /// The middle is a moderate hand movement (the other tools of this kind sit around there too): the stick has
    /// to be fully over long before a fast swipe, or the camera only ever crawls.
    static func fullSpeed(sensitivity: Int) -> Float {
        400 / powf(1.3, Float(min(10, max(1, sensitivity)) - 5))
    }

    /// The curve setting (0 linear, 1 boosted, 2 strong) as an exponent.
    static func curve(setting: Int) -> Float { [1, 0.7, 0.5][min(2, max(0, setting))] }

    /// What a fast flick may be owed, in seconds of full deflection, while the setting is on.
    static let carryLimit: Float = 0.1
}
