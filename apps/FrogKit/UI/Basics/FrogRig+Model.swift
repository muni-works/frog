import CoreGraphics
import Foundation

// The rigged frog's model: the skeleton, the poses as data and the simulation that moves
// between them. Nothing here draws; `FrogRig` (FrogRig.swift) draws a `RigSkeleton`.
//
// Units are the mark's 1024 grid (`FrogMark`), y down. The head is the mark exactly where the
// mark draws it; the body hangs under it, and a sitting frog's feet rest on y 1010
// (`RigBody.ground`). "Body frame" is that rest layout before the body moves; "rig space" is
// the same grid after it moves (the host's grips and targets are in rig space).

/// What the whole frog is doing, apart from its mood (which colours every pose). Jumping is
/// not a pose: bump `RigInputs.hop`.
enum RigPose: Equatable, Hashable, CaseIterable {
    /// The default: compact, hands and feet on the ground.
    case sit
    /// Hanging by one hand from `RigInputs.grips[0]`, body dangling and swaying.
    case hangOne
    /// Hanging by both hands from `grips[0]` and `grips[1]`.
    case hangTwo
    /// Climbing down a vertical line at `RigBody.rope` (body frame); the host moves the view
    /// down at `RigBody.climbSpeed` to make it travel.
    case climb
    /// Reaching an open hand toward `RigInputs.target`.
    case reach
    /// Pointing one finger at `RigInputs.target`.
    case point
    /// Tongue out to `RigInputs.target`.
    case tongue
    /// Eyes shut, slow breathing.
    case asleep
}

/// Everything the host drives, any frame.
struct RigInputs: Equatable {
    var mood: FrogMood = .idle
    var pose: RigPose = .sit
    /// Where the pupils are drawn toward, in grid units, the same as `FrogFace.look` (about 40
    /// units of room); the head turns a little with them.
    var look: CGSize = .zero
    /// Grip points in rig space for the hanging poses; empty uses the pose's own.
    var grips: [CGPoint] = []
    /// What a reach, point or tongue goes for, in rig space; nil uses the pose's own.
    var target: CGPoint?
    /// Bump to make the frog jump once (from sitting).
    var hop: Int = 0
}

/// Fixed proportions of the body, in the body frame.
enum RigBody {
    static let ground: CGFloat = 1010
    /// The point the body squashes and turns about: on the ground under the pelvis.
    static let root = CGPoint(x: 512, y: ground)
    /// The neck, where the head turns.
    static let neck = CGPoint(x: 512, y: 790)
    /// The trunk under the head.
    static let trunk = CGRect(x: 512 - 212, y: ground - 292, width: 424, height: 292)
    static let belly = CGRect(x: 512 - 130, y: ground - 196, width: 260, height: 180)
    /// Shoulders tuck under the head's sides; hips sit low in the trunk. Index 0 is the left
    /// one on screen.
    static let shoulders = [CGPoint(x: 262, y: 730), CGPoint(x: 762, y: 730)]
    static let hips = [CGPoint(x: 392, y: 930), CGPoint(x: 632, y: 930)]
    static let arm = Bone(upper: 172, lower: 158, radii: (58, 38, 29))
    static let leg = Bone(upper: 175, lower: 165, radii: (80, 52, 36))
    /// How far a hanging arm stretches under the frog's weight (rubber hose, on purpose).
    static let hangStretch: CGFloat = 1.06
    /// Where the mouth is, in the head's (mark's) grid, for the tongue.
    static let mouth = CGPoint(x: 512, y: 600)
    /// The line a climbing frog holds, in the body frame, and how fast it goes down it.
    static let rope: CGFloat = 820
    static let climbPeriod = 1.3
    static let climbStroke: CGFloat = 300
    static var climbSpeed: CGFloat { climbStroke / CGFloat(climbPeriod) }

    struct Bone: Equatable {
        var upper: CGFloat
        var lower: CGFloat
        /// Thickness at the base, the middle joint and the end.
        var radii: (CGFloat, CGFloat, CGFloat)
        var reach: CGFloat { upper + lower }
        static func == (a: Bone, b: Bone) -> Bool {
            a.upper == b.upper && a.lower == b.lower && a.radii == b.radii
        }
    }
}

/// How a hand is held.
enum HandShape: Equatable {
    /// Fingers spread, along the forearm.
    case open
    /// Pads down on the ground, fingers fanned wide.
    case flat
    /// Curled over an edge.
    case grip
    /// One finger out.
    case point
}

// MARK: - Inverse kinematics

