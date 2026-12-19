import Accelerate
import CoreGraphics
import simd

/// Draws the Dot Scope on the CPU. Any Metal rendering, however small, costs the process about
/// 30 MB of driver memory, and older iPhones allow the whole keyboard extension 77 MB.
extension DotScopeSimulation {
    /// The current frame: the dots, and the glow to scale up behind them, which has one pixel
    /// per dot inside a ring of clear ones, so it fades out past the outer dots. Both sit
    /// centered in the tuning's bounds.
    func images(scale: CGFloat, look: DotScopeLook, isDark: Bool) -> (dots: CGImage, glow: CGImage) {
        // Read once: a class property read per dot costs more than the drawing.
        let (tuning, columns, rows, dots, pose) = (tuning, columns, rows, dots, pose)
        let pitch = tuning.spacing
        let cell = Int((pitch * Float(scale)).rounded())
        let half = SIMD2(tuning.width, tuning.height) * 0.5
        let gridHalf = SIMD2(Float(columns), Float(rows)) * 0.5 * pitch
        let strip = look == .strip
        let palette = strip
            ? DotScopePalette.strip(isDark: isDark, pose: pose, saturation: tuning.saturation)
            : DotScopePalette.palette(isDark: isDark, pose: pose, saturation: tuning.saturation)

        // Every dot fits inside its own cell of whole pixels, so a few sizes of dot, drawn once
        // a frame, are stamped without blending.
        let sizes = 32
        let smallest = 0.2 * Float(cell)
        let sizeStep = 0.22 * Float(cell) / Float(sizes - 1)
        var stamps = [UInt32](repeating: 0, count: sizes * cell * cell)
        for size in 0..<sizes {
            let radius = smallest + Float(size) * sizeStep
            for y in 0..<cell {
                for x in 0..<cell {
                    let distance = length(SIMD2(Float(x), Float(y)) - Float(cell - 1) * 0.5) - radius
                    stamps[(size * cell + y) * cell + x] = UInt32(smoothstep(0.75, -0.75, distance) * 256)
                }
            }
        }

        let unlit: Float = strip ? (isDark ? 0.07 : 0.085) : (isDark ? 0.055 : 0.10)
        let full: Float = strip ? (isDark ? 0.96 : 1.0) : (isDark ? 0.85 : 0.88)
        let curve: Float = isDark ? 0.9 : strip ? 0.75 : 0.76
        let rest = unlit * (0.5 + 0.5 * max(pose.live, pose.cool)) * pose.grid
        let rimFade: (Float, Float) = strip ? (1.4, 4.6) : (2.0, 6.2)

        let mid = mix(palette.base, palette.core, 0.5)
        let glowColor = strip ? mid : isDark ? saturate(mid, 1.5) : mix(saturate(palette.base, 1.8), .one, 0.12)
        let glowStrength = pose.opacity * (strip
            ? (isDark ? 0.26 : 0.10) * DotScopeLook.stripGlow
            : (isDark ? 0.30 : 0.18) * 0.55)
        let lobe = min(1, pose.glow * 0.85 + 0.045 * max(pose.live, pose.cool * 0.6))
        let underLit = strip ? spreadLight(dots, columns: columns, rows: rows) : []

        let dotsContext = bitmap(width: columns * cell, height: rows * cell)
        let glowContext = bitmap(width: columns + 2, height: rows + 2)
        let dotsPixels = dotsContext.data!.assumingMemoryBound(to: UInt32.self)
        let glowPixels = glowContext.data!.assumingMemoryBound(to: UInt32.self)
        for j in 0..<rows {
            let y = (Float(j) + 0.5) * pitch - gridHalf.y
            let floor = rest * (1 - 0.7 * smoothstep(0.35, 0.95, abs(y) / half.y))
            let round = half.y - sqrt(max(half.y * half.y - y * y, 0))
            for i in 0..<columns {
                let x = (Float(i) + 0.5) * pitch - gridHalf.x
                let index = j * columns + i

                /// The dots fade out beside the buttons and along the capsule's round ends.
                func side(inset: Float, distance: Float) -> Float {
                    let fade = smoothstep(inset + round, inset + round + tuning.windowFade, distance)
                    return inset > 0.5 ? fade : mix(1, fade, 0.72)
                }
                let window = min(
                    side(inset: pose.leadingInset, distance: half.x + x),
                    side(inset: pose.trailingInset, distance: half.x - x)
                )

                // Under the lit dots, or a soft lobe beside each button.
                func lobeAt(_ distance: Float, _ g: Float) -> Float {
                    let dx = distance - 28
                    let sx = dx > 0 ? 34 + 36 * g : 26
                    let sy = 0.44 * (0.85 + 0.15 * g)
                    let yn = y / half.y
                    return g * exp(-dx * dx / (2 * sx * sx) - yn * yn / (2 * sy * sy))
                }
                let light = strip
                    ? (1 - exp(-0.9 * underLit[index])) * smoothstep(1, 8, half.x - abs(x)) * smoothstep(1, 8, half.y - abs(y))
                    : lobeAt(half.x + x, lobe) + lobeAt(half.x - x, lobe * 0.92)
                glowPixels[(j + 1) * (columns + 2) + i + 1] = premultiplied(glowColor, alpha: light * window * glowStrength)

                let rim = half.y - length(SIMD2(max(abs(x) - half.x + half.y, 0), y))
                let shown = window * pose.opacity * smoothstep(rimFade.0, rimFade.1, rim)
                guard shown > 0.001 else { continue }
                let power = max(dots[index].x, 1e-5)
                let fresh = dots[index].y
                let alpha = shown * (floor + (full - floor) * pow(power, curve * mix(1.4, 1, fresh)))
                let color = premultiplied(
                    mix(palette.base, palette.core, min(0.9, power * power * 1.1) * mix(0.3, 1, fresh)), alpha: alpha
                )
                let radius = (0.25 + 0.17 * pow(power, 0.6)) * Float(cell)
                    * mix(1, mix(0.82, 1, fresh), smoothstep(0.03, 0.2, power))
                let size = Int((radius - smallest) / sizeStep + 0.5)
                let corner = dotsPixels + (j * columns * cell + i) * cell
                stamps.withUnsafeBufferPointer { stamps in
                    for row in 0..<cell {
                        let stamp = stamps.baseAddress! + (size * cell + row) * cell
                        let pixels = corner + row * columns * cell
                        for column in 0..<cell {
                            pixels[column] = scaled(color, by: stamp[column])
                        }
                    }
                }
            }
        }
        return (dotsContext.makeImage()!, glowContext.makeImage()!)
    }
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
    let falloff = (-3...3).map { exp(-Float($0 * $0) / (2 * 1.35 * 1.35)) }
    let blurred = vDSP.convolve(
        lit, rowCount: height, columnCount: width,
        withKernel: falloff.flatMap { a in falloff.map { a * $0 } }, kernelRowCount: 7, kernelColumnCount: 7
    )
    return (0..<rows).flatMap { j in blurred[((j + 3) * width + 3)...].prefix(columns) }
}

/// A clear BGRA bitmap, premultiplied, its rows packed.
private func bitmap(width: Int, height: Int) -> CGContext {
    CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    )!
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
