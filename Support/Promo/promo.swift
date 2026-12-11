// Draws the promo video's frames (1080×1920, 60 fps) and writes them to stdout as raw BGRA, for
// ffmpeg (make.sh). Every scene starts on a beat of music.py's 98 BPM track. The app is shown in
// clips recorded from it (record.py), zoomed in on what happens.
//
//     promo <repo root> [--frame <beat>]   (--frame: one PNG of that moment, to stdout)
import AppKit
import CoreText
import ImageIO

let W = 1080.0, H = 1920.0
let fps = 60.0
let beat = 60.0 / 98
let totalBeats = 60.0
let duration = totalBeats * beat + 0.4
let frameCount = Int((duration * fps).rounded())
let root = URL(fileURLWithPath: CommandLine.arguments[1])
let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

// MARK: - Assets

func image(_ path: String) -> CGImage {
    let url = root.appendingPathComponent(path)
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { fatalError("Missing \(path)") }
    return image
}

/// An SF Symbol in white, `size` pixels tall.
func symbol(_ name: String, size: Double) -> CGImage {
    let config = NSImage.SymbolConfiguration(pointSize: size * 0.8, weight: .semibold)
        .applying(.init(paletteColors: [.white]))
    guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config) else {
        fatalError("No symbol \(name)")
    }
    let scale = size / max(image.size.width, image.size.height)
    let pixels = CGSize(width: (image.size.width * scale).rounded(), height: (image.size.height * scale).rounded())
    let context = CGContext(data: nil, width: Int(pixels.width), height: Int(pixels.height), bitsPerComponent: 8,
                            bytesPerRow: 0, space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    image.draw(in: NSRect(origin: .zero, size: pixels))
    NSGraphicsContext.restoreGraphicsState()
    return context.makeImage()!
}

let icon = image("docs/images/icon.png")

/// A clip recorded by record.py: JPEG frames at 60 fps, read when they're drawn.
struct Clip {
    let folder: URL
    let count: Int
    let size: CGSize

    init(_ name: String) {
        folder = root.appendingPathComponent("build/Promo/clips/\(name)")
        let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        count = files.filter { $0.hasSuffix(".jpg") }.count
        guard count > 0 else { fatalError("No clip \(name): run Support/Promo/record.py") }
        let first = Clip.read(folder, 1)
        size = CGSize(width: first.width, height: first.height)
    }

    func frame(at seconds: Double) -> CGImage {
        Clip.read(folder, min(max(Int(seconds * fps) + 1, 1), count))
    }

    private static func read(_ folder: URL, _ index: Int) -> CGImage {
        let url = folder.appendingPathComponent(String(format: "%04d.jpg", index))
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { fatalError("Missing \(url.path)") }
        return image
    }
}

/// A clip as a scene shows it: from `offset` seconds into it, at `speed`, and framed by `keys`:
/// (clip seconds, center x, center y, width), in the clip's pixels, eased from one to the next.
struct Shot {
    let clip: Clip
    let offset: Double
    let speed: Double
    let keys: [(Double, Double, Double, Double)]

    init(_ name: String, from offset: Double, speed: Double = 1, _ keys: [(Double, Double, Double, Double)]) {
        clip = Clip(name)
        self.offset = offset
        self.speed = speed
        self.keys = keys
    }

    /// The part of the clip in view at `time` (clip seconds), `aspect` (height / width) in shape.
    func crop(at time: Double, aspect: Double) -> CGRect {
        var key = keys[0]
        if time >= keys[keys.count - 1].0 {
            key = keys[keys.count - 1]
        } else if time > keys[0].0, let i = keys.firstIndex(where: { $0.0 > time }) {
            let a = keys[i - 1], b = keys[i]
            let p = easeInOut((time - a.0) / (b.0 - a.0))
            key = (time, mix(a.1, b.1, p), mix(a.2, b.2, p), mix(a.3, b.3, p))
        }
        let w = min(key.3, clip.size.width, clip.size.height / aspect), h = w * aspect
        return CGRect(x: clamp(key.1 - w / 2, 0, clip.size.width - w), y: clamp(key.2 - h / 2, 0, clip.size.height - h),
                      width: w, height: h)
    }
}

struct Feature {
    let caption: String
    let shot: Shot
}

