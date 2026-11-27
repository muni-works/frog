import SwiftUI

#if DEBUG
/// Every pose and mood of the rigged frog, live, plus the still pose sheet the tests render.
/// Debug builds only: the release app ships no gallery.
struct FrogRigGallery: View {
    @State private var size: CGFloat = 90
    @State private var hop = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                HStack {
                    Slider(value: $size, in: 30...180) { Text("size") }
                    Button("hop") { hop += 1 }
                }
                motion
                section("Poses", FrogRigSheet.poses.map { ($0.name, $0.inputs) })
                section("Moods", FrogRigSheet.moods.map { ($0.name, $0.inputs) })
            }
            .padding(24)
        }
        .background(Color(white: 0.11))
    }

    /// The transitions on a loop, to judge the springs: sit → hang two → hang one (sway) →
    /// sit → hop (crouch, launch, air, land) → point → sit, blinking throughout.
    @State private var beat = 0
    private static let script: [(String, RigPose, Bool, Double)] = [
        ("sit", .sit, false, 1.6), ("hang two", .hangTwo, false, 2.6), ("hang one", .hangOne, false, 3.2),
        ("sit", .sit, false, 1.4), ("hop", .sit, true, 1.6), ("point", .point, false, 1.8)
    ]

    private var motion: some View {
        let step = Self.script[beat % Self.script.count]
        let hops = Self.script.prefix(beat % Self.script.count + 1).filter(\.2).count + beat / Self.script.count
        let grips: [CGPoint] = switch step.1 {
        case .hangOne: [CGPoint(x: 800, y: 380)]
        case .hangTwo: [CGPoint(x: 300, y: 400), CGPoint(x: 724, y: 400)]
        default: []
        }
        return VStack(alignment: .leading, spacing: 8) {
            Text("Motion: \(step.0)").font(.headline).foregroundStyle(.secondary)
            FrogRig(mood: .idle, pose: step.1,
                    grips: grips.map { FrogRig.point($0, size: size * 1.4) },
                    target: step.1 == .point ? FrogRig.point(CGPoint(x: 1000, y: 420), size: size * 1.4) : nil,
                    size: size * 1.4, hop: hop + hops)
                .padding(size * 0.8)
        }
        .task(id: beat) {
            try? await Task.sleep(for: .seconds(step.3))
            beat += 1
        }
    }

    private func section(_ title: String, _ items: [(String, RigInputs)]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline).foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: size * 2.2))], spacing: size) {
                ForEach(items, id: \.0) { name, i in
                    VStack(spacing: size * 0.4) {
                        FrogRig(mood: i.mood, pose: i.pose,
                                grips: i.grips.map { FrogRig.point($0, size: size) },
                                target: i.target.map { FrogRig.point($0, size: size) },
                                size: size, hop: hop)
                        Text(name).font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.top, size * 0.6)
                }
            }
        }
    }
}

/// A still sheet of every pose, mood and jump phase at one size, each frog simulated from
/// rest for a fixed time, so the sheet is the same every render.
struct FrogRigSheet: View {
    var size: CGFloat

    struct Cell {
        var name: String
        var inputs: RigInputs
        /// Seconds simulated before the still (after a hop when `hop` is set).
        var at: Double = 1.6
        var hop = false
    }

    static let poses: [Cell] = [
        Cell(name: "sit", inputs: RigInputs()),
        Cell(name: "hang one", inputs: RigInputs(pose: .hangOne, grips: [CGPoint(x: 800, y: 250)])),
        Cell(name: "hang two", inputs: RigInputs(pose: .hangTwo, grips: [CGPoint(x: 222, y: 270), CGPoint(x: 802, y: 270)])),
        Cell(name: "climb", inputs: RigInputs(pose: .climb), at: 1.0),
        Cell(name: "reach", inputs: RigInputs(pose: .reach, target: CGPoint(x: 980, y: 560))),
        Cell(name: "point", inputs: RigInputs(pose: .point, target: CGPoint(x: 1000, y: 420))),
        Cell(name: "tongue", inputs: RigInputs(pose: .tongue, target: CGPoint(x: 920, y: 700))),
        Cell(name: "asleep", inputs: RigInputs(pose: .asleep)),
        Cell(name: "crouch", inputs: RigInputs(), at: 0.1, hop: true),
        Cell(name: "launch", inputs: RigInputs(), at: 0.24, hop: true),
        Cell(name: "air", inputs: RigInputs(), at: 0.38, hop: true),
        Cell(name: "land", inputs: RigInputs(), at: 0.62, hop: true)
    ]

    static let moods: [Cell] = [FrogMood.idle, .reading, .thinking, .working, .done, .waiting, .sad].map {
        Cell(name: "\($0)", inputs: RigInputs(mood: $0), at: $0 == .done ? 2.4 : 1.6)
    }

    static func skeleton(_ c: Cell) -> RigSkeleton {
        var s = RigState(c.inputs)
        if c.hop {
            run(&s, 0.5)
            s.inputs.hop += 1
        }
        run(&s, c.at)
        return s.skeleton
    }

