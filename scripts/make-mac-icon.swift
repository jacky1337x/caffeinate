// Run from the project root with swift scripts/make-mac-icon.swift for macOS,
// or pass --ios for the three iPhone/iPad appearances. Both share the drawing.
import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

private let space = CGColorSpace(name: CGColorSpace.sRGB)!
private enum Icon { case mac, light, dark, tinted }

private func pigment(_ hex: Int, alpha: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: space, components: [CGFloat((hex >> 16) & 255) / 255, CGFloat((hex >> 8) & 255) / 255,
                                            CGFloat(hex & 255) / 255, alpha])!
}

private func oval(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> CGPath {
    CGPath(ellipseIn: CGRect(x: x, y: y, width: width, height: height), transform: nil)
}

private func contour(_ x: CGFloat, _ y: CGFloat, _ points: [(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)]) -> CGPath {
    let path = CGMutablePath()
    path.move(to: CGPoint(x: x, y: y))
    for (ax, ay, bx, by, cx, cy) in points {
        path.addCurve(to: CGPoint(x: cx, y: cy), control1: CGPoint(x: ax, y: ay), control2: CGPoint(x: bx, y: by))
    }
    return path
}

private struct Artwork {
    let context: CGContext
    let pixels: Int
    let scale: CGFloat
    let icon: Icon

    func paint(_ path: CGPath, _ hex: Int, _ opacity: CGFloat = 1) {
        context.addPath(path)
        context.setFillColor(pigment(hex, alpha: opacity))
        context.fillPath()
    }

    func shade(_ path: CGPath, _ colors: [Int], _ x: CGFloat, _ y: CGFloat, _ x2: CGFloat, _ y2: CGFloat,
               alpha: [CGFloat] = []) {
        let stops = colors.enumerated().map { pigment($1, alpha: alpha.isEmpty ? 1 : alpha[$0]) }
        let gradient = CGGradient(colorsSpace: space, colors: stops as CFArray, locations: nil)!
        context.saveGState()
        context.addPath(path)
        context.clip()
        context.drawLinearGradient(gradient, start: CGPoint(x: x, y: y), end: CGPoint(x: x2, y: y2),
                                   options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        context.restoreGState()
    }

    func rim(_ path: CGPath, _ hex: Int, _ width: CGFloat, _ opacity: CGFloat = 1) {
        context.addPath(path)
        context.setStrokeColor(pigment(hex, alpha: opacity))
        context.setLineCap(.round)
        context.setLineWidth(width)
        context.strokePath()
    }

    func shadow(_ path: CGPath, _ y: CGFloat, _ blur: CGFloat, _ alpha: CGFloat, color: Int = 0x00174F) {
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -y * scale), blur: blur * scale,
                          color: pigment(color, alpha: alpha))
        paint(path, color, alpha)
        context.restoreGState()
    }

    func background() {
        // iOS masks the entire square. Let the system supply its own dark backdrop.
        if icon == .dark { return }
        if icon != .mac {
            let square = CGPath(rect: CGRect(x: 0, y: 0, width: 1024, height: 1024), transform: nil)
            if icon == .tinted {
                shade(square, [0x353535, 0x101010, 0x030303], 210, 0, 744, 1000)
            } else {
                shade(square, [0x42CDFF, 0x1389FE, 0x1450DE, 0x182CAD, 0x10166B], 206, 0, 789, 1040)
                let wave = contour(0, 813, [(354, 665, 376, 193, 1024, 93),
                                             (1024, 93, 1024, 1024, 1024, 1024), (1024, 1024, 0, 1024, 0, 1024)])
                shade(wave, [0x8EF7FF, 0x368CFF, 0x111DA2], 543, 202, 744, 567, alpha: [0.30, 0.14, 0])
            }
            return
        }
        // Flat edges with continuously easing corners and a 100-point optical margin.
        let plate = CGMutablePath()
        plate.move(to: .init(x: 512, y: 100))
        for i in 0..<4 {
            let turn = CGAffineTransform(translationX: 512, y: 512).rotated(by: CGFloat(i) * .pi / 2)
            func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x - 512, y: y - 512).applying(turn) }
            plate.addLine(to: point(626, 100))
            plate.addCurve(to: point(866, 158), control1: point(770, 100), control2: point(822, 114))
            plate.addCurve(to: point(924, 398), control1: point(910, 202), control2: point(924, 254))
            plate.addLine(to: point(924, 512))
        }
        plate.closeSubpath()
        shadow(plate, 16, 25, 0.24, color: 0x020815)
        shadow(plate, 3, 5, 0.18, color: 0x000000)
        shade(plate, [0x51CBFF, 0x169EFC, 0x1767ED, 0x173FC8, 0x141D8E], 370, 76, 610, 950)
        context.saveGState()
        context.addPath(plate)
        context.clip()
        let sweep = contour(80, 797, [(313, 718, 361, 197, 949, 145), (970, 150, 970, 990, 970, 990),
                                      (970, 990, 80, 990, 80, 990)])
        shade(sweep, [0x80F3FF, 0x196CF7, 0x122FBA], 418, 259, 662, 575, alpha: [0.42, 0.23, 0])
        let glow = CGGradient(colorsSpace: space, colors: [pigment(0x03E4FF, alpha: 0.52),
                                                          pigment(0x4C98FF, alpha: 0)] as CFArray, locations: nil)!
        context.drawRadialGradient(glow, startCenter: .init(x: 118, y: 776), startRadius: 0,
                                   endCenter: .init(x: 118, y: 776), endRadius: 488, options: [])
        rim(plate, 0xE3FFFF, 10, 0.22)
        rim(plate, 0xE3FFFF, 4, 0.38)
        context.restoreGState()
    }

    func saucer() {
        let side = contour(188, 689, [(201, 862, 745, 872, 767, 689), (709, 629, 217, 630, 188, 689)])
        shadow(side, 27, 34, 0.61)
        shadow(oval(272, 707, 422, 92), 20, 14, 0.75)
        shade(side, [0xFEFFFF, 0xD8E7FF, 0x9FB9EE, 0x6E8ACA, 0x97B6EA], 223, 748, 756, 787)
        let saucer = oval(188, 588, 579, 203)
        shade(saucer, [0xFFFFFF, 0xDFE9FF, 0xBACBEC, 0xF4F9FF], 340, 761, 639, 628)
        rim(saucer, 0xFFFFFF, 5, 0.86)
        let well = oval(247, 614, 471, 144)
        shade(well, [0x789CD6, 0xDEE6F7, 0xFFFFFF], 421, 640, 460, 764)
        let contact = CGGradient(colorsSpace: space,
                                 colors: [pigment(0x0B2663), pigment(0x244080, alpha: 0.83),
                                          pigment(0x4C6FAF, alpha: 0)] as CFArray, locations: [0, 0.57, 1])!
        context.saveGState()
        context.translateBy(x: 481, y: 699)
        context.scaleBy(x: 1, y: 0.285)
        context.drawRadialGradient(contact, startCenter: .zero, startRadius: 0, endCenter: .zero,
                                   endRadius: 212, options: [])
        context.restoreGState()
    }

    func cup() {
        let handle = contour(660, 514, [(856, 348, 842, 626, 629, 642)])
        rim(handle, 0x0F2780, 55, 0.36)
        rim(handle, 0x93ACDB, 49)
        context.saveGState()
        context.addPath(handle)
        context.setLineWidth(43)
        context.replacePathWithStrokedPath()
        context.clip()
        shade(oval(540, 346, 390, 462), [0xECF6FF, 0xFFFFFF, 0xDEE9FF, 0x86A4DA], 721, 464, 754, 632)
        context.restoreGState()
        rim(contour(696, 479, [(731, 451, 769, 453, 781, 480)]), 0xFFFFFF, 8, 0.9)

        let foot = oval(355, 659, 239, 75)
        shade(foot, [0xF4F8FF, 0xC7D8F2, 0x7895CA], 355, 695, 594, 696)
        let bowl = contour(242, 448, [(243, 607, 306, 718, 474, 718), (642, 718, 707, 600, 705, 448)])
        shade(bowl, [0xAEC4EC, 0xF1F8FF, 0xFFFFFF, 0xFBFDFF, 0xE6F0FF, 0xBCCDF1, 0x90A9D7, 0xA9CDF8],
              238, 537, 703, 574)
        shade(bowl, [0xFFFDF4, 0xA7C9FF, 0x355BA3], 470, 545, 463, 730, alpha: [0.14, 0, 0.48])
        if icon == .dark {
            shade(bowl, [0x62DEFF, 0x1799FF, 0x126AF0, 0x1643BB, 0x5597FF], 245, 508, 699, 612)
            shade(bowl, [0xB8ECFF, 0x0063F9, 0x040F6B], 465, 493, 473, 720, alpha: [0.3, 0, 0.6])
            rim(bowl, 0xA7E8FF, 3, 0.62)
        }
        let sheen = contour(272, 494, [(276, 541, 295, 587, 318, 614), (306, 581, 298, 540, 305, 514)])
        shade(sheen, [0xFFFFFF, 0xFFFFFF], 295, 495, 295, 615, alpha: [0.77, 0])

        let lip = oval(242, 364, 463, 166)
        shade(lip, [0xFFFFFF, 0xF0F6FF, 0xFCFFFF], 421, 390, 645, 501)
        rim(lip, 0xFFFFFF, 3, 0.63)
        let inner = oval(265, 383, 417, 129)
        shade(inner, [0x8D9FC8, 0xCBD9F1, 0xFFFFFF], 382, 390, 418, 504)
        context.saveGState()
        context.addPath(inner)
        context.clip()
        shade(oval(264, 406, 423, 126), [0xB55014, 0xF49937, 0xE17718], 302, 412, 666, 510)
        shade(oval(276, 416, 398, 109), [0x80320D, 0x381207, 0x31120D, 0x8F3B0F], 468, 416, 468, 512)
        if pixels >= 64 {
            rim(contour(311, 458, [(329, 435, 394, 429, 421, 429)]), 0xFFA44B, 5, 0.77)
            rim(contour(333, 462, [(356, 446, 389, 445, 403, 445)]), 0xFFDCA8, 3, 0.7)
            rim(contour(591, 497, [(618, 492, 642, 484, 649, 471)]), 0xFDAD55, 4, 0.7)
        }
        context.restoreGState()
    }

    func steam() {
        let first = contour(397, 393, [(322, 335, 448, 315, 399, 237), (509, 313, 363, 329, 397, 393)])
        let second = contour(483, 384, [(378, 315, 570, 286, 484, 176), (618, 276, 456, 314, 483, 384)])
        let third = contour(583, 390, [(504, 341, 623, 301, 571, 247), (681, 309, 553, 341, 583, 390)])
        for shape in [first, second, third] {
            shade(shape, [0xCFF6FF, 0xFFFFFF, 0xE0F5FF], 480, 183, 480, 392, alpha: [0.68, 1, 0.86])
            if pixels <= 64 || icon != .mac { rim(shape, 0xECFAFF, pixels <= 16 ? 17 : 8, 0.78) }
        }
    }
}

