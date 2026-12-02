import CoreFoundation
import Foundation
import SwiftUI

/// The controller's avatar: a small, constrained vector drawing kept as JSON. Shared by the Mac app and
/// the phone app (ios/FloatermRemote compiles this same file), so both validate and draw it the same way.
///
/// Only shapes (circle, ellipse, rect, roundrect), paths made of M/L/Q/C/Z commands, solid colors, linear
/// gradients and an optional stroke. No scripts, no external references, no text. Every number is clamped
/// to the view box. `validate` is strict: unknown keys, wrong types and anything over the limits are refused.
///
/// ```json
/// {"v":1,"viewBox":[0,0,256,256],"background":"#101820",
///  "elements":[{"type":"circle","cx":128,"cy":128,"r":90,"fill":"#F2C94C","stroke":{"color":"#000000","width":4}},
///              {"type":"path","d":[["M",80,150],["Q",128,190,176,150]],"stroke":{"color":"#222222","width":6}},
///              {"type":"rect","x":40,"y":40,"w":60,"h":20,"fill":{"linear":{"x1":40,"y1":40,"x2":100,"y2":60,
///               "stops":[{"offset":0,"color":"#FF0000"},{"offset":1,"color":"#0000FF80"}]}}}]}
/// ```
enum FloatAvatarShape {
    static let version = 1
    static let maxElements = 256
    static let maxBytes = 64 * 1024
    static let maxPathCommands = 512
    static let maxTotalCommands = 4096
    static let minStops = 2
    static let maxStops = 8
    static let sizeRange: ClosedRange<Double> = 16...1024
    static let maxStrokeWidth: Double = 64

    struct Problem: Error, Equatable {
        let message: String
        init(_ message: String) { self.message = message }
    }

    /// Straight (not premultiplied) RGBA, each 0...1.
    struct RGBA: Equatable {
        var r: Double, g: Double, b: Double, a: Double

        /// `#RRGGBB` or `#RRGGBBAA`, upper-case hex.
        var hex: String {
            func byte(_ v: Double) -> String { String(format: "%02X", Int((v * 255).rounded())) }
            return "#" + byte(r) + byte(g) + byte(b) + (a < 1 ? byte(a) : "")
        }

        static func parse(_ text: String) -> RGBA? {
            guard text.count == 7 || text.count == 9, text.first == "#" else { return nil }
            let digits = Array(text.dropFirst())
            guard digits.allSatisfy({ $0.isHexDigit && $0.isASCII }) else { return nil }
            var values: [Double] = []
            var index = 0
            while index < digits.count {
                guard let value = UInt8(String(digits[index..<index + 2]), radix: 16) else { return nil }
                values.append(Double(value) / 255)
                index += 2
            }
            return RGBA(r: values[0], g: values[1], b: values[2], a: values.count == 4 ? values[3] : 1)
        }
    }

    struct Stop: Equatable {
        var offset: Double
        var color: RGBA
    }

    enum Paint: Equatable {
        case solid(RGBA)
        case linear(x1: Double, y1: Double, x2: Double, y2: Double, stops: [Stop])
    }

    struct Stroke: Equatable {
        var color: RGBA
        var width: Double
    }

    enum Command: Equatable {
        case move(Double, Double)
        case line(Double, Double)
        case quad(Double, Double, Double, Double)
        case cubic(Double, Double, Double, Double, Double, Double)
        case close
    }

    enum Geometry: Equatable {
        case circle(cx: Double, cy: Double, r: Double)
        case ellipse(cx: Double, cy: Double, rx: Double, ry: Double)
        /// `r` 0 is a plain rect (type "rect"); above 0 it is a rounded rect (type "roundrect").
        case rect(x: Double, y: Double, w: Double, h: Double, r: Double)
        case path([Command])
    }

    struct Element: Equatable {
        var geometry: Geometry
        var fill: Paint?
        var stroke: Stroke?
        var opacity: Double = 1
    }

    struct Drawing: Equatable {
        var width: Double
        var height: Double
        var background: Paint?
        var elements: [Element]
    }