/// Two-bone IK: places the middle joint so the chain base → mid → end reaches `target`, bent
/// toward `pole`. Unreachable targets clamp to the nearest reachable point on the same line.
struct TwoBoneIK {
    var upper: CGFloat
    var lower: CGFloat
    /// The interior angle allowed at the middle joint, in degrees (180 is straight).
    var bend: ClosedRange<Double> = 20...180
    /// The upper bone's direction allowed, in degrees from +x (y down), if limited.
    var swing: ClosedRange<Double>?

    struct Solution: Equatable {
        var mid: CGPoint
        var end: CGPoint
    }

    func solve(base: CGPoint, target: CGPoint, pole: CGPoint) -> Solution {
        let dx = target.x - base.x, dy = target.y - base.y
        var dist = hypot(dx, dy)
        let dir = dist > 1e-6 ? atan2(dy, dx) : atan2(pole.y - base.y, pole.x - base.x)
        // The bend limits set the nearest and farthest the end can be from the base.
        let near = side(bend.lowerBound), far = side(min(bend.upperBound, 180))
        dist = min(max(dist, near), far)
        // Law of cosines for the angle at the base between the target line and the upper bone.
        let cosA = (upper * upper + dist * dist - lower * lower) / (2 * upper * max(dist, 1e-6))
        let a = acos(min(max(cosA, -1), 1))
        let cross = dx * (pole.y - base.y) - dy * (pole.x - base.x)
        var upperAngle = dir + (cross >= 0 ? a : -a)
        if let swing { upperAngle = clampAngle(upperAngle, swing) }
        let mid = CGPoint(x: base.x + upper * cos(upperAngle), y: base.y + upper * sin(upperAngle))
        if swing == nil {
            return Solution(mid: mid, end: CGPoint(x: base.x + dist * cos(dir), y: base.y + dist * sin(dir)))
        }
        // Swing clamped: the lower bone points at the target as well as the bend limits allow.
        var lowerAngle = atan2(target.y - mid.y, target.x - mid.x)
        let interior = 180 - abs(degrees(wrap(lowerAngle - upperAngle)))
        if interior < bend.lowerBound {
            let sign: CGFloat = wrap(lowerAngle - upperAngle) >= 0 ? 1 : -1
            lowerAngle = upperAngle + sign * radians(180 - bend.lowerBound)
        }
        return Solution(mid: mid, end: CGPoint(x: mid.x + lower * cos(lowerAngle), y: mid.y + lower * sin(lowerAngle)))
    }

    /// The distance base to end when the middle joint's interior angle is `deg`.
    private func side(_ deg: Double) -> CGFloat {
        let c = cos(radians(deg))
        return sqrt(max(upper * upper + lower * lower - 2 * upper * lower * c, 0))
    }

    private func clampAngle(_ a: CGFloat, _ r: ClosedRange<Double>) -> CGFloat {
        let lo = radians(r.lowerBound), hi = radians(r.upperBound)
        let mid = (lo + hi) / 2
        let rel = wrap(a - mid)
        let half = (hi - lo) / 2
        return mid + min(max(rel, -half), half)
    }
}

func radians(_ d: Double) -> CGFloat { CGFloat(d * .pi / 180) }
func degrees(_ r: CGFloat) -> Double { Double(r) * 180 / .pi }
/// An angle brought into -π...π.
func wrap(_ a: CGFloat) -> CGFloat {
    var x = a.truncatingRemainder(dividingBy: 2 * .pi)
    if x > .pi { x -= 2 * .pi }
    if x < -.pi { x += 2 * .pi }
    return x
}

// MARK: - Springs

/// A damped spring on one value, stepped with semi-implicit Euler in fixed substeps so a
/// long frame can't blow it up and the same steps always give the same result.
struct Spring: Equatable {
    var x: CGFloat
    var v: CGFloat = 0

    struct Tuning: Equatable {
        var k: CGFloat
        var c: CGFloat
        /// A spring that rings at `hz` with damping ratio `zeta` (1 is critical, no overshoot).
        static func hz(_ hz: CGFloat, zeta: CGFloat) -> Tuning {
            let w = 2 * .pi * hz
            return Tuning(k: w * w, c: 2 * zeta * w)
        }
    }

    mutating func step(to target: CGFloat, _ t: Tuning, _ dt: CGFloat) {
        v += (t.k * (target - x) - t.c * v) * dt
        x += v * dt
    }
}

struct Spring2: Equatable {
    var x: Spring
    var y: Spring
    init(_ p: CGPoint) { x = Spring(x: p.x); y = Spring(x: p.y) }
    var point: CGPoint { CGPoint(x: x.x, y: y.x) }
    mutating func step(to p: CGPoint, _ t: Spring.Tuning, _ dt: CGFloat) {
        x.step(to: p.x, t, dt)
        y.step(to: p.y, t, dt)
    }
    mutating func snap(_ p: CGPoint) { self = Spring2(p) }
}

