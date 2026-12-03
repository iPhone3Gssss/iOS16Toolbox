// 模块图标生成-1.10.0.swift
//
// 生成 4G / 5G / VPN 三个控制中心模块的设置页图标：
//   cc/<模块>/Resources/SettingsIcon@2x.png  (58×58)
//   cc/<模块>/Resources/SettingsIcon@3x.png  (87×87)
//
// 风格对齐用户给的截图：近黑圆角方块 + 白色实心符号，圆角 22.37%。
// 用法：swift 模块图标生成-1.10.0.swift

import AppKit
import Foundation

let root = "/Volumes/固态256_EXFAT/workbuddy/2026-11-28-23-18-11/iOS16Toolbox"
let cornerRatio: CGFloat = 0.2237

func tintedWhite(_ image: NSImage) -> NSImage {
    let size = image.size
    let out = NSImage(size: size)
    out.lockFocus()
    image.draw(in: NSRect(origin: .zero, size: size))
    NSColor.white.set()
    NSRect(origin: .zero, size: size).fill(using: .sourceAtop)
    out.unlockFocus()
    return out
}

func drawText(_ text: String, in size: CGFloat) {
    let font = NSFont.systemFont(ofSize: size * 0.42, weight: .semibold)
    let attributes: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: NSColor.white,
        .kern: -size * 0.012
    ]
    let string = NSAttributedString(string: text, attributes: attributes)
    let bounds = string.boundingRect(with: NSSize(width: size * 2, height: size * 2),
                                     options: [.usesLineFragmentOrigin])
    let origin = NSPoint(x: (size - bounds.width) / 2.0,
                         y: (size - bounds.height) / 2.0)
    string.draw(at: origin)
}

func drawSymbol(_ name: String, in size: CGFloat) {
    let configuration = NSImage.SymbolConfiguration(pointSize: size * 0.46, weight: .medium)
    guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(configuration) else {
        drawText("VPN", in: size)
        return
    }
    let white = tintedWhite(symbol)
    let symbolSize = white.size
    let origin = NSPoint(x: (size - symbolSize.width) / 2.0,
                         y: (size - symbolSize.height) / 2.0)
    white.draw(in: NSRect(origin: origin, size: symbolSize))
}

func render(size: CGFloat, text: String?, symbol: String?, output: String) {
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                     pixelsWide: Int(size),
                                     pixelsHigh: Int(size),
                                     bitsPerSample: 8,
                                     samplesPerPixel: 4,
                                     hasAlpha: true,
                                     isPlanar: false,
                                     colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0,
                                     bitsPerPixel: 0) else {
        print("bitmap failed: \(output)")
        return
    }
    rep.size = NSSize(width: size, height: size)

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    let rect = NSRect(x: 0, y: 0, width: size, height: size)
    let shape = NSBezierPath(roundedRect: rect,
                             xRadius: size * cornerRatio,
                             yRadius: size * cornerRatio)
    shape.addClip()

    if let gradient = NSGradient(colors: [
        NSColor(srgbRed: 0.192, green: 0.192, blue: 0.203, alpha: 1.0),
        NSColor(srgbRed: 0.071, green: 0.071, blue: 0.078, alpha: 1.0)
    ]) {
        gradient.draw(in: rect, angle: -90)
    }

    if let text {
        drawText(text, in: size)
    } else if let symbol {
        drawSymbol(symbol, in: size)
    }

    NSGraphicsContext.restoreGraphicsState()

    guard let png = rep.representation(using: .png, properties: [:]) else {
        print("encode failed: \(output)")
        return
    }
    do {
        try png.write(to: URL(fileURLWithPath: output))
        print("wrote \(output) (\(Int(size))px)")
    } catch {
        print("write failed: \(output): \(error)")
    }
}

let modules: [(dir: String, text: String?, symbol: String?)] = [
    ("cc/cellular4g", "4G", nil),
    ("cc/cellular5g", "5G", nil),
    ("cc/vpn", nil, "lock.shield.fill")
]

for module in modules {
    let directory = "\(root)/\(module.dir)/Resources"
    try? FileManager.default.createDirectory(atPath: directory,
                                             withIntermediateDirectories: true)
    render(size: 58.0, text: module.text, symbol: module.symbol,
           output: "\(directory)/SettingsIcon@2x.png")
    render(size: 87.0, text: module.text, symbol: module.symbol,
           output: "\(directory)/SettingsIcon@3x.png")
}