// Each plays for a scene of 4 beats (2.45 s), zooming in on what happens.
let features = [
    Feature(caption: "*Tapbacks* & replies",
            shot: Shot("tapbacks", from: 0.5, [(0.75, 1000, 700, 1190), (1.15, 930, 960, 760)])),
    Feature(caption: "Live *typing* & formatting",
            shot: Shot("typing", from: 0.6, [(0.8, 1000, 700, 1190), (1.3, 985, 1000, 820)])),
    Feature(caption: "*Search* any chat",
            shot: Shot("find", from: 0.6, [(0.8, 1000, 700, 1190), (1.2, 1100, 400, 1000)])),
    Feature(caption: "Audio & video *calls*",
            shot: Shot("calls", from: 0.4, [(0.75, 1000, 760, 1300), (1.15, 1280, 500, 720)])),
    Feature(caption: "*Separate* chat windows",
            shot: Shot("windows", from: 0.6, [(1.0, 821, 752, 1190), (1.7, 600, 720, 1140)])),
]
let appShot = Shot("app", from: 0.7, speed: 1.2, [(0.7, 821, 672, 1642), (3.6, 821, 672, 1480)])
let pinShot = Shot("pin", from: 0.8, speed: 1.4, [(0.9, 1000, 700, 1190), (1.3, 820, 690, 800), (3.2, 820, 690, 800),
                                                  (3.5, 900, 700, 1100)])
let signinShot = Shot("signin", from: 0.3, speed: 1.2, [(0.4, 500, 540, 1000), (0.9, 440, 670, 777)])

struct Tile {
    let label: String
    let symbol: CGImage
    let color: UInt32
}

let tiles = [
    Tile(label: "Notifications", symbol: symbol("bell.badge.fill", size: 120), color: 0xff453a),
    Tile(label: "Shortcuts", symbol: symbol("square.2.layers.3d.fill", size: 120), color: 0x5e5ce6),
    Tile(label: "Spotlight", symbol: symbol("magnifyingglass", size: 110), color: 0x8e8e93),
    Tile(label: "Share menu", symbol: symbol("square.and.arrow.up", size: 120), color: 0x0a84ff),
    Tile(label: "Widget", symbol: symbol("widget.small", size: 110), color: 0x40c8e0),
    Tile(label: "Dock badge", symbol: symbol("dock.rectangle", size: 110), color: 0xbf5af2),
    Tile(label: "Contacts", symbol: symbol("person.crop.circle", size: 120), color: 0xac8e68),
    Tile(label: "Auto-updates", symbol: symbol("arrow.triangle.2.circlepath", size: 110), color: 0x30d158),
    Tile(label: "Accounts", symbol: symbol("person.2.fill", size: 110), color: 0xff9f0a),
]

// MARK: - Basics

func rgb(_ hex: UInt32, _ alpha: Double = 1) -> CGColor {
    CGColor(srgbRed: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255,
            blue: Double(hex & 255) / 255, alpha: alpha)
}

let white = rgb(0xffffff)
let gradient = CGGradient(colorsSpace: srgb, colors: [rgb(0x3d9bff), rgb(0xa77bff), rgb(0xff6bb5)] as CFArray,
                          locations: [0, 0.55, 1])!

func clamp(_ x: Double, _ lo: Double = 0, _ hi: Double = 1) -> Double { min(max(x, lo), hi) }
func mix(_ a: Double, _ b: Double, _ p: Double) -> Double { a + (b - a) * p }
func easeOut(_ p: Double) -> Double { 1 - pow(1 - clamp(p), 3) }
func easeIn(_ p: Double) -> Double { pow(clamp(p), 3) }
func easeInOut(_ p: Double) -> Double {
    let p = clamp(p)
    return p < 0.5 ? 4 * p * p * p : 1 - pow(-2 * p + 2, 3) / 2
}

/// 0 → 1 with a little overshoot.
func spring(_ p: Double) -> Double {
    guard p > 0 else { return 0 }
    return p >= 1.5 ? 1 : 1 - exp(-6 * p) * cos(9 * p)
}

struct Frame {
    let ctx: CGContext
    let t: Double
    var b: Double { t / beat }
    /// Seconds since a beat (negative before it).
    func since(_ b: Double) -> Double { t - b * beat }
    /// A decaying pulse on each beat from `from`.
    func pulse(from: Double = 0, decay: Double = 0.12) -> Double {
        guard b >= from else { return 0 }
        return exp(-(t - floor(b) * beat) / decay)
    }
}

// MARK: - Text

func font(_ size: Double, _ weight: NSFont.Weight) -> CTFont { NSFont.systemFont(ofSize: size, weight: weight) as CTFont }

