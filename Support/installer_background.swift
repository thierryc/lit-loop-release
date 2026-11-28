// Render the same artwork at Finder's standard and Retina resolutions.
import AppKit

let canvas = CGSize(width: 576, height: 300)
let colors = CGColorSpace(name: CGColorSpace.sRGB)!

func rgb(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat, alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: red / 255, green: green / 255, blue: blue / 255, alpha: alpha)
}

func render(scale: Int, to output: URL) throws {
    let width = Int(canvas.width) * scale
    let height = Int(canvas.height) * scale
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                        bytesPerRow: 0, space: colors, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    ctx.translateBy(x: 0, y: CGFloat(height))
    ctx.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))

    // Leave a neutral strip behind Finder's black or white filename labels.
    let neutral = rgb(117, 117, 117)
    let gradient = CGGradient(colorsSpace: colors,
                              colors: [rgb(156, 152, 166), neutral, neutral, rgb(57, 56, 64)] as CFArray,
                              locations: [0, 0.42, 0.9, 1])!
    ctx.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: canvas.height), options: [])

    ctx.setStrokeColor(rgb(236, 234, 245, alpha: 0.2))
    ctx.setLineWidth(1)
    for (x, y) in [(15, -120), (568, 447)] {
        for radius in [180, 188] {
            ctx.strokeEllipse(in: CGRect(x: x - radius, y: y - radius, width: 2 * radius, height: 2 * radius))
        }
    }

    let arrow = CGMutablePath()
    arrow.move(to: CGPoint(x: 244, y: 130))
    arrow.addLine(to: CGPoint(x: 332, y: 130))
    arrow.move(to: CGPoint(x: 312, y: 110))
    arrow.addLine(to: CGPoint(x: 332, y: 130))
    arrow.addLine(to: CGPoint(x: 312, y: 150))
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    for (width, color) in [(8.0, rgb(36, 35, 42)), (4.0, rgb(255, 255, 255))] {
        ctx.addPath(arrow)
        ctx.setLineWidth(width)
        ctx.setStrokeColor(color)
        ctx.strokePath()
    }
    let image = NSBitmapImageRep(cgImage: ctx.makeImage()!)
    image.size = canvas
    try image.representation(using: .png, properties: [:])!.write(to: output)
}

let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try render(scale: 1, to: directory.appendingPathComponent("background.png"))
try render(scale: 2, to: directory.appendingPathComponent("background@2x.png"))
