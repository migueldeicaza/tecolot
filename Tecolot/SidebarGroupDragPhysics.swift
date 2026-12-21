import CoreGraphics
import Foundation
import QuartzCore

/// Pure velocity-driven underdamped angular spring physics for sidebar group/session dragging.
/// Models Rex's grab-pivot wobble:
/// - Horizontal pointer velocity drives clockwise/counter-clockwise tilt around the cursor's grab point.
/// - Off-center vertical pointer velocity applies subtle 2D pendulum torque proportional to horizontal lever arm.
/// - Abrupt stops ring down through an underdamped spring (`ω_n = 16 rad/s`, `ζ = 0.65`) with organic overshoot.
/// - Respects `TabAnimationPolicy` so Reduce Motion / `.immediate` disable tilt cleanly.
nonisolated struct SidebarGroupDragPhysics: Equatable, Sendable {
    enum Style: Equatable, Sendable {
        /// Matches Rex's measured wobble (`ω_n = 16 rad/s`, `ζ = 0.65`, `~6-10%` ringdown overshoot).
        case natural
        /// Tighter, crisper wobble for the "Snappy" tab animation preference.
        case snappy
        /// Reduce Motion (`.crossfade`) or animation off (`.immediate`): angle stays strictly `0`.
        case disabled

        static func from(motion: TabAnimationPolicy, animationStyle: String) -> Self {
            switch motion {
            case .moving:
                return animationStyle == "snappy" ? .snappy : .natural
            case .crossfade, .immediate:
                return .disabled
            }
        }
    }

    let style: Style
    let pivotFractionX: CGFloat
    let pivotFractionY: CGFloat

    /// Current tilt angle in radians (positive = clockwise in flipped coordinates).
    private(set) var angleRadians: CGFloat = 0
    /// Current angular velocity in radians/second.
    private(set) var angularVelocity: CGFloat = 0

    /// Smoothed pointer velocity in flipped screen coordinates (`+vx` right, `+vy` down), pt/s.
    private(set) var velocityX: CGFloat = 0
    private(set) var velocityY: CGFloat = 0

    private var lastPointerScreenPoint: CGPoint?
    private var lastPointerTimestamp: Double?

    init(
        style: Style,
        pivotFractionX: CGFloat = 0.5,
        pivotFractionY: CGFloat = 0.25
    ) {
        self.style = style
        self.pivotFractionX = min(0.95, max(0.05, pivotFractionX))
        self.pivotFractionY = min(1, max(0, pivotFractionY))
    }

    /// Current tilt angle in degrees (convenience for assertions and diagnostics).
    var angleDegrees: CGFloat {
        angleRadians * 180 / .pi
    }

    var naturalFrequency: CGFloat {
        switch style {
        case .natural: 16.0
        case .snappy: 20.0
        case .disabled: 0
        }
    }

    var dampingRatio: CGFloat {
        switch style {
        case .natural: 0.65
        case .snappy: 0.78
        case .disabled: 1.0
        }
    }

    /// Horizontal velocity-to-angle gain in degrees per (pt/s).
    var horizontalGainDegreesPerPointPerSecond: CGFloat {
        switch style {
        case .natural: 0.00085
        case .snappy: 0.00075
        case .disabled: 0
        }
    }

    /// Off-center vertical velocity-to-angle lever gain in degrees per (pt/s) at full edge lever (`|leverX| == 1`).
    var verticalLeverGainDegreesPerPointPerSecond: CGFloat {
        switch style {
        case .natural: 0.0026
        case .snappy: 0.0022
        case .disabled: 0
        }
    }

    /// Soft saturation asymptote for target tilt in degrees.
    var maxAngleDegrees: CGFloat {
        switch style {
        case .natural: 6.5
        case .snappy: 5.5
        case .disabled: 0
        }
    }

    /// Minimum elapsed time between velocity samples (4 ms) so back-to-back queued events
    /// after a main-thread hitch never produce artificial velocity spikes.
    static let minimumSampleDelta: Double = 0.004

    /// Records a pointer sample in AppKit screen coordinates (`+X` right, `+Y` up) and updates
    /// the low-pass-filtered flipped pointer velocity (`+vx` right, `+vy` down).
    mutating func recordPointer(screenPoint: CGPoint, timestamp: Double) {
        guard style != .disabled else {
            velocityX = 0
            velocityY = 0
            lastPointerScreenPoint = screenPoint
            lastPointerTimestamp = timestamp
            return
        }
        guard let prevPoint = lastPointerScreenPoint,
              let prevTime = lastPointerTimestamp
        else {
            lastPointerScreenPoint = screenPoint
            lastPointerTimestamp = timestamp
            return
        }
        let dt = timestamp - prevTime
        guard dt >= Self.minimumSampleDelta else {
            return
        }
        lastPointerScreenPoint = screenPoint
        lastPointerTimestamp = timestamp
        if dt > 0.12 {
            // Pointer was idle long enough that previous motion is stale.
            velocityX = 0
            velocityY = 0
            return
        }
        let rawVx = (screenPoint.x - prevPoint.x) / CGFloat(dt)
        // AppKit screen Y grows upward; flipped sidebar Y grows downward.
        let rawVy = -(screenPoint.y - prevPoint.y) / CGFloat(dt)
        // Clamp extreme instantaneous spikes (e.g. synthetic teleports or tiny HID intervals).
        let clampedVx = min(12_000, max(-12_000, rawVx))
        let clampedVy = min(12_000, max(-12_000, rawVy))

        let alpha: CGFloat = 0.55
        velocityX = velocityX + alpha * (clampedVx - velocityX)
        velocityY = velocityY + alpha * (clampedVy - velocityY)
    }

    /// Computes the steady-state target tilt angle in radians for a given flipped pointer velocity.
    func targetAngleRadians(velocityX vx: CGFloat, velocityY vy: CGFloat) -> CGFloat {
        guard style != .disabled else {
            return 0
        }
        // Lever arm in [-1, +1]: negative when grabbed left of center, positive when grabbed right of center.
        let leverX = (pivotFractionX - 0.5) * 2
        let rawDegrees = horizontalGainDegreesPerPointPerSecond * vx
            + verticalLeverGainDegreesPerPointPerSecond * leverX * vy
        let maxDeg = maxAngleDegrees
        guard maxDeg > 0 else {
            return 0
        }
        let saturatedDegrees = maxDeg * CGFloat(tanh(Double(rawDegrees / maxDeg)))
        return saturatedDegrees * .pi / 180
    }

    /// Advances the angular spring by `dt` seconds at wall time `now`.
    /// When the pointer stops firing drag events (`now - lastPointerTimestamp > 0.025 s`),
    /// input velocity decays cleanly to zero so the spring rings down organically.
    mutating func step(dt rawDt: Double, now: Double, isSettling: Bool) {
        guard style != .disabled else {
            angleRadians = 0
            angularVelocity = 0
            velocityX = 0
            velocityY = 0
            return
        }
        let dt = min(0.05, max(0, rawDt))
        guard dt > 0 else {
            return
        }

        if isSettling {
            velocityX = 0
            velocityY = 0
        } else if let lastTime = lastPointerTimestamp, (now - lastTime) > 0.025 {
            // Pointer stopped moving while button remains held: decay residual velocity rapidly.
            let decay = CGFloat(exp(-dt * 45.0))
            velocityX *= decay
            velocityY *= decay
            if abs(velocityX) < 1 { velocityX = 0 }
            if abs(velocityY) < 1 { velocityY = 0 }
        }

        let target = isSettling ? 0 : targetAngleRadians(velocityX: velocityX, velocityY: velocityY)
        let wn = isSettling ? naturalFrequency * 1.25 : naturalFrequency
        let zeta = isSettling ? max(0.82, dampingRatio) : dampingRatio
        let stiffness = wn * wn
        let damping = 2 * zeta * wn

        // Sub-step at <= 1/240 s for unconditional numerical stability.
        let maxSubstep: Double = 1.0 / 240.0
        let steps = max(1, Int(ceil(dt / maxSubstep)))
        let h = CGFloat(dt / Double(steps))

        for _ in 0..<steps {
            let accel = -damping * angularVelocity - stiffness * (angleRadians - target)
            angularVelocity += accel * h
            angleRadians += angularVelocity * h
        }

        // Snap negligible residual motion to exact zero when quiescent.
        if abs(target) < 1e-6 && abs(angleRadians) < 1e-4 && abs(angularVelocity) < 1e-3 {
            angleRadians = 0
            angularVelocity = 0
        }
    }

    /// Resets tilt and velocity back to flat rest.
    mutating func reset() {
        angleRadians = 0
        angularVelocity = 0
        velocityX = 0
        velocityY = 0
        lastPointerScreenPoint = nil
        lastPointerTimestamp = nil
    }

    /// Builds a `CATransform3D` that rotates around the exact cursor grab point inside `bounds`
    /// while leaving `CALayer.anchorPoint` at AppKit's default `(0, 0)`.
    func rotationTransform(in bounds: CGRect) -> CATransform3D {
        guard style != .disabled, abs(angleRadians) > 1e-5 else {
            return CATransform3DIdentity
        }
        let pivotX = bounds.width * pivotFractionX
        let pivotY = bounds.height * pivotFractionY
        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, pivotX, pivotY, 0)
        t = CATransform3DRotate(t, angleRadians, 0, 0, 1)
        t = CATransform3DTranslate(t, -pivotX, -pivotY, 0)
        return t
    }
}
