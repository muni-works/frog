import SwiftUI

// The rigged frog: the app mark's head on a body with arms, legs, lids and a tongue, for the
// pet. Same head, eyes, glints, spots, smile and colours as `FrogFace`; the rest is drawn to
// match (flat fills, round joins, no outlines).
//
// Swapping it in for FrogFace:
//
//     FrogFace(mood: m, size: s, hop: h, animating: a, look: l)
//     FrogRig(mood: m, size: s, hop: h, animating: a, look: l)          // sits, same inputs
//     FrogRig(mood: m, pose: .hangOne, grips: [p], size: s, ...)        // the rest of the rig
//
// - `size` is the side of the square the sitting frog fills (`FrogRig.box`, bump tops to
//   toes), like FrogFace's. The frog may draw outside it (hanging arms, a reach, the tongue):
//   nothing is clipped up to one `size` beyond each edge.
// - `look` is FrogFace's: a pupil offset in grid units (about 40 of room); the head turns a
//   little with it and the eyes sit a few units in front of the head.
// - `grips` and `target` are points in the view's own coordinates (points, origin top left
//   of the `size` square), so the host can pass the notch corner or a pad's centre as it
//   lays them out. `FrogRig.grid(_:size:)` and `point(_:size:)` convert.
// - `pose` moves between poses with springs; `hop` bumps make it jump from sitting.
//
// It ticks only while animating, on screen, in a visible window and without Reduce Motion
// (then it holds the pose's still frame), at most 60 times a second.

struct FrogRig: View {
    var mood: FrogMood
    var pose: RigPose = .sit
    var grips: [CGPoint] = []
    var target: CGPoint?
    var size: CGFloat = 64
    var hop: Int = 0
    var animating = true
    var look: CGSize = .zero

    /// The sitting frog's square on the mark's grid: the eye bumps' tops to the toes, centred.
    static let box = CGRect(x: 112, y: 222, width: 800, height: 800)

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var driver = RigDriver()
    @State private var onScreen = false
    @State private var windowVisible = true

    private var paused: Bool { reduceMotion || !animating || !onScreen || !windowVisible }

    var body: some View {
        let inputs = RigInputs(mood: mood, pose: pose, look: look,
                               grips: grips.map { Self.grid($0, size: size) },
                               target: target.map { Self.grid($0, size: size) }, hop: hop)
        TimelineView(.animation(minimumInterval: 1 / 60, paused: paused)) { timeline in
            let skeleton = driver.frame(inputs, at: timeline.date, still: reduceMotion || !animating)
            RigCanvas(skeleton: skeleton)
                .frame(width: size * 3, height: size * 3)
        }
        .frame(width: size, height: size)
        .onAppear { onScreen = true }
        .onDisappear { onScreen = false }
        #if os(macOS)
        .background(RigWindowVisibility(visible: $windowVisible))
        #endif
        .accessibilityHidden(true)
    }

    /// A point in the view (points) on the mark's grid.
    static func grid(_ p: CGPoint, size: CGFloat) -> CGPoint {
        let k = box.width / size
        return CGPoint(x: box.minX + p.x * k, y: box.minY + p.y * k)
    }

    /// A grid point in the view (points).
    static func point(_ g: CGPoint, size: CGFloat) -> CGPoint {
        let k = size / box.width
        return CGPoint(x: (g.x - box.minX) * k, y: (g.y - box.minY) * k)
    }
}

/// Holds the simulation between frames. A class, so a frame can advance it without a state
/// write (which would redraw again); the view only reads what it returns.
@MainActor
final class RigDriver {
    private(set) var state = RigState()
    private var last: Date?
    private var started = false

    /// The skeleton at `date`. `still` (Reduce Motion, not animating) holds the pose's settled
    /// frame and steps nothing, so nothing moves however often it is asked.
    func frame(_ inputs: RigInputs, at date: Date, still: Bool) -> RigSkeleton {
        if still {
            last = nil
            if state.inputs != inputs || !started || state.t != 0 {
                var s = RigState(inputs)
                s.inputs = inputs
                state = s
                started = true
            }
            return state.skeleton
        }
        if !started {
            state = RigState(inputs)
            started = true
        }
        state.inputs = inputs
        if let last { state.advance(by: date.timeIntervalSince(last)) }
        last = date
        return state.skeleton
    }
}

// MARK: - Drawing

/// One frame of the rig, painted in one pass from back to front: shadow, legs, trunk, feet,
/// arms, head, face. The canvas is three `size`s wide with the frog's box in the middle.
struct RigCanvas: View {
    var skeleton: RigSkeleton

