import MetalKit
import SwiftUI

/// Drives the loop: engine.tick → solver.step → draw dye texture. The MTKView's
/// display link is the sim clock (fixed dt — semi-Lagrangian advection doesn't
/// care about hiccups).
final class SimRenderer: NSObject, MTKViewDelegate {
    let device: MTLDevice
    let engine: PourEngine
    private let queue: MTLCommandQueue
    private let renderPipeline: MTLRenderPipelineState

    init?(device: MTLDevice, engine: PourEngine) {
        guard let q = device.makeCommandQueue(),
              let lib = device.makeDefaultLibrary(),
              let vfn = lib.makeFunction(name: "v_fullscreen"),
              let ffn = lib.makeFunction(name: "f_latte") else { return nil }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vfn
        desc.fragmentFunction = ffn
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let pipe = try? device.makeRenderPipelineState(descriptor: desc) else { return nil }
        self.device = device
        self.engine = engine
        self.queue = q
        self.renderPipeline = pipe
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let cb = queue.makeCommandBuffer() else { return }

        if engine.tick(dt: 1.0 / 60.0) {
            engine.solver.reset(in: cb)
        }
        engine.solver.step(dt: 1.0 / 60.0, in: cb)

        if let rpd = view.currentRenderPassDescriptor,
           let enc = cb.makeRenderCommandEncoder(descriptor: rpd) {
            enc.setRenderPipelineState(renderPipeline)
            enc.setFragmentTexture(engine.solver.dyeTexture, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            enc.endEncoding()
            if let drawable = view.currentDrawable { cb.present(drawable) }
        }
        cb.commit()
    }
}

/// SwiftUI wrapper. Square by convention — the sim domain is the cup disc.
struct SimView: UIViewRepresentable {
    let engine: PourEngine

    func makeCoordinator() -> SimRenderer? {
        guard let dev = engine.solver.device as MTLDevice? else { return nil }
        return SimRenderer(device: dev, engine: engine)
    }

    func makeUIView(context: Context) -> MTKView {
        let v = MTKView(frame: .zero, device: engine.solver.device)
        v.delegate = context.coordinator
        v.preferredFramesPerSecond = 60
        v.colorPixelFormat = .bgra8Unorm
        v.clearColor = MTLClearColor(red: 0.12, green: 0.12, blue: 0.12, alpha: 1)
        return v
    }

    func updateUIView(_ uiView: MTKView, context: Context) {}
}