    // MARK: Validation

    /// Validates raw JSON bytes (at most `maxBytes`).
    static func validate(data: Data) -> Result<Drawing, Problem> {
        guard data.count <= maxBytes else { return .failure(Problem("shape is over \(maxBytes / 1024) KiB")) }
        guard let object = try? JSONSerialization.jsonObject(with: data) else { return .failure(Problem("shape is not JSON")) }
        return validate(object: object)
    }

    /// Validates an already parsed JSON value. Its encoded size counts too.
    static func validate(object: Any) -> Result<Drawing, Problem> {
        guard JSONSerialization.isValidJSONObject(object),
              let encoded = try? JSONSerialization.data(withJSONObject: object) else { return .failure(Problem("shape must be a JSON object")) }
        guard encoded.count <= maxBytes else { return .failure(Problem("shape is over \(maxBytes / 1024) KiB")) }
        do {
            var parser = Parser()
            return .success(try parser.drawing(object))
        } catch let problem as Problem {
            return .failure(problem)
        } catch {
            return .failure(Problem("shape is not valid"))
        }
    }

    private struct Parser {
        var width: Double = 0
        var height: Double = 0
        var commands = 0

        mutating func drawing(_ value: Any) throws -> Drawing {
            let object = try dict(value, "shape", allowed: ["v", "viewBox", "background", "elements"], required: ["v", "viewBox", "elements"])
            guard let v = int(object["v"]), v == FloatAvatarShape.version else { throw Problem("v must be \(FloatAvatarShape.version)") }
            guard let box = object["viewBox"] as? [Any], box.count == 4 else { throw Problem("viewBox must be [0,0,width,height]") }
            let numbers = try box.map { try number($0, "viewBox") }
            guard numbers[0] == 0, numbers[1] == 0, sizeRange.contains(numbers[2]), sizeRange.contains(numbers[3]) else {
                throw Problem("viewBox must be [0,0,w,h] with w and h in \(Int(sizeRange.lowerBound))...\(Int(sizeRange.upperBound))")
            }
            width = numbers[2]
            height = numbers[3]
            let background = try object["background"].map { try paint($0, "background") }
            guard let list = object["elements"] as? [Any] else { throw Problem("elements must be a list") }
            guard list.count <= maxElements else { throw Problem("at most \(maxElements) elements") }
            var elements: [Element] = []
            for (index, item) in list.enumerated() { elements.append(try element(item, "elements[\(index)]")) }
            return Drawing(width: width, height: height, background: background, elements: elements)
        }

        mutating func element(_ value: Any, _ at: String) throws -> Element {
            guard let raw = value as? [String: Any], let type = raw["type"] as? String else { throw Problem("\(at): needs a type") }
            let style: Set<String> = ["type", "fill", "stroke", "opacity"]
            let geometry: Geometry
            switch type {
            case "circle":
                let o = try dict(raw, at, allowed: style.union(["cx", "cy", "r"]), required: ["cx", "cy", "r"])
                geometry = .circle(cx: try x(o["cx"], at), cy: try y(o["cy"], at), r: try size(o["r"], at))
            case "ellipse":
                let o = try dict(raw, at, allowed: style.union(["cx", "cy", "rx", "ry"]), required: ["cx", "cy", "rx", "ry"])
                geometry = .ellipse(cx: try x(o["cx"], at), cy: try y(o["cy"], at), rx: try size(o["rx"], at), ry: try size(o["ry"], at))
            case "rect", "roundrect":
                let keys: Set<String> = type == "rect" ? ["x", "y", "w", "h"] : ["x", "y", "w", "h", "r"]
                let o = try dict(raw, at, allowed: style.union(keys), required: keys)
                let w = clamp(try number(o["w"], at), 0, width), h = clamp(try number(o["h"], at), 0, height)
                let r = type == "rect" ? 0 : clamp(try number(o["r"], at), 0, min(w, h) / 2)
                geometry = .rect(x: try x(o["x"], at), y: try y(o["y"], at), w: w, h: h, r: r)
            case "path":
                let o = try dict(raw, at, allowed: style.union(["d"]), required: ["d"])
                geometry = .path(try path(o["d"], at))
            default:
                throw Problem("\(at): type must be circle, ellipse, rect, roundrect or path")
            }
            let fill = try raw["fill"].map { try paint($0, at + ".fill") }
            let stroke = try raw["stroke"].map { try strokeValue($0, at + ".stroke") }
            guard fill != nil || stroke != nil else { throw Problem("\(at): needs a fill or a stroke") }
            let opacity = try raw["opacity"].map { clamp(try number($0, at + ".opacity"), 0, 1) } ?? 1
            return Element(geometry: geometry, fill: fill, stroke: stroke, opacity: opacity)
        }