/// A small deterministic generator (SplitMix64), so blinks and glances repeat exactly.
struct RigRandom: Equatable {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
    mutating func range(_ r: ClosedRange<Double>) -> Double { r.lowerBound + unit() * (r.upperBound - r.lowerBound) }
}

// MARK: - Poses as data

/// What a pose asks for at one moment: the body, the head and where each hand and foot goes.
/// Plain values, so poses can be compared, mixed and tested without a view.
struct RigTargets: Equatable {
    /// The body frame's root in rig space, and its turn (degrees) and squash (1 is rest; the
    /// width keeps the volume).
    var root = RigBody.root
    var tilt: CGFloat = 0
    var squash: CGFloat = 1
    var headTilt: CGFloat = 0
    var headLift: CGFloat = 0
    /// 1 open, 0 shut.
    var lids: CGFloat = 1
    var mouth: CGFloat = 0
    var tongue: CGFloat = 0
    var throat: CGFloat = 0
    var frown = false
    /// Pupil offset and scale from the mood, in the mark's grid.
    var eyes = CGSize.zero
    var eyeScale: CGFloat = 1
    /// Hands and feet in rig space (pinned) or the body frame (carried), index 0 on the left.
    var hands: [Effector] = [.body(CGPoint(x: 392, y: 1000)), .body(CGPoint(x: 632, y: 1000))]
    var feet: [Effector] = [.world(CGPoint(x: 248, y: 1004)), .world(CGPoint(x: 776, y: 1004))]
    var handShapes: [HandShape] = [.flat, .flat]
    /// Toe direction in degrees from +x, in the body frame.
    var toes: [CGFloat] = [160, 20]
    /// How far the arms may stretch past their length (hanging).
    var stretch: CGFloat = 1
    var tongueTarget: CGPoint?
    /// On the ground: the contact shadow shows.
    var grounded = true

    enum Effector: Equatable {
        case world(CGPoint)
        case body(CGPoint)
    }

    /// Interpolates every continuous value; discrete ones (shapes, frown, pins) switch halfway.
    func mix(_ o: RigTargets, _ f: CGFloat, body: (CGPoint) -> CGPoint = { $0 }) -> RigTargets {
        func m(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * f }
        func p(_ a: CGPoint, _ b: CGPoint) -> CGPoint { CGPoint(x: m(a.x, b.x), y: m(a.y, b.y)) }
        func e(_ a: Effector, _ b: Effector) -> Effector {
            let pa = a.resolve(body), pb = b.resolve(body)
            return .world(p(pa, pb))
        }
        var r = f < 0.5 ? self : o
        r.root = p(root, o.root)
        r.tilt = m(tilt, o.tilt)
        r.squash = m(squash, o.squash)
        r.headTilt = m(headTilt, o.headTilt)
        r.headLift = m(headLift, o.headLift)
        r.lids = m(lids, o.lids)
        r.mouth = m(mouth, o.mouth)
        r.tongue = m(tongue, o.tongue)
        r.throat = m(throat, o.throat)
        r.eyes = CGSize(width: m(eyes.width, o.eyes.width), height: m(eyes.height, o.eyes.height))
        r.eyeScale = m(eyeScale, o.eyeScale)
        r.hands = zip(hands, o.hands).map(e)
        r.feet = zip(feet, o.feet).map(e)
        r.toes = zip(toes, o.toes).map { m($0, $1) }
        r.stretch = m(stretch, o.stretch)
        return r
    }
}

extension RigTargets.Effector {
    func resolve(_ body: (CGPoint) -> CGPoint) -> CGPoint {
        switch self {
        case .world(let p): p
        case .body(let p): body(p)
        }
    }
}

/// The body transform for a root, turn and squash: body frame → rig space.
func rigBodyTransform(root: CGPoint, tilt: CGFloat, squash: CGFloat) -> CGAffineTransform {
    let sy = squash, sx = 1 + (1 - squash) * 0.9
    return CGAffineTransform(translationX: root.x, y: root.y)
        .rotated(by: radians(Double(tilt)))
        .scaledBy(x: sx, y: sy)
        .translatedBy(x: -RigBody.root.x, y: -RigBody.root.y)
}

extension RigTargets {
    /// The pose's targets `t` seconds in (loops like typing need the time), before springs.
    static func make(_ i: RigInputs, t: Double) -> RigTargets {
        var r = RigTargets()
        let mood = i.mood
        switch i.pose {
        case .sit: r.sit(mood, t: t)
        case .asleep: r.asleep(t: t)
        case .hangOne: r.hangOne(i, t: t)
        case .hangTwo: r.hangTwo(i, t: t)
        case .climb: r.climb(t: t)
        case .reach, .point: r.reach(i, point: i.pose == .point)
        case .tongue: r.tongueOut(i)
        }
        // The mood's eyes everywhere but asleep: the pupil moves of FrogFace's loops, a lowered
        // lid where the loop squashed the pupils (sad droop, thinking).
        if i.pose != .asleep {
            let eyes = FrogPose(mood: mood, t: t).eyes
            let blinking = mood == .idle || mood == .working
            r.eyes = CGSize(width: eyes.tx, height: eyes.ty)
            if !blinking, eyes.sy < 1 { r.lids = min(r.lids, max(eyes.sy + 0.2, 0.45)) }
            if eyes.sx > 1 { r.eyeScale = eyes.sx }
            r.frown = mood == .sad
        }
        return r
    }