private func render(_ pixels: Int, icon: Icon) -> CGImage {
    let density = pixels <= 256 ? 4 : 2
    let size = pixels * density
    func canvas(_ n: Int) -> CGContext {
        CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4, space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    }
    let context = canvas(size)
    let scale = CGFloat(size) / 1024
    context.translateBy(x: 0, y: CGFloat(size))
    context.scaleBy(x: scale, y: -scale)
    // On the phone the cup takes the place of the inset Mac icon's plate.
    let zoom: CGFloat = icon == .mac ? 1 : 1.18
    let art = Artwork(context: context, pixels: pixels, scale: scale * zoom, icon: icon)
    art.background()
    if icon != .mac {
        context.translateBy(x: 512, y: 501)
        context.scaleBy(x: zoom, y: zoom)
        context.translateBy(x: -512, y: -512)
    }
    art.saucer()
    art.cup()
    art.steam()
    let target: CGContext
    switch icon {
    case .mac, .dark: target = canvas(pixels)
    case .light, .tinted:
        let gray = icon == .tinted
        target = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                           space: gray ? CGColorSpaceCreateDeviceGray() : space,
                           bitmapInfo: (gray ? CGImageAlphaInfo.none : .noneSkipLast).rawValue)!
    }
    target.interpolationQuality = .high
    target.draw(context.makeImage()!, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
    return target.makeImage()!
}