    var body: some View {
        Canvas { ctx, size in
            let k = size.width / 3 / FrogRig.box.width
            ctx.translateBy(x: size.width / 3, y: size.height / 3)
            ctx.scaleBy(x: k, y: k)
            ctx.translateBy(x: -FrogRig.box.minX, y: -FrogRig.box.minY)
            RigPainter.paint(skeleton, in: &ctx)
        }
    }
}

enum RigPainter {
    static let skin = FrogMark.skin
    static let spot = FrogMark.spot
    static let ink = FrogMark.ink
    static let paper = FrogMark.paper
    /// A paler green for the belly and throat, and the tongue's pink.
    static let belly = Color(.sRGB, red: 0x9b / 255.0, green: 0xec / 255.0, blue: 0xa2 / 255.0)
    static let tongue = Color(.sRGB, red: 0xf2 / 255.0, green: 0x6d / 255.0, blue: 0x86 / 255.0)
    static let mouthInside = Color(.sRGB, red: 0x7a / 255.0, green: 0x22 / 255.0, blue: 0x34 / 255.0)

    static func paint(_ s: RigSkeleton, in ctx: inout GraphicsContext) {
        if let shadow = s.shadow {
            let r = CGRect(x: shadow.x - shadow.width / 2, y: RigBody.ground - 18, width: shadow.width, height: 40)
            ctx.fill(Path(ellipseIn: r), with: .color(ink.opacity(Double(shadow.alpha))))
        }

        // Legs (thigh and shin) sit behind the trunk; one fill, so the knee has no seam.
        var legs = Path()
        for l in s.legs { legs.addPath(limb(l)) }
        ctx.fill(legs, with: .color(skin))
        // A darker crease where each thigh folds against the shin.
        for l in s.legs {
            ctx.fill(capsule(l.mid, l.end, l.bone.radii.1 * 0.55, l.bone.radii.2 * 0.5), with: .color(spot.opacity(0.55)))
        }

        let trunk = Path(ellipseIn: RigBody.trunk).applying(s.body)
        ctx.fill(trunk, with: .color(skin))
        var bellyCtx = ctx
        bellyCtx.clip(to: trunk)
        bellyCtx.fill(Path(ellipseIn: RigBody.belly).applying(s.body), with: .color(belly))

        // Feet in front of the trunk, each fused to its ankle.
        var feet = Path()
        for (i, l) in s.legs.enumerated() { feet.addPath(foot(at: l.end, toes: s.toes[i], radius: l.bone.radii.2)) }
        shadowed(feet, on: trunk, in: &ctx)
        ctx.fill(feet, with: .color(skin))

        // Arms over the trunk, under the head (the shoulders tuck beneath it).
        var arms = Path()
        for (i, a) in s.arms.enumerated() {
            arms.addPath(limb(a))
            arms.addPath(hand(a, shape: s.hands[i]))
        }
        shadowed(arms, on: trunk, in: &ctx)
        ctx.fill(arms, with: .color(skin))

        paintHead(s, in: &ctx)
    }

    /// A soft spot-green occlusion under a part that crosses the trunk, so a limb in front of
    /// the body reads without an outline.
    private static func shadowed(_ part: Path, on trunk: Path, in ctx: inout GraphicsContext) {
        var c = ctx
        c.clip(to: trunk)
        c.translateBy(x: 0, y: 14)
        c.fill(part, with: .color(spot.opacity(0.6)))
    }

    private static func paintHead(_ s: RigSkeleton, in ctx: inout GraphicsContext) {
        var head = ctx
        head.concatenate(s.head)
        let silhouette = FrogMark.silhouette
        head.fill(silhouette, with: .color(skin))

        var skinCtx = head
        skinCtx.clip(to: silhouette)
        var face = skinCtx
        face.translateBy(x: s.face.width, y: s.face.height)
        face.fill(FrogMark.spots, with: .color(spot))
        // The throat swells under the smile.
        if s.throat > 0.01 {
            let w = 120 + 40 * s.throat, h = 30 + 46 * s.throat
            face.fill(Path(ellipseIn: CGRect(x: 512 - w / 2, y: 760 - h * 0.35, width: w, height: h)),
                      with: .color(belly.opacity(0.85)))
        }
        // A wet highlight up on the brow.
        var wet = skinCtx
        wet.concatenate(CGAffineTransform(translationX: 410, y: 446).rotated(by: -0.32))
        wet.fill(Path(ellipseIn: CGRect(x: -82, y: -20, width: 164, height: 40)), with: .color(paper.opacity(0.2)))
        wet.fill(Path(ellipseIn: CGRect(x: 104, y: -14, width: 30, height: 22)), with: .color(paper.opacity(0.2)))

        paintEyes(s, in: &head)
        paintMouth(s, in: &face)
        if let t = s.tongue { paintTongue(t, in: &ctx) }
    }

