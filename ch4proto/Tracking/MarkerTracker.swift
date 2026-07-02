import CoreGraphics
import CoreVideo
import Foundation

/// CPU HSV blob tracker for the two green pitcher markers. Downsamples the
/// BGRA buffer on a stride grid, thresholds on hue/sat/value, labels connected
/// components with an explicit-stack flood fill (no recursion — grids can be
/// large enough to blow the call stack), then keeps the two biggest blobs.
final class MarkerTracker {
    // downsample stride (both axes) — full-res accuracy isn't needed for a
    // handful of blob centroids, and this keeps the per-frame CPU cost low.
    private let stride = 4
    private let minComponentPixels = 10

    private let smoothingAlpha: CGFloat = 0.35
    private var smoothedA: CGPoint?
    private var smoothedB: CGPoint?
    private var smoothedSizeA: CGFloat?
    private var smoothedSizeB: CGFloat?

    // Single-frame dropout tolerance: a missed detection coasts on the last
    // smoothed pair for a few frames rather than snapping tilt to 0.
    private let maxGraceFrames = 12
    private var graceRemaining = 0

    /// True when the pair most recently returned by `process` came from the
    /// grace period (i.e. this frame's own detection failed).
    private(set) var isCoasting = false

    func resetSmoothing() {
        smoothedA = nil
        smoothedB = nil
        smoothedSizeA = nil
        smoothedSizeB = nil
        graceRemaining = 0
    }

    /// Returns (a, b) marker centroids plus their smoothed major-axis sizes
    /// (full-res px), in full-res buffer pixel coords, or nil if fewer than two
    /// valid blobs were found this frame (and grace has run out).
    func process(_ pixelBuffer: CVPixelBuffer, cupCenter: CGPoint?) -> (a: CGPoint, b: CGPoint, sizeA: CGFloat, sizeB: CGFloat)? {
        guard let blobs = findTopTwoBlobs(pixelBuffer) else {
            if graceRemaining > 0, let a = smoothedA, let b = smoothedB,
               let sa = smoothedSizeA, let sb = smoothedSizeB {
                graceRemaining -= 1
                isCoasting = true
                return (a, b, sa, sb)
            }
            resetSmoothing()
            isCoasting = false
            return nil
        }
        graceRemaining = maxGraceFrames
        isCoasting = false
        let (raw1, raw2) = (blobs[0], blobs[1])

        let rawA: (center: CGPoint, size: CGFloat)
        let rawB: (center: CGPoint, size: CGFloat)
        if let prevA = smoothedA, let prevB = smoothedB {
            // Once acquired, keep identity stable by matching to the previous
            // smoothed pair (nearest total distance) rather than re-deriving
            // from cupCenter every frame — avoids an A/B flip near the
            // midpoint between the two markers.
            let straight = distance(raw1.center, prevA) + distance(raw2.center, prevB)
            let swapped = distance(raw1.center, prevB) + distance(raw2.center, prevA)
            if straight <= swapped {
                rawA = raw1; rawB = raw2
            } else {
                rawA = raw2; rawB = raw1
            }
        } else if let cup = cupCenter {
            // Fresh acquisition: a = blob closer to the cup/rim center (spout side).
            if distance(raw1.center, cup) <= distance(raw2.center, cup) {
                rawA = raw1; rawB = raw2
            } else {
                rawA = raw2; rawB = raw1
            }
        } else {
            // No cup reference yet: a = leftmost.
            if raw1.center.x <= raw2.center.x {
                rawA = raw1; rawB = raw2
            } else {
                rawA = raw2; rawB = raw1
            }
        }

        let a = ema(rawA.center, previous: &smoothedA)
        let b = ema(rawB.center, previous: &smoothedB)
        let sizeA = emaScalar(rawA.size, previous: &smoothedSizeA)
        let sizeB = emaScalar(rawB.size, previous: &smoothedSizeB)
        return (a, b, sizeA, sizeB)
    }

    private func ema(_ raw: CGPoint, previous: inout CGPoint?) -> CGPoint {
        guard let prev = previous else {
            previous = raw
            return raw
        }
        let s = CGPoint(x: smoothingAlpha * raw.x + (1 - smoothingAlpha) * prev.x,
                         y: smoothingAlpha * raw.y + (1 - smoothingAlpha) * prev.y)
        previous = s
        return s
    }

