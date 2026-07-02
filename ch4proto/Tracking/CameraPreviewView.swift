import AVFoundation
import SwiftUI

/// Fullscreen live camera preview, aspect-fill (matches how we map marker
/// coordinates between buffer space and view space, see AspectFill below).
struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewContainerView {
        let view = PreviewContainerView()
        view.videoPreviewLayer.session = session
        view.videoPreviewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ uiView: PreviewContainerView, context: Context) {}
}

final class PreviewContainerView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var videoPreviewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
}

/// Aspect-fill mapping between camera buffer pixel space and on-screen view
/// space — the same geometry AVCaptureVideoPreviewLayer's .resizeAspectFill
/// uses, so marker dots / rim overlays line up with the live preview.
enum AspectFill {
    static func scale(buffer: CGSize, view: CGSize) -> CGFloat {
        guard buffer.width > 0, buffer.height > 0 else { return 1 }
        return max(view.width / buffer.width, view.height / buffer.height)
    }
}

func bufferToView(_ p: CGPoint, buffer: CGSize, view: CGSize) -> CGPoint {
    let scale = AspectFill.scale(buffer: buffer, view: view)
    let offsetX = (view.width - buffer.width * scale) / 2
    let offsetY = (view.height - buffer.height * scale) / 2
    return CGPoint(x: p.x * scale + offsetX, y: p.y * scale + offsetY)
}

func viewToBuffer(_ p: CGPoint, buffer: CGSize, view: CGSize) -> CGPoint {
    let scale = AspectFill.scale(buffer: buffer, view: view)
    guard scale > 0 else { return .zero }
    let offsetX = (view.width - buffer.width * scale) / 2
    let offsetY = (view.height - buffer.height * scale) / 2
    return CGPoint(x: (p.x - offsetX) / scale, y: (p.y - offsetY) / scale)
}