    mutating func sit(_ mood: FrogMood, t: Double) {
        let wave = { (hz: Double, phase: Double) in CGFloat(sin(2 * .pi * (t * hz + phase))) }
        switch mood {
        case .idle, .done:
            break
        case .reading:
            headLift = 12
            hands = [.body(CGPoint(x: 420, y: 880)), .body(CGPoint(x: 604, y: 880))]
            handShapes = [.open, .open]
        case .thinking:
            headTilt = -6
            hands[1] = .body(CGPoint(x: 616, y: 806))
            handShapes[1] = .grip
        case .working:
            // Typing: the hands tap in turn.
            let tap = { (phase: Double) in -26 * max(0, wave(2.6, phase)) }
            hands = [.body(CGPoint(x: 420, y: 990 + tap(0))), .body(CGPoint(x: 604, y: 990 + tap(0.5)))]
            throat = 0.6 + 0.4 * max(0, wave(0.9, 0))
        case .waiting:
            hands = [.body(CGPoint(x: 488, y: 940)), .body(CGPoint(x: 536, y: 940))]
            handShapes = [.grip, .grip]
            // A foot taps.
            let tap = max(0, wave(1.1, 0))
            feet[1] = .world(CGPoint(x: 776, y: 1004 - 22 * tap))
            toes[1] = 20 - 14 * tap
        case .sad:
            headLift = 22
            headTilt = 4
            lids = 0.6
            hands = [.body(CGPoint(x: 330, y: 1004)), .body(CGPoint(x: 694, y: 1004))]
            handShapes = [.flat, .flat]
        }
        if mood == .done {
            // Arms up, both hands open, cheering.
            hands = [.body(CGPoint(x: 150, y: 470)), .body(CGPoint(x: 874, y: 470))]
            handShapes = [.open, .open]
        }
    }

    mutating func asleep(t: Double) {
        let breath = CGFloat(sin(2 * .pi * t / 4.5))
        lids = 0
        headTilt = 5
        headLift = 18 + 6 * breath
        squash = 1 - 0.025 * (breath + 1)
        throat = 0.5 + 0.5 * breath
        hands = [.body(CGPoint(x: 436, y: 1000)), .body(CGPoint(x: 588, y: 1000))]
    }

    /// The one-hand hang: the body turns under the grip and swings about it.
    mutating func hangOne(_ i: RigInputs, t: Double) {
        let side = (i.grips.first.map { $0.x < 512 } ?? false) ? 0 : 1
        let grip = i.grips.first ?? CGPoint(x: side == 1 ? 800 : 224, y: 250)
        let sign: CGFloat = side == 1 ? 1 : -1
        // The hand sits above and out from the shoulder, closer than the arm's reach, so the
        // elbow bends out; the body hangs off-centre under it.
        let hand = CGPoint(x: RigBody.shoulders[side].x + 70 * sign, y: 450)
        tilt = -12 * sign + 4 * CGFloat(sin(2 * .pi * t / 2.6))
        squash = 1.05
        stretch = RigBody.hangStretch
        root = rootUnder(hand: hand, grip: grip)
        hands[side] = .world(grip)
        handShapes[side] = .grip
        // The free arm hangs loose beside the body, a little forward.
        hands[1 - side] = .body(CGPoint(x: RigBody.shoulders[1 - side].x - 70 * sign, y: 1010))
        handShapes[1 - side] = .open
        dangle(sway: CGFloat(sin(2 * .pi * (t / 2.6 + 0.2))))
        grounded = false
    }

    mutating func hangTwo(_ i: RigInputs, t: Double) {
        let grips = i.grips.count >= 2 ? i.grips : [CGPoint(x: 222, y: 270), CGPoint(x: 802, y: 270)]
        let mid = CGPoint(x: (grips[0].x + grips[1].x) / 2, y: (grips[0].y + grips[1].y) / 2)
        tilt = 2.5 * CGFloat(sin(2 * .pi * t / 3.1))
        squash = 1.05
        stretch = RigBody.hangStretch
        // Hands wider than the shoulders' reach would allow straight: elbows bend out.
        root = rootUnder(hand: CGPoint(x: 512, y: 470), grip: mid)
        hands = grips.prefix(2).map { .world($0) }
        handShapes = [.grip, .grip]
        dangle(sway: CGFloat(sin(2 * .pi * (t / 3.1 + 0.25))))
        grounded = false
    }

