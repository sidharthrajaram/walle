// Renders walle's pixel mascot (assets/walle.svg) into an .icns for the menu bar app.
// usage: swift scripts/make-icon.swift assets/walle.svg out.icns
import AppKit

let args = CommandLine.arguments
guard args.count == 3, let svg = try? String(contentsOfFile: args[1], encoding: .utf8) else {
    FileHandle.standardError.write("usage: make-icon.swift <walle.svg> <out.icns>\n".data(using: .utf8)!); exit(1)
}

// The mascot is only <rect x y width height fill> cells; read them straight from the SVG.
struct Cell { var x, y, w, h: Double; var cutout: Bool }
func attr(_ s: Substring, _ k: String) -> String? {
    guard let r = s.range(of: " \(k)=\"") else { return nil }
    return String(s[r.upperBound...].prefix { $0 != "\"" })
}
// The visor (near-black) and the belly light (yellow) are the cut-outs, as in the menu bar icon.
let cutouts: Set<String> = ["#121212", "#ffd700"]
let cells: [Cell] = svg.components(separatedBy: "<rect").dropFirst().compactMap { raw in
    let s = Substring(raw)
    guard let x = attr(s, "x").flatMap(Double.init), let y = attr(s, "y").flatMap(Double.init),
          let w = attr(s, "width").flatMap(Double.init), let h = attr(s, "height").flatMap(Double.init),
          let f = attr(s, "fill") else { return nil }
    return Cell(x: x, y: y, w: w, h: h, cutout: cutouts.contains(f.lowercased()))
}
guard !cells.isEmpty else { FileHandle.standardError.write("no cells in svg\n".data(using: .utf8)!); exit(1) }
let artW = cells.map { $0.x + $0.w }.max()!, artH = cells.map { $0.y + $0.h }.max()!

func rgb(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) -> NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: a) }

func png(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = ctx
    ctx.imageInterpolation = .none
    let S = Double(px)
    // macOS icon grid: the tile is ~80% of the canvas, corner radius ~22.5% of the tile.
    let inset = S * 0.1, tile = NSRect(x: inset, y: inset, width: S - 2 * inset, height: S - 2 * inset)
    let radius = tile.width * 0.225
    let shape = NSBezierPath(roundedRect: tile, xRadius: radius, yRadius: radius)

    // 1. Soft drop shadow under the tile.
    NSGraphicsContext.saveGraphicsState()
    let drop = NSShadow()
    drop.shadowColor = rgb(0, 0, 0, 0.45); drop.shadowBlurRadius = S * 0.03; drop.shadowOffset = NSSize(width: 0, height: -S * 0.012)
    drop.set(); rgb(0, 0, 0).setFill(); shape.fill()
    NSGraphicsContext.restoreGraphicsState()

    // 2. Body: graphite at the top falling to black, lit from above.
    NSGradient(colors: [rgb(0.22, 0.22, 0.24), rgb(0.07, 0.07, 0.08), rgb(0.01, 0.01, 0.01)],
               atLocations: [0, 0.55, 1], colorSpace: .sRGB)!.draw(in: shape, angle: -90)

    // 3. Glassy sheen across the top half, clipped to the tile.
    NSGraphicsContext.saveGraphicsState()
    shape.addClip()
    let sheen = NSBezierPath(ovalIn: NSRect(x: tile.minX - tile.width * 0.25, y: tile.midY - tile.height * 0.05,
                                            width: tile.width * 1.5, height: tile.height * 1.1))
    NSGradient(starting: rgb(1, 1, 1, 0.13), ending: rgb(1, 1, 1, 0.0))!.draw(in: sheen, angle: -90)
    NSGraphicsContext.restoreGraphicsState()

    // 4. Mascot: 62% of the tile wide, centred; cells snap to whole pixels so they stay crisp.
    //    Like the menu bar icon: one colour, visor and belly light see-through.
    let scale = tile.width * 0.62 / artW
    let ox = tile.midX - artW * scale / 2, oy = tile.midY - artH * scale / 2
    let robot = NSBezierPath()
    for c in cells where !c.cutout {
        // SVG y grows down, AppKit's grows up.
        robot.appendRect(NSRect(x: (ox + c.x * scale).rounded(), y: (oy + (artH - c.y - c.h) * scale).rounded(),
                                width: (c.w * scale).rounded(.up), height: (c.h * scale).rounded(.up)))
    }
    robot.windingRule = .nonZero
    // it casts a soft shadow onto the tile, so it floats a little
    NSGraphicsContext.saveGraphicsState()
    let lift = NSShadow()
    lift.shadowColor = rgb(0, 0, 0, 0.6); lift.shadowBlurRadius = S * 0.025; lift.shadowOffset = NSSize(width: 0, height: -S * 0.015)
    lift.set(); rgb(1, 1, 1).setFill(); robot.fill()
    NSGraphicsContext.restoreGraphicsState()
    // and is lit from above: bright white falling to a cool pale grey
    NSGradient(starting: rgb(1, 1, 1), ending: rgb(0.80, 0.81, 0.85))!.draw(in: robot, angle: -90)

    // 5. Hairline rim: catches light at the top edge, fades out toward the bottom.
    let w = max(1, S * 0.006)
    let ring = NSBezierPath(roundedRect: tile, xRadius: radius, yRadius: radius)
    ring.append(NSBezierPath(roundedRect: tile.insetBy(dx: w, dy: w), xRadius: radius - w, yRadius: radius - w))
    ring.windingRule = .evenOdd
    NSGradient(starting: rgb(1, 1, 1, 0.35), ending: rgb(1, 1, 1, 0.04))!.draw(in: ring, angle: -90)

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let set = NSTemporaryDirectory() + "walle-\(getpid()).iconset"
try? FileManager.default.removeItem(atPath: set)
try! FileManager.default.createDirectory(atPath: set, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try! png(base).write(to: URL(fileURLWithPath: "\(set)/icon_\(base)x\(base).png"))
    try! png(base * 2).write(to: URL(fileURLWithPath: "\(set)/icon_\(base)x\(base)@2x.png"))
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", set, "-o", args[2]]
try! p.run(); p.waitUntilExit()
try? FileManager.default.removeItem(atPath: set)
exit(p.terminationStatus)
