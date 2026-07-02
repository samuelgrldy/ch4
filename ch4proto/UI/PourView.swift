import simd
import SwiftUI

/// Main pour screen: the fluid sim plus a HUD of live readouts and tuning
/// sliders. In touch mode (no camera / simulator) a drag gesture over the
/// sim substitutes for the tracked pitcher.
struct PourView: View {
    @ObservedObject var engine: PourEngine
    let onRecalibrate: (() -> Void)?
    var camera: CameraController? = nil     // nil in touch mode → no PiP
    var rim: RimMapping? = nil              // cup circle in buffer px, for the PiP overlay

    @State private var lastDragLocation: CGPoint?

    var body: some View {
        VStack(spacing: 16) {
            Text("Latte Trainer \u{2014} Phase 1")
                .font(.headline)

            SimView(engine: engine)
                .aspectRatio(1, contentMode: .fit)
                .overlay(touchOverlay)
                .overlay(landingIndicator)
                .overlay(alignment: .topTrailing) { cameraPiP }

            if engine.touchMode {
                HStack {
                    Text("Tilt").font(.caption)
                    Slider(
                        value: Binding(
                            get: { Double(engine.touchTiltDeg) },
                            set: { engine.touchTiltDeg = Float($0) }
                        ),
                        in: 0...90
                    )
                }
            }

            VStack(spacing: 10) {
                readoutsRow
                fillBar
                tuningSliders
                buttonsRow
            }
        }
        .padding()
        .onAppear {
            // headless demo trigger: simctl launch --setenv DEMO_POUR=1 …
            if ProcessInfo.processInfo.environment["DEMO_POUR"] == "1" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    engine.startDemoPour()
                }
            }
        }
    }

    // MARK: - touch input

    @ViewBuilder
    private var touchOverlay: some View {
        if engine.touchMode {
            GeometryReader { geo in
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(dragGesture(size: geo.size))
            }
        }
    }

    private func dragGesture(size: CGSize) -> some Gesture {
        // SimView is square (aspectRatio(1)); guard against any centering
        // slop if the overlay's frame isn't exactly square.
        let side = min(size.width, size.height)
        let offsetX = (size.width - side) / 2
        let offsetY = (size.height - side) / 2

        return DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard side > 0 else { return }
                let lx = (value.location.x - offsetX) / side
                let ly = (value.location.y - offsetY) / side
                engine.touchLandingUV = SIMD2(Float(min(max(lx, 0), 1)), Float(min(max(ly, 0), 1)))

                let prev = lastDragLocation ?? value.startLocation
                let delta = SIMD2<Float>(Float(value.location.x - prev.x), Float(value.location.y - prev.y))
                let len = simd_length(delta)
                engine.touchStreamDir = len > 2 ? delta / len : .zero
                lastDragLocation = value.location
            }
            .onEnded { _ in
                engine.touchLandingUV = nil
                lastDragLocation = nil
            }
    }

    // MARK: - landing indicator

    @ViewBuilder
    private var landingIndicator: some View {
        if let uv = engine.stats.landingUV {
            GeometryReader { geo in
                let side = min(geo.size.width, geo.size.height)
                let xOffset = (geo.size.width - side) / 2
                let yOffset = (geo.size.height - side) / 2
                Circle()
                    .stroke(Color.cyan, lineWidth: 2)
                    .frame(width: 22, height: 22)
                    .position(x: CGFloat(uv.x) * side + xOffset, y: CGFloat(uv.y) * side + yOffset)
            }
        }
    }

    // MARK: - camera PiP

    private let pipSize = CGSize(width: 110, height: 170)

    @ViewBuilder
    private var cameraPiP: some View {
        if let camera {
            ZStack {
                CameraPreviewView(session: camera.session)

                if camera.bufferSize != .zero {
                    if let a = camera.markerA {
                        Circle()
                            .fill(camera.isCoasting ? Color.yellow : Color.green)
                            .frame(width: 8, height: 8)
                            .position(bufferToView(a, buffer: camera.bufferSize, view: pipSize))
                    }
                    if let b = camera.markerB {
                        Circle()
                            .fill(camera.isCoasting ? Color.yellow : Color.green)
                            .frame(width: 8, height: 8)
                            .position(bufferToView(b, buffer: camera.bufferSize, view: pipSize))
                    }
                    if let rim {
                        let scale = AspectFill.scale(buffer: camera.bufferSize, view: pipSize)
                        Circle()
                            .stroke(Color.white, lineWidth: 1)
                            .frame(width: rim.radius * scale * 2, height: rim.radius * scale * 2)
                            .position(bufferToView(rim.center, buffer: camera.bufferSize, view: pipSize))
                    }
                }
            }
            .frame(width: pipSize.width, height: pipSize.height)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.8), lineWidth: 1))
            .padding(8)
        }
    }

    // MARK: - HUD

    private var readoutsRow: some View {
        HStack {
            Text(readoutText)
                .font(.caption.monospacedDigit())
            Spacer()
            if !engine.touchMode {
                let coasting = camera?.isCoasting ?? false
                Circle()
                    .fill(!engine.stats.trackingOK ? Color.orange : (coasting ? Color.yellow : Color.green))
                    .frame(width: 8, height: 8)
            }
        }
    }

    private var readoutText: String {
        var s = String(format: "tilt %.0f\u{B0} \u{B7} Q %.0f ml/s \u{B7} \u{3C6} %.2f",
                       engine.stats.tiltDeg, engine.stats.flowMlPerSec, engine.stats.phi)
        // height is a live signal only under camera tracking; in touch mode it's
        // the fixed fallback, so omit it as noise.
        if !engine.touchMode {
            s += String(format: " \u{B7} h %.0f cm", engine.stats.heightM * 100)
        }
        return s
    }

    private var fillBar: some View {
        let target = engine.model.cupTarget
        let frac: Float = target > 0 ? min(max(engine.stats.cupVolume / target, 0), 1) : 0
        return VStack(alignment: .leading, spacing: 2) {
            Text("cup").font(.caption2)
            ProgressView(value: Double(frac))
        }
    }

    private var tuningSliders: some View {
        VStack(spacing: 6) {
            HStack {
                Text("v_crit").font(.caption)
                Slider(
                    value: Binding(
                        get: { Double(engine.model.vCrit) },
                        set: { engine.model.vCrit = Float($0) }
                    ),
                    in: 0.3...2.0
                )
                Text(String(format: "%.2f", engine.model.vCrit))
                    .font(.caption.monospacedDigit())
            }
            HStack {
                Text("k").font(.caption)
                Slider(
                    value: Binding(
                        get: { Double(engine.model.k) },
                        set: { engine.model.k = Float($0) }
                    ),
                    in: 0.02...0.4
                )
                Text(String(format: "%.2f", engine.model.k))
                    .font(.caption.monospacedDigit())
            }
        }
    }

    private var buttonsRow: some View {
        HStack {
            Button("Reset") { engine.requestReset() }
            if engine.touchMode {
                Button("Demo pour") { engine.startDemoPour() }
            }
            if let onRecalibrate {
                Button("Recalibrate") { onRecalibrate() }
            }
        }
    }
}
