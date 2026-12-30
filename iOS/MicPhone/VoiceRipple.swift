import SwiftUI

/// A single hit target for the existing press-and-hold or toggle control.
struct VoiceDial: View {
    enum State { case idle, recording, pending }

    let side: CGFloat
    let title: String
    let symbol: String
    let state: State
    let level: CGFloat

    var body: some View {
        let recording = state == .recording
        // Keep the 44 pt action and its rounded ends inside the circular touch surface.
        let diameter = max(0, side - 44 - 20)
        let base = recording ? Color(red: 0.77, green: 0.12, blue: 0.09) : Color(red: 0.8, green: 0.2, blue: 0.06)
        VStack(spacing: 0) {
            VoiceRipple(level: level, state: state)
                .frame(width: diameter, height: diameter)
            Label(title, systemImage: symbol)
                .font(.headline).lineLimit(1).minimumScaleFactor(0.8)
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .frame(width: min(side * 0.5 + 40, 156), height: 44)
                .background(base.gradient, in: Capsule())
                .shadow(color: base.opacity(0.2), radius: 8, y: 4)
        }
        .padding(.bottom, 20)
        .frame(width: side, height: side)
        .contentShape(Circle())
    }
}

private struct VoiceRipple: View {
    let level: CGFloat
    let state: VoiceDial.State

    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @State private var envelope = Envelope()
    @State private var sceneStart = Date.timeIntervalSinceReferenceDate

