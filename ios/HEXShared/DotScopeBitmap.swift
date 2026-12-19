import Accelerate
import CoreVideo
import IOSurface
import simd

/// The dots' grid in pixels: each dot has its own square cell. One surface holds the dots and,
/// below them, the glow to scale up behind them, because each surface costs two kernel calls a
/// frame to lock and unlock. The glow has one pixel per dot inside a ring of clear ones, so it
/// fades out past the outer dots. A clear row parts the two, because scaling the glow up blends
/// in half a pixel from outside it.
struct DotScopeGrid: Equatable {
    let columns: Int
    let rows: Int
    let cell: Int

    var dotsSize: (width: Int, height: Int) { (columns * cell, rows * cell) }
    var glowSize: (width: Int, height: Int) { (columns + 2, rows + 2) }
    var glowTop: Int { dotsSize.height + 1 }
    var surfaceSize: (width: Int, height: Int) { (max(dotsSize.width, glowSize.width), glowTop + glowSize.height) }
}

/// Draws the Dot Scope on the CPU. Any Metal rendering, however small, costs the process about
/// 30 MB of driver memory, and older iPhones allow the whole keyboard extension 77 MB.
///
/// It draws into surfaces shared with the render server, because allocating, sending and freeing
/// an image every frame costs more than drawing it.
final class DotScopeRenderer {
    let grid: DotScopeGrid
    /// Core Animation shows a surface only when a layer's contents change to it, and may still be
    /// reading the last two.
    private let frames: [IOSurface]
    private var next = 0
    private let stamps: DotStamps
    private var layout: DotLayout?

    init(grid: DotScopeGrid) {
        self.grid = grid
        frames = (0..<3).map { _ in
            let surface = IOSurface(properties: [
                .width: grid.surfaceSize.width, .height: grid.surfaceSize.height,
                .bytesPerElement: 4, .pixelFormat: kCVPixelFormatType_32BGRA,
            ])!
            surface.setAttachment(CGColorSpace(name: CGColorSpace.sRGB)!.copyPropertyList()!, forKey: kIOSurfaceColorSpace as String)
            return surface
        }
        stamps = DotStamps(cell: grid.cell)
    }

    /// The simulation's current frame, premultiplied, laid out as `grid` says.
    func draw(_ simulation: DotScopeSimulation, look: DotScopeLook, isDark: Bool) -> IOSurface {
        // Read once: a class property read per dot costs more than the drawing.
        let (grid, stamps, tuning, dots, pose) = (grid, stamps, simulation.tuning, simulation.dots, simulation.pose)
        let key = DotLayout.Key(tuning: tuning, look: look, leadingInset: pose.leadingInset, trailingInset: pose.trailingInset)
        if layout?.key != key {
            layout = DotLayout(key: key, grid: grid)
        }
        let places = layout!.places

        let strip = look == .strip
        let palette = strip
            ? DotScopePalette.strip(isDark: isDark, pose: pose, saturation: tuning.saturation)
            : DotScopePalette.palette(isDark: isDark, pose: pose, saturation: tuning.saturation)
        let unlit: Float = strip ? (isDark ? 0.07 : 0.085) : (isDark ? 0.055 : 0.10)
        let full: Float = strip ? (isDark ? 0.96 : 1.0) : (isDark ? 0.85 : 0.88)
        let curve: Float = isDark ? 0.9 : strip ? 0.75 : 0.76
        let rest = unlit * (0.5 + 0.5 * max(pose.live, pose.cool)) * pose.grid

        let mid = mix(palette.base, palette.core, 0.5)
        let glowColor = strip ? mid : isDark ? saturate(mid, 1.5) : mix(saturate(palette.base, 1.8), .one, 0.12)
        let glowStrength = pose.opacity * (strip
            ? (isDark ? 0.26 : 0.10) * DotScopeLook.stripGlow
            : (isDark ? 0.30 : 0.18) * 0.55)
        let lobe = min(1, pose.glow * 0.85 + 0.045 * max(pose.live, pose.cool * 0.6))
        let underLit = strip ? spreadLight(dots, columns: grid.columns, rows: grid.rows) : []

        let frame = frames[next]
        next = (next + 1) % frames.count
        frame.lock(seed: nil)
        let pixels = frame.baseAddress.assumingMemoryBound(to: UInt32.self)
        let stride = frame.bytesPerRow / 4
        for j in 0..<grid.rows {
            let glowRow = pixels + (grid.glowTop + 1 + j) * stride + 1
            for i in 0..<grid.columns {
                let index = j * grid.columns + i
                let place = places[index]

                // Under the lit dots, or a soft lobe beside each button.
                func lobeAt(_ distance: Float, _ g: Float) -> Float {
                    let dx = distance - 28
                    let sx = dx > 0 ? 34 + 36 * g : 26
                    let sy = 0.44 * (0.85 + 0.15 * g)
                    return g * exp(-dx * dx / (2 * sx * sx) - place.height * place.height / (2 * sy * sy))
                }
                let light = strip
                    ? 1 - exp(-0.9 * underLit[index])
                    : lobeAt(place.leading, lobe) + lobeAt(tuning.width - place.leading, lobe * 0.92)
                glowRow[i] = premultiplied(glowColor, alpha: light * place.glow * glowStrength)

                let power = max(dots[index].x, 1e-5)
                let fresh = dots[index].y
                let floor = rest * place.rest
                let alpha = floor + (full - floor) * pow(power, curve * mix(1.4, 1, fresh))
                let color = premultiplied(
                    mix(palette.base, palette.core, min(0.9, power * power * 1.1) * mix(0.3, 1, fresh)),
                    alpha: place.shown * pose.opacity * alpha
                )
                // In cells.
                let radius = (0.25 + 0.17 * pow(power, 0.6))
                    * mix(1, mix(0.82, 1, fresh), smoothstep(0.03, 0.2, power))
                stamps.stamp(color, radius: radius, at: pixels + (j * stride + i) * grid.cell, stride: stride)
            }
        }
        frame.unlock(seed: nil)
        return frame
    }
}

