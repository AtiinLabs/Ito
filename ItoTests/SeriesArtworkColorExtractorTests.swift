import XCTest
import UIKit
@testable import Ito

final class SeriesArtworkColorExtractorTests: XCTestCase {
    @MainActor
    func testNeutralArtworkWithSubstantialTealUsesTealSeed() async throws {
        let image = try makeImage { context in
            context.setFillColor(UIColor(white: 0.75, alpha: 1).cgColor)
            context.fill(CGRect(x: 0, y: 0, width: 100, height: 100))
            context.setFillColor(UIColor(red: 0.0, green: 0.58, blue: 0.55, alpha: 1).cgColor)
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 100))
        }

        let colors = await ColorExtractor.shared.extractArtworkColors(from: image)
        let palette = try XCTUnwrap(colors)
        let dominantHex = palette.dominantHex
        let secondaryHex = palette.secondaryHex
        let dominant = try rgb(dominantHex)
        XCTAssertLessThan(dominant.red, 16)
        XCTAssertGreaterThan(dominant.green, 130)
        XCTAssertEqual(dominantHex, secondaryHex)
    }

    @MainActor
    func testTinySaturatedSpecksDoNotOutrankNeutralArtwork() async throws {
        let image = try makeImage { context in
            context.setFillColor(UIColor(white: 0.72, alpha: 1).cgColor)
            context.fill(CGRect(x: 0, y: 0, width: 100, height: 100))
            context.setFillColor(UIColor(red: 0, green: 0.9, blue: 0.8, alpha: 1).cgColor)
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }

        let colors = await ColorExtractor.shared.extractArtworkColors(from: image)
        XCTAssertNil(colors)
    }

    @MainActor
    func testBlackAndWhiteArtworkHasNoChromaticPalette() async throws {
        for white in [CGFloat(0), CGFloat(1)] {
            let image = try makeImage { context in
                context.setFillColor(UIColor(white: white, alpha: 1).cgColor)
                context.fill(CGRect(x: 0, y: 0, width: 100, height: 100))
            }
            let colors = await ColorExtractor.shared.extractArtworkColors(from: image)
            XCTAssertNil(colors)
        }
    }

    @MainActor
    func testDistinctHueSurvivesBesideDominantTeal() async throws {
        let image = try makeImage { context in
            context.setFillColor(UIColor(red: 0, green: 0.60, blue: 0.55, alpha: 1).cgColor)
            context.fill(CGRect(x: 0, y: 0, width: 100, height: 100))
            context.setFillColor(UIColor(red: 0.28, green: 0.22, blue: 0.76, alpha: 1).cgColor)
            context.fill(CGRect(x: 75, y: 0, width: 25, height: 100))
        }

        let colors = await ColorExtractor.shared.extractArtworkColors(from: image)
        let palette = try XCTUnwrap(colors)
        let dominant = try rgb(palette.dominantHex)
        let secondary = try rgb(palette.secondaryHex)
        XCTAssertGreaterThan(dominant.green, dominant.blue)
        XCTAssertGreaterThan(secondary.blue, secondary.green + 90)
    }

    private func rgb(_ hex: String) throws -> (red: Int, green: Int, blue: Int) {
        let value = try XCTUnwrap(Int(hex.dropFirst(), radix: 16))
        return (value >> 16, (value >> 8) & 255, value & 255)
    }

    private func makeImage(draw: (CGContext) -> Void) throws -> UIImage {
        let width = 100
        let height = 100
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let image = pixels.withUnsafeMutableBytes { bytes -> UIImage? in
            guard let context = CGContext(
                data: bytes.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ) else { return nil }
            draw(context)
            guard let cgImage = context.makeImage() else { return nil }
            return UIImage(cgImage: cgImage)
        }
        guard let image else { throw NSError(domain: "SeriesArtworkColorExtractorTests", code: 1) }
        return image
    }
}
