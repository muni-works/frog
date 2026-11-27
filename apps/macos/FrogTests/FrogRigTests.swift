import SwiftUI
import XCTest
@testable import Frog

/// The rigged pet frog (FrogKit/UI/Basics/FrogRig*.swift): IK, poses, springs, the still frame
/// under Reduce Motion, the cost of a frame, and the pose sheet.
@MainActor
final class FrogRigTests: XCTestCase {
    private func dist(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }

    func testIKReachesAReachablePoint() {
        let ik = TwoBoneIK(upper: 100, lower: 80)
        let base = CGPoint(x: 0, y: 0), target = CGPoint(x: 120, y: 60)
        let s = ik.solve(base: base, target: target, pole: CGPoint(x: 0, y: 200))
        XCTAssertEqual(dist(s.end, target), 0, accuracy: 0.01)
        XCTAssertEqual(dist(base, s.mid), 100, accuracy: 0.01)
        XCTAssertEqual(dist(s.mid, s.end), 80, accuracy: 0.01)
        // Bent toward the pole (below the base→target line).
        let cross = target.x * s.mid.y - target.y * s.mid.x
        XCTAssertGreaterThan(cross, 0)
    }

    func testIKClampsAnUnreachablePoint() {
        let ik = TwoBoneIK(upper: 100, lower: 80)
        let s = ik.solve(base: .zero, target: CGPoint(x: 500, y: 0), pole: CGPoint(x: 0, y: 100))
        XCTAssertEqual(s.end.x, 180, accuracy: 0.01)
        XCTAssertEqual(s.end.y, 0, accuracy: 0.01)
    }

    func testIKRespectsJointLimits() {
        // The elbow can't fold tighter than 60°: a target at the base stays that far out.
        let ik = TwoBoneIK(upper: 100, lower: 100, bend: 60...180)
        let s = ik.solve(base: .zero, target: CGPoint(x: 1, y: 0), pole: CGPoint(x: 0, y: 100))
        XCTAssertEqual(dist(.zero, s.end), 100, accuracy: 0.5)
        // The upper bone can't swing past its range (0°...45° here).
        let limited = TwoBoneIK(upper: 100, lower: 100, swing: 0...45)
        let r = limited.solve(base: .zero, target: CGPoint(x: -150, y: 0), pole: CGPoint(x: 0, y: -100))
        let angle = atan2(r.mid.y, r.mid.x) * 180 / .pi
        XCTAssertGreaterThanOrEqual(angle, -0.01)
        XCTAssertLessThanOrEqual(angle, 45.01)
        let inner = 180 - abs(atan2(r.end.y - r.mid.y, r.end.x - r.mid.x) - atan2(r.mid.y, r.mid.x)) * 180 / .pi
        XCTAssertGreaterThanOrEqual(inner, 19.9)
    }

    func testPoseInterpolation() {
        let a = RigTargets.make(RigInputs(), t: 0)
        let b = RigTargets.make(RigInputs(pose: .asleep), t: 0)
        XCTAssertEqual(a.mix(b, 0), a.mix(a, 0))
        let half = a.mix(b, 0.5)
        XCTAssertEqual(half.lids, (a.lids + b.lids) / 2, accuracy: 1e-6)
        XCTAssertEqual(half.headLift, (a.headLift + b.headLift) / 2, accuracy: 1e-6)
        XCTAssertEqual(a.mix(b, 1).lids, b.lids)
    }

    func testSpringSettlesAndIsDeterministic() {
        var s = Spring(x: 0)
        for _ in 0..<480 { s.step(to: 1, RigState.bodyT, 1.0 / 240) }
        XCTAssertEqual(s.x, 1, accuracy: 0.01)
        XCTAssertEqual(s.v, 0, accuracy: 0.05)

        func run() -> RigSkeleton {
            var r = RigState(RigInputs())
            r.inputs.pose = .hangOne
            for _ in 0..<120 { r.advance(by: 1.0 / 60) }
            r.inputs.hop += 1
            r.inputs.pose = .sit
            for _ in 0..<90 { r.advance(by: 1.0 / 60) }
            return r.skeleton
        }
        XCTAssertEqual(run(), run())
    }

    func testHangingHandHoldsTheGrip() {
        let grip = CGPoint(x: 800, y: 250)
        var r = RigState(RigInputs(pose: .hangOne, grips: [grip]))
        for _ in 0..<240 { r.advance(by: 1.0 / 60) }
        XCTAssertLessThan(dist(r.skeleton.arms[1].end, grip), 12)
    }

    func testReduceMotionHoldsStill() {
        let driver = RigDriver()
        let inputs = RigInputs(mood: .working)
        let t0 = Date()
        let a = driver.frame(inputs, at: t0, still: true)
        let b = driver.frame(inputs, at: t0.addingTimeInterval(5), still: true)
        XCTAssertEqual(a, b)
        XCTAssertEqual(driver.state.t, 0)
        // Animating, the same five seconds move it.
        let live = RigDriver()
        let c = live.frame(inputs, at: t0, still: false)
        let d = live.frame(inputs, at: t0.addingTimeInterval(0.2), still: false)
        XCTAssertNotEqual(c, d)
    }

    /// The cost of one frame: a simulation step plus a paint at 90 pt (2x).
    func testFrameCost() {
        var s = RigState(RigInputs(mood: .working))
        let t0 = Date()
        for _ in 0..<600 { s.advance(by: 1.0 / 60) }
        let step = Date().timeIntervalSince(t0) / 600
        let sk = s.skeleton
        let t1 = Date()
        for _ in 0..<60 {
            let r = ImageRenderer(content: RigCanvas(skeleton: sk).frame(width: 270, height: 270))
            r.scale = 2
            _ = r.cgImage
        }
        let paint = Date().timeIntervalSince(t1) / 60
        print(String(format: "FrogRig frame: step %.1f µs, paint %.2f ms", step * 1e6, paint * 1e3))
        XCTAssertLessThan(step, 0.001)
        XCTAssertLessThan(paint, 0.008)
    }

    func testRendersThePoseSheet() throws {
        for size in [32.0, 160.0] {
            let r = ImageRenderer(content: FrogRigSheet(size: size))
            r.scale = 2
            let image = try XCTUnwrap(r.cgImage)
            let rep = NSBitmapImageRep(cgImage: image)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("frog-rig-sheet-\(Int(size)).png")
            try png.write(to: url)
            print("FrogRig sheet: \(url.path)")
            XCTAssertGreaterThan(image.width, 100)
        }
    }
}
