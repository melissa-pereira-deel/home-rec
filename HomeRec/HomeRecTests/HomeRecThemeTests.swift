//
//  HomeRecThemeTests.swift
//  HomeRecTests
//
//  The app's accent is one value with three dependants (pressed, disabled,
//  failure) and one reason: a white label has to be readable on it. These pin
//  the value, the relationships, and the reason — so a later change to the red
//  that breaks the label's contrast fails here rather than in someone's eyes.
//

import Testing
import SwiftUI
import AppKit
@testable import HomeRec

@MainActor
struct HomeRecThemeTests {

    // MARK: - Measuring

    private struct RGB: Equatable, CustomStringConvertible {
        let red: Int
        let green: Int
        let blue: Int

        init(_ hex: UInt32) {
            red = Int((hex >> 16) & 0xFF)
            green = Int((hex >> 8) & 0xFF)
            blue = Int(hex & 0xFF)
        }

        init(red: Int, green: Int, blue: Int) {
            self.red = red
            self.green = green
            self.blue = blue
        }

        var description: String { String(format: "#%02X%02X%02X", red, green, blue) }

        /// WCAG 2.x relative luminance.
        var luminance: Double {
            func linear(_ channel: Int) -> Double {
                let value = Double(channel) / 255
                return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
        }

        func contrast(against other: RGB) -> Double {
            let lighter = max(luminance, other.luminance)
            let darker = min(luminance, other.luminance)
            return (lighter + 0.05) / (darker + 0.05)
        }
    }

    private static let white = RGB(0xFFFFFF)

    /// WCAG 2.x SC 1.4.3, text under 18pt regular / 14pt bold.
    private static let minimumTextContrast = 4.5

    private func resolve(_ color: Color) throws -> (rgb: RGB, alpha: Double) {
        let resolved = try #require(NSColor(color).usingColorSpace(.sRGB))
        let rgb = RGB(
            red: Int((resolved.redComponent * 255).rounded()),
            green: Int((resolved.greenComponent * 255).rounded()),
            blue: Int((resolved.blueComponent * 255).rounded())
        )
        return (rgb, Double(resolved.alphaComponent))
    }

    // MARK: - The accent family

    @Test("The accent is the deeper red")
    func accentValue() throws {
        #expect(try resolve(GlassColors.homeRec.accent).rgb == RGB(0xCE3131))
    }

    @Test("A white label on the accent fill clears WCAG AA")
    func labelContrast() throws {
        let fill = try resolve(GlassColors.homeRec.accent).rgb
        let label = try resolve(GlassColors.homeRec.textOnAccent).rgb
        #expect(label.contrast(against: fill) >= Self.minimumTextContrast)
    }

    @Test("Pressed is a visible step below resting")
    func pressedIsDeeper() throws {
        let resting = try resolve(GlassColors.homeRec.accent).rgb
        let pressed = try resolve(GlassColors.homeRec.accentStrong).rgb
        #expect(pressed == RGB(0xA91C1C))
        #expect(pressed.luminance < resting.luminance)
    }

    @Test("Disabled is the same red at 45%, not a different red")
    func disabledIsTheAccentFaded() throws {
        let accent = try resolve(GlassColors.homeRec.accent)
        let muted = try resolve(GlassColors.homeRec.accentMuted)
        #expect(muted.rgb == accent.rgb)
        #expect(abs(muted.alpha - 0.45) < 0.005)
    }

    @Test("Failure wears the accent, as the design system specifies")
    func dangerIsTheAccent() throws {
        #expect(try resolve(GlassColors.homeRec.statusDanger).rgb
            == resolve(GlassColors.homeRec.accent).rgb)
    }