    private func emaScalar(_ raw: CGFloat, previous: inout CGFloat?) -> CGFloat {
        guard let prev = previous else {
            previous = raw
            return raw
        }
        let s = smoothingAlpha * raw + (1 - smoothingAlpha) * prev
        previous = s
        return s
    }

    private func distance(_ p: CGPoint, _ q: CGPoint) -> CGFloat {
        hypot(p.x - q.x, p.y - q.y)
    }

    // MARK: - blob finding

    private struct Component {
        var count: Int
        var sumX: Int
        var sumY: Int
        var minX: Int
        var maxX: Int
        var minY: Int
        var maxY: Int
    }

    private func findTopTwoBlobs(_ pixelBuffer: CVPixelBuffer) -> [(center: CGPoint, size: CGFloat)]? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let buf = base.assumingMemoryBound(to: UInt8.self)

        let gw = width / stride
        let gh = height / stride
        guard gw > 0, gh > 0 else { return nil }

        var mask = [Bool](repeating: false, count: gw * gh)

        for gy in 0..<gh {
            let y = gy * stride
            let rowPtr = buf + y * bytesPerRow
            for gx in 0..<gw {
                let x = gx * stride
                let px = rowPtr + x * 4   // BGRA
                let b = Float(px[0]) / 255
                let g = Float(px[1]) / 255
                let r = Float(px[2]) / 255

                let maxc = max(r, max(g, b))
                let minc = min(r, min(g, b))
                let delta = maxc - minc
                let value = maxc
                let saturation = maxc > 0 ? delta / maxc : 0

                var hue: Float = 0
                if delta > 0 {
                    if maxc == r {
                        hue = 60 * (((g - b) / delta).truncatingRemainder(dividingBy: 6))
                    } else if maxc == g {
                        hue = 60 * ((b - r) / delta + 2)
                    } else {
                        hue = 60 * ((r - g) / delta + 4)
                    }
                    if hue < 0 { hue += 360 }
                }

                if hue >= 80, hue <= 170, saturation > 0.28, value > 0.2 {
                    mask[gy * gw + gx] = true
                }
            }
        }

        var visited = [Bool](repeating: false, count: gw * gh)
        var components: [Component] = []
        var stack: [(Int, Int)] = []

        for gy in 0..<gh {
            for gx in 0..<gw {
                let idx = gy * gw + gx
                guard mask[idx], !visited[idx] else { continue }

                var count = 0, sumX = 0, sumY = 0
                var minX = gx, maxX = gx, minY = gy, maxY = gy
                stack.removeAll(keepingCapacity: true)
                stack.append((gx, gy))
                visited[idx] = true

                while let (cx, cy) = stack.popLast() {
                    count += 1
                    sumX += cx
                    sumY += cy
                    if cx < minX { minX = cx }
                    if cx > maxX { maxX = cx }
                    if cy < minY { minY = cy }
                    if cy > maxY { maxY = cy }

                    let neighbors = [(cx - 1, cy), (cx + 1, cy), (cx, cy - 1), (cx, cy + 1)]
                    for (nx, ny) in neighbors {
                        guard nx >= 0, nx < gw, ny >= 0, ny < gh else { continue }
                        let nidx = ny * gw + nx
                        if mask[nidx], !visited[nidx] {
                            visited[nidx] = true
                            stack.append((nx, ny))
                        }
                    }
                }

                if count >= minComponentPixels {
                    components.append(Component(count: count, sumX: sumX, sumY: sumY,
                                                minX: minX, maxX: maxX, minY: minY, maxY: maxY))
                }
            }
        }

        guard components.count >= 2 else { return nil }
        components.sort { $0.count > $1.count }

        return components.prefix(2).map { c in
            let gx = CGFloat(c.sumX) / CGFloat(c.count)
            let gy = CGFloat(c.sumY) / CGFloat(c.count)
            // Major axis of the blob's bounding box, in full-res px. A circular
            // sticker projects to an ellipse whose major axis is tilt-invariant,
            // so this tracks distance-to-camera (height) independent of tilt.
            let boxWidth = CGFloat(c.maxX - c.minX + 1)
            let boxHeight = CGFloat(c.maxY - c.minY + 1)
            let size = max(boxWidth, boxHeight) * CGFloat(stride)
            return (CGPoint(x: gx * CGFloat(stride), y: gy * CGFloat(stride)), size)
        }
    }
}