    /// Legs hang loose, knees a little bent, toes toward the floor, trailing the sway.
    private mutating func dangle(sway: CGFloat = 0) {
        let s = 26 * sway
        feet = [.body(CGPoint(x: 404 + s, y: 1185)), .body(CGPoint(x: 620 + s * 0.7, y: 1170))]
        toes = [104 + 8 * sway, 76 + 8 * sway]
        lids = min(lids, 0.9)
    }

    /// Where the root goes so a body-frame `hand` lands on `grip` at the current turn.
    private func rootUnder(hand: CGPoint, grip: CGPoint) -> CGPoint {
        let m = rigBodyTransform(root: RigBody.root, tilt: tilt, squash: squash)
        let at = hand.applying(m)
        return CGPoint(x: RigBody.root.x + grip.x - at.x, y: RigBody.root.y + grip.y - at.y)
    }

    /// Hand over hand down `RigBody.rope`: each hand holds and rides up with the line (the frog
    /// is going down), lets go and reaches lower; the feet hug the line below.
    mutating func climb(t: Double) {
        let period = RigBody.climbPeriod, stroke = RigBody.climbStroke
        func hand(_ phase: Double) -> (CGPoint, Bool) {
            let p = (t / period + phase).truncatingRemainder(dividingBy: 1)
            let hold = 0.72
            if p < hold {
                return (CGPoint(x: RigBody.rope, y: 640 - stroke * CGFloat(p / hold)), true)
            }
            // Reaching down for the next hold, swung out from the line.
            let r = CGFloat((p - hold) / (1 - hold))
            return (CGPoint(x: RigBody.rope - 120 * sin(.pi * r), y: 640 - stroke + stroke * r), false)
        }
        let (a, aHolds) = hand(0), (b, bHolds) = hand(0.5)
        hands = [.body(a), .body(b)]
        handShapes = [aHolds ? .grip : .open, bHolds ? .grip : .open]
        tilt = 7
        root.y += 8 * CGFloat(sin(4 * .pi * t / period))
        stretch = 1.12
        // The feet alternate against the hands: the leg opposite the high hand is drawn up.
        let pa = (t / period).truncatingRemainder(dividingBy: 1)
        let up = CGFloat(0.5 + 0.5 * cos(2 * .pi * pa))
        feet = [.body(CGPoint(x: RigBody.rope - 150, y: 1150 - 170 * up)),
                .body(CGPoint(x: RigBody.rope - 40, y: 1150 - 170 * (1 - up)))]
        toes = [20, 40]
        grounded = false
    }

    mutating func reach(_ i: RigInputs, point: Bool) {
        let target = i.target ?? CGPoint(x: 960, y: 560)
        let side = target.x < 512 ? 0 : 1
        let sign: CGFloat = side == 1 ? 1 : -1
        tilt = 6 * sign
        headTilt = 4 * sign
        stretch = 1.08
        hands[side] = .world(target)
        handShapes[side] = point ? .point : .open
        eyes = lookToward(target)
    }

    mutating func tongueOut(_ i: RigInputs) {
        let target = i.target ?? CGPoint(x: 880, y: 640)
        tongue = 1
        mouth = 1
        tongueTarget = target
        headTilt = target.x < 512 ? -3 : 3
        eyes = lookToward(target)
    }

    private func lookToward(_ p: CGPoint) -> CGSize {
        let c = CGPoint(x: 512, y: 344)
        let d = hypot(p.x - c.x, p.y - c.y)
        guard d > 1 else { return .zero }
        return CGSize(width: (p.x - c.x) / d * 34, height: (p.y - c.y) / d * 34)
    }
}

// MARK: - Simulation

/// The frog's whole moving state. `advance(by:)` is a pure step over plain values: the same
/// inputs and steps give the same frog, so tests can drive it frame by frame.
struct RigState: Equatable {
    var inputs = RigInputs()
    /// Seconds since this state began.
    var t: Double = 0

    var root: Spring2
    var tilt: Spring
    var squash: Spring
    var headTilt: Spring
    var headLift: Spring
    var lids: Spring
    var mouth: Spring
    var tongue: Spring
    var throat: Spring
    var eyes: Spring2
    var look: Spring2
    var hands: [Spring2]
    var feet: [Spring2]
    var toes: [Spring]
    var stretch: Spring
    var eyeScale: Spring
    /// Where the hop is: seconds since it started, nil when not hopping.
    var hopTime: Double?
    var seenHop = 0
    var height: CGFloat = 0
    var heightV: CGFloat = 0
    var rng = RigRandom(state: 0xF206)
    var nextBlink: Double = 2.4
    var blinkStart: Double?
    var nextGlance: Double = 1.1
    var glance = CGSize.zero
    var current: RigTargets

