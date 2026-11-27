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
                section("Poses", FrogRigSheet.poses.map { ($0.name, $0.inputs) })
                section("Moods", FrogRigSheet.moods.map { ($0.name, $0.inputs) })
            }
            .padding(24)
        }
        .background(Color(white: 0.11))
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

#Preview("Frog rig") {
    FrogRigGallery().frame(width: 900, height: 700)
}
#endif