func line(_ text: String, _ font: CTFont, _ color: CGColor, kern: Double) -> CTLine {
    let string = NSAttributedString(string: text, attributes: [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        NSAttributedString.Key(kCTKernAttributeName as String): kern,
    ])
    return CTLineCreateWithAttributedString(string)
}

func width(_ line: CTLine) -> Double { CTLineGetTypographicBounds(line, nil, nil, nil) }

/// Draws a line with its baseline at `y`; with `fancy`, filled with the blue-purple-pink gradient.
func draw(_ ctx: CGContext, _ line: CTLine, x: Double, y: Double, size: Double, fancy: Bool) {
    ctx.saveGState()
    ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
    ctx.textPosition = CGPoint(x: x, y: y)
    if fancy {
        // The glyphs' outlines as a clip (CTLineDraw ignores the text clip mode).
        let outline = CGMutablePath()
        for run in CTLineGetGlyphRuns(line) as! [CTRun] {
            let count = CTRunGetGlyphCount(run)
            var glyphs = [CGGlyph](repeating: 0, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            CTRunGetGlyphs(run, CFRange(location: 0, length: count), &glyphs)
            CTRunGetPositions(run, CFRange(location: 0, length: count), &positions)
            let attributes = CTRunGetAttributes(run) as NSDictionary
            let runFont = attributes[kCTFontAttributeName as String] as! CTFont
            for (glyph, position) in zip(glyphs, positions) {
                var transform = CGAffineTransform(translationX: x + position.x, y: y).scaledBy(x: 1, y: -1)
                if let path = CTFontCreatePathForGlyph(runFont, glyph, &transform) { outline.addPath(path) }
            }
        }
        ctx.addPath(outline)
        ctx.clip()
        ctx.drawLinearGradient(gradient, start: CGPoint(x: x, y: y - size), end: CGPoint(x: x + width(line), y: y), options: [])
    } else {
        CTLineDraw(line, ctx)
    }
    ctx.restoreGState()
}

enum Entrance { case rise, slam, none }

/// Centered text whose words come in one after another from beat `at`. Words in *stars* get the
/// gradient. Returns the text's frame (for strike-throughs).
@discardableResult
func text(_ f: Frame, _ string: String, size: Double, weight: NSFont.Weight = .heavy, y: Double, at start: Double,
          entrance: Entrance = .rise, stagger: Double = 0.06, color: CGColor = white, alpha: Double = 1,
          x center: Double = W / 2, fit: Double = W - 100) -> CGRect {
    let ctx = f.ctx
    let typeface = font(size, weight)
    let kern = -size * 0.025
    let words = string.split(separator: " ").map { word -> (CTLine, Bool) in
        let fancy = word.hasPrefix("*") || word.hasSuffix("*")
        return (line(word.replacingOccurrences(of: "*", with: ""), typeface, color, kern: kern), fancy)
    }
    let space = width(line(" ", typeface, color, kern: kern))
    let total = words.reduce(0) { $0 + width($1.0) } + space * Double(words.count - 1)
    if total > fit {
        return text(f, string, size: size * fit / total * 0.99, weight: weight, y: y, at: start, entrance: entrance,
                    stagger: stagger, color: color, alpha: alpha, x: center, fit: fit)
    }
    var x = center - total / 2
    for (index, (word, fancy)) in words.enumerated() {
        let local = f.since(start) - Double(index) * stagger
        let w = width(word)
        defer { x += w + space }
        guard local >= 0 || entrance == .none else { continue }
        ctx.saveGState()
        ctx.setAlpha(alpha * (entrance == .none ? 1 : clamp(local / 0.09)))
        switch entrance {
        case .rise:
            ctx.translateBy(x: 0, y: (1 - spring(local / 0.45)) * 80)
        case .slam:
            let scale = 1 + (1 - easeOut(local / 0.2)) * 0.9
            ctx.translateBy(x: x + w / 2, y: y - size * 0.35)
            ctx.scaleBy(x: scale, y: scale)
            ctx.translateBy(x: -(x + w / 2), y: -(y - size * 0.35))
        case .none:
            break
        }
        draw(ctx, word, x: x, y: y, size: size, fancy: fancy)
        ctx.restoreGState()
    }
    return CGRect(x: center - total / 2, y: y - CTFontGetCapHeight(typeface), width: total, height: CTFontGetCapHeight(typeface))
}

/// A red line drawn through `rect` from beat `at`.
func strike(_ f: Frame, _ rect: CGRect, at start: Double) {
    let p = easeOut(f.since(start) / 0.16)
    guard p > 0 else { return }
    let ctx = f.ctx
    ctx.saveGState()
    ctx.setStrokeColor(rgb(0xff453a))
    ctx.setLineWidth(16)
    ctx.setLineCap(.round)
    let y = rect.midY + 4
    ctx.move(to: CGPoint(x: rect.minX - 20, y: y + 6))
    ctx.addLine(to: CGPoint(x: rect.minX - 20 + (rect.width + 40) * p, y: y + 6 - 12 * p))
    ctx.strokePath()
    ctx.restoreGState()
}

// MARK: - Shapes and pictures

func drawImage(_ ctx: CGContext, _ image: CGImage, center: CGPoint, scale: Double, rotation: Double = 0, alpha: Double = 1) {
    ctx.saveGState()
    ctx.setAlpha(alpha)
    ctx.translateBy(x: center.x, y: center.y)
    ctx.rotate(by: rotation)
    ctx.scaleBy(x: scale, y: -scale)
    let w = Double(image.width), h = Double(image.height)
    ctx.draw(image, in: CGRect(x: -w / 2, y: -h / 2, width: w, height: h))
    ctx.restoreGState()
}

func rounded(_ rect: CGRect, _ radius: Double) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

/// A squircle: corners that are quarters of a superellipse |x|ⁿ + |y|ⁿ = 1, `extent` pixels each
/// way, so the curve eases into the sides. With `extent` half the side of a square, the whole
/// shape is a superellipse, like the app icons.
func squircle(_ rect: CGRect, _ extent: Double, n: Double = 5) -> CGPath {
    let e = min(extent, rect.width / 2, rect.height / 2)
    let centers = [CGPoint(x: rect.maxX - e, y: rect.minY + e), CGPoint(x: rect.maxX - e, y: rect.maxY - e),
                   CGPoint(x: rect.minX + e, y: rect.maxY - e), CGPoint(x: rect.minX + e, y: rect.minY + e)]
    let path = CGMutablePath()
    let steps = 32
    for (corner, c) in centers.enumerated() {
        for i in 0...steps {
            // Clockwise on screen (y down), from the top of the top right corner.
            let angle = (Double(corner) - 1 + Double(i) / Double(steps)) * .pi / 2
            let x = cos(angle), y = sin(angle)
            let point = CGPoint(x: c.x + e * copysign(pow(abs(x), 2 / n), x), y: c.y + e * copysign(pow(abs(y), 2 / n), y))
            if corner == 0, i == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
    }
    path.closeSubpath()
    return path
}

/// A shot in a squircle card filling `rect`, `start` being the beat it starts on.
func card(_ f: Frame, _ shot: Shot, _ rect: CGRect, start: Double) {
    let ctx = f.ctx
    let time = shot.offset + max(f.since(start), 0) * shot.speed
    let frame = shot.clip.frame(at: time)
    let crop = shot.crop(at: time, aspect: rect.height / rect.width)
    let shape = squircle(rect, 120, n: 4)
    shadowed(ctx) {
        ctx.addPath(shape)
        ctx.setFillColor(rgb(0x1e1e22))
        ctx.fillPath()
    }
    ctx.saveGState()
    ctx.addPath(shape)
    ctx.clip()
    let scale = rect.width / crop.width
    let w = Double(frame.width), h = Double(frame.height)
    let center = CGPoint(x: rect.minX + (w / 2 - crop.minX) * scale, y: rect.minY + (h / 2 - crop.minY) * scale)
    drawImage(ctx, frame, center: center, scale: scale)
    ctx.restoreGState()
    ctx.addPath(shape)
    ctx.setStrokeColor(rgb(0xffffff, 0.16))
    ctx.setLineWidth(3)
    ctx.strokePath()
}

func glow(_ ctx: CGContext, at center: CGPoint, radius: Double, color: UInt32, alpha: Double) {
    let g = CGGradient(colorsSpace: srgb, colors: [rgb(color, alpha), rgb(color, 0)] as CFArray, locations: [0, 1])!
    ctx.drawRadialGradient(g, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
}

func shadowed(_ ctx: CGContext, blur: Double = 70, alpha: Double = 0.55, _ body: () -> Void) {
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -28), blur: blur, color: rgb(0, alpha))
    body()
    ctx.restoreGState()
}

/// The app icon, `size` pixels, with a blue glow.
func appIcon(_ f: Frame, center: CGPoint, size: Double, at start: Double) {
    let p = spring(f.since(start) / 0.6)
    guard p > 0 else { return }
    let ctx = f.ctx
    glow(ctx, at: center, radius: size * 1.3 * p, color: 0x0a7cff, alpha: 0.55 * clamp(p))
    let bump = 1 + 0.05 * f.pulse(from: start + 1)
    shadowed(ctx, blur: 50, alpha: 0.5) {
        drawImage(ctx, icon, center: center, scale: size / Double(icon.width) * p * bump, rotation: (1 - p) * -0.5)
    }
}

/// A pill with the gradient and white text.
func pill(_ f: Frame, _ title: String, size: Double, center: CGPoint, height: Double, at start: Double, shine: Double? = nil) {
    let p = spring(f.since(start) / 0.5)
    guard p > 0 else { return }
    let ctx = f.ctx
    let label = line(title, font(size, .bold), white, kern: size * 0.02)
    let w = width(label) + height * 0.9
    ctx.saveGState()
    ctx.translateBy(x: center.x, y: center.y)
    ctx.scaleBy(x: p, y: p)
    let rect = CGRect(x: -w / 2, y: -height / 2, width: w, height: height)
    shadowed(ctx, blur: 40, alpha: 0.4) {
        ctx.addPath(rounded(rect, height / 2))
        ctx.setFillColor(rgb(0x7b3fe4))
        ctx.fillPath()
    }
    ctx.saveGState()
    ctx.addPath(rounded(rect, height / 2))
    ctx.clip()
    ctx.drawLinearGradient(gradient, start: CGPoint(x: rect.minX, y: 0), end: CGPoint(x: rect.maxX, y: 0), options: [])
    if let shine {
        // A white band sweeping across.
        let s = easeInOut(f.since(shine) / 0.5)
        if s > 0, s < 1 {
            let x = mix(rect.minX - 200, rect.maxX + 200, s)
            let band = CGGradient(colorsSpace: srgb, colors: [rgb(0xffffff, 0), rgb(0xffffff, 0.55), rgb(0xffffff, 0)] as CFArray,
                                  locations: [0, 0.5, 1])!
            ctx.drawLinearGradient(band, start: CGPoint(x: x - 90, y: 0), end: CGPoint(x: x + 90, y: 0), options: [])
        }
    }
    ctx.restoreGState()
    draw(ctx, label, x: -width(label) / 2, y: size * 0.36, size: size, fancy: false)
    ctx.restoreGState()
}

// MARK: - Background

func background(_ f: Frame) {
    let ctx = f.ctx
    ctx.setFillColor(rgb(0x06060c))
    ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
    let b = f.b
    let groove = (b >= 4 && b < 28) || (b >= 32 && b < 56)
    let dim = b >= 28 && b < 32 ? mix(1, 0.35, clamp((b - 28) / 3)) : 1
    let energy = (groove ? 0.8 + 0.45 * f.pulse(decay: 0.16) : 0.85) * dim
    let t = f.t
    glow(ctx, at: CGPoint(x: W * (0.2 + 0.12 * sin(t * 0.6)), y: H * (0.22 + 0.05 * cos(t * 0.45))), radius: 950,
         color: 0x0a7cff, alpha: 0.42 * energy)
    glow(ctx, at: CGPoint(x: W * (0.85 + 0.1 * cos(t * 0.5)), y: H * (0.58 + 0.06 * sin(t * 0.7))), radius: 1000,
         color: 0x7b3fe4, alpha: 0.38 * energy)
    glow(ctx, at: CGPoint(x: W * (0.3 + 0.15 * sin(t * 0.4 + 2)), y: H * (0.95 + 0.04 * sin(t * 0.8))), radius: 850,
         color: 0xff4fa0, alpha: 0.22 * energy)
}

func flash(_ f: Frame, at start: Double, strength: Double) {
    let a = strength * (1 - easeOut(f.since(start) / 0.35))
    guard f.since(start) >= 0, a > 0 else { return }
    f.ctx.setFillColor(rgb(0xffffff, a))
    f.ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
}

/// Draws a scene between two beats; in its last `out` beats it grows and fades away.
func scene(_ f: Frame, _ from: Double, _ to: Double, out: Double = 0.3, _ body: () -> Void) {
    guard f.b >= from, f.b < to else { return }
    let q = easeIn((f.b - (to - out)) / out)
    let ctx = f.ctx
    guard q > 0 else { return body() }
    ctx.saveGState()
    ctx.translateBy(x: W / 2, y: H / 2)
    ctx.scaleBy(x: 1 + 0.15 * q, y: 1 + 0.15 * q)
    ctx.translateBy(x: -W / 2, y: -H / 2)
    ctx.setAlpha(1 - q)
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    body()
    ctx.endTransparencyLayer()
    ctx.restoreGState()
}

// MARK: - Scenes

func render(_ f: Frame) {
    let ctx = f.ctx
    background(f)

    // 0: the hook.
    scene(f, 0, 2, out: 0.25) {
        text(f, "Messenger", size: 170, y: 900, at: 0, entrance: .slam)
        text(f, "on your *Mac?*", size: 110, y: 1060, at: 1)
    }
    scene(f, 2, 4) {
        appIcon(f, center: CGPoint(x: W / 2, y: 820), size: 400, at: 2)
        text(f, "Meet *Hermes.*", size: 130, y: 1240, at: 3, entrance: .slam)
    }

    // 4: the app, light then dark.
    scene(f, 4, 8) {
        let p = spring(f.since(4) / 0.7)
        let bump = 1 + 0.02 * f.pulse(from: 5)
        let rect = CGRect(x: 50, y: 600, width: W - 100, height: (W - 100) * 1344 / 1642)
        ctx.saveGState()
        ctx.translateBy(x: rect.midX, y: rect.midY + (1 - p) * 900)
        ctx.rotate(by: (1 - p) * 0.14)
        ctx.scaleBy(x: mix(0.8, 1, p) * bump, y: mix(0.8, 1, p) * bump)
        ctx.translateBy(x: -rect.midX, y: -rect.midY)
        card(f, appShot, rect, start: 4)
        ctx.restoreGState()
        // The clip turns dark 2 s in.
        let dark = 4 + (2.0 - appShot.offset) / appShot.speed / beat
        if f.b < dark {
            text(f, "A real *Mac app.*", size: 104, y: 360, at: 4, alpha: 1 - clamp((f.b - dark + 0.2) / 0.2))
        } else {
            text(f, "Light. And *dark.*", size: 104, y: 360, at: dark, entrance: .slam)
        }
        text(f, "Swift + AppKit. No Electron.", size: 46, weight: .semibold, y: 460, at: 4.5, color: rgb(0xffffff, 0.7))
        text(f, "Your chats, your contacts: all in one window.", size: 40, weight: .semibold, y: 1520, at: 5.5,
             stagger: 0.03, color: rgb(0xffffff, 0.6))
    }

    // 8: features, four beats each.
    for (index, feature) in features.enumerated() {
        let start = 8 + Double(index) * 4
        scene(f, start, start + 4, out: 0.01) {
            let enter = easeOut(f.since(start) / 0.4)
            let leave = easeIn((f.b - (start + 3.6)) / 0.4)
            let offset = (1 - enter) * 1150 - leave * 1150
            let rect = CGRect(x: 50, y: 560, width: W - 100, height: 1100)
            ctx.saveGState()
            ctx.translateBy(x: offset + rect.midX, y: rect.midY)
            ctx.rotate(by: (1 - enter) * 0.09 - leave * 0.09)
            ctx.translateBy(x: -rect.midX, y: -rect.midY)
            card(f, feature.shot, rect, start: start)
            ctx.restoreGState()
            text(f, feature.caption, size: 92, y: 400, at: start, stagger: 0.07,
                 alpha: 1 - clamp((f.b - (start + 3.6)) / 0.3))
        }
    }

    // 28: the breakdown.
    scene(f, 28, 32, out: 0.01) {
        var shake = 0.0
        if f.b >= 31 { shake = sin(f.t * 90) * 10 * exp(-f.since(31) / 0.12) }
        ctx.saveGState()
        ctx.translateBy(x: shake, y: 0)
        pill(f, "NEW IN 2.0", size: 40, center: CGPoint(x: W / 2, y: 650), height: 84, at: 28)
        text(f, "No more", size: 160, y: 900, at: 29, entrance: .slam)
        let struck = clamp(f.since(31) / 0.15)
        let rect = text(f, "web view.", size: 160, y: 1080, at: 30, entrance: .slam, alpha: 1 - 0.55 * struck)
        strike(f, rect, at: 31)
        ctx.restoreGState()
    }

    // 32: the drop.
    scene(f, 32, 36) {
        for k in 32..<36 {
            let s = f.since(Double(k))
            guard s >= 0, s < 0.8 else { continue }
            ctx.setStrokeColor(rgb(0xffffff, 0.45 * (1 - s / 0.8)))
            ctx.setLineWidth(10 * (1 - s / 0.8) + 2)
            let r = 160 + s * 1400
            ctx.strokeEllipse(in: CGRect(x: W / 2 - r, y: 900 - r, width: 2 * r, height: 2 * r))
        }
        text(f, "*100%*", size: 280, y: 960, at: 32, entrance: .slam)
        text(f, "native.", size: 190, y: 1160, at: 32.5, entrance: .slam)
        text(f, "No hidden browser.", size: 60, weight: .bold, y: 1330, at: 34, color: rgb(0xffffff, 0.85))
        text(f, "Nothing in the background.", size: 60, weight: .bold, y: 1415, at: 34.5, color: rgb(0xffffff, 0.85))
    }

    // 36: the PIN.
    scene(f, 36, 40) {
        text(f, "Your encrypted history,", size: 82, y: 330, at: 36, stagger: 0.05)
        text(f, "restored with your *PIN.*", size: 82, y: 430, at: 36.5, stagger: 0.05)
        let p = spring(f.since(36) / 0.7)
        let rect = CGRect(x: 50, y: 560, width: W - 100, height: 1100)
        ctx.saveGState()
        ctx.translateBy(x: 0, y: (1 - p) * 1200)
        card(f, pinShot, rect, start: 36)
        ctx.restoreGState()
        // The sheet closes 3.35 s into the clip: restored.
        let done = 36 + (3.35 - pinShot.offset) / pinShot.speed / beat
        let check = spring(f.since(done) / 0.45)
        if check > 0 {
            let c = CGPoint(x: W / 2, y: rect.midY)
            ctx.saveGState()
            ctx.translateBy(x: c.x, y: c.y)
            ctx.scaleBy(x: check, y: check)
            glow(ctx, at: .zero, radius: 260, color: 0x30d158, alpha: 0.5)
            shadowed(ctx, blur: 40, alpha: 0.5) {
                ctx.setFillColor(rgb(0x30d158))
                ctx.fillEllipse(in: CGRect(x: -100, y: -100, width: 200, height: 200))
            }
            ctx.setStrokeColor(white)
            ctx.setLineWidth(20)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.move(to: CGPoint(x: -45, y: 2))
            ctx.addLine(to: CGPoint(x: -12, y: 35))
            ctx.addLine(to: CGPoint(x: 48, y: -32))
            ctx.strokePath()
            ctx.restoreGState()
        }
        text(f, "History restored", size: 64, weight: .bold, y: 1790, at: done + 0.25, color: rgb(0x30d158))
    }

    // 40: signing in with Safari.
    scene(f, 40, 44) {
        text(f, "Sign in with *Safari.*", size: 104, y: 330, at: 40)
        text(f, "Your password goes only to Facebook.", size: 46, weight: .semibold, y: 430, at: 40.5, stagger: 0.04,
             color: rgb(0xffffff, 0.7))
        let p = spring(f.since(40) / 0.7)
        let rect = CGRect(x: 90, y: 600, width: W - 180, height: (W - 180) * 1.08)
        ctx.saveGState()
        ctx.translateBy(x: rect.midX, y: rect.midY + (1 - p) * 500 + sin(f.t * 2.2) * 8)
        ctx.scaleBy(x: mix(0.7, 1, p), y: mix(0.7, 1, p))
        ctx.translateBy(x: -rect.midX, y: -rect.midY)
        card(f, signinShot, rect, start: 40)
        ctx.restoreGState()
    }

    // 44: the rest of the Mac.
    scene(f, 44, 48) {
        text(f, "Works with your", size: 92, y: 330, at: 44)
        text(f, "*whole Mac.*", size: 92, y: 435, at: 44.25)
        for (i, tile) in tiles.enumerated() {
            let start = 44.5 + Double(i) * 0.25
            let p = spring(f.since(start) / 0.45)
            guard p > 0 else { continue }
            let c = CGPoint(x: [215.0, 540, 865][i % 3], y: [720.0, 1060, 1400][i / 3])
            let bump = 1 + 0.06 * f.pulse(from: 47)
            let size = 220 * p * bump
            let rect = CGRect(x: c.x - size / 2, y: c.y - size / 2, width: size, height: size)
            let shape = squircle(rect, size / 2)
            ctx.saveGState()
            shadowed(ctx, blur: 30, alpha: 0.4) {
                ctx.addPath(shape)
                ctx.setFillColor(rgb(tile.color))
                ctx.fillPath()
            }
            ctx.addPath(shape)
            ctx.clip()
            let sheen = CGGradient(colorsSpace: srgb, colors: [rgb(0xffffff, 0.28), rgb(0xffffff, 0)] as CFArray, locations: [0, 1])!
            ctx.drawLinearGradient(sheen, start: CGPoint(x: 0, y: rect.minY), end: CGPoint(x: 0, y: rect.maxY), options: [])
            ctx.restoreGState()
            drawImage(ctx, tile.symbol, center: c, scale: p * bump * 0.95)
            text(f, tile.label, size: 36, weight: .semibold, y: c.y + 165, at: start, entrance: .none,
                 alpha: clamp(f.since(start) / 0.15) * 0.85, x: c.x)
        }
    }

    // 48: what it will never have.
    scene(f, 48, 52) {
        text(f, "What you'll *never* get:", size: 80, y: 470, at: 48)
        for (i, word) in ["Meta AI", "Ads", "Paid subscription"].enumerated() {
            let start = 48.5 + Double(i) * 0.9
            let struck = clamp(f.since(start + 0.45) / 0.15)
            let rect = text(f, word, size: 160, y: 790 + Double(i) * 215, at: start, entrance: .slam,
                            alpha: 1 - 0.55 * struck, fit: W - 160)
            strike(f, rect, at: start + 0.45)
        }
        text(f, "Just your *chats.*", size: 84, y: 1530, at: 51)
    }

    // 52: the end card.
    scene(f, 52, 70) {
        appIcon(f, center: CGPoint(x: W / 2, y: 560), size: 320, at: 52)
        text(f, "Hermes", size: 180, y: 930, at: 52.5, entrance: .slam)
        text(f, "*for Mac*", size: 100, y: 1050, at: 53, entrance: .slam)
        text(f, "Free & open source · macOS 14+", size: 48, weight: .semibold, y: 1160, at: 54, stagger: 0.03,
             color: rgb(0xffffff, 0.75))
        pill(f, "Download free", size: 56, center: CGPoint(x: W / 2, y: 1310), height: 132, at: 54.5, shine: 56)
        text(f, "gklka.github.io/Hermes", size: 46, weight: .semibold, y: 1470, at: 55, stagger: 0, color: rgb(0xffffff, 0.8))
        text(f, "Not affiliated with Meta. Messenger is a trademark of Meta Platforms, Inc.", size: 24, weight: .regular,
             y: 1800, at: 55.5, entrance: .none, stagger: 0, color: rgb(0xffffff, 0.45),
             alpha: clamp(f.since(55.5) / 0.3))
    }

    flash(f, at: 32, strength: 0.9)
    flash(f, at: 52, strength: 0.6)
    flash(f, at: 56, strength: 0.25)
    let end = clamp((f.t - (duration - 0.35)) / 0.35)
    if end > 0 {
        ctx.setFillColor(rgb(0, end))
        ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
    }
}

// MARK: - Output

func makeContext() -> CGContext {
    let ctx = CGContext(data: nil, width: Int(W), height: Int(H), bitsPerComponent: 8, bytesPerRow: Int(W) * 4, space: srgb,
                        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
    // Top-left origin, y down.
    ctx.translateBy(x: 0, y: H)
    ctx.scaleBy(x: 1, y: -1)
    ctx.interpolationQuality = .high
    ctx.setShouldSmoothFonts(false)
    return ctx
}

let arguments = CommandLine.arguments
if let i = arguments.firstIndex(of: "--frame"), i + 1 < arguments.count, let b = Double(arguments[i + 1]) {
    let ctx = makeContext()
    render(Frame(ctx: ctx, t: b * beat))
    let data = NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .png, properties: [:])!
    FileHandle.standardOutput.write(data)
    exit(0)
}

// Frames in batches, drawn in parallel and written in order.
let batch = ProcessInfo.processInfo.activeProcessorCount
let contexts = (0..<batch).map { _ in makeContext() }
var next = 0
while next < frameCount {
    let count = min(batch, frameCount - next)
    let first = next
    DispatchQueue.concurrentPerform(iterations: count) { i in
        let ctx = contexts[i]
        ctx.saveGState()
        render(Frame(ctx: ctx, t: Double(first + i) / fps))
        ctx.restoreGState()
    }
    for i in 0..<count {
        let ctx = contexts[i]
        FileHandle.standardOutput.write(Data(bytesNoCopy: ctx.data!, count: Int(W) * Int(H) * 4, deallocator: .none))
    }
    next += count
    FileHandle.standardError.write("\r\(next)/\(frameCount)".data(using: .utf8)!)
}
FileHandle.standardError.write("\n".data(using: .utf8)!)