    /// A frog already settled into `inputs` (no swing in), at time 0.
    init(_ inputs: RigInputs = RigInputs()) {
        self.inputs = inputs
        seenHop = inputs.hop
        let g = RigTargets.make(inputs, t: 0)
        current = g
        let body = rigBodyTransform(root: g.root, tilt: g.tilt, squash: g.squash)
        root = Spring2(g.root)
        tilt = Spring(x: g.tilt)
        squash = Spring(x: g.squash)
        headTilt = Spring(x: g.headTilt)
        headLift = Spring(x: g.headLift)
        lids = Spring(x: g.lids)
        mouth = Spring(x: g.mouth)
        tongue = Spring(x: g.tongue)
        throat = Spring(x: g.throat)
        eyes = Spring2(CGPoint(x: g.eyes.width, y: g.eyes.height))
        look = Spring2(CGPoint(x: inputs.look.width, y: inputs.look.height))
        hands = g.hands.map { Spring2($0.resolve { $0.applying(body) }) }
        feet = g.feet.map { Spring2($0.resolve { $0.applying(body) }) }
        toes = g.toes.map { Spring(x: $0) }
        stretch = Spring(x: g.stretch)
        eyeScale = Spring(x: g.eyeScale)
    }

    // Tunings: the body is firm with a little give, limbs looser and a beat late, a hanging
    // body swings slowly with little damping, lids and the tongue snap.
    static let bodyT = Spring.Tuning.hz(3.2, zeta: 0.62)
    static let swingT = Spring.Tuning.hz(0.9, zeta: 0.12)
    static let squashT = Spring.Tuning.hz(4.5, zeta: 0.38)
    static let headT = Spring.Tuning.hz(2.6, zeta: 0.5)
    static let limbT = Spring.Tuning.hz(2.4, zeta: 0.55)
    static let airT = Spring.Tuning.hz(5.5, zeta: 0.6)
    static let pinT = Spring.Tuning.hz(9, zeta: 0.9)
    static let snapT = Spring.Tuning.hz(9, zeta: 0.8)
    static let tongueT = Spring.Tuning.hz(7, zeta: 0.55)
    static let eyeT = Spring.Tuning.hz(7, zeta: 0.85)

    static let step = 1.0 / 240

    mutating func advance(by dt: Double) {
        guard dt > 0 else { return }
        var left = min(dt, 0.25)
        while left > 1e-9 {
            let h = min(Self.step, left)
            tick(CGFloat(h))
            left -= h
        }
    }

    private mutating func tick(_ h: CGFloat) {
        t += Double(h)
        if inputs.hop != seenHop {
            seenHop = inputs.hop
            if inputs.pose == .sit || inputs.pose == .asleep { hopTime = 0 }
        }
        var g = RigTargets.make(inputs, t: t)
        let hanging = !g.grounded
        // A hop overrides the sit: crouch, launch, fly, land.
        if var ht = hopTime {
            ht += Double(h)
            hopTime = ht < 1.0 ? ht : nil
            hop(&g, ht, h)
        } else {
            height = 0
            heightV = 0
        }
        current = g

        root.step(to: g.root, hanging ? Self.swingT : Self.bodyT, h)
        tilt.step(to: g.tilt, hanging ? Self.swingT : Self.bodyT, h)
        squash.step(to: g.squash, Self.squashT, h)
        headTilt.step(to: g.headTilt, Self.headT, h)
        headLift.step(to: g.headLift, Self.headT, h)
        mouth.step(to: g.mouth, Self.snapT, h)
        tongue.step(to: g.tongue, Self.tongueT, h)
        throat.step(to: g.throat, Self.headT, h)
        stretch.step(to: g.stretch, Self.bodyT, h)
        eyeScale.step(to: g.eyeScale, Self.eyeT, h)
        look.step(to: CGPoint(x: inputs.look.width, y: inputs.look.height), Self.eyeT, h)
        blinkAndGlance()
        eyes.step(to: CGPoint(x: g.eyes.width + glance.width, y: g.eyes.height + glance.height), Self.eyeT, h)
        lids.step(to: min(g.lids, blinkLid), Self.snapT, h)

        let body = bodyTransform
        for i in 0..<2 {
            let pinned: Bool = if case .world = g.hands[i] { true } else { false }
            hands[i].step(to: g.hands[i].resolve { $0.applying(body) }, pinned ? Self.pinT : Self.limbT, h)
            let planted: Bool = if case .world = g.feet[i] { true } else { false }
            feet[i].step(to: g.feet[i].resolve { $0.applying(body) }, planted ? Self.pinT : (hopTime != nil ? Self.airT : Self.limbT), h)
            toes[i].step(to: g.toes[i], Self.limbT, h)
        }
    }