    private static func paintEyes(_ s: RigSkeleton, in head: inout GraphicsContext) {
        for c in FrogMark.pupils {
            // The eyes sit in front of the head: a few units more of the look than the face.
            let at = CGPoint(x: c.x + s.face.width * 0.5, y: c.y + s.face.height * 0.5)
            let bump = FrogMark.circle(CGPoint(x: at.x, y: 352 + s.face.height * 0.5), 120)
            var eye = head
            eye.clip(to: bump)
            let p = CGPoint(x: at.x + s.pupils.width, y: at.y + s.pupils.height)
            let r = FrogMark.pupil * s.eyeScale
            eye.fill(FrogMark.circle(p, r), with: .color(ink))
            var glints = eye
            glints.concatenate(CGAffineTransform(translationX: p.x, y: p.y).scaledBy(x: s.eyeScale, y: s.eyeScale)
                .translatedBy(x: -p.x, y: -p.y))
            glints.fill(FrogMark.glints(p), with: .color(paper))
            // The lid comes down from above the pupil, its edge a gentle curve; shut, it leaves
            // a closed-eye line.
            let closed = 1 - s.lids
            guard closed > 0.02 else { continue }
            let top = at.y - 130, low = at.y + 78
            let edge = top + (low - top) * closed
            var lid = Path()
            lid.move(to: CGPoint(x: at.x - 140, y: top))
            lid.addLine(to: CGPoint(x: at.x + 140, y: top))
            lid.addLine(to: CGPoint(x: at.x + 140, y: edge - 10))
            lid.addQuadCurve(to: CGPoint(x: at.x - 140, y: edge - 10), control: CGPoint(x: at.x, y: edge + 26))
            lid.closeSubpath()
            eye.fill(lid, with: .color(skin))
            var line = Path()
            line.move(to: CGPoint(x: at.x - 74, y: edge - 2))
            line.addQuadCurve(to: CGPoint(x: at.x + 74, y: edge - 2), control: CGPoint(x: at.x, y: edge + 22))
            let width: CGFloat = closed > 0.9 ? 22 : 12
            eye.stroke(line, with: .color(closed > 0.9 ? ink : spot), style: StrokeStyle(lineWidth: width, lineCap: .round))
        }
    }

    private static func paintMouth(_ s: RigSkeleton, in face: inout GraphicsContext) {
        if s.mouth > 0.05 {
            // Open: the smile's ends hold, the middle drops into a dark mouth.
            var m = Path()
            m.move(to: CGPoint(x: 420, y: 572))
            m.addQuadCurve(to: CGPoint(x: 604, y: 572), control: CGPoint(x: 512, y: 600))
            m.addQuadCurve(to: CGPoint(x: 420, y: 572), control: CGPoint(x: 512, y: 600 + 110 * s.mouth))
            m.closeSubpath()
            face.fill(m, with: .color(mouthInside))
            face.stroke(m, with: .color(ink), style: StrokeStyle(lineWidth: 26, lineCap: .round, lineJoin: .round))
            return
        }
        var mouth = face
        if s.frown { mouth.concatenate(FrogMark.frown) }
        mouth.fill(FrogMark.mouth, with: .color(ink))
    }

    private static func paintTongue(_ t: (from: CGPoint, to: CGPoint), in ctx: inout GraphicsContext) {
        let tip = 34.0
        let path = capsule(t.from, t.to, 18, 18)
        ctx.fill(path, with: .color(tongue))
        ctx.fill(FrogMark.circle(t.to, tip), with: .color(tongue))
        ctx.fill(FrogMark.circle(CGPoint(x: t.to.x - 8, y: t.to.y - 10), 9), with: .color(paper.opacity(0.35)))
    }

    // MARK: Shapes

    /// A limb as two tapered capsules: base to middle joint, middle joint to end.
    static func limb(_ l: RigLimb) -> Path {
        var p = capsule(l.base, l.mid, l.bone.radii.0, l.bone.radii.1)
        p.addPath(capsule(l.mid, l.end, l.bone.radii.1, l.bone.radii.2))
        return p
    }

