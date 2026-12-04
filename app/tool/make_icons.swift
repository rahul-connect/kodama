// Builds macos/Runner/Assets.xcassets/AppIcon.appiconset from docs/brand (M7a).
//   swift tool/make_icons.swift        (from app/)
// The brand SVGs are simple (a rounded square + two stroked quadratic arcs), so they are drawn here with
// CoreGraphics instead of needing an SVG renderer. 16 and 32 px use kodama-icon-small.svg (thicker strokes),
// the rest kodama-icon.svg. The icon body sits on Apple's macOS grid (824 of 1024 px, centred) like other apps.
import AppKit
import Foundation

struct Shape {
  var rect: (rx: CGFloat, fill: NSColor)?
  var paths: [(pts: [CGFloat], color: NSColor, width: CGFloat)] = []
}

func color(_ hex: String, _ alpha: CGFloat = 1) -> NSColor {
  let v = Int(hex.dropFirst(), radix: 16)!
  return NSColor(srgbRed: CGFloat((v >> 16) & 255) / 255, green: CGFloat((v >> 8) & 255) / 255,
                 blue: CGFloat(v & 255) / 255, alpha: alpha)
}

func attr(_ s: String, _ name: String) -> String? {
  guard let r = s.range(of: "\(name)=\"([^\"]*)\"", options: .regularExpression) else { return nil }
  return String(s[r].dropFirst(name.count + 2).dropLast())
}

func parse(_ file: String) -> Shape {
  let svg = try! String(contentsOfFile: file, encoding: .utf8)
  var shape = Shape()
  for line in svg.components(separatedBy: "\n") {
    if line.contains("<rect"), let fill = attr(line, "fill"), let rx = attr(line, "rx") {
      shape.rect = (CGFloat(Double(rx)!), color(fill))
    }
    if line.contains("<path"), let d = attr(line, "d"), let stroke = attr(line, "stroke") {
      let nums = d.replacingOccurrences(of: "M", with: " ").replacingOccurrences(of: "Q", with: " ")
        .split(separator: " ").compactMap { Double($0) }.map { CGFloat($0) }
      let op = CGFloat(Double(attr(line, "stroke-opacity") ?? "1")!)
      shape.paths.append((nums, color(stroke, op), CGFloat(Double(attr(line, "stroke-width")!)!)))
    }
  }
  return shape
}

func render(_ shape: Shape, px: Int, to out: String) {
  let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                             samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                             bytesPerRow: 0, bitsPerPixel: 0)!
  NSGraphicsContext.saveGraphicsState()
  NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
  let cg = NSGraphicsContext.current!.cgContext
  let body = CGFloat(px) * 824 / 1024, inset = (CGFloat(px) - body) / 2
  cg.translateBy(x: inset, y: CGFloat(px) - inset)
  cg.scaleBy(x: body / 512, y: -body / 512)  // SVG units (512), y down
  if let r = shape.rect {
    cg.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: 512, height: 512), cornerWidth: r.rx,
                      cornerHeight: r.rx, transform: nil))
    cg.setFillColor(r.fill.cgColor)
    cg.fillPath()
  }
  for p in shape.paths {
    let a = p.pts
    cg.move(to: CGPoint(x: a[0], y: a[1]))
    cg.addQuadCurve(to: CGPoint(x: a[4], y: a[5]), control: CGPoint(x: a[2], y: a[3]))
    cg.setStrokeColor(p.color.cgColor)
    cg.setLineWidth(p.width)
    cg.setLineCap(.round)
    cg.strokePath()
  }
  NSGraphicsContext.restoreGraphicsState()
  try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
}

let brand = "../docs/brand"
let set = "macos/Runner/Assets.xcassets/AppIcon.appiconset"
let big = parse("\(brand)/kodama-icon.svg"), small = parse("\(brand)/kodama-icon-small.svg")
for px in [16, 32, 64, 128, 256, 512, 1024] {
  render(px <= 32 ? small : big, px: px, to: "\(set)/app_icon_\(px).png")
}
print("AppIcon: 16, 32 (small) and 64-1024 px written to \(set)")