/// Every dot fits inside its own cell of whole pixels, so a few sizes of dot, drawn once, are
/// stamped without blending.
private struct DotStamps {
    private static let sizes = 32
    /// In cells.
    private static let radii: ClosedRange<Float> = 0.2...0.42
    private static let step = (radii.upperBound - radii.lowerBound) / Float(sizes - 1)
    private let cell: Int
    /// Each size's coverage, out of 256.
    private let coverage: [UInt32]

    init(cell: Int) {
        self.cell = cell
        coverage = (0..<Self.sizes).flatMap { size in
            let radius = (Self.radii.lowerBound + Float(size) * Self.step) * Float(cell)
            return (0..<cell * cell).map { pixel in
                let at = SIMD2(Float(pixel % cell), Float(pixel / cell)) - Float(cell - 1) * 0.5
                return UInt32(smoothstep(0.75, -0.75, length(at) - radius) * 256)
            }
        }
    }

    func stamp(_ color: UInt32, radius: Float, at corner: UnsafeMutablePointer<UInt32>, stride: Int) {
        let size = Int((radius - Self.radii.lowerBound) / Self.step + 0.5)
        coverage.withUnsafeBufferPointer { coverage in
            for row in 0..<cell {
                let stamp = coverage.baseAddress! + (size * cell + row) * cell
                let pixels = corner + row * stride
                for column in 0..<cell {
                    pixels[column] = scaled(color, by: stamp[column])
                }
            }
        }
    }
}

/// What each dot's place in the view does to it, which holds from frame to frame.
private struct DotLayout {
    struct Key: Equatable {
        let tuning: DotScopeTuning
        let look: DotScopeLook
        let leadingInset: Float
        let trailingInset: Float
    }

    struct Place {
        /// In points from the view's leading edge.
        let leading: Float
        /// From the middle (0) to the view's top or bottom edge (1).
        let height: Float
        /// How much of the dot, the glow on it and the unlit dot's light show here.
        let shown: Float
        let glow: Float
        let rest: Float
    }

    let key: Key
    let places: [Place]

