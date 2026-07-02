import Combine
import CoreGraphics
import Foundation
import simd

/// Rim circle in camera-buffer pixel coordinates → sim UV mapping (spec §4.6).
struct RimMapping {
    var center: CGPoint
    var radius: CGFloat

    /// Camera px → sim UV (0…1, cup rim = unit disc). Clamps into the disc.
    func simUV(from p: CGPoint) -> SIMD2<Float> {
        var v = SIMD2<Float>(Float((p.x - center.x) / radius),
                             Float((p.y - center.y) / radius))
        let len = simd_length(v)
        if len > 0.97 { v *= 0.97 / len }
        return v * 0.5 + SIMD2(0.5, 0.5)
    }
}

/// Latest tracked pitcher state, written by the tracking pipeline (main thread),
/// read by the render loop (also main thread).
struct PitcherTrack {
    var markerA: CGPoint          // spout-side marker, buffer px, smoothed
    var markerB: CGPoint          // rear marker
    var markerSize: CGFloat? = nil  // avg marker major axis px (height de-confound)
    var distance: Float { Float(hypot(markerA.x - markerB.x, markerA.y - markerB.y)) }
    /// Landing point ≈ a bit past A along B→A (spec §4.1).
    var landingPoint: CGPoint {
        CGPoint(x: markerA.x + 0.35 * (markerA.x - markerB.x),
                y: markerA.y + 0.35 * (markerA.y - markerB.y))
    }
    var streamDir: SIMD2<Float> {
        let d = SIMD2<Float>(Float(markerA.x - markerB.x), Float(markerA.y - markerB.y))
        let l = simd_length(d)
        return l > 1e-3 ? d / l : .zero
    }
}

/// Per-frame readouts for the HUD.
struct PourStats {
    var tiltDeg: Float = 0
    var flowMlPerSec: Float = 0
    var phi: Float = 0
    var cupVolume: Float = 0
    var trackingOK = false
    var landingUV: SIMD2<Float>? = nil
    var heightM: Float = 0
}

/// The BRAIN glue: consumes tracking (or touch input), runs PourModel, queues
/// splats on the FluidSolver. Called once per rendered frame by SimRenderer.
final class PourEngine: ObservableObject {
    let solver: FluidSolver

    @Published var model = PourModel()
    @Published var stats = PourStats()
    var rim: RimMapping?

    // camera input (nil when tracking is lost)
    var track: PitcherTrack?

    // touch-debug input (simulator / couch tuning)
    var touchMode = false
    var touchLandingUV: SIMD2<Float>?     // sim UV straight from the gesture
    var touchStreamDir: SIMD2<Float> = .zero
    var touchTiltDeg: Float = 0

    private var cupVolume: Float = 0
    private var wantsReset = false
    private var frame = 0
    private var demoClock: Float?     // non-nil while the scripted demo pour runs
    private var lastLandingUV: SIMD2<Float>?

    // injection scaling (visual tuning, not physics)
    private let dyePerSecond: Float = 28
    private let baseRadius: Float = 0.022
    private let flowRadius: Float = 0.035
    // Momentum comes from the LANDING POINT's motion (sweep), not the spout's
    // facing direction — a top-down stream lands ~vertically, so a stationary
    // pour must not push the surface sideways. A constant spout-direction push
    // drags all the milk one way (the "everything drifts up" bug).
    private let sweepMomentum: Float = 110    // cells/s per (uv/s) of sweep
    private let sweepCap: Float = 150         // cells/s
    private let streamMomentum: Float = 12    // small residual along-spout push

    init(solver: FluidSolver) {
        self.solver = solver
    }

    func requestReset() { wantsReset = true }

    /// Scripted pour for demos/tuning (and for driving the sim where touch
    /// input isn't possible): gentle wiggle sweeping up the cup, then a fast
    /// centre pull-through. Same input path as a real pour — no special-casing
    /// downstream.
    func startDemoPour() { demoClock = 0 }

    private func demoInput(dt: Float) -> (uv: SIMD2<Float>, dir: SIMD2<Float>, tiltDeg: Float)? {
        guard var t = demoClock else { return nil }
        t += dt
        demoClock = t
        let wiggleEnd: Float = 5.5, pullEnd: Float = 6.8
        if t < wiggleEnd {
            let f = t / wiggleEnd
            let x = 0.5 + (0.20 - 0.14 * f) * sin(f * 11 * 2 * .pi)
            let y = 0.72 - 0.38 * f
            return (SIMD2(x, y), SIMD2(0, -1), 33)         // gentle → φ high
        } else if t < pullEnd {
            let f = (t - wiggleEnd) / (pullEnd - wiggleEnd)
            return (SIMD2(0.5, 0.34 + 0.48 * f), SIMD2(0, 1), 55)  // fast pull
        }
        demoClock = nil
        return nil
    }

    /// One sim tick. Returns true if the solver should reset this frame.
    func tick(dt: Float) -> Bool {
        var s = PourStats()
        var landingUV: SIMD2<Float>?
        var dir = SIMD2<Float>.zero
        var tilt: Float = 0
        var h = model.pourHeight

        if let demo = demoInput(dt: dt) {
            tilt = demo.tiltDeg * .pi / 180
            landingUV = demo.uv
            dir = demo.dir
            s.trackingOK = true
        } else if touchMode {
            tilt = touchTiltDeg * .pi / 180
            landingUV = touchLandingUV
            dir = touchStreamDir
            s.trackingOK = landingUV != nil
        } else if let t = track, let rim {
            tilt = model.tilt(markerDistance: t.distance, markerSize: t.markerSize.map { Float($0) })
            landingUV = rim.simUV(from: t.landingPoint)
            dir = t.streamDir
            h = model.estimatedHeight(markerSize: t.markerSize.map { Float($0) })
            s.trackingOK = true
        }

        let q = model.flow(tilt: tilt)
        let v = model.vImpact(flow: q, height: h)
        let phi = model.floatFraction(vImpact: v)

        if q > 0, let uv = landingUV {
            let qn = q / model.qMax

            var momentum = dir * (streamMomentum * qn)
            if let last = lastLandingUV {
                let velUV = (uv - last) / dt               // sweep, uv/s
                let speed = simd_length(velUV)
                if speed > 1e-3 {
                    momentum += (velUV / speed) * min(speed * sweepMomentum, sweepCap) * qn
                }
            }
            lastLandingUV = uv

            solver.queue(Splat(
                point: uv,
                radius: baseRadius + flowRadius * qn,
                dye: phi * qn * dyePerSecond * dt,
                momentum: momentum
            ))
            cupVolume = min(cupVolume + q * dt, model.cupTarget)
        } else {
            lastLandingUV = nil
        }

        s.tiltDeg = tilt * 180 / .pi
        s.flowMlPerSec = q
        s.phi = phi
        s.cupVolume = cupVolume
        s.landingUV = landingUV
        s.heightM = h

        // publish HUD readouts at ~12 Hz, not 60 — they're display-only
        frame += 1
        if frame % 5 == 0 { stats = s }

        if wantsReset {
            wantsReset = false
            cupVolume = 0
            stats = PourStats()
            return true
        }
        return false
    }
}