    /// Steps in display frames: `advance` caps one call at a quarter second.
    private static func run(_ s: inout RigState, _ seconds: Double) {
        for _ in 0..<Int((seconds * 60).rounded()) { s.advance(by: 1.0 / 60) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: size * 0.5) {
            row(Self.poses)
            row(Self.moods)
        }
        .padding(size * 0.9)
        .background(Color(white: 0.11))
    }

    private func row(_ cells: [Cell]) -> some View {
        HStack(alignment: .bottom, spacing: size * 0.7) {
            ForEach(cells.indices, id: \.self) { i in
                VStack(spacing: size * 0.45) {
                    ZStack {
                        props(cells[i])
                        RigCanvas(skeleton: Self.skeleton(cells[i])).frame(width: size * 3, height: size * 3)
                    }
                    .frame(width: size, height: size)
                    .padding(.top, size * 0.5)
                    Text(cells[i].name).font(.system(size: max(9, size * 0.14))).foregroundStyle(Color(white: 0.6))
                }
            }
        }
    }

    /// What the frog holds or aims at: a ledge for a grip, the line for a climb, a dot for a target.
    @ViewBuilder private func props(_ c: Cell) -> some View {
        let k = size / FrogRig.box.width
        Canvas { ctx, sz in
            ctx.translateBy(x: sz.width / 3, y: sz.height / 3)
            for g in c.inputs.grips {
                let p = FrogRig.point(g, size: size)
                ctx.fill(Path(roundedRect: CGRect(x: p.x - 60 * k, y: p.y - 8 * k, width: 120 * k, height: 26 * k),
                              cornerRadius: 6 * k), with: .color(Color(white: 0.45)))
            }
            if c.inputs.pose == .climb {
                let x = FrogRig.point(CGPoint(x: RigBody.rope, y: 0), size: size).x
                ctx.fill(Path(CGRect(x: x - 5 * k, y: -size * 0.4, width: 10 * k, height: size * 1.8)),
                         with: .color(Color(white: 0.45)))
            }
            if let t = c.inputs.target {
                let p = FrogRig.point(t, size: size)
                ctx.fill(Path(ellipseIn: CGRect(x: p.x - 14 * k, y: p.y - 14 * k, width: 28 * k, height: 28 * k)),
                         with: .color(Color.orange.opacity(0.8)))
            }
        }
        .frame(width: size * 3, height: size * 3)
    }
}

/// Hang one and hang two at menu-bar size under a notch-shaped black cutout, drawn over the
/// frog so nothing shows inside the notch: the hands grip its bottom edge and corner.
struct FrogRigNotchSheet: View {
    /// Points per frog `size`: the sitting box. A hanging frog is about 1.15 boxes tall.
    var sizes: [CGFloat] = [24, 30, 37, 120]

    var body: some View {
        HStack(alignment: .top, spacing: 40) {
            ForEach(sizes, id: \.self) { size in
                VStack(spacing: 10) {
                    HStack(alignment: .top, spacing: size * 0.6) {
                        cell(size, pose: .hangOne)
                        cell(size, pose: .hangTwo)
                    }
                    Text("\(Int(size)) pt").font(.system(size: 10)).foregroundStyle(Color(white: 0.6))
                }
            }
        }
        .padding(30)
        .background(Color(white: 0.92))
    }

    /// A menu bar strip with the notch; the frog hangs from its bottom edge.
    private func cell(_ size: CGFloat, pose: RigPose) -> some View {
        let notchW = size * 2.2, notchH = size * 0.42
        // The notch's bottom edge in the frog's view space: the frog's box top sits at the edge.
        let edgeY: CGFloat = size * 0.02
        let grips: [CGPoint] = pose == .hangOne
            ? [CGPoint(x: size * 0.9, y: edgeY + size * 0.04)]
            : [CGPoint(x: size * 0.15, y: edgeY), CGPoint(x: size * 0.85, y: edgeY)]
        var s = RigState(RigInputs(pose: pose, grips: grips.map { FrogRig.grid($0, size: size) }))
        for _ in 0..<96 { s.advance(by: 1.0 / 60) }
        let sk = s.skeleton
        return ZStack(alignment: .top) {
            Rectangle().fill(Color(white: 0.86)).frame(height: notchH)
            RigCanvas(skeleton: sk)
                .frame(width: size * 3, height: size * 3)
                .frame(width: size, height: size)
                .offset(y: notchH)
                .frame(width: notchW, height: size * 1.6, alignment: .top)
                .clipped()
            UnevenRoundedRectangle(bottomLeadingRadius: notchH * 0.45, bottomTrailingRadius: notchH * 0.45)
                .fill(.black)
                .frame(width: pose == .hangOne ? size * 1.1 : notchW * 0.9, height: notchH)
                // Hang one holds the notch's left corner from beside it, head clear of it.
                .offset(x: pose == .hangOne ? size * 0.55 + size * 0.15 : 0)
        }
        .frame(width: notchW, height: size * 1.6, alignment: .top)
    }
}

#Preview("Frog rig") {
    FrogRigGallery().frame(width: 900, height: 700)
}
#endif