    /// The hop's phases. Height is ballistic (gravity, not a spring) so the air time has weight;
    /// squash is a spring kicked at take-off and landing so it overshoots and settles.
    private mutating func hop(_ g: inout RigTargets, _ ht: Double, _ h: CGFloat) {
        let crouch = 0.13, air = 0.46
        let lift: CGFloat = 230
        let gravity = 8 * lift / CGFloat(air * air)
        if ht < crouch {
            g.squash = 0.8
            g.lids = 0.75
            g.hands = [.body(CGPoint(x: 330, y: 1004)), .body(CGPoint(x: 694, y: 1004))]
            g.headLift = 16
        } else if ht < crouch + air {
            if heightV == 0 && height == 0 {
                heightV = gravity * CGFloat(air) / 2
                squash.v += 1.4
            }
            heightV -= gravity * h
            height = max(height + heightV * h, 0)
            g.squash = heightV > 0 ? 1.12 : 1.04
            g.hands = [.body(CGPoint(x: 210, y: 640)), .body(CGPoint(x: 814, y: 640))]
            g.handShapes = [.open, .open]
            g.feet = [.body(CGPoint(x: 430, y: 1120)), .body(CGPoint(x: 594, y: 1120))]
            g.toes = [110, 70]
            g.headLift = -6
        } else {
            if height > 0 || heightV != 0 {
                height = 0
                heightV = 0
                squash.v -= 5.5
            }
        }
    }

    /// Irregular blinks (now and then a double) and small saccades between them.
    private mutating func blinkAndGlance() {
        if t >= nextBlink {
            blinkStart = t
            let double = rng.unit() < 0.2
            nextBlink = t + (double ? 0.32 : rng.range(2.2...6.5))
        }
        if t >= nextGlance {
            glance = CGSize(width: rng.range(-9...9), height: rng.range(-5...5))
            nextGlance = t + rng.range(0.5...2.6)
        }
    }

    /// The lid a blink asks for: down fast, up a little slower.
    var blinkLid: CGFloat {
        guard let s = blinkStart else { return 1 }
        let a = t - s
        if a < 0.06 { return CGFloat(1 - a / 0.06) }
        if a < 0.16 { return CGFloat((a - 0.06) / 0.1) }
        return 1
    }

    var bodyTransform: CGAffineTransform {
        rigBodyTransform(root: CGPoint(x: root.point.x, y: root.point.y - height), tilt: tilt.x, squash: squash.x + breath)
    }

    /// A breath on top of the body, slower and deeper asleep.
    var breath: CGFloat {
        switch inputs.pose {
        case .asleep: 0
        default: -0.009 * CGFloat(1 - cos(2 * .pi * t / 3.2))
        }
    }

    /// Mood overlays from FrogFace's own loops (the done hop, the waiting tilt, the sad sink),
    /// added after the springs so they keep their snap.
    var overlay: CGAffineTransform {
        guard inputs.pose == .sit, hopTime == nil else { return .identity }
        let m = FrogPose(mood: inputs.mood, t: t).body
        switch inputs.mood {
        case .done, .waiting, .sad:
            return m.matrix(about: RigBody.root)
        default:
            return .identity
        }
    }

