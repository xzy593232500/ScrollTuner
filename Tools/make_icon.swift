import Cocoa

// 生成 AppIcon.icns：渐变圆角方块 + 鼠标图标
let out = CommandLine.arguments[1]

func render(_ size: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(size)
    let rect = NSRect(x: s * 0.1, y: s * 0.1, width: s * 0.8, height: s * 0.8)
    let path = NSBezierPath(roundedRect: rect, xRadius: s * 0.18, yRadius: s * 0.18)
    NSGradient(starting: NSColor(calibratedRed: 0.35, green: 0.55, blue: 1.0, alpha: 1),
               ending: NSColor(calibratedRed: 0.55, green: 0.3, blue: 0.95, alpha: 1))!.draw(in: path, angle: -90)
    let cfg = NSImage.SymbolConfiguration(pointSize: s * 0.42, weight: .medium)
        .applying(.init(paletteColors: [.white]))
    if let sym = NSImage(systemSymbolName: "computermouse.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(cfg) {
        let sz = sym.size
        sym.draw(in: NSRect(x: (s - sz.width) / 2, y: (s - sz.height) / 2, width: sz.width, height: sz.height))
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

// 直接写 .icns（PNG 分块），不依赖 iconutil
let chunks: [(String, Int)] = [("icp4", 16), ("icp5", 32), ("ic07", 128), ("ic08", 256),
                               ("ic09", 512), ("ic10", 1024), ("ic11", 32), ("ic12", 64),
                               ("ic13", 256), ("ic14", 512)]
func be32(_ v: Int) -> Data { var b = UInt32(v).bigEndian; return Data(bytes: &b, count: 4) }
var body = Data()
for (type, size) in chunks {
    let png = render(size)
    body.append(type.data(using: .ascii)!)
    body.append(be32(png.count + 8))
    body.append(png)
}
var icns = "icns".data(using: .ascii)!
icns.append(be32(body.count + 8))
icns.append(body)
try! icns.write(to: URL(fileURLWithPath: out))
