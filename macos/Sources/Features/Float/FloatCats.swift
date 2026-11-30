import AppKit
import Foundation

/// Two cats in the usage bar: 핑코 runs with CPU load, 아카 with RAM and swap pressure.
/// Drawn with paths (no image assets): four run frames, and a sitting pose while resting.
enum FloatCatArt {
    static let frameCount = 4
    static let catWidth: CGFloat = 22
    static let height: CGFloat = 14
    static let pingkoFur = NSColor(srgbRed: 0.92, green: 0.78, blue: 0.46, alpha: 1)
    static let akaFur = NSColor(srgbRed: 0.86, green: 0.62, blue: 0.36, alpha: 1)
    /// Every cat image has this size, so a frame change never moves the text next to it.
    static var catSize: NSSize { NSSize(width: catWidth, height: height) }

    /// One cat in `rect`. `frame` 0..<frameCount is a run cycle; nil is the sitting pose.
    static func draw(frame: Int?, fur: NSColor, in rect: NSRect) {
        fur.setFill()
        fur.setStroke()
        let x = rect.minX
        let y = rect.minY
        guard let frame else {
            NSBezierPath(ovalIn: NSRect(x: x + 6, y: y + 1, width: 8, height: 10)).fill()
            NSBezierPath(ovalIn: NSRect(x: x + 8, y: y + 9, width: 6, height: 5)).fill()
            let tail = NSBezierPath()
            tail.lineWidth = 1.4
            tail.move(to: NSPoint(x: x + 7, y: y + 3))
            tail.curve(to: NSPoint(x: x + 2, y: y + 8), controlPoint1: NSPoint(x: x + 2, y: y + 2), controlPoint2: NSPoint(x: x + 1, y: y + 6))
            tail.stroke()
            return
        }
        let phase = Double(frame) / Double(frameCount) * 2 * Double.pi
        NSBezierPath(ovalIn: NSRect(x: x + 3, y: y + 4, width: 13, height: 6)).fill()
        NSBezierPath(ovalIn: NSRect(x: x + 13, y: y + 7, width: 6, height: 6)).fill()
        let legs = NSBezierPath()
        legs.lineWidth = 1.3
        for (index, legX) in [x + 5, x + 7, x + 12, x + 14].enumerated() {
            let swing = CGFloat(sin(phase + (index % 2 == 0 ? 0 : Double.pi))) * 2.5
            legs.move(to: NSPoint(x: legX, y: y + 4))
            legs.line(to: NSPoint(x: legX + swing, y: y))
        }
        legs.stroke()
        let tail = NSBezierPath()
        tail.lineWidth = 1.4
        tail.move(to: NSPoint(x: x + 4, y: y + 7))
        tail.curve(to: NSPoint(x: x, y: y + 11), controlPoint1: NSPoint(x: x + 1, y: y + 7), controlPoint2: NSPoint(x: x, y: y + 9))
        tail.stroke()
        NSBezierPath(ovalIn: NSRect(x: x + 15, y: y + 9, width: 1.5, height: 1.5)).fill()
    }

    /// One cat as its own status-bar image. nil for a frame means the cat sits.
    static func image(frame: Int?, fur: NSColor) -> NSImage {
        let size = catSize
        return NSImage(size: size, flipped: false) { _ in
            draw(frame: frame, fur: fur, in: NSRect(origin: .zero, size: size))
            return true
        }
    }
}

/// Advances one cat's animation by `step` seconds. A resting cat (nil interval) sits on frame 0.
enum FloatCatStep {
    static func next(frame: Int, elapsed: Double, interval: TimeInterval?, step: TimeInterval) -> (frame: Int, elapsed: Double) {
        guard let interval else { return (0, 0) }
        let advanced = elapsed + step
        guard advanced >= interval else { return (frame, advanced) }
        return ((frame + 1) % FloatCatArt.frameCount, 0)
    }
}

/// Drives both cats from one timer. Stops when the caller stops it (hidden, inactive or turned off).
final class FloatCatAnimator {
    static let tick: TimeInterval = 0.1

    private var timer: Timer?
    private var pingko = (frame: 0, elapsed: 0.0, interval: nil as TimeInterval?)
    private var aka = (frame: 0, elapsed: 0.0, interval: nil as TimeInterval?)
    /// Called every tick with 핑코's image and 아카's image.
    var onImages: ((NSImage, NSImage) -> Void)?

    /// Paces from the current loads: 핑코 from CPU %, 아카 from RAM + swap pressure (both 0...100).
    func setLoads(cpu: Double, ram: Double) {
        pingko.interval = FloatCatPace.frameInterval(load: cpu)
        aka.interval = FloatCatPace.frameInterval(load: ram)
    }

    var isRunning: Bool { timer != nil }

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: Self.tick, repeats: true) { [weak self] _ in
            self?.step()
        }
        step()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func step() {
        let p = FloatCatStep.next(frame: pingko.frame, elapsed: pingko.elapsed, interval: pingko.interval, step: Self.tick)
        pingko.frame = p.frame
        pingko.elapsed = p.elapsed
        let a = FloatCatStep.next(frame: aka.frame, elapsed: aka.elapsed, interval: aka.interval, step: Self.tick)
        aka.frame = a.frame
        aka.elapsed = a.elapsed
        onImages?(cachedImage(&pingkoImages, frame: pingko.interval == nil ? nil : pingko.frame, fur: FloatCatArt.pingkoFur),
                  cachedImage(&akaImages, frame: aka.interval == nil ? nil : aka.frame, fur: FloatCatArt.akaFur))
    }

    /// Each cat has 5 poses (4 run frames and sitting), so each is drawn once and reused: no drawing per tick.
    private var pingkoImages: [Int: NSImage] = [:]
    private var akaImages: [Int: NSImage] = [:]

    private func cachedImage(_ cache: inout [Int: NSImage], frame: Int?, fur: NSColor) -> NSImage {
        let key = frame ?? -1
        if let cached = cache[key] { return cached }
        let image = FloatCatArt.image(frame: frame, fur: fur)
        cache[key] = image
        return image
    }
}