    /// Two circles and the band tangent to both, as one closed outline (any angle, no gap).
    static func capsule(_ a: CGPoint, _ b: CGPoint, _ ra: CGFloat, _ rb: CGFloat) -> Path {
        let dx = b.x - a.x, dy = b.y - a.y
        let d = hypot(dx, dy)
        var p = Path()
        guard d > abs(ra - rb) + 0.5 else {
            p.addPath(FrogMark.circle(ra > rb ? a : b, max(ra, rb)))
            return p
        }
        let base = atan2(dy, dx)
        let off = acos((ra - rb) / d)
        p.addArc(center: a, radius: ra, startAngle: .radians(base + off), endAngle: .radians(base - off + 2 * .pi), clockwise: false)
        p.addArc(center: b, radius: rb, startAngle: .radians(base - off), endAngle: .radians(base + off), clockwise: false)
        p.closeSubpath()
        return p
    }

    /// A hand at the end of the forearm, by shape.
    static func hand(_ a: RigLimb, shape: HandShape) -> Path {
        let dir = atan2(a.end.y - a.mid.y, a.end.x - a.mid.x)
        let palm: CGFloat = 30
        var p = FrogMark.circle(a.end, palm)
        func finger(_ angle: CGFloat, _ len: CGFloat, _ r: CGFloat = 11, pad: CGFloat = 16) {
            let tip = CGPoint(x: a.end.x + len * cos(angle), y: a.end.y + len * sin(angle))
            p.addPath(capsule(a.end, tip, r + 4, r))
            p.addPath(FrogMark.circle(tip, pad))
        }
        switch shape {
        case .open:
            for f in [-0.55, 0.0, 0.55] { finger(dir + f, 56) }
        case .flat:
            // Pads on the ground: fanned along the floor, whichever way the arm comes in.
            let down = CGFloat.pi / 2
            for f in [-0.85, 0.0, 0.85] { finger(down + f, 46) }
        case .grip:
            // Curled over an edge: the palm hangs just under the lip and three fingers reach up
            // and over it, toe-pad dots resting on top.
            let up = -CGFloat.pi / 2
            for (i, f) in [-0.42, 0.0, 0.42].enumerated() {
                let knuckle = CGPoint(x: a.end.x + 30 * f * 2.2, y: a.end.y - 30)
                p.addPath(capsule(a.end, knuckle, 18, 15))
                let tip = CGPoint(x: knuckle.x + 16 * cos(up + CGFloat(f)), y: knuckle.y - 22 + (i == 1 ? -4 : 0))
                p.addPath(capsule(knuckle, tip, 15, 13))
                p.addPath(FrogMark.circle(tip, 17))
            }
        case .point:
            finger(dir, 76, 11, pad: 15)
            for f in [-0.9, 0.9] { finger(dir + f, 22, 11, pad: 14) }
        }
        return p
    }

    /// A webbed foot: three splayed toes with round pads, the web between them.
    static func foot(at ankle: CGPoint, toes: CGFloat, radius: CGFloat) -> Path {
        let dir = radians(Double(toes))
        var p = FrogMark.circle(ankle, radius + 6)
        var tips: [CGPoint] = []
        for f in [-0.55, 0.0, 0.55] {
            let a = dir + CGFloat(f)
            let len: CGFloat = f == 0 ? 84 : 72
            let tip = CGPoint(x: ankle.x + len * cos(a), y: ankle.y + len * sin(a))
            tips.append(tip)
            p.addPath(capsule(ankle, tip, 16, 10))
            p.addPath(FrogMark.circle(tip, 16))
        }
        // The web: dips between each pair of toes.
        var web = Path()
        web.move(to: ankle)
        web.addLine(to: tips[0])
        for i in 1..<tips.count {
            let mid = CGPoint(x: (tips[i - 1].x + tips[i].x) / 2, y: (tips[i - 1].y + tips[i].y) / 2)
            let dip = CGPoint(x: mid.x + (ankle.x - mid.x) * 0.3, y: mid.y + (ankle.y - mid.y) * 0.3)
            web.addQuadCurve(to: tips[i], control: dip)
        }
        web.closeSubpath()
        p.addPath(web)
        return p
    }
}

#if os(macOS)
/// Reports whether the hosting window is visible (FrogFace keeps its own copy private).
private struct RigWindowVisibility: NSViewRepresentable {
    @Binding var visible: Bool

    func makeNSView(context: Context) -> Probe { Probe(visible: $visible) }
    func updateNSView(_ view: Probe, context: Context) { view.visible = $visible }

    final class Probe: NSView {
        var visible: Binding<Bool>
        private var observer: NSObjectProtocol?

        init(visible: Binding<Bool>) {
            self.visible = visible
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { fatalError() }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            guard let window else { return }
            observer = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.report() }
            }
            report()
        }

        private func report() {
            let now = window?.occlusionState.contains(.visible) ?? false
            if visible.wrappedValue != now { visible.wrappedValue = now }
        }

        isolated deinit {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }
    }
}
#endif
