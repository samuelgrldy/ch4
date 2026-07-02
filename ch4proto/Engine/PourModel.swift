import Foundation

/// All the pour physics as pure functions of the tracked signals. No camera,
/// no Metal, no state beyond calibration + tunables — trivially testable.
struct PourModel {
    // calibration
    var dUpright: Float = 1          // marker px distance, pitcher held level
    var sizeUpright: Float = 0       // marker major axis px at calibration (0 = height de-confound inert)

    // placeholder Q(θ): linear from start angle to max (spec §4.2 — real curve
    // comes from the empirical calibration session later)
    var thetaStart: Float = 22 * .pi / 180
    var thetaMax: Float = 80 * .pi / 180
    var qMax: Float = 100            // ml/s at full tilt

    // stream (spec §4.3)
    var spoutArea: Float = 1.2e-4    // m², effective stream cross-section
    var pourHeight: Float = 0.02     // m, spout → surface (fallback when height estimate is inert)

    // height estimation from marker apparent size (pinhole: size ∝ 1/Z)
    var markerDiameter: Float = 0.02   // m, real major axis of the stickers
    var focalPx: Float = 0             // camera focal length in buffer px; 0 = height estimate inert
    var hCal: Float = 0.02             // m, spout height above the surface in the calibration pose

    // float-vs-sink sigmoid (spec §4.4) — LIVE SLIDERS, tuned constantly
    var vCrit: Float = 0.85          // m/s
    var k: Float = 0.08

    var cupTarget: Float = 220       // ml, full cup

    /// θ from two-marker foreshortening: d ≈ d_upright·cos(θ).
    /// arccos is insensitive near upright — by design, nothing pours at 0°.
    ///
    /// Raising/lowering the pitcher also scales d (distance to the overhead
    /// camera) and would be misread as tilt. A circular sticker's projected
    /// ellipse has a major axis invariant to tilt — it changes only with
    /// distance — so `markerSize / sizeUpright` is a pure height scale we
    /// divide out of d before reading the angle.
    func tilt(markerDistance d: Float, markerSize: Float?) -> Float {
        guard dUpright > 0 else { return 0 }
        var dCorrected = d
        if sizeUpright > 0, let s = markerSize, s > 1 {
            dCorrected = d * (sizeUpright / s)
        }
        return acos(min(max(dCorrected / dUpright, 0), 1))
    }

    /// Placeholder weir flow, ml/s.
    func flow(tilt theta: Float) -> Float {
        let f = (theta - thetaStart) / (thetaMax - thetaStart)
        return qMax * min(max(f, 0), 1)
    }

    /// Estimated spout height above the surface, from marker apparent size
    /// (pinhole: size ∝ 1/Z). Falls back to the fixed pourHeight when the
    /// estimate isn't available. Clamped to a sane pouring range.
    func estimatedHeight(markerSize: Float?) -> Float {
        guard focalPx > 0, sizeUpright > 1, let s = markerSize, s > 1 else { return pourHeight }
        let zCal = focalPx * markerDiameter / sizeUpright
        let zNow = focalPx * markerDiameter / s
        let h = hCal + (zCal - zNow)          // raising pitcher → closer → zNow smaller → h grows
        return min(max(h, 0.005), 0.30)
    }

    /// v_impact = sqrt(v_exit² + 2gH); v_exit from Q through the spout area.
    func vImpact(flow qMlPerSec: Float, height h: Float) -> Float {
        let q = qMlPerSec * 1e-6                  // → m³/s
        let vExit = q / spoutArea
        return (vExit * vExit + 2 * 9.81 * h).squareRoot()
    }

    /// φ ∈ [0,1]: 1 = milk floats (deposit white dye), 0 = punches under
    /// (canvas phase, momentum only). The soft middle gives snail trails free.
    func floatFraction(vImpact v: Float) -> Float {
        1 / (1 + exp(-(vCrit - v) / k))
    }
}
