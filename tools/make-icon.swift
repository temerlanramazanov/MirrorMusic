// Рисует иконку Mirror Music (три полосы и их стеклянное отражение) и собирает assets/AppIcon.icns.
// Запуск: swift tools/make-icon.swift
import AppKit
import CoreGraphics

let out = URL(fileURLWithPath: "assets", isDirectory: true)
let iconset = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}

/// Иконка на холсте 1024: тело 824×824 с отступом 100, как в шаблоне Apple.
func draw(_ ctx: CGContext) {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    // Координаты холста 1024 сверху вниз.
    ctx.translateBy(x: 0, y: 1024)
    ctx.scaleBy(x: 1, y: -1)

    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)

    // Мягкая тень под иконкой.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: 12), blur: 28, color: rgb(0x000000, 0.28))
    ctx.addPath(shape); ctx.setFillColor(rgb(0x534AB7)); ctx.fillPath()
    ctx.restoreGState()

    // Фон: диагональный градиент голубой → фиолетовый.
    ctx.saveGState()
    ctx.addPath(shape); ctx.clip()
    let bg = CGGradient(colorsSpace: space, colors: [rgb(0x8FC0F0), rgb(0x6A63D2), rgb(0x4A40A8)] as CFArray,
                        locations: [0, 0.6, 1])!
    ctx.drawLinearGradient(bg, start: CGPoint(x: 100, y: 100), end: CGPoint(x: 924, y: 924), options: [])
    // Световое пятно сверху слева.
    let glow = CGGradient(colorsSpace: space, colors: [rgb(0xFFFFFF, 0.35), rgb(0xFFFFFF, 0)] as CFArray, locations: [0, 1])!
    ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 300, y: 220), startRadius: 0,
                           endCenter: CGPoint(x: 300, y: 220), endRadius: 520, options: [])

    // Полосы: x центра, высота. Ось отражения — по центру.
    let axis: CGFloat = 512
    let w: CGFloat = 92, gap: CGFloat = 40
    let bars: [(CGFloat, CGFloat)] = [(512 - w - gap, 150), (512, 250), (512 + w + gap, 185)]

    for (cx, h) in bars {
        // Верхняя полоса — плотное «стекло».
        let top = CGRect(x: cx - w / 2, y: axis - 20 - h, width: w, height: h)
        let topPath = CGPath(roundedRect: top, cornerWidth: w / 2, cornerHeight: w / 2, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 10), blur: 24, color: rgb(0x1E1660, 0.35))
        ctx.addPath(topPath); ctx.setFillColor(rgb(0xFFFFFF, 0.95)); ctx.fillPath()
        ctx.restoreGState()
        ctx.saveGState()
        ctx.addPath(topPath); ctx.clip()
        let shade = CGGradient(colorsSpace: space, colors: [rgb(0xFFFFFF, 0), rgb(0xD9D6FF, 0.55)] as CFArray, locations: [0, 1])!
        ctx.drawLinearGradient(shade, start: CGPoint(x: 0, y: top.minY), end: CGPoint(x: 0, y: top.maxY), options: [])
        ctx.restoreGState()

        // Нижняя полоса — прозрачное стекло с бликом по краю.
        let bottom = CGRect(x: cx - w / 2, y: axis + 20, width: w, height: h)
        let botPath = CGPath(roundedRect: bottom, cornerWidth: w / 2, cornerHeight: w / 2, transform: nil)
        ctx.saveGState()
        ctx.addPath(botPath); ctx.clip()
        let glass = CGGradient(colorsSpace: space, colors: [rgb(0xFFFFFF, 0.42), rgb(0xFFFFFF, 0.08)] as CFArray, locations: [0, 1])!
        ctx.drawLinearGradient(glass, start: CGPoint(x: 0, y: bottom.minY), end: CGPoint(x: 0, y: bottom.maxY), options: [])
        ctx.restoreGState()
        ctx.addPath(botPath); ctx.setStrokeColor(rgb(0xFFFFFF, 0.55)); ctx.setLineWidth(4); ctx.strokePath()
    }

    // Тонкая линия отражения.
    ctx.setStrokeColor(rgb(0xFFFFFF, 0.35)); ctx.setLineWidth(3)
    ctx.move(to: CGPoint(x: 250, y: axis)); ctx.addLine(to: CGPoint(x: 774, y: axis)); ctx.strokePath()
    ctx.restoreGState()

    // Стеклянная кромка: блик сверху, мягче снизу.
    ctx.saveGState()
    ctx.addPath(shape); ctx.setLineWidth(6); ctx.replacePathWithStrokedPath(); ctx.clip()
    let rim = CGGradient(colorsSpace: space, colors: [rgb(0xFFFFFF, 0.85), rgb(0xFFFFFF, 0.1), rgb(0xFFFFFF, 0.35)] as CFArray,
                         locations: [0, 0.55, 1])!
    ctx.drawLinearGradient(rim, start: CGPoint(x: 0, y: 100), end: CGPoint(x: 0, y: 924), options: [])
    ctx.restoreGState()
}

func png(size: Int) -> Data {
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.interpolationQuality = .high
    let s = CGFloat(size) / 1024
    ctx.scaleBy(x: s, y: s)
    draw(ctx)
    return NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .png, properties: [:])!
}

for base in [16, 32, 128, 256, 512] {
    try png(size: base).write(to: iconset.appendingPathComponent("icon_\(base)x\(base).png"))
    try png(size: base * 2).write(to: iconset.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
try png(size: 1024).write(to: out.appendingPathComponent("AppIcon.png"))

let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", out.appendingPathComponent("AppIcon.icns").path]
try p.run(); p.waitUntilExit()
print(p.terminationStatus == 0 ? "assets/AppIcon.icns готов" : "iconutil завершился с ошибкой")