private func write(_ name: String, pixels: Int, icon: Icon) {
    let app = icon == .mac ? "CaffeinateMac" : "CaffeinateiOS"
    let url = URL(fileURLWithPath: "Apps/\(app)/Resources/Assets.xcassets/AppIcon.appiconset/\(name)")
    let file = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    let origin = [kCGImagePropertyPNGDescription: "Original Core Graphics drawing rendered by scripts/make-mac-icon.swift."]
    CGImageDestinationAddImage(file, render(pixels, icon: icon), [kCGImagePropertyPNGDictionary: origin] as CFDictionary)
    if !CGImageDestinationFinalize(file) { fatalError("Could not save \(name)") }
}

if CommandLine.arguments.dropFirst() == ["--ios"] {
    write("AppIcon.png", pixels: 1024, icon: .light)
    write("AppIcon-Dark.png", pixels: 1024, icon: .dark)
    write("AppIcon-Tinted.png", pixels: 1024, icon: .tinted)
} else if CommandLine.arguments.count == 1 {
    for points in [16, 32, 128, 256, 512] {
        for factor in 1...2 {
            let suffix = factor == 1 ? "" : "@2x"
            write("AppIcon-\(points)\(suffix).png", pixels: points * factor, icon: .mac)
        }
    }
} else {
    fatalError("Usage: swift scripts/make-mac-icon.swift [--ios]")
}
