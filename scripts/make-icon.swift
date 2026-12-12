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
    let shape = NSBezierPath(roundedRect: tile, xRadius: tile.width * 0.225, yRadius: tile.width * 0.225)
    NSGradient(starting: NSColor(srgbRed: 0.11, green: 0.11, blue: 0.12, alpha: 1),
               ending: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 1))!.draw(in: shape, angle: -90)
    // Mascot: 62% of the tile wide, centred; cells snap to whole pixels so they stay crisp.
    let scale = tile.width * 0.62 / artW
    let ox = tile.midX - artW * scale / 2, oy = tile.midY - artH * scale / 2
    // Like the menu bar icon: one colour, the robot in white with visor and belly light see-through.
    NSColor.white.setFill()
    for c in cells where !c.cutout {
        // SVG y grows down, AppKit's grows up.
        NSRect(x: (ox + c.x * scale).rounded(), y: (oy + (artH - c.y - c.h) * scale).rounded(),
               width: (c.w * scale).rounded(.up), height: (c.h * scale).rounded(.up)).fill()
    }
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