        mutating func path(_ value: Any?, _ at: String) throws -> [Command] {
            guard let list = value as? [Any], !list.isEmpty else { throw Problem("\(at).d must be a non-empty list of commands") }
            guard list.count <= maxPathCommands else { throw Problem("\(at).d: at most \(maxPathCommands) commands") }
            commands += list.count
            guard commands <= maxTotalCommands else { throw Problem("at most \(maxTotalCommands) path commands in all") }
            var out: [Command] = []
            for item in list {
                guard let parts = item as? [Any], let letter = parts.first as? String else { throw Problem("\(at).d: each command is [\"M\", x, y]") }
                let args = Array(parts.dropFirst())
                func points(_ count: Int) throws -> [Double] {
                    guard args.count == count * 2 else { throw Problem("\(at).d: \(letter) takes \(count * 2) numbers") }
                    var values: [Double] = []
                    for pair in stride(from: 0, to: args.count, by: 2) {
                        values.append(try x(args[pair], at))
                        values.append(try y(args[pair + 1], at))
                    }
                    return values
                }
                switch letter {
                case "M": let p = try points(1); out.append(.move(p[0], p[1]))
                case "L": let p = try points(1); out.append(.line(p[0], p[1]))
                case "Q": let p = try points(2); out.append(.quad(p[0], p[1], p[2], p[3]))
                case "C": let p = try points(3); out.append(.cubic(p[0], p[1], p[2], p[3], p[4], p[5]))
                case "Z":
                    guard args.isEmpty else { throw Problem("\(at).d: Z takes no numbers") }
                    out.append(.close)
                default: throw Problem("\(at).d: only M, L, Q, C and Z")
                }
            }
            guard case .move = out[0] else { throw Problem("\(at).d must start with M") }
            return out
        }

        func paint(_ value: Any, _ at: String) throws -> Paint {
            if let text = value as? String {
                guard let color = RGBA.parse(text) else { throw Problem("\(at): color must be #RRGGBB or #RRGGBBAA") }
                return .solid(color)
            }
            let outer = try dict(value, at, allowed: ["linear"], required: ["linear"])
            let o = try dict(outer["linear"] as Any, at + ".linear", allowed: ["x1", "y1", "x2", "y2", "stops"],
                             required: ["x1", "y1", "x2", "y2", "stops"])
            guard let list = o["stops"] as? [Any], (minStops...maxStops).contains(list.count) else {
                throw Problem("\(at).linear.stops: \(minStops) to \(maxStops) stops")
            }
            let stops = try list.map { item -> Stop in
                let s = try dict(item, at + ".linear.stops", allowed: ["offset", "color"], required: ["offset", "color"])
                guard let text = s["color"] as? String, let color = RGBA.parse(text) else { throw Problem("\(at): stop color must be #RRGGBB or #RRGGBBAA") }
                return Stop(offset: clamp(try number(s["offset"], at), 0, 1), color: color)
            }
            return .linear(x1: try x(o["x1"], at), y1: try y(o["y1"], at), x2: try x(o["x2"], at), y2: try y(o["y2"], at), stops: stops)
        }

