import CoreGraphics
import CoreImage
import Foundation
import Testing
@testable import DollyCore
@testable import DollyRender

@Suite struct RedactionRenderTests {
    private func stripedRecording(size: Int = 200) -> CGImage? {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: size * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        for x in 0..<size {
            let isWhite = (x / 2) % 2 == 0
            ctx.setFillColor(red: isWhite ? 1 : 0, green: isWhite ? 1 : 0, blue: isWhite ? 1 : 0, alpha: 1)
            ctx.fill(CGRect(x: x, y: 0, width: 1, height: size))
        }
        return ctx.makeImage()
    }

    private func horizontalRedRange(in image: CIImage, y: Int, xRange: ClosedRange<Int>) -> Int {
        var minR = 255
        var maxR = 0
        for x in stride(from: xRange.lowerBound, through: xRange.upperBound, by: 4) {
            let p = pixel(image, x, y)
            minR = min(minR, p.r)
            maxR = max(maxR, p.r)
        }
        return maxR - minR
    }

    @Test func timedRedactionBlursInsideRectOnlyWhileActive() throws {
        let recording = try #require(stripedRecording(size: 200))
        var look = Look()
        look.padding = 0
        look.corners = 0
        look.shadow = 0

        var take = Take(
            name: "blur-render",
            target: .display,
            size: CGSize(width: 200, height: 200),
            pixelScale: 1,
            fps: 60,
            duration: 6,
            look: look
        )
        take.shape = .original
        take.redactionRegions = [
            RedactionRegion(start: 1.0, end: 3.0, rect: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5), blurRadius: 24),
        ]

        let activeCG = try #require(
            StillRenderer.render(take: take, shape: .original, recording: recording, camera: nil, pointer: nil, ring: nil, at: 2.0)
        )
        let inactiveCG = try #require(
            StillRenderer.render(take: take, shape: .original, recording: recording, camera: nil, pointer: nil, ring: nil, at: 5.0)
        )

        let active = CIImage(cgImage: activeCG)
        let inactive = CIImage(cgImage: inactiveCG)

        let activeCenterContrast = horizontalRedRange(in: active, y: 960, xRange: 900...980)
        let inactiveCenterContrast = horizontalRedRange(in: inactive, y: 960, xRange: 900...980)
        let activeOutsideContrast = horizontalRedRange(in: active, y: 120, xRange: 900...980)

        #expect(inactiveCenterContrast > 200)
        #expect(activeCenterContrast < 40)
        #expect(activeOutsideContrast > 200)
    }
}