    init(key: Key, grid: DotScopeGrid) {
        self.key = key
        let (tuning, strip) = (key.tuning, key.look == .strip)
        let half = SIMD2(tuning.width, tuning.height) * 0.5
        let rimFade: (Float, Float) = strip ? (1.4, 4.6) : (2.0, 6.2)
        places = (0..<grid.rows * grid.columns).map { index in
            // In points from the view's center.
            let x = (Float(index % grid.columns) - Float(grid.columns - 1) * 0.5) * tuning.spacing
            let y = (Float(index / grid.columns) - Float(grid.rows - 1) * 0.5) * tuning.spacing
            let round = half.y - sqrt(max(half.y * half.y - y * y, 0))
            /// The dots fade out beside the buttons and along the capsule's round ends.
            func side(inset: Float, distance: Float) -> Float {
                let fade = smoothstep(inset + round, inset + round + tuning.windowFade, distance)
                return inset > 0.5 ? fade : mix(1, fade, 0.72)
            }
            let window = min(
                side(inset: key.leadingInset, distance: half.x + x),
                side(inset: key.trailingInset, distance: half.x - x)
            )
            let rim = half.y - length(SIMD2(max(abs(x) - half.x + half.y, 0), y))
            let edge = smoothstep(1, 8, half.x - abs(x)) * smoothstep(1, 8, half.y - abs(y))
            return Place(
                leading: half.x + x,
                height: abs(y) / half.y,
                shown: window * smoothstep(rimFade.0, rimFade.1, rim),
                glow: strip ? window * edge : window,
                rest: 1 - 0.7 * smoothstep(0.35, 0.95, abs(y) / half.y)
            )
        }
    }
}

/// How a lit dot's glow falls off over the three dots on every side.
private let spread: [Float] = (-3...3).flatMap { y in
    (-3...3).map { x in exp(-Float(x * x + y * y) / (2 * 1.35 * 1.35)) }
}

/// Each dot's light blurred over the dots within three of it.
private func spreadLight(_ dots: [SIMD2<Float>], columns: Int, rows: Int) -> [Float] {
    let (width, height) = (columns + 6, rows + 6)
    var lit = [Float](repeating: 0, count: width * height)
    for j in 0..<rows {
        for i in 0..<columns {
            let power = dots[j * columns + i].x
            lit[(j + 3) * width + i + 3] = power * power
        }
    }
    let blurred = vDSP.convolve(
        lit, rowCount: height, columnCount: width, withKernel: spread, kernelRowCount: 7, kernelColumnCount: 7
    )
    return (0..<rows).flatMap { j in blurred[((j + 3) * width + 3)...].prefix(columns) }
}

private func premultiplied(_ color: SIMD3<Float>, alpha: Float) -> UInt32 {
    let alpha = simd_clamp(alpha, 0, 1) * 255
    let c = color * alpha + 0.5
    // One channel at a time: Swift's SIMD integer conversion cost more than the rest of the dot.
    return UInt32(alpha + 0.5) << 24 | UInt32(c.x) << 16 | UInt32(c.y) << 8 | UInt32(c.z)
}

/// Scales two channels at a time, each with 16 bits to itself. `amount` is out of 256. Overflow
/// checks would keep the compiler from scaling several pixels at once.
private func scaled(_ pixel: UInt32, by amount: UInt32) -> UInt32 {
    let mask: UInt32 = 0xFF00FF
    let half: UInt32 = 0x800080
    let redBlue = (pixel & mask) &* amount &+ half
    let alphaGreen = (pixel >> 8 & mask) &* amount &+ half
    return (redBlue >> 8 & mask) | (alphaGreen & ~mask)
}

private func smoothstep(_ a: Float, _ b: Float, _ x: Float) -> Float {
    let t = simd_clamp((x - a) / (b - a), 0, 1)
    return t * t * (3 - 2 * t)
}

private func mix(_ a: Float, _ b: Float, _ t: Float) -> Float { a + (b - a) * t }

private func mix(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ t: Float) -> SIMD3<Float> { a + (b - a) * t }

private func saturate(_ color: SIMD3<Float>, _ amount: Float) -> SIMD3<Float> {
    let luma = SIMD3<Float>(repeating: dot(color, SIMD3(0.299, 0.587, 0.114)))
    return simd_clamp(luma + (color - luma) * amount, .zero, .one)
}
