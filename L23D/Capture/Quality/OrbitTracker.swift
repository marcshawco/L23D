import CoreMotion
import Foundation

/// Notes which direction each object photo was taken from.
///
/// Apple's capture session doesn't share camera positions. But the phone always points at the
/// object, so the way it faces (from the motion sensors) gives the side and the height.
@MainActor
final class OrbitTracker {
    private let motion = CMMotionManager()
    private var firstAngle: Double?
    /// Only shots before the first flip: after a flip, "low" and "high" mean something else.
    private(set) var angles: [Double] = []
    private(set) var heights: [Double] = []
    private(set) var flipped = false
    private(set) var lapsDone = 0
    private var shots = 0
    private var lowLightShots = 0
    private var darkShots = 0

    func start() {
        guard motion.isDeviceMotionAvailable, !motion.isDeviceMotionActive else { return }
        motion.deviceMotionUpdateInterval = 1.0 / 20
        motion.startDeviceMotionUpdates(using: .xArbitraryZVertical)
    }

    func stop() { motion.stopDeviceMotionUpdates() }

    func lapFinished() { lapsDone += 1 }
    func objectFlipped() { flipped = true }

    func recordShot(light: LightLevel) {
        shots += 1
        if light <= .low { lowLightShots += 1 }
        if light == .dark { darkShots += 1 }
        guard !flipped, let r = motion.deviceMotion?.attitude.rotationMatrix else { return }
        record(Self.direction(facing: SIMD3(-r.m31, -r.m32, -r.m33)))
    }

    /// Side (nil when looking almost straight down) and height of a camera that faces `facing`
    /// (z up), in degrees. The side grows counterclockwise seen from above.
    nonisolated static func direction(facing d: SIMD3<Double>) -> (side: Double?, height: Double) {
        let height = asin(max(-1, min(1, -d.z))) * 180 / .pi
        return (abs(height) > 75 ? nil : atan2(d.y, d.x) * 180 / .pi, height)
    }

    private func record(_ direction: (side: Double?, height: Double)) {
        heights.append(direction.height)
        guard let side = direction.side else { return }
        let first = firstAngle ?? side
        firstAngle = first
        angles.append(side - first)
    }

    var light: LightLevel {
        guard shots > 0 else { return .good }
        if Double(darkShots) / Double(shots) > 0.1 { return .dark }
        return Double(lowLightShots) / Double(shots) > 0.3 ? .low : .good
    }

    func issues(photoCount: Int) -> [ScanIssue] {
        CoverageCheck.object(angles: angles, heights: heights, photoCount: photoCount, lapDone: lapsDone > 0, flipped: flipped)
    }
}
