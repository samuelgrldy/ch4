import AVFoundation
import Combine
import CoreGraphics
import CoreVideo

/// Owns the capture session and the CPU marker tracker. Publishes smoothed
/// marker positions in full-res buffer pixel coordinates; publishes nil when
/// tracking is lost so downstream code (PourEngine.track) can react.
final class CameraController: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()

    @Published var isAvailable = false
    @Published var markerA: CGPoint?
    @Published var markerB: CGPoint?
    @Published var markerSize: CGFloat?      // avg marker major axis (full-res px), nil when pair lost
    @Published var isCoasting = false
    @Published var bufferSize: CGSize = .zero
    @Published var focalPx: Float?           // focal length in buffer px, published once bufferSize is known

    /// Set by the UI so the tracker can disambiguate spout-side (A) vs rear (B).
    /// Called from the sample-buffer queue (not main) — keep it cheap.
    var cupCenterProvider: (() -> CGPoint?)?

    private let tracker = MarkerTracker()
    private let sessionQueue = DispatchQueue(label: "com.ch4proto.camera.session")
    private let sampleQueue = DispatchQueue(label: "com.ch4proto.camera.samples")
    private var bufferSizeKnown = false
    private var fovDeg: Float = 0    // sensor horizontal FOV, captured at configuration time

    func start() {
        AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
            guard let self else { return }
            guard granted else {
                DispatchQueue.main.async { self.isAvailable = false }
                return
            }
            self.sessionQueue.async { self.configureAndStart() }
        }
    }

    func stop() {
        sessionQueue.async { [weak self] in
            self?.session.stopRunning()
        }
    }

    // MARK: - session setup (background queue)

    private func configureAndStart() {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
            // No back camera — e.g. simulator.
            DispatchQueue.main.async { self.isAvailable = false }
            return
        }

        session.beginConfiguration()
        session.sessionPreset = .hd1280x720

        do {
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input) else {
                session.commitConfiguration()
                DispatchQueue.main.async { self.isAvailable = false }
                return
            }
            session.addInput(input)
        } catch {
            session.commitConfiguration()
            DispatchQueue.main.async { self.isAvailable = false }
            return
        }

        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: sampleQueue)

        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            DispatchQueue.main.async { self.isAvailable = false }
            return
        }
        session.addOutput(output)

        if let connection = output.connection(with: .video), connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90   // portrait buffers
        }

        session.commitConfiguration()
        session.startRunning()

        // Horizontal FOV along the sensor's long side; combined with bufferSize
        // in the frame callback to get the focal length in buffer px.
        fovDeg = device.activeFormat.videoFieldOfView

        DispatchQueue.main.async { self.isAvailable = true }

        // Auto-exposure/WB drift (esp. hand shadow over the scene) shifts the
        // marker hue mid-pour — lock down once the image has settled.
        sessionQueue.asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.lockExposureAndWhiteBalance(device: device)
        }
    }

    private func lockExposureAndWhiteBalance(device: AVCaptureDevice) {
        do {
            try device.lockForConfiguration()
            if device.isExposureModeSupported(.locked) {
                device.exposureMode = .locked
            }
            if device.isWhiteBalanceModeSupported(.locked) {
                device.whiteBalanceMode = .locked
            }
            device.unlockForConfiguration()
        } catch {
            // Non-critical — proceed with auto exposure/WB.
        }
    }

    // MARK: - AVCaptureVideoDataOutputSampleBufferDelegate

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                        from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        if !bufferSizeKnown {
            bufferSizeKnown = true
            let size = CGSize(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))
            // Portrait buffers (videoRotationAngle 90): the sensor's long side —
            // which fovDeg describes — is the buffer's HEIGHT.
            let fov = fovDeg
            let focal: Float? = fov > 0
                ? Float(size.height / 2) / tan(fov * .pi / 180 / 2)
                : nil
            DispatchQueue.main.async {
                self.bufferSize = size
                self.focalPx = focal
            }
        }

        let cupCenter = cupCenterProvider?()
        let result = tracker.process(pixelBuffer, cupCenter: cupCenter)
        let coasting = tracker.isCoasting

        DispatchQueue.main.async {
            self.markerA = result?.a
            self.markerB = result?.b
            self.markerSize = result.map { ($0.sizeA + $0.sizeB) / 2 }
            self.isCoasting = coasting
        }
    }
}