        func strokeValue(_ value: Any, _ at: String) throws -> Stroke {
            let o = try dict(value, at, allowed: ["color", "width"], required: ["color", "width"])
            guard let text = o["color"] as? String, let color = RGBA.parse(text) else { throw Problem("\(at).color must be #RRGGBB or #RRGGBBAA") }
            return Stroke(color: color, width: clamp(try number(o["width"], at), 0, maxStrokeWidth))
        }

        func dict(_ value: Any, _ at: String, allowed: Set<String>, required: Set<String>) throws -> [String: Any] {
            guard let object = value as? [String: Any] else { throw Problem("\(at) must be an object") }
            if let extra = object.keys.sorted().first(where: { !allowed.contains($0) }) { throw Problem("\(at): unknown key \(extra)") }
            if let missing = required.sorted().first(where: { object[$0] == nil }) { throw Problem("\(at): missing \(missing)") }
            return object
        }

        /// A finite JSON number (booleans are refused).
        func number(_ value: Any?, _ at: String) throws -> Double {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { throw Problem("\(at): numbers only") }
            let double = number.doubleValue
            guard double.isFinite else { throw Problem("\(at): numbers must be finite") }
            return double
        }

        func int(_ value: Any?) -> Int? {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            return number.doubleValue == Double(number.intValue) ? number.intValue : nil
        }

        func x(_ value: Any?, _ at: String) throws -> Double { clamp(try number(value, at), 0, width) }
        func y(_ value: Any?, _ at: String) throws -> Double { clamp(try number(value, at), 0, height) }
        func size(_ value: Any?, _ at: String) throws -> Double { clamp(try number(value, at), 0, max(width, height)) }
        func clamp(_ value: Double, _ low: Double, _ high: Double) -> Double { min(max(value, low), high) }
    }

    // MARK: Canonical JSON (after clamping)

    static func json(_ drawing: Drawing) -> [String: Any] {
        func n(_ v: Double) -> Any { v == v.rounded() && abs(v) < 1e9 ? Int(v) as Any : (v * 1000).rounded() / 1000 as Any }
        func paint(_ p: Paint) -> Any {
            switch p {
            case .solid(let c): return c.hex
            case .linear(let x1, let y1, let x2, let y2, let stops):
                return ["linear": ["x1": n(x1), "y1": n(y1), "x2": n(x2), "y2": n(y2),
                                   "stops": stops.map { ["offset": n($0.offset), "color": $0.color.hex] }]]
            }
        }
        let elements: [[String: Any]] = drawing.elements.map { element in
            var o: [String: Any]
            switch element.geometry {
            case .circle(let cx, let cy, let r): o = ["type": "circle", "cx": n(cx), "cy": n(cy), "r": n(r)]
            case .ellipse(let cx, let cy, let rx, let ry): o = ["type": "ellipse", "cx": n(cx), "cy": n(cy), "rx": n(rx), "ry": n(ry)]
            case .rect(let x, let y, let w, let h, let r):
                o = ["type": r > 0 ? "roundrect" : "rect", "x": n(x), "y": n(y), "w": n(w), "h": n(h)]
                if r > 0 { o["r"] = n(r) }
            case .path(let commands):
                o = ["type": "path", "d": commands.map { command -> [Any] in
                    switch command {
                    case .move(let x, let y): return ["M", n(x), n(y)]
                    case .line(let x, let y): return ["L", n(x), n(y)]
                    case .quad(let a, let b, let x, let y): return ["Q", n(a), n(b), n(x), n(y)]
                    case .cubic(let a, let b, let c, let d, let x, let y): return ["C", n(a), n(b), n(c), n(d), n(x), n(y)]
                    case .close: return ["Z"]
                    }
                }]
            }
            if let fill = element.fill { o["fill"] = paint(fill) }
            if let stroke = element.stroke { o["stroke"] = ["color": stroke.color.hex, "width": n(stroke.width)] }
            if element.opacity < 1 { o["opacity"] = n(element.opacity) }
            return o
        }
        var out: [String: Any] = ["v": version, "viewBox": [0, 0, n(drawing.width), n(drawing.height)], "elements": elements]
        if let background = drawing.background { out["background"] = paint(background) }
        return out
    }

