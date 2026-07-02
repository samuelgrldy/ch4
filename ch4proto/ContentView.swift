//
//  ContentView.swift
//  ch4proto
//
//  Created by sam on 29/06/26.
//

// Root wiring. Owns the app model.

import Combine
import Metal
import SwiftUI

enum Phase {
    case calibration
    case pour
}

/// Owns everything that outlives any single screen: the Metal device/solver,
/// the pour engine, and the camera controller. Views are thin over this.
final class AppModel: ObservableObject {
    @Published var phase: Phase = .calibration

    let camera = CameraController()
    let engine: PourEngine?
    let setupError: String?

    init() {
        guard let device = MTLCreateSystemDefaultDevice() else {
            engine = nil
            setupError = "No Metal device available on this device."
            return
        }
        guard let solver = FluidSolver(device: device, size: 256) else {
            engine = nil
            setupError = "Failed to initialize the fluid solver."
            return
        }
        engine = PourEngine(solver: solver)
        setupError = nil
    }
}

struct ContentView: View {
    @StateObject private var app = AppModel()

    var body: some View {
        Group {
            if let engine = app.engine {
                phaseView(engine: engine)
            } else {
                Text(app.setupError ?? "Setup failed.")
                    .padding()
            }
        }
        .onAppear {
            // no camera on the simulator — don't even prompt for permission
            #if targetEnvironment(simulator)
            app.engine?.touchMode = true
            app.phase = .pour
            #else
            app.camera.start()
            #endif
        }
        .onReceive(app.camera.$isAvailable.dropFirst()) { available in
            // dropFirst: the published initial `false` isn't a verdict, it's
            // just the default — acting on it would lock touchMode on.
            if available {
                app.engine?.touchMode = false
                app.phase = .calibration
            } else {
                app.engine?.touchMode = true
                app.phase = .pour
            }
        }
        .onReceive(app.camera.$focalPx) { f in
            if let f { app.engine?.model.focalPx = f }
        }
        .onReceive(app.camera.$markerA.combineLatest(app.camera.$markerB)) { a, b in
            if let a, let b {
                app.engine?.track = PitcherTrack(markerA: a, markerB: b, markerSize: app.camera.markerSize)
            } else {
                app.engine?.track = nil
            }
        }
    }

    @ViewBuilder
    private func phaseView(engine: PourEngine) -> some View {
        switch app.phase {
        case .calibration:
            CalibrationView(camera: app.camera, engine: engine, onDone: { app.phase = .pour })
        case .pour:
            PourView(
                engine: engine,
                onRecalibrate: engine.touchMode ? nil : { app.phase = .calibration },
                camera: engine.touchMode ? nil : app.camera,
                rim: engine.touchMode ? nil : engine.rim
            )
        }
    }
}

#Preview {
    ContentView()
}