    /// The skeleton as drawn now.
    var skeleton: RigSkeleton {
        let body = bodyTransform.concatenating(overlay)
        let lookPt = look.point
        // The head turns a little toward the look; its features move a little more (a round
        // head turning) and the eyes a little more again (they sit in front).
        // The head keeps its shape: it rides the squashed neck but takes no stretch and only
        // half a squash, so a launch stretches the body and legs, not the face.
        let sq = squash.x + breath
        let headSq = sq < 1 ? 1 - (1 - sq) * 0.5 : 1
        let neckAt = RigBody.neck.applying(bodyTransform)
        let headFrame = rigBodyTransform(root: RigBody.root, tilt: tilt.x, squash: headSq)
        let neckRest = RigBody.neck.applying(headFrame)
        let headBody = headFrame
            .concatenating(CGAffineTransform(translationX: neckAt.x - neckRest.x, y: neckAt.y - neckRest.y))
            .concatenating(overlay)
        let head = CGAffineTransform(translationX: RigBody.neck.x + lookPt.x * 0.18, y: RigBody.neck.y + headLift.x + lookPt.y * 0.12)
            .rotated(by: radians(Double(headTilt.x + lookPt.x * 0.06)))
            .translatedBy(x: -RigBody.neck.x, y: -RigBody.neck.y)
            .concatenating(headBody)
        var pupils = CGSize(width: eyes.point.x + lookPt.x, height: eyes.point.y + lookPt.y)
        let n = hypot(pupils.width, pupils.height)
        if n > 46 { pupils = CGSize(width: pupils.width / n * 46, height: pupils.height / n * 46) }

        let arm = RigBody.arm, leg = RigBody.leg
        var arms: [RigLimb] = []
        for i in 0..<2 {
            let sign: CGFloat = i == 0 ? -1 : 1
            let s = stretch.x
            let base = RigBody.shoulders[i].applying(body)
            // Elbows out and a little down.
            // Elbows out and a little down; hanging, out to the side (a bent hanging arm).
            let hangingArm = !current.grounded && current.handShapes[i] == .grip
            let pole = CGPoint(x: RigBody.shoulders[i].x + (hangingArm ? 400 : 260) * sign,
                               y: RigBody.shoulders[i].y + (hangingArm ? 40 : 160)).applying(body)
            let ik = TwoBoneIK(upper: arm.upper * s, lower: arm.lower * s, bend: 25...180)
            let sol = ik.solve(base: base, target: hands[i].point, pole: pole)
            arms.append(RigLimb(base: base, mid: sol.mid, end: sol.end, bone: arm))
        }
        var legs: [RigLimb] = []
        for i in 0..<2 {
            let sign: CGFloat = i == 0 ? -1 : 1
            let base = RigBody.hips[i].applying(body)
            // Knees out and up, a frog's folded leg.
            let pole = CGPoint(x: RigBody.hips[i].x + 300 * sign, y: RigBody.hips[i].y - 200).applying(body)
            let ik = TwoBoneIK(upper: leg.upper, lower: leg.lower, bend: 18...180)
            let sol = ik.solve(base: base, target: feet[i].point, pole: pole)
            legs.append(RigLimb(base: base, mid: sol.mid, end: sol.end, bone: leg))
        }
        let rot = atan2(body.b, body.a)
        let tongueFrom = RigBody.mouth.applying(head)
        let tongueTo = current.tongueTarget ?? CGPoint(x: tongueFrom.x + 200, y: tongueFrom.y)
        let ext = max(min(tongue.x, 1.1), 0)
        return RigSkeleton(
            body: body, head: head,
            face: CGSize(width: lookPt.x * 0.12, height: lookPt.y * 0.08),
            pupils: pupils, eyeScale: eyeScale.x,
            lids: min(max(lids.x, 0), 1),
            mouth: min(max(mouth.x, 0), 1),
            tongue: ext > 0.02 ? (tongueFrom, CGPoint(x: tongueFrom.x + (tongueTo.x - tongueFrom.x) * ext,
                                                     y: tongueFrom.y + (tongueTo.y - tongueFrom.y) * ext)) : nil,
            throat: max(throat.x, 0), frown: current.frown,
            arms: arms, legs: legs,
            hands: current.handShapes,
            toes: toes.map { $0.x + CGFloat(degrees(rot)) },
            shadow: current.grounded ? RigShadow(x: root.point.x, width: 330 * max(0.4, 1 - height / 500),
                                                 alpha: 0.2 * max(0.25, 1 - height / 400)) : nil)
    }
}

/// One arm or leg, solved.
struct RigLimb: Equatable {
    var base: CGPoint
    var mid: CGPoint
    var end: CGPoint
    var bone: RigBody.Bone
}

struct RigShadow: Equatable {
    var x: CGFloat
    var width: CGFloat
    var alpha: CGFloat
}

/// Everything the view needs to draw one frame, in rig space.
struct RigSkeleton: Equatable {
    var body: CGAffineTransform
    /// The mark's grid → rig space, for the head.
    var head: CGAffineTransform
    /// Extra shift for the face's features (mouth, spots) inside the head.
    var face: CGSize
    var pupils: CGSize
    var eyeScale: CGFloat
    var lids: CGFloat
    var mouth: CGFloat
    var tongue: (from: CGPoint, to: CGPoint)?
    var throat: CGFloat
    var frown: Bool
    var arms: [RigLimb]
    var legs: [RigLimb]
    var hands: [HandShape]
    var toes: [CGFloat]
    var shadow: RigShadow?

    static func == (a: RigSkeleton, b: RigSkeleton) -> Bool {
        a.body == b.body && a.head == b.head && a.face == b.face && a.pupils == b.pupils
            && a.eyeScale == b.eyeScale && a.lids == b.lids && a.mouth == b.mouth
            && a.tongue?.from == b.tongue?.from && a.tongue?.to == b.tongue?.to
            && a.throat == b.throat && a.frown == b.frown && a.arms == b.arms && a.legs == b.legs
            && a.hands == b.hands && a.toes == b.toes && a.shadow == b.shadow
    }
}