    /// Rough size facts for listings (no drawing needed).
    static func summary(_ drawing: Drawing) -> [String: Any] {
        let commands = drawing.elements.reduce(0) { total, element in
            if case .path(let list) = element.geometry { return total + list.count }
            return total
        }
        let bytes = (try? JSONSerialization.data(withJSONObject: json(drawing)))?.count ?? 0
        return ["elements": drawing.elements.count, "pathCommands": commands, "bytes": bytes,
                "viewBox": [0, 0, Int(drawing.width), Int(drawing.height)]]
    }

    // MARK: Drawing (SwiftUI Canvas)

    static func path(_ geometry: Geometry) -> Path {
        switch geometry {
        case .circle(let cx, let cy, let r):
            return Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
        case .ellipse(let cx, let cy, let rx, let ry):
            return Path(ellipseIn: CGRect(x: cx - rx, y: cy - ry, width: rx * 2, height: ry * 2))
        case .rect(let x, let y, let w, let h, let r):
            let rect = CGRect(x: x, y: y, width: w, height: h)
            return r > 0 ? Path(roundedRect: rect, cornerRadius: r) : Path(rect)
        case .path(let commands):
            var path = Path()
            for command in commands {
                switch command {
                case .move(let x, let y): path.move(to: CGPoint(x: x, y: y))
                case .line(let x, let y): path.addLine(to: CGPoint(x: x, y: y))
                case .quad(let a, let b, let x, let y): path.addQuadCurve(to: CGPoint(x: x, y: y), control: CGPoint(x: a, y: b))
                case .cubic(let a, let b, let c, let d, let x, let y):
                    path.addCurve(to: CGPoint(x: x, y: y), control1: CGPoint(x: a, y: b), control2: CGPoint(x: c, y: d))
                case .close: path.closeSubpath()
                }
            }
            return path
        }
    }

    static func color(_ c: RGBA) -> Color { Color(.sRGB, red: c.r, green: c.g, blue: c.b, opacity: c.a) }

    static func shading(_ paint: Paint) -> GraphicsContext.Shading {
        switch paint {
        case .solid(let c): return .color(color(c))
        case .linear(let x1, let y1, let x2, let y2, let stops):
            let gradient = Gradient(stops: stops.map { Gradient.Stop(color: color($0.color), location: $0.offset) })
            return .linearGradient(gradient, startPoint: CGPoint(x: x1, y: y1), endPoint: CGPoint(x: x2, y: y2))
        }
    }

    /// Draws the drawing scaled to fit `size`, centered.
    static func draw(_ drawing: Drawing, in context: GraphicsContext, size: CGSize) {
        guard drawing.width > 0, drawing.height > 0, size.width > 0, size.height > 0 else { return }
        var context = context
        let scale = min(size.width / drawing.width, size.height / drawing.height)
        context.translateBy(x: (size.width - drawing.width * scale) / 2, y: (size.height - drawing.height * scale) / 2)
        context.scaleBy(x: scale, y: scale)
        if let background = drawing.background {
            context.fill(Path(CGRect(x: 0, y: 0, width: drawing.width, height: drawing.height)), with: shading(background))
        }
        for element in drawing.elements {
            var layer = context
            layer.opacity = element.opacity
            let shape = path(element.geometry)
            if let fill = element.fill { layer.fill(shape, with: shading(fill)) }
            if let stroke = element.stroke, stroke.width > 0 {
                layer.stroke(shape, with: .color(color(stroke.color)), style: StrokeStyle(lineWidth: stroke.width, lineCap: .round, lineJoin: .round))
            }
        }
    }
}

/// An avatar drawing in a SwiftUI view (Mac settings preview and the phone's chat and profile).
struct FloatAvatarView: View {
    let drawing: FloatAvatarShape.Drawing

    var body: some View {
        Canvas { context, size in FloatAvatarShape.draw(drawing, in: context, size: size) }
            .aspectRatio(drawing.width / max(drawing.height, 1), contentMode: .fit)
            .accessibilityLabel("avatar")
    }
}
