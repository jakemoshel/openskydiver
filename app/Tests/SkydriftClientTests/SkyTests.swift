import AppKit
import SwiftUI
import Testing
@testable import SkydriftClient
@testable import SkydriftCore

/// Design tokens, overlay presets and the Line's geometry.
@Suite struct SkyTests {
    private func rgba(_ c: Color, dark: Bool) -> (hex: UInt32, alpha: CGFloat) {
        var out: (UInt32, CGFloat) = (0, 0)
        NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
            let n = NSColor(c).usingColorSpace(.sRGB)!
            func byte(_ v: CGFloat) -> UInt32 { UInt32((v * 255).rounded()) }
            out = (byte(n.redComponent) << 16 | byte(n.greenComponent) << 8 | byte(n.blueComponent), n.alphaComponent)
        }
        return out
    }

    @Test func tokensMatchTheDesignSystemInBothAppearances() {
        let tokens: [(Color, UInt32, UInt32)] = [
            (Sky.panel, 0xFAFAFA, 0x0C0C0E), (Sky.raised, 0xFFFFFF, 0x121214), (Sky.ink, 0x09090B, 0xF5F5F5), (Sky.ink2, 0x52525B, 0xA1A1AA),
            (Sky.live, 0x18181B, 0xF4F4F5), (Sky.delete, 0xB91C1C, 0xF87171), (Sky.running, 0x15803D, 0x4ADE80), (Sky.onFill, 0xFFFFFF, 0x0A0A0A),
            (Sky.wave, 0x52525B, 0xA1A1AA), (Sky.crest, 0x09090B, 0xF5F5F5),
            (Sky.captionPanel, 0xFFFFFF, 0xFFFFFF), (Sky.captionInk, 0x09090B, 0x09090B),
        ]
        for (color, light, dark) in tokens {
            #expect(rgba(color, dark: false).hex == light && rgba(color, dark: false).alpha == 1)
            #expect(rgba(color, dark: true).hex == dark && rgba(color, dark: true).alpha == 1)
        }
    }

    @Test func hairlinesGetStrongerWithIncreasedContrast() {
        #expect(rgba(Sky.hairline(increasedContrast: false), dark: false) == (0xE4E4E7, 1))
        #expect(rgba(Sky.hairline(increasedContrast: true), dark: false) == (0x71717A, 1))
        let darkNormal = rgba(Sky.hairline(increasedContrast: false), dark: true)
        let darkStrong = rgba(Sky.hairline(increasedContrast: true), dark: true)
        #expect(darkNormal.hex == 0xF8FAFC && abs(darkNormal.alpha - 0.12) < 0.005)
        #expect(darkStrong.hex == 0xF8FAFC && abs(darkStrong.alpha - 0.45) < 0.005)
        for dark in [false, true] {
            #expect(rgba(Sky.captionBorder(), dark: dark) == (0xD4D4D8, 1))
            #expect(rgba(Sky.captionBorder(increasedContrast: true), dark: dark) == (0x71717A, 1))
        }
    }

    @Test func textColorsKeepTheirContrastOnThePanel() {
        func luminance(_ hex: UInt32) -> Double {
            let c = [hex >> 16 & 0xFF, hex >> 8 & 0xFF, hex & 0xFF].map { v -> Double in
                let s = Double(v) / 255
                return s <= 0.04045 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2]
        }
        func contrast(_ a: UInt32, _ b: UInt32) -> Double {
            let x = luminance(a), y = luminance(b)
            return (max(x, y) + 0.05) / (min(x, y) + 0.05)
        }
        func contrast(_ a: Color, _ b: Color, dark: Bool) -> Double { contrast(rgba(a, dark: dark).hex, rgba(b, dark: dark).hex) }
        func blend(_ top: Color, over bottom: Color, dark: Bool) -> UInt32 {
            let t = rgba(top, dark: dark), b = rgba(bottom, dark: dark).hex
            return [16, 8, 0].reduce(0) { out, shift in
                let mixed = CGFloat(t.hex >> UInt32(shift) & 0xFF) * t.alpha + CGFloat(b >> UInt32(shift) & 0xFF) * (1 - t.alpha)
                return out | UInt32(mixed.rounded()) << UInt32(shift)
            }
        }
        for dark in [false, true] {
            for color in [Sky.ink, Sky.ink2, Sky.live, Sky.delete] {
                #expect(contrast(color, Sky.panel, dark: dark) >= 5.9)
                #expect(contrast(color, Sky.raised, dark: dark) >= 5.9)
            }
            if !dark {
                #expect(contrast(Sky.faint, Sky.raised, dark: false) >= 4.5)
                #expect(contrast(Sky.hairline(increasedContrast: true), Sky.raised, dark: false) >= 3)
            }
            // Rows are tinted and the active segment is a raised, opaque pill.
            for surface in [Sky.panel, Sky.raised] {
                let activeRow = blend(Sky.selected, over: surface, dark: dark)
                for color in [Sky.ink, Sky.ink2, Sky.live] {
                    #expect(contrast(rgba(color, dark: dark).hex, activeRow) >= 4.5)
                }
            }
            for surface in [Sky.composer, Sky.segActive] {
                for color in [Sky.ink, Sky.ink2] {
                    #expect(contrast(color, surface, dark: dark) >= 4.5)
                }
            }
            // The peak of the wave and the dot of a running server are graphics: 3:1.
            #expect(contrast(Sky.crest, Sky.panel, dark: dark) >= 3)
            #expect(contrast(Sky.running, Sky.raised, dark: dark) >= 3)
            #expect(contrast(Sky.noteInk, Sky.notePanel, dark: dark) >= 7)
            // Button labels on state fills.
            for fill in [Sky.live, Sky.delete] {
                #expect(contrast(Sky.onFill, fill, dark: dark) >= 5.9)
            }
        }
        #expect(contrast(Sky.captionInk, Sky.captionPanel, dark: false) >= 7)
        #expect(contrast(Sky.captionInk, Sky.captionPanel, dark: true) >= 7)
    }

    @Test func overlayPresets() {
        #expect(OverlayColor.allCases.map(\.hex) == [0x38BDF8, 0x3FCF8E, 0xF0B83A, 0xFF7C93, 0xFFFFFF])
        #expect(OverlayColor.allCases.map(\.stroke) == [2, 2, 2, 2, 3])
        // Every stroke has an edge: 60% dark, or solid black for high contrast.
        #expect(abs(rgba(OverlayColor.cyan.edge, dark: false).alpha - 0.6) < 0.005 && rgba(OverlayColor.cyan.edge, dark: false).hex == 0x15171D)
        #expect(rgba(OverlayColor.highContrast.edge, dark: false) == (0, 1))
        // Callouts sit on other apps: they do not follow the appearance.
        for c in OverlayColor.allCases { #expect(rgba(c.color, dark: true) == rgba(c.color, dark: false)) }
        #expect(OverlayColor(rawValue: OverlayColor.highContrast.rawValue) == .highContrast)
    }

    // MARK: The Line

    @Test
    func customOverlayColorRoundTripsThroughSettings() {
        let color = OverlayColor(rawValue: " #17a589 ")
        #expect(color?.hex == 0x17A589)
        #expect(color?.rawValue == "#17A589")
        #expect(OverlayColor(rawValue: "17A589") == color)
        #expect(OverlayColor(rawValue: "#17A58") == nil)
        #expect(OverlayColor(rawValue: "#+7A589") == nil)
    }

    @Test func silenceIsAFlatLineAndLoudnessStaysInside() {
        let size = CGSize(width: 408, height: 14), base = size.height - LineGeometry.inset
        let quiet = LineGeometry.wave([], time: 3, in: size)
        #expect(quiet.allSatisfy { $0.y == base } && quiet.first?.x == 0 && quiet.last?.x == 408)
        for time in stride(from: 0.0, to: 9, by: 0.7) {
            let loud = LineGeometry.wave(Array(repeating: 5, count: 99), time: time, in: size)
            #expect(loud.allSatisfy { $0.y >= Sky.lineWidth && $0.y <= base })
            // It leaves the edge and comes back to it at both ends.
            #expect(abs(loud.first!.y - base) < 0.01 && abs(loud.last!.y - base) < 0.01)
            #expect(loud.map(\.y).min()! < size.height / 2)
        }
    }

    @Test func theWaveRisesWithTheVoiceFromTheMiddle() {
        let size = CGSize(width: 408, height: 14)
        func top(_ level: Double) -> CGFloat { LineGeometry.wave(Array(repeating: level, count: 24), time: 1, in: size).map(\.y).min()! }
        #expect(top(0.1) > top(0.4) && top(0.4) > top(1))
        // The newest sample moves the middle first.
        let points = LineGeometry.wave(Array(repeating: 0, count: 23) + [1], time: 1, in: size)
        let highest = points.min { $0.y < $1.y }!
        #expect(abs(highest.x - 204) < 60)
        #expect(LineGeometry.loudness([0.25, 0.25, 0.25, 0.25], age: 0.5) == 0.5)
    }

    @Test func theDotsAreEvenCenteredAndInside() {
        for width in [40.0, 116, 408] as [CGFloat] {
            let dots = LineGeometry.dots(width: width)
            #expect(dots.count > 5 && dots.first! >= LineGeometry.dot / 2 && abs(dots.first! + dots.last! - width) < 0.001)
            #expect(zip(dots, dots.dropFirst()).allSatisfy { abs($1 - $0 - LineGeometry.pitch) < 0.001 })
        }
    }

    @Test func theSweepCrossesTheWholeLine() {
        #expect(LineGeometry.sweep(phase: 0, width: 40) == 0...0)
        #expect(LineGeometry.sweep(phase: 1, width: 40) == 40...40)
        let middle = LineGeometry.sweep(phase: 0.5, width: 100)
        #expect(abs(middle.upperBound - middle.lowerBound - LineGeometry.segment(width: 100)) < 0.001)
        for i in 0...50 {
            let r = LineGeometry.sweep(phase: Double(i) / 50, width: 40)
            #expect(r.lowerBound >= 0 && r.upperBound <= 40)
        }
    }

    @Test func aConfirmationBreaksTheLineAndDrainsIt() {
        #expect(LineGeometry.broken(remaining: 1, width: 106) == [0...45, 61...106])
        #expect(LineGeometry.broken(remaining: 0.25, width: 106) == [0...26.5])
        #expect(LineGeometry.broken(remaining: 0, width: 106).isEmpty)
        #expect(LineGeometry.broken(remaining: 7, width: 106) == [0...45, 61...106])
    }
}