    @Test("Nothing outside the accent family moves")
    func restOfThePaletteIsTheKits() throws {
        let ours = GlassColors.homeRec
        let kit = GlassColors.standard
        #expect(try resolve(ours.textAccent).rgb == resolve(kit.textAccent).rgb)
        #expect(try resolve(ours.surfaceCard).rgb == resolve(kit.surfaceCard).rgb)
        #expect(try resolve(ours.statusWarning).rgb == resolve(kit.statusWarning).rgb)
        #expect(try resolve(ours.statusSuccess).rgb == resolve(kit.statusSuccess).rgb)
        #expect(try resolve(ours.controlPrimaryNeutral).rgb
            == resolve(kit.controlPrimaryNeutral).rgb)
    }

    // MARK: - Increased contrast

    @Test("Increased contrast fills with the pressed red and keeps the kit's other moves")
    func increasedContrast() throws {
        let ours = GlassColors.homeRecHighContrast
        let kit = GlassColors.highContrast
        #expect(try resolve(ours.accent).rgb == RGB(0xA91C1C))
        #expect(try resolve(ours.statusDanger).rgb == RGB(0xCE3131))
        #expect(try resolve(ours.textTertiary).rgb == resolve(kit.textTertiary).rgb)
        #expect(try resolve(ours.textSecondary).alpha == resolve(kit.textSecondary).alpha)
        #expect(try resolve(ours.lineStrong).alpha == resolve(kit.lineStrong).alpha)
    }

    @Test("The theme follows the system's contrast setting")
    func themeSelection() throws {
        #expect(try resolve(GlassTheme.homeRec(contrast: .standard).colors.accent).rgb
            == RGB(0xCE3131))
        #expect(try resolve(GlassTheme.homeRec(contrast: .increased).colors.accent).rgb
            == RGB(0xA91C1C))
    }

    // MARK: - The reds that used to bypass the token

    @Test("The live status label is the accent, and the lighter text red under increased contrast")
    func liveStatusLabel() throws {
        let standard = LiveStatusTint.text(in: .homeRec, contrast: .standard)
        #expect(try resolve(standard).rgb == RGB(0xCE3131))

        // The increased-contrast accent is tuned to sit *under* white text, so
        // it gets darker — the wrong direction for a word on dark glass.
        let increased = LiveStatusTint.text(in: .homeRecHighContrast, contrast: .increased)
        #expect(try resolve(increased).rgb == resolve(GlassColors.standard.textAccent).rgb)
    }

    @Test("The menu-bar recording icon is tinted with the accent")
    func menuBarTint() throws {
        let tint = try #require(LiveStatusTint.menuBar.usingColorSpace(.sRGB))
        let rgb = RGB(
            red: Int((tint.redComponent * 255).rounded()),
            green: Int((tint.greenComponent * 255).rounded()),
            blue: Int((tint.blueComponent * 255).rounded())
        )
        #expect(rgb == RGB(0xCE3131))
    }

    @Test("The main window's recording indicator draws in the accent, not system red")
    func statusBarUsesTheToken() throws {
        let renderer = ImageRenderer(
            content: StatusBar(isRecording: true, duration: "02:47", statusText: "Recording")
                .frame(width: 300, height: 120)
                .glassTheme(.homeRec)
        )
        renderer.scale = 2
        let image = try #require(renderer.cgImage)

        // Redrawn into a bitmap of known layout, so the bytes mean what the
        // loop below assumes regardless of what the renderer handed back.
        let width = image.width
        let height = image.height
        let bytesPerPixel = 4
        var pixels = [UInt8](repeating: 0, count: width * height * bytesPerPixel)
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * bytesPerPixel,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        let accent = RGB(0xCE3131)
        // Rounding in the renderer moves a solid fill by a level at most.
        let tolerance = 2
        var accentPixels = 0
        var brighterReds = 0
        for offset in stride(from: 0, to: pixels.count, by: bytesPerPixel)
        where pixels[offset + 3] == 255 {
            let red = Int(pixels[offset])
            let green = Int(pixels[offset + 1])
            let blue = Int(pixels[offset + 2])
            if abs(red - accent.red) <= tolerance,
               abs(green - accent.green) <= tolerance,
               abs(blue - accent.blue) <= tolerance {
                accentPixels += 1
            } else if red > accent.red + 20, green < 110, blue < 110 {
                brighterReds += 1
            }
        }

        // The 12pt dot alone is ~450 pixels at 2×.
        #expect(accentPixels > 300)
        #expect(brighterReds == 0)
    }
}