    var body: some View {
        let recording = state == .recording
        let animate = phase == .active && !reduceMotion && state != .pending
        let metering = recording && animate
        let dark = scheme == .dark
        TimelineView(.animation(minimumInterval: 1.0 / (recording ? 30 : 20), paused: !animate)) { tick in
            let now = tick.date.timeIntervalSinceReferenceDate
            let time = animate ? max(0, now - sceneStart) : 0
            let strength = metering ? envelope.value(at: now) : 0
            Canvas(rendersAsynchronously: true) { context, size in
                Self.draw(in: &context, size: size, time: time, strength: strength,
                          recording: recording, dark: dark, animate: animate)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onChange(of: state) { sceneStart = Date.timeIntervalSinceReferenceDate }
        .onChange(of: metering ? level : 0, initial: true) { _, peak in
            let now = Date.timeIntervalSinceReferenceDate
            let target = min(1, max(0, (Double(peak) - 0.04) * 1.85))
            envelope = metering ? Envelope(start: envelope.value(at: now), target: target, time: now) : Envelope()
        }
    }

    // Interpolate between meter readings. A syllable expands the ring quickly
    // and the longer release keeps it from collapsing between words.
    private struct Envelope {
        var start = 0.0
        var target = 0.0
        var time = 0.0

        func value(at now: Double) -> Double {
            let tau = target > start ? 0.065 : 0.26
            return target + (start - target) * exp(-max(0, now - time) / tau)
        }
    }

    private static func rgb(_ hex: Int) -> Color {
        Color(red: Double(hex >> 16) / 255, green: Double((hex >> 8) & 255) / 255,
              blue: Double(hex & 255) / 255)
    }

    // Reuse directions for all 36 strands and the five idle rings.
    private static let directions = (0..<180).map { i in
        let a = Double(i) * .pi / 90
        return (a, cos(a), sin(a))
    }

    private static func draw(in context: inout GraphicsContext, size: CGSize, time t: Double,
                             strength: Double, recording: Bool, dark: Bool, animate: Bool) {
        let scale = min(size.width, size.height) / 2
        context.translateBy(x: size.width / 2, y: size.height / 2)
        if !recording {
            context.scaleBy(x: scale / 160, y: scale / 160)
            daydream(context, time: t, dark: dark, sparkles: animate)
            return
        }
        let energy = 0.52 + 0.48 * strength
        let breath = 0.014 * sin(1.43 * t)
        let radius = 0.58 + 0.098 * energy + breath
        let spread = 0.204 * energy
        let width = max(0.45, scale * 0.0039)
        let drift = 0.55 * sin(0.74 * t) - 0.19 * t
        let twist = 0.68 * sin(0.56 * t) + 4.95 + drift

        // Each particle follows the same contour as its strand.
        func contour(_ a: Double, _ u: Double) -> Double {
            let depth = 0.076 - 0.033 * u * u
            let offset = drift + (2.30 - 1.15 * u) * u + 3.65
            let wave = 0.026 * (1 - u * u) * sin(4 * a + 5.1 * u + twist)
                     + depth * sin(4 * a + offset + 0.55 * sin(a + 0.65 * t))
                     + 0.022 * sin(3 * a + 0.69 * t - 0.75 * u)
                     + 0.013 * cos(2 * a - 0.36 * t)
                     + 0.017 * sin(7 * a + 0.53 * t + u)
            return radius + spread * u + energy * wave
        }

        for i in 0..<36 {
            let u = Double(i) / 17.5 - 1
            var path = Path()
            for (a, x, y) in directions {
                let r = scale * contour(a, u)
                let point = CGPoint(x: r * x, y: r * y)
                if a == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
            path.closeSubpath()
            let edge = abs(u + 0.32) / (u < -0.32 ? 0.68 : 1.32)
            let color = Color(red: 1, green: (dark ? 112 + 78 * edge : 79 + 64 * edge) / 255,
                              blue: (dark ? 59 + 43 * edge : 29 + 30 * edge) / 255)
            let alpha = (0.78 - 0.51 * edge) * (0.75 + 0.25 * strength)
            context.stroke(path, with: .color(color.opacity(alpha)), lineWidth: width)
        }

        guard animate else { return }
        var clearings: [(x: Double, y: Double, size: Double, opacity: Double)] = []
        // Stagger the reveals so only a few symbols are legible at once.
        let voice = min(1, 1.5 * strength)
        let symbols = ["</>", "♫", "{}", "♪", "=>", "♪"]
        for (index, token) in symbols.enumerated() {
            let note = !index.isMultiple(of: 2)
            let i = Double(index)
            let pulse = min(1, max(0, 0.53 + 0.86 * cos(1.04 * t + 2.4 * i)))
            let reveal = pulse * pulse * (3 - 2 * pulse)
            let amount = reveal * (index % 3 == 2 ? voice : 0.32 + 0.68 * voice)
            let a = i * .pi / 3 - 2.55 + 0.19 * sin(0.42 * t + 2.13 * i)
            let side = index % 3 == 1 ? -1.0 : 1.0
            let gap = 0.04 + 0.062 * reveal
            let r = max(0.34, contour(a, side) + side * gap)
            let unit = max(11, scale * 0.091) * (0.65 + 0.35 * reveal)
            let fontSize = note ? unit * 1.38 : unit
            let limit = max(0, scale - unit * 1.05)
            let x = min(limit, max(-limit, scale * r * cos(a)))
            let lift = note ? 0.055 * voice * reveal : 0
            let y = min(limit, max(-limit, scale * (r * sin(a) - lift)))
            let tint = note ? rgb(dark ? 0xffcb86 : 0xeb481b) : rgb(dark ? 0xffac58 : 0xcc330f)
            let mask = min(1, amount * 4)
            if mask < 1 {
                let d = scale * 0.009
                let dot = CGRect(x: x - d, y: y - d, width: 2 * d, height: 2 * d)
                context.fill(Path(ellipseIn: dot), with: .color(tint.opacity(0.54 * (1 - mask))))
            }
            if amount > 0 {
                clearings.append((x, y, unit, mask))
                let font = Font.system(size: fontSize, weight: .semibold, design: note ? .default : .monospaced)
                let text = Text(verbatim: token).font(font)
                var glyph = context.resolve(text)
                glyph.shading = .color(tint.opacity(0.90 * amount))
                context.draw(glyph, at: CGPoint(x: x, y: y))
            }
        }

        for index in 0..<204 {
            // Stable phases avoid per-frame randomness. Respawn only at zero opacity.
            let i = Double(index)
            let seed = 0.5 + 0.5 * sin(13.71 * i + 1.3)
            let cycle = 0.41 + i * 0.72361 + t * (0.19 + 0.115 * seed)
            let age = cycle - floor(cycle)
            let a = i * 2.39996 + t * (0.09 + 0.14 * seed) + 0.06 * sin(0.76 * t + i)
            let strand = index % 5
            let u = strand < 3 ? 1.0 : (strand == 3 ? -1.0 : 0.7 * sin(3.79 * i))
            let drift = (0.08 + 0.13 * strength) * age * (0.6 + 0.65 * seed)
            let r = contour(a, u) + (strand < 3 ? drift : (strand == 3 ? -0.6 * drift : 0))
            let fade = sin(.pi * age) * min(1, max(0, (0.985 - r) * 16))
            var alpha = fade * (0.58 + 0.34 * strength)
            let size = 0.5 + 0.5 * cos(8.17 * i)
            let dot = scale * (0.0037 + 0.006 * size * size + 0.0016 * strength)
            let x = scale * r * cos(a), y = scale * r * sin(a)
            // Fade nearby particles instead of letting them overlap fading punctuation.
            for mark in clearings {
                let distance = max(abs(x - mark.x), 1.4 * abs(y - mark.y)) / mark.size
                alpha *= 1 - mark.opacity * min(1, max(0, 3 - 2 * distance))
            }
            guard alpha > 0 else { continue }
            let bounds = CGRect(x: x - dot, y: y - dot, width: 2 * dot, height: 2 * dot)
            let color = Color(red: 1, green: (dark ? 140 + 69 * seed : 79 + 64 * seed) / 255,
                              blue: (dark ? 73 + 54 * seed : 29 + 30 * seed) / 255)
            if size > 0.9 {
                let halo = bounds.insetBy(dx: -dot, dy: -dot)
                context.fill(Path(ellipseIn: halo), with: .color(color.opacity(0.12 * alpha)))
            }
            context.fill(Path(ellipseIn: bounds), with: .color(color.opacity(alpha)))
        }
    }

    // Idle animation in a 320-point square. No audio input drives this scene.
    private static func daydream(_ canvas: GraphicsContext, time t: Double, dark: Bool, sparkles: Bool) {
        var c = canvas
        let accent = rgb(dark ? 0xff9f38 : 0xff4f1d)
        let ink = rgb(0x202124)
        func oval(_ x: Double, _ y: Double, _ rx: Double, _ ry: Double, _ fill: Color, _ alpha: Double = 1) {
            let box = CGRect(x: x - rx, y: y - ry, width: 2 * rx, height: 2 * ry)
            c.fill(Path(ellipseIn: box), with: .color(fill.opacity(alpha)))
        }
        func stroke(_ path: Path, _ color: Color, _ width: Double) {
            c.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: width, lineCap: .round))
        }
        func smooth(_ x: Double) -> Double {
            let v = min(1, max(0, x))
            return v * v * (3 - 2 * v)
        }
        let phase = t.truncatingRemainder(dividingBy: 6)
        let thought = smooth((phase - 2.6) / 0.44) * smooth((5.2 - phase) / 0.48)
        let gaze = smooth(phase / 0.72) * smooth((5.85 - phase) / 0.64)
        let blink = max(0.09, min(1, abs(phase - 1.56) * 7, abs(phase - 5.45) * 8))
        let bob = sin(1.5 * t)
        for j in 0..<5 {
            let layer = Double(j)
            var halo = Path()
            for (a, x, y) in directions {
                let wave = (1 + layer * 0.6) * sin(3 * a + 0.58 * t + 0.52 * layer)
                let r = 104 + 3.4 * layer + 2 * bob + wave
                let p = CGPoint(x: r * x, y: r * y)
                if a == 0 { halo.move(to: p) } else { halo.addLine(to: p) }
            }
            halo.closeSubpath()
            stroke(halo, accent.opacity(0.27 - 0.038 * layer), 0.85)
        }
        if sparkles {
            func star(_ x: Double, _ y: Double, _ r: Double, _ alpha: Double) {
                var s = Path()
                let q = 0.12 * r
                s.move(to: CGPoint(x: x, y: y - r))
                s.addQuadCurve(to: CGPoint(x: x + r, y: y), control: CGPoint(x: x + q, y: y - q))
                s.addQuadCurve(to: CGPoint(x: x, y: y + r), control: CGPoint(x: x + q, y: y + q))
                s.addQuadCurve(to: CGPoint(x: x - r, y: y), control: CGPoint(x: x - q, y: y + q))
                s.addQuadCurve(to: CGPoint(x: x, y: y - r), control: CGPoint(x: x - q, y: y - q))
                c.fill(s, with: .color(accent.opacity(alpha)))
            }
            star(-73, -32, 5.5 + 1.6 * bob, 0.58)
            star(64, 34, 4.5 + 2 * thought, 0.55)
            star(79, -46, 3 + 3 * thought, 0.25 + 0.6 * thought)
            oval(-60, -45, 1.8, 1.8, accent, 0.44)
            oval(50, 50, 1.6, 1.6, accent, 0.5)
        }
        oval(-6, 70, 35 - 3 * bob, 4.4, accent, 0.07)
        oval(-6, 70, 22 - 3 * bob, 2.5, accent, 0.09)

        c.translateBy(x: -7, y: 13 - 3.3 * bob - 3 * thought)
        c.rotate(by: .radians(-0.085 * gaze + 0.018 * bob))
        var band = Path()
        band.move(to: CGPoint(x: -48, y: 2))
        band.addCurve(to: CGPoint(x: 48, y: 2), control1: CGPoint(x: -49, y: -70), control2: CGPoint(x: 49, y: -70))
        stroke(band, rgb(dark ? 0x68686e : 0x38383c), 8)
        var rim = Path()
        rim.move(to: CGPoint(x: -50, y: -2))
        rim.addCurve(to: CGPoint(x: 50, y: -2), control1: CGPoint(x: -46, y: -69), control2: CGPoint(x: 44, y: -69))
        stroke(rim, rgb(dark ? 0xc2c2c6 : 0x929296), 2.4)

        var jelly = Path()
        jelly.move(to: CGPoint(x: -46, y: 7))
        jelly.addCurve(to: CGPoint(x: -2, y: -40), control1: CGPoint(x: -46, y: -21), control2: CGPoint(x: -29, y: -40))
        jelly.addCurve(to: CGPoint(x: 46, y: 6), control1: CGPoint(x: 24, y: -40), control2: CGPoint(x: 45, y: -24))
        jelly.addCurve(to: CGPoint(x: 0, y: 42), control1: CGPoint(x: 48, y: 29), control2: CGPoint(x: 32, y: 42))
        jelly.addCurve(to: CGPoint(x: -46, y: 7), control1: CGPoint(x: -32, y: 42), control2: CGPoint(x: -48, y: 29))
        jelly.closeSubpath()
        let gradient = Gradient(stops: [.init(color: rgb(0xffe2b3), location: 0),
                                        .init(color: rgb(0xff9c55), location: 0.45),
                                        .init(color: rgb(0xff4f1d), location: 0.8),
                                        .init(color: rgb(0xcc330f), location: 1)])
        c.fill(jelly, with: .radialGradient(gradient, center: CGPoint(x: -16, y: -25), startRadius: 2, endRadius: 72))
        oval(-18, -29, 7, 2.4, .white, 0.45)
        oval(-7, -32, 2, 1.5, .white, 0.6)
        let head = c
        for side in [-1.0, 1.0] {
            c = head
            c.translateBy(x: 47 * side, y: 5)
            c.rotate(by: .radians(-side * 0.1))
            c.fill(Path(roundedRect: CGRect(x: -9, y: -18, width: 18, height: 36), cornerRadius: 8), with: .color(ink))
            let cup = CGRect(x: side * 3 - 7, y: -15, width: 14, height: 30)
            c.fill(Path(roundedRect: cup, cornerRadius: 6), with: .color(rgb(dark ? 0x535356 : 0x454549)))
            for k in [-1.0, 0.0, 1.0] {
                let bar = 5 - abs(k) * 2.5
                let mark = CGRect(x: side * 3 + 3.3 * k - 1, y: -bar, width: 2, height: 2 * bar)
                c.fill(Path(roundedRect: mark, cornerRadius: 1), with: .color(rgb(0xffaf74)))
            }
        }
        c = head
        c.translateBy(x: 4 * gaze, y: -4 * gaze)
        for side in [-1.0, 1.0] {
            oval(side * 22, 9, 5.7, 2.7, rgb(0xfff2d9), 0.46)
            oval(side * 15, -2, 4.3, 7 * blink, ink)
            if blink > 0.7 { oval(side * 15 + 1.15, -4.8, 1.35, 1.7, .white, 0.96) }
        }
        var smile = Path()
        smile.move(to: CGPoint(x: -3.6, y: 7))
        smile.addQuadCurve(to: CGPoint(x: 4.6, y: 6.3), control: CGPoint(x: 0.6, y: 7.3 + 5.1 * thought))
        stroke(smile, ink, 2.3)
        c = head
        oval(11, 21 + 6 * thought, 9.5, 10.5, rgb(0xbc3111), 0.36)
        oval(11, 19 + 6 * thought, 9, 10, rgb(0xffab66))
        oval(8.5, 14 + 6 * thought, 3.1, 2.1, rgb(0xffdfac), 0.76)

        c = canvas
        c.translateBy(x: 48, y: -60 - 2 * bob - 2 * thought)
        oval(-23, 28, 2.6, 2.6, accent, 0.44)
        oval(-16, 21, 4.3, 4.3, accent, 0.25)
        oval(0, 0, 24, 17.5, rgb(dark ? 0x482514 : 0xffede4))
        for j in [-1.0, 0.0, 1.0] {
            let bounce = max(0, sin(5.4 * t - j * 0.94))
            oval(j * 8, 1.4 - 3.4 * bounce, 2.2, 2.2, accent, (1 - thought) * (0.44 + 0.56 * bounce))
        }
        if thought > 0 {
            let ideas = ["♪", "</>", "?"]
            let token = ideas[Int(t / 6) % ideas.count]
            let code = token == "</>"
            let font = Font.system(size: code ? 14 : 22, weight: .semibold, design: code ? .monospaced : .default)
            var glyph = c.resolve(Text(verbatim: token).font(font))
            glyph.shading = .color(rgb(dark ? 0xffac58 : 0xcc330f).opacity(thought))
            c.draw(glyph, at: CGPoint(x: 0, y: 3 * (1 - thought)))
        }
    }
}
