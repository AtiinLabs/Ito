import UIKit
import CoreGraphics
import SwiftUI

public struct ThemeColors: Equatable, Sendable, Codable {
    public let dominantHex: String
    public let secondaryHex: String

    nonisolated public init(dominantHex: String, secondaryHex: String) {
        self.dominantHex = dominantHex
        self.secondaryHex = secondaryHex
    }
}

public final class ColorExtractor: Sendable {
    public static let shared = ColorExtractor()
    private init() {}

    public func extractColors(from image: UIImage) async -> ThemeColors? {
        guard let cgImage = image.cgImage else { return nil }

        return await Task.detached(priority: .userInitiated) {
            let width = 40
            let height = 40
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            var rawData = [UInt8](repeating: 0, count: width * height * 4)

            guard let context = CGContext(
                data: &rawData,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ) else {
                return nil
            }

            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

            struct ColorVec: Equatable {
                var r: Float, g: Float, b: Float
                func distanceSq(to other: ColorVec) -> Float {
                    let dr = r - other.r, dg = g - other.g, db = b - other.b
                    return dr * dr + dg * dg + db * db
                }
            }

            var pixels: [ColorVec] = []
            pixels.reserveCapacity(width * height)
            for i in stride(from: 0, to: rawData.count, by: 4) {
                let a = rawData[i + 3]
                if a > 127 { // Only somewhat opaque pixels
                    pixels.append(ColorVec(r: Float(rawData[i]), g: Float(rawData[i + 1]), b: Float(rawData[i + 2])))
                }
            }

            guard !pixels.isEmpty else { return nil }

            // K-Means with K=4
            let k = min(4, pixels.count)
            var centroids = (0..<k).map { i -> ColorVec in
                pixels[(i * pixels.count) / k] // rough scatter initialization
            }

            var clusters: [[ColorVec]] = Array(repeating: [], count: k)

            for _ in 0..<10 {
                clusters = Array(repeating: [], count: k)
                for p in pixels {
                    var minDist = Float.infinity
                    var bestIdx = 0
                    for i in 0..<k {
                        let d = p.distanceSq(to: centroids[i])
                        if d < minDist {
                            minDist = d
                            bestIdx = i
                        }
                    }
                    clusters[bestIdx].append(p)
                }

                var changed = false
                for i in 0..<k {
                    let cluster = clusters[i]
                    if cluster.isEmpty { continue }
                    var sumR: Float = 0, sumG: Float = 0, sumB: Float = 0
                    for c in cluster { sumR += c.r; sumG += c.g; sumB += c.b }
                    let count = Float(cluster.count)
                    let newC = ColorVec(r: sumR / count, g: sumG / count, b: sumB / count)
                    if newC.distanceSq(to: centroids[i]) > 1.0 { changed = true }
                    centroids[i] = newC
                }
                if !changed { break }
            }

            // Sort by size to find dominant
            let sortedIdx = (0..<k).sorted { clusters[$0].count > clusters[$1].count }
            let dom = centroids[sortedIdx[0]]

            // Try to find a secondary color that is somewhat different
            var sec = dom
            if sortedIdx.count > 1 {
                for i in 1..<sortedIdx.count {
                    let c = centroids[sortedIdx[i]]
                    if c.distanceSq(to: dom) > 2000 { // Ensuring accent has *some* contrast
                        sec = c
                        break
                    }
                }
                if sec == dom && sortedIdx.count > 1 {
                    sec = centroids[sortedIdx[1]]
                }
            }

            return ThemeColors(
                dominantHex: String(format: "#%02lX%02lX%02lX", Int(dom.r), Int(dom.g), Int(dom.b)),
                secondaryHex: String(format: "#%02lX%02lX%02lX", Int(sec.r), Int(sec.g), Int(sec.b))
            )
        }.value
    }

    /// Finds color families with enough coverage to represent the visible artwork,
    /// ignoring neutral pixels and isolated accents.
    public func extractArtworkColors(from image: UIImage) async -> ThemeColors? {
        guard let cgImage = image.cgImage else { return nil }

        return await Task.detached(priority: .userInitiated) {
            Self.artworkColors(in: cgImage)
        }.value
    }

    nonisolated private static func artworkColors(in image: CGImage) -> ThemeColors? {
        let side = 64
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              ),
              let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        context.interpolationQuality = .low
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))

        let bucketCount = 24
        var bins = [HueBin](repeating: HueBin(), count: bucketCount)
        var opaqueCount = 0
        for offset in stride(from: 0, to: context.bytesPerRow * side, by: 4) where pixels[offset + 3] >= 224 {
            opaqueCount += 1
            let r = Int(pixels[offset])
            let g = Int(pixels[offset + 1])
            let b = Int(pixels[offset + 2])
            let maximum = max(r, g, b)
            let chroma = maximum - min(r, g, b)
            guard chroma >= 32 else { continue }

            // HSV hue in units of 60 degrees; wrap the red bucket around zero.
            let segment: Double
            switch maximum {
            case r: segment = Double(g - b) / Double(chroma)
            case g: segment = 2 + Double(b - r) / Double(chroma)
            default: segment = 4 + Double(r - g) / Double(chroma)
            }
            let index = (Int((segment * 4).rounded()) + bucketCount) % bucketCount
            bins[index].count += 1
            bins[index].weight += chroma
            bins[index].r += r
            bins[index].g += g
            bins[index].b += b
        }

        let minimumCoverage = max(1, (opaqueCount + 49) / 50)
        func strongestHue(excluding nearby: Int? = nil) -> Int? {
            var best: Int?
            for index in bins.indices where bins[index].count >= minimumCoverage {
                if let nearby {
                    let distance = abs(nearby - index)
                    guard min(distance, bucketCount - distance) >= 3 else { continue }
                }
                if let best, bins[index].weight <= bins[best].weight { continue }
                best = index
            }
            return best
        }

        guard let dominant = strongestHue() else { return nil }
        let secondary = strongestHue(excluding: dominant) ?? dominant
        return ThemeColors(dominantHex: bins[dominant].hex, secondaryHex: bins[secondary].hex)
    }

    nonisolated private struct HueBin {
        var count = 0
        var weight = 0
        var r = 0
        var g = 0
        var b = 0

        var hex: String {
            String(format: "#%02X%02X%02X", r / count, g / count, b / count)
        }
    }
}

public extension Color {
    init(hex: String) {
        let hex = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&int)
        let a, r, g, b: UInt64
        switch hex.count {
        case 3: // RGB (12-bit)
            (a, r, g, b) = (255, (int >> 8) * 17, (int >> 4 & 0xF) * 17, (int & 0xF) * 17)
        case 6: // RGB (24-bit)
            (a, r, g, b) = (255, int >> 16, int >> 8 & 0xFF, int & 0xFF)
        case 8: // ARGB (32-bit)
            (a, r, g, b) = (int >> 24, int >> 16 & 0xFF, int >> 8 & 0xFF, int & 0xFF)
        default:
            (a, r, g, b) = (255, 0, 0, 0)
        }

        self.init(
            .sRGB,
            red: Double(r) / 255,
            green: Double(g) / 255,
            blue: Double(b) / 255,
            opacity: Double(a) / 255
        )
    }
}
