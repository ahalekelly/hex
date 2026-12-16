import CoreGraphics
import simd

/// Draws the Dot Scope on the CPU. Any Metal rendering, however small, costs the process about
/// 30 MB of driver memory, and older iPhones allow the whole keyboard extension 77 MB.
extension DotScopeSimulation {
    /// The current frame, as large as the tuning was fitted to. Positions are in points from its
    /// center (x right, y down).
    func image(scale displayScale: CGFloat, look: DotScopeLook, isDark: Bool) -> CGImage {
        // Read once: a class property read per pixel costs more than the drawing.
        let (tuning, columns, rows, dots, pose) = (tuning, columns, rows, dots, pose)
        let scale = Float(displayScale)
        let pixels = SIMD2(Int((tuning.width * scale).rounded()), Int((tuning.height * scale).rounded()))
        let pitch = tuning.spacing
        let half = SIMD2(tuning.width, tuning.height) * 0.5
        let middle = SIMD2(Float(columns - 1), Float(rows - 1)) * 0.5
        let strip = look == .strip
        let palette = strip
            ? DotScopePalette.strip(isDark: isDark, pose: pose, saturation: tuning.saturation)
            : DotScopePalette.palette(isDark: isDark, pose: pose, saturation: tuning.saturation)

        /// The dots fade out beside the buttons and along the capsule's round ends.
        func window(_ p: SIMD2<Float>) -> Float {
            let rim = half.y - sqrt(max(half.y * half.y - p.y * p.y, 0))
            func side(inset: Float, distance: Float) -> Float {
                let fade = smoothstep(inset + rim, inset + rim + tuning.windowFade, distance)
                return inset > 0.5 ? fade : mix(1, fade, 0.72)
            }
            return min(
                side(inset: pose.leadingInset, distance: half.x + p.x),
                side(inset: pose.trailingInset, distance: half.x - p.x)
            )
        }

        let context = bitmap(width: pixels.x, height: pixels.y)

        // The glow is smooth, so it is drawn one pixel per dot and scaled up.
        let margin = SIMD2(
            Int(((tuning.width / pitch - Float(columns)) / 2).rounded(.up)),
            Int(((tuning.height / pitch - Float(rows)) / 2).rounded(.up))
        )
        let glowSize = SIMD2(columns, rows) &+ 2 &* margin
        let glowContext = bitmap(width: glowSize.x, height: glowSize.y)
        let glowPixels = glowContext.data!.assumingMemoryBound(to: UInt32.self)
        let mid = mix(palette.base, palette.core, 0.5)
        let glowColor = packed(strip ? mid : isDark ? saturate(mid, 1.5) : mix(saturate(palette.base, 1.8), .one, 0.12))
        let glowStrength = pose.opacity * (strip
            ? (isDark ? 0.26 : 0.10) * DotScopeLook.stripGlow
            : (isDark ? 0.30 : 0.18) * 0.55)
        let lobe = min(1, pose.glow * 0.85 + 0.045 * max(pose.live, pose.cool * 0.6))
        let spread = (-3...3).map { exp(-Float($0 * $0) / (2 * 1.35 * 1.35)) }
        var lit = [Float](repeating: 0, count: dots.count)
        if strip {
            for j in 0..<rows {
                for i in 0..<columns {
                    let power = dots[j * columns + i].x
                    lit[j * columns + i] = power * power * window((SIMD2(Float(i), Float(j)) - middle) * pitch)
                }
            }
        }
        for y in 0..<glowSize.y {
            for x in 0..<glowSize.x {
                let i = x - margin.x
                let j = y - margin.y
                let p = (SIMD2(Float(i), Float(j)) - middle) * pitch
                var glow: Float
                if strip {
                    // Under the lit dots, falling to zero inside the view.
                    var sum: Float = 0
                    for dj in -3...3 where (0..<rows).contains(j + dj) {
                        for di in -3...3 where (0..<columns).contains(i + di) {
                            sum += lit[(j + dj) * columns + i + di] * spread[di + 3] * spread[dj + 3]
                        }
                    }
                    let edge = half - abs(p)
                    glow = (1 - exp(-0.9 * sum)) * smoothstep(1, 8, edge.x) * smoothstep(1, 8, edge.y)
                } else {
                    // A soft lobe beside each button.
                    func lobeAt(_ distance: Float, _ g: Float) -> Float {
                        let dx = distance - 28
                        let sx = dx > 0 ? 34 + 36 * g : 26
                        let sy = 0.44 * (0.85 + 0.15 * g)
                        let yn = p.y / half.y
                        return g * exp(-dx * dx / (2 * sx * sx) - yn * yn / (2 * sy * sy))
                    }
                    glow = lobeAt(half.x + p.x, lobe) + lobeAt(half.x - p.x, lobe * 0.92)
                }
                glow *= glowStrength * window(p)
                blend(glowColor, alpha: glow, over: &glowPixels[y * glowSize.x + x])
            }
        }
        let cell = CGFloat(pitch) * displayScale
        let glowRect = CGSize(width: CGFloat(glowSize.x) * cell, height: CGFloat(glowSize.y) * cell)
        context.interpolationQuality = .low
        context.draw(glowContext.makeImage()!, in: CGRect(
            x: (CGFloat(pixels.x) - glowRect.width) / 2, y: (CGFloat(pixels.y) - glowRect.height) / 2,
            width: glowRect.width, height: glowRect.height
        ))

        let bitmapPixels = context.data!.assumingMemoryBound(to: UInt32.self)
        let unlit: Float = strip ? (isDark ? 0.07 : 0.085) : (isDark ? 0.055 : 0.10)
        let full: Float = strip ? (isDark ? 0.96 : 1.0) : (isDark ? 0.85 : 0.88)
        let curve: Float = isDark ? 0.9 : strip ? 0.75 : 0.76
        let rest = unlit * (0.5 + 0.5 * max(pose.live, pose.cool)) * pose.grid
        for j in 0..<rows {
            for i in 0..<columns {
                let center = (SIMD2(Float(i), Float(j)) - middle) * pitch
                let rim = half.y - length(SIMD2(max(abs(center.x) - half.x + half.y, 0), center.y))
                let win = window(center)
                let shown = win * pose.opacity * (strip ? smoothstep(1.4, 4.6, rim) : smoothstep(2.0, 6.2, rim))
                guard shown > 0.001 else { continue }

                let power = max(dots[j * columns + i].x, 1e-5)
                let fresh = dots[j * columns + i].y
                let floor = rest * (1 - 0.7 * smoothstep(0.35, 0.95, abs(center.y) / half.y))
                let alpha = shown * (floor + (full - floor) * pow(power, curve * mix(1.4, 1, fresh)))
                let color = packed(mix(palette.base, palette.core, min(0.9, power * power * 1.1) * mix(0.3, 1, fresh)))
                // Pixels from here on.
                var radius = (0.25 + 0.17 * pow(power, 0.6)) * pitch * scale
                radius *= mix(1, mix(0.82, 1, fresh), smoothstep(0.03, 0.2, power))
                var softness: Float = 1.5
                var halo: Float = 0
                var haloLength: Float = 1
                if !strip {
                    let blur = 1 - win
                    radius *= 1 + 0.35 * blur
                    softness = 1 + 2.6 * blur * scale
                    halo = 0.20 * power * power * shown
                    haloLength = (0.12 + 0.20 * blur) * pitch * scale
                }
                let reach = radius + max(softness / 2, haloLength * log(max(1, halo * 512)))
                let at = center * scale + SIMD2(Float(pixels.x), Float(pixels.y)) * 0.5 - 0.5
                let low = simd_max(SIMD2<Int>((at - reach).rounded(.up)), .zero)
                let high = simd_min(SIMD2<Int>((at + reach).rounded(.down)), pixels &- 1)
                for y in low.y...high.y {
                    for x in low.x...high.x {
                        let distance = length(SIMD2(Float(x), Float(y)) - at) - radius
                        let ramp = simd_clamp(0.5 - distance / softness, 0, 1)
                        let coverage = strip ? ramp * ramp * (3 - 2 * ramp) : ramp
                        let haloAlpha = halo > 0 ? halo * exp(-max(distance, 0) / haloLength) * (1 - coverage) : 0
                        blend(color, alpha: alpha * coverage + haloAlpha, over: &bitmapPixels[y * pixels.x + x])
                    }
                }
            }
        }
        return context.makeImage()!
    }
}

/// A clear BGRA bitmap, premultiplied, its rows packed.
private func bitmap(width: Int, height: Int) -> CGContext {
    CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    )!
}

private func packed(_ color: SIMD3<Float>) -> UInt32 {
    let c = color * 255
    return 0xFF00_0000 | UInt32(c.x.rounded()) << 16 | UInt32(c.y.rounded()) << 8 | UInt32(c.z.rounded())
}

/// Composites two channels at a time, each with 16 bits to itself.
private func blend(_ color: UInt32, alpha: Float, over pixel: inout UInt32) {
    let alpha = UInt32(simd_clamp(alpha, 0, 1) * 256 + 0.5)
    let keep = 256 - alpha
    let mask: UInt32 = 0xFF00FF
    let half: UInt32 = 0x800080
    let redBlue = (color & mask) * alpha + (pixel & mask) * keep + half
    let alphaGreen = (color >> 8 & mask) * alpha + (pixel >> 8 & mask) * keep + half
    pixel = (redBlue >> 8 & mask) | (alphaGreen & ~mask)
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
