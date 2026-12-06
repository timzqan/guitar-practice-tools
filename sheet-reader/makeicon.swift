// makeicon.swift — 生成「谱」字图标
import AppKit

func render(_ size: Int) -> NSBitmapImageRep? {
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                     isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(size)

    let inset = s * 0.04
    let bg = NSBezierPath(roundedRect: NSRect(x: inset, y: inset,
                                              width: s - inset * 2, height: s - inset * 2),
                          xRadius: s * 0.225, yRadius: s * 0.225)
    let gradient = NSGradient(colors: [
        NSColor(calibratedRed: 0.22, green: 0.36, blue: 0.85, alpha: 1),
        NSColor(calibratedRed: 0.45, green: 0.22, blue: 0.72, alpha: 1),
    ])
    gradient?.draw(in: bg, angle: -45)

    let text = "谱" as NSString
    let fontSize = s * 0.60
    let font = NSFont(name: "PingFangSC-Semibold", size: fontSize)
        ?? NSFont.boldSystemFont(ofSize: fontSize)
    let attrs: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: NSColor.white,
    ]
    let size2 = text.size(withAttributes: attrs)
    let origin = NSPoint(x: (s - size2.width) / 2,
                         y: (s - size2.height) / 2)
    text.draw(at: origin, withAttributes: attrs)

    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let out = URL(fileURLWithPath: CommandLine.arguments[1])
try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
let specs: [(Int, String)] = [
    (16, "icon_16x16.png"), (32, "icon_16x16@2x.png"),
    (32, "icon_32x32.png"), (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"), (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"), (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"), (1024, "icon_512x512@2x.png"),
]
for (size, name) in specs {
    if let rep = render(size), let data = rep.representation(using: .png, properties: [:]) {
        try? data.write(to: out.appendingPathComponent(name))
    }
}
print("ok")
