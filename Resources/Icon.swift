import CoreGraphics
import Foundation
import ImageIO

func block(_ kind: String, _ bytes: Data) -> Data {
    var length = UInt32(bytes.count + 8).bigEndian
    return Data(kind.utf8) + withUnsafeBytes(of: &length) { Data($0) } + bytes
}

var icon = Data()
for (n, kind) in [(16,"icp4"), (32,"icp5"), (64,"icp6"), (128,"ic07"), (256,"ic08"), (512,"ic09"), (1024,"ic10")] {
    let space = CGColorSpaceCreateDeviceRGB()
    let c = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: 0,
                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.scaleBy(x: CGFloat(n)/1024, y: CGFloat(n)/1024)
    c.addPath(CGPath(roundedRect: CGRect(x: 96, y: 96, width: 832, height: 832),
                     cornerWidth: 188, cornerHeight: 188, transform: nil))
    c.clip()
    let gradient = CGGradient(colorSpace: space, colorComponents: [0.04,0.10,0.18,1, 0.09,0.28,0.38,1],
                              locations: [0,1], count: 2)!
    c.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 960, y: 960), options: [])
    c.setLineCap(.round)
    c.setLineWidth(80)
    c.setStrokeColor(red: 0.26, green: 0.94, blue: 0.80, alpha: 1)
    c.addArc(center: CGPoint(x: 512, y: 488), radius: 278, startAngle: 1.2 * .pi, endAngle: -0.2 * .pi, clockwise: true)
    c.strokePath()
    c.setStrokeColor(red: 1, green: 1, blue: 1, alpha: 1)
    c.move(to: CGPoint(x: 512, y: 488))
    c.addLine(to: CGPoint(x: 645, y: 598))
    c.strokePath()
    c.move(to: CGPoint(x: 422, y: 295))
    c.addLine(to: CGPoint(x: 602, y: 295))
    c.strokePath()
    let png = NSMutableData()
    let dest = CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, c.makeImage()!, nil)
    precondition(CGImageDestinationFinalize(dest))
    icon.append(block(kind, png as Data))
}
try block("icns", icon).write(to: URL(fileURLWithPath: "CodexLimit.app/Contents/Resources/AppIcon.icns"))
