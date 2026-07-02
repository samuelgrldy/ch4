import SwiftUI

/// Pre-pour setup screen (camera mode only): confirm both markers are seen,
/// position the rim circle over the cup, capture the level marker distance,
/// then hand off to PourView.
struct CalibrationView: View {
    @ObservedObject var camera: CameraController
    @ObservedObject var engine: PourEngine
    let onDone: () -> Void

    @State private var rimCenterView: CGPoint = .zero
    @State private var rimRadiusView: CGFloat = 120
    @State private var viewSize: CGSize = .zero
    @State private var dragStartCenter: CGPoint?
    @State private var pinchStartRadius: CGFloat?

    @State private var isCapturing = false
    @State private var captureSamples: [CGFloat] = []
    @State private var sizeSamples: [CGFloat] = []
    @State private var captureTimer: Timer?
    @State private var dUprightCaptured: Float?
    @State private var sizeUprightCaptured: Float?

    private var markersFound: Bool { camera.markerA != nil && camera.markerB != nil }

    private var markerDiameterCm: Binding<Double> {
        Binding(
            get: { Double(engine.model.markerDiameter * 100) },
            set: { engine.model.markerDiameter = Float($0 / 100) }
        )
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                CameraPreviewView(session: camera.session)
                    .ignoresSafeArea()

                markerOverlay(size: geo.size)

                rimOverlay

                Color.clear
                    .contentShape(Rectangle())
                    .gesture(rimDragGesture)
                    .simultaneousGesture(rimPinchGesture)

                VStack {
                    statusPill
                    Spacer()
                    controls
                }
                .padding()
            }
            .onAppear {
                viewSize = geo.size
                if rimCenterView == .zero {
                    rimCenterView = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
                }
                camera.cupCenterProvider = { [weak camera] in
                    guard let camera, camera.bufferSize != .zero else { return nil }
                    return viewToBuffer(rimCenterView, buffer: camera.bufferSize, view: viewSize)
                }
            }
            .onChange(of: geo.size) { _, newSize in
                viewSize = newSize
            }
        }
    }

    // MARK: - overlays

    @ViewBuilder
    private func markerOverlay(size: CGSize) -> some View {
        if camera.bufferSize != .zero {
            if let a = camera.markerA {
                let pt = bufferToView(a, buffer: camera.bufferSize, view: size)
                Circle().fill(Color.green).frame(width: 14, height: 14).position(pt)
            }
            if let b = camera.markerB {
                let pt = bufferToView(b, buffer: camera.bufferSize, view: size)
                Circle().fill(Color.green).frame(width: 14, height: 14).position(pt)
            }
        }
    }

    private var statusPill: some View {
        Text(markersFound ? "2 markers \u{2713}" : "markers not found")
            .font(.caption)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(markersFound ? Color.green.opacity(0.85) : Color.orange.opacity(0.85))
            .foregroundStyle(Color.white)
            .clipShape(Capsule())
    }

    private var rimOverlay: some View {
        ZStack {
            Circle()
                .stroke(Color.white, lineWidth: 2)
                .frame(width: rimRadiusView * 2, height: rimRadiusView * 2)
                .position(rimCenterView)

            Circle()
                .fill(Color.white)
                .frame(width: 4, height: 4)
                .position(rimCenterView)
        }
    }

    private var rimDragGesture: some Gesture {
        DragGesture()
            .onChanged { value in
                if dragStartCenter == nil { dragStartCenter = rimCenterView }
                guard let start = dragStartCenter else { return }
                var newCenter = CGPoint(x: start.x + value.translation.width,
                                         y: start.y + value.translation.height)
                if viewSize != .zero {
                    newCenter.x = min(max(newCenter.x, 0), viewSize.width)
                    newCenter.y = min(max(newCenter.y, 0), viewSize.height)
                }
                rimCenterView = newCenter
            }
            .onEnded { _ in dragStartCenter = nil }
    }

    private var rimPinchGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                if pinchStartRadius == nil { pinchStartRadius = rimRadiusView }
                guard let start = pinchStartRadius else { return }
                rimRadiusView = min(max(start * value.magnification, 40), 300)
            }
            .onEnded { _ in pinchStartRadius = nil }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("1. Rim size").font(.caption)
                Slider(value: $rimRadiusView, in: 40...300)
            }
            Text("Drag to move \u{B7} pinch to resize").font(.caption2).opacity(0.7)

            HStack {
                Text("Marker \u{2300}").font(.caption)
                Slider(value: markerDiameterCm, in: 1.0...4.0, step: 0.1)
                Text(String(format: "%.1f cm", engine.model.markerDiameter * 100))
                    .font(.caption.monospacedDigit())
            }

            HStack(spacing: 8) {
                Button(isCapturing ? "Capturing\u{2026}" : "2. Capture level (1 s)") {
                    startCapture()
                }
                .buttonStyle(.bordered)
                .tint(.white)
                .disabled(isCapturing)

                if let d = dUprightCaptured {
                    if let sz = sizeUprightCaptured {
                        Text("\u{2713} d \(String(format: "%.0f", d)) px \u{B7} size \(String(format: "%.0f", sz)) px").font(.caption)
                    } else {
                        Text("\u{2713} d \(String(format: "%.0f", d)) px").font(.caption)
                    }
                } else {
                    Text(markersFound ? "hold the pitcher LEVEL, spout at cup-rim height, then tap"
                                      : "waiting for both markers\u{2026}")
                        .font(.caption2).opacity(0.7)
                }
            }

            HStack(spacing: 8) {
                Button("3. Start pouring") {
                    startPouring()
                }
                .buttonStyle(.borderedProminent)
                .disabled(dUprightCaptured == nil)

                if dUprightCaptured == nil {
                    Text("capture level first").font(.caption2).opacity(0.7)
                }
            }
        }
        .padding()
        .background(Color.black.opacity(0.6))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .foregroundStyle(Color.white)
    }

    // MARK: - actions

    private func startCapture() {
        guard !isCapturing else { return }
        isCapturing = true
        captureSamples = []
        sizeSamples = []
        captureTimer?.invalidate()

        var elapsed: TimeInterval = 0
        captureTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { timer in
            elapsed += 0.05
            if let a = camera.markerA, let b = camera.markerB {
                captureSamples.append(hypot(a.x - b.x, a.y - b.y))
                if let sz = camera.markerSize { sizeSamples.append(sz) }
            }
            // run until we have a full second's worth of real samples; give up
            // at 3 s so a lost marker can't spin this forever
            if captureSamples.count >= 20 || elapsed >= 3.0 {
                timer.invalidate()
                isCapturing = false
                if captureSamples.count >= 5 {
                    let avg = captureSamples.reduce(0, +) / CGFloat(captureSamples.count)
                    dUprightCaptured = Float(avg)
                    engine.model.dUpright = Float(avg)
                    if !sizeSamples.isEmpty {
                        let avgSize = sizeSamples.reduce(0, +) / CGFloat(sizeSamples.count)
                        sizeUprightCaptured = Float(avgSize)
                        engine.model.sizeUpright = Float(avgSize)
                    }
                }
            }
        }
    }

    private func startPouring() {
        guard camera.bufferSize != .zero, viewSize != .zero else { return }
        let scale = AspectFill.scale(buffer: camera.bufferSize, view: viewSize)
        guard scale > 0 else { return }
        let centerBuf = viewToBuffer(rimCenterView, buffer: camera.bufferSize, view: viewSize)
        let radiusBuf = rimRadiusView / scale
        engine.rim = RimMapping(center: centerBuf, radius: radiusBuf)
        onDone()
    }
}
