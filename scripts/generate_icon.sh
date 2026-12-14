#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OUT_ICNS="${ROOT_DIR}/assets/AppIcon.icns"
WORK_DIR="$(mktemp -d /tmp/OpenClashWidgetIconGen.XXXXXX)"
trap 'rm -rf "${WORK_DIR}"' EXIT
ICONSET="${WORK_DIR}/AppIcon.iconset"

mkdir -p "${ICONSET}" "${ROOT_DIR}/assets"

swift - "${WORK_DIR}/icon_1024.png" << 'EOF'
import AppKit

let outPath = CommandLine.arguments[1]
let size: CGFloat = 1024
let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
)!
rep.size = NSSize(width: size, height: size)

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

// macOS Big Sur+ 风格圆角矩形画布（留安全边距）
let pad: CGFloat = 92
let cardRect = NSRect(x: pad, y: pad, width: size - pad * 2, height: size - pad * 2)
let cardPath = NSBezierPath(roundedRect: cardRect, xRadius: 190, yRadius: 190)

// 深海蓝到墨绿渐变背景
let bgGrad = NSGradient(
    starting: NSColor(calibratedRed: 0.08, green: 0.14, blue: 0.24, alpha: 1.0),
    ending: NSColor(calibratedRed: 0.05, green: 0.23, blue: 0.22, alpha: 1.0)
)!
bgGrad.draw(in: cardPath, angle: -45)

// 微弱内描边高光
NSColor.white.withAlphaComponent(0.16).setStroke()
cardPath.lineWidth = 8
cardPath.stroke()

// 居中绘制精致的红绿灯胶囊外壳 + 三颗发光信号灯
let housingW: CGFloat = 290
let housingH: CGFloat = 560
let housingRect = NSRect(
    x: (size - housingW) / 2,
    y: (size - housingH) / 2,
    width: housingW,
    height: housingH
)
let housingPath = NSBezierPath(roundedRect: housingRect, xRadius: 110, yRadius: 110)
NSColor.black.withAlphaComponent(0.36).setFill()
housingPath.fill()
NSColor.white.withAlphaComponent(0.22).setStroke()
housingPath.lineWidth = 8
housingPath.stroke()

let lights: [(CGFloat, NSColor)] = [
    (housingRect.maxY - 125, NSColor(calibratedRed: 0.19, green: 0.85, blue: 0.42, alpha: 1.0)),
    (housingRect.midY,       NSColor(calibratedRed: 1.00, green: 0.74, blue: 0.18, alpha: 1.0)),
    (housingRect.minY + 125, NSColor(calibratedRed: 0.25, green: 0.65, blue: 1.00, alpha: 1.0))
]

for (cy, color) in lights {
    let cx = housingRect.midX
    // 外层光晕
    color.withAlphaComponent(0.22).setFill()
    NSBezierPath(ovalIn: NSRect(x: cx - 88, y: cy - 88, width: 176, height: 176)).fill()
    // 中层光晕
    color.withAlphaComponent(0.42).setFill()
    NSBezierPath(ovalIn: NSRect(x: cx - 68, y: cy - 68, width: 136, height: 136)).fill()
    // 核心灯珠
    color.setFill()
    NSBezierPath(ovalIn: NSRect(x: cx - 52, y: cy - 52, width: 104, height: 104)).fill()
    // 高光点
    NSColor.white.withAlphaComponent(0.6).setFill()
    NSBezierPath(ovalIn: NSRect(x: cx - 22, y: cy + 12, width: 28, height: 28)).fill()
}

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: outPath))
EOF

for sz in 16 32 128 256 512; do
    sips -z "${sz}" "${sz}" "${WORK_DIR}/icon_1024.png" --out "${ICONSET}/icon_${sz}x${sz}.png" >/dev/null
    sz2=$((sz * 2))
    sips -z "${sz2}" "${sz2}" "${WORK_DIR}/icon_1024.png" --out "${ICONSET}/icon_${sz}x${sz}@2x.png" >/dev/null
done

iconutil -c icns "${ICONSET}" -o "${OUT_ICNS}"
echo "Generated: ${OUT_ICNS}"
