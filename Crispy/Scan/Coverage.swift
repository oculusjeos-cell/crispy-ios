import CoreMotion
import Foundation
import SwiftUI

/// Which directions around a car have photos. Each shot marks the bin the camera faced and its neighbors.
struct CoverageRing: Equatable {
    private(set) var bins: [Bool]

    init(count: Int = 36) { bins = Array(repeating: false, count: count) }

    var fraction: Double { Double(bins.filter { $0 }.count) / Double(bins.count) }
    var isComplete: Bool { fraction >= 0.9 }

    static func bin(for azimuth: Double, count: Int) -> Int {
        var a = azimuth.truncatingRemainder(dividingBy: 2 * .pi)
        if a < 0 { a += 2 * .pi }
        return min(count - 1, Int(a / (2 * .pi) * Double(count)))
    }

    mutating func mark(azimuth: Double) {
        let i = Self.bin(for: azimuth, count: bins.count)
        for d in -1...1 { bins[(i + d + bins.count) % bins.count] = true }
    }

    mutating func reset() { bins = Array(repeating: false, count: bins.count) }
}

/// Compass-free heading of the back camera around the vertical axis, in radians.
final class HeadingTracker: ObservableObject {
    @Published private(set) var azimuth: Double = 0
    private let motion = CMMotionManager()

    func start() {
        guard motion.isDeviceMotionAvailable, !motion.isDeviceMotionActive else { return }
        motion.deviceMotionUpdateInterval = 1.0 / 20
        motion.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: .main) { [weak self] data, _ in
            guard let m = data?.attitude.rotationMatrix else { return }
            // The rows of the rotation matrix are the device axes in the reference frame. The back camera looks
            // along the device's -Z axis.
            self?.azimuth = atan2(-m.m32, -m.m31)
        }
    }

    func stop() { motion.stopDeviceMotionUpdates() }
}

struct CoverageRingView: View {
    var ring: CoverageRing
    var heading: Double

    var body: some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let radius: CGFloat = min(size.width, size.height) / 2 - 6
            let count: Int = ring.bins.count
            let full: Double = 2 * Double.pi
            let lit = GraphicsContext.Shading.color(Theme.accent)
            let unlit = GraphicsContext.Shading.color(Color.white.opacity(0.18))
            let style = StrokeStyle(lineWidth: 7, lineCap: .round)
            for (i, covered) in ring.bins.enumerated() {
                let start: Double = Double(i) / Double(count) * full - Double.pi / 2
                let end: Double = Double(i + 1) / Double(count) * full - Double.pi / 2
                var path = Path()
                path.addArc(center: center, radius: radius, startAngle: Angle.radians(start + 0.03),
                            endAngle: Angle.radians(end - 0.03), clockwise: false)
                context.stroke(path, with: covered ? lit : unlit, style: style)
            }
            let bin: Int = CoverageRing.bin(for: heading, count: count)
            let a: Double = Double(bin) / Double(count) * full - Double.pi / 2
            let dx: CGFloat = CGFloat(cos(a)) * radius
            let dy: CGFloat = CGFloat(sin(a)) * radius
            let dot = CGPoint(x: center.x + dx, y: center.y + dy)
            context.fill(Path(ellipseIn: CGRect(x: dot.x - 7, y: dot.y - 7, width: 14, height: 14)), with: .color(.white))
        }
    }
}
