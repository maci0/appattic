import AppKit
import SwiftUI

extension Color {
    /// The window draws with system label, background, and separator colors;
    /// the status tones below are the only values spelled out.
    ///
    /// Resolves per appearance at draw time, so a Light/Dark switch repaints
    /// without a relaunch.
    static func adaptive(light: Color, dark: Color) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(dark) : NSColor(light)
        })
    }

    // Remove, review, and keep are the same three values in the Qt window
    // (`toneFrom` in ui/linux-qt/main.cpp) and in the CLI (`CliTone` in
    // Sources/AppAtticScan/CLIParse.swift). The system reds and greens are not
    // those values: on a light pane system green reads 1.9:1 against white,
    // so the light pair is spelled out. Both are Apple's dark system values,
    // which the shared dark pair already matches.
    //
    // Written as bytes over 255, so one value is spelled the same way in all
    // three shells and a level cannot drift by a rounding step between them.
    // The light green was the one that had: it sat at 4.40:1 on white, under
    // the 4.5:1 the red and amber above hold and the Qt shell measures its
    // own tones against. It now carries the shared 28/110/48 (6.32:1).
    static let appRed = Color.adaptive(
        light: Color(red: 192.0 / 255.0, green: 28.0 / 255.0, blue: 40.0 / 255.0),
        dark: Color(red: 255.0 / 255.0, green: 69.0 / 255.0, blue: 58.0 / 255.0)
    )
    static let appYellow = Color.adaptive(
        light: Color(red: 158.0 / 255.0, green: 102.0 / 255.0, blue: 0.0),
        dark: Color(red: 255.0 / 255.0, green: 214.0 / 255.0, blue: 10.0 / 255.0)
    )
    static let appGreen = Color.adaptive(
        light: Color(red: 28.0 / 255.0, green: 110.0 / 255.0, blue: 48.0 / 255.0),
        dark: Color(red: 48.0 / 255.0, green: 209.0 / 255.0, blue: 88.0 / 255.0)
    )
}

