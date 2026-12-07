import AppKit

/// The menu bar icon: the app icon's speech bubble as an outline. At rest it holds three dots, like a
/// chat partner typing; while recording the dots become voice bars.
///
/// Drawn in code as a template image, so it is sharp at any scale and takes the menu bar's colour.
@MainActor
enum MenuBarIcon {
    private static let atRest = make(recording: false)
    private static let whileRecording = make(recording: true)

    static func image(recording: Bool) -> NSImage {
        recording ? whileRecording : atRest
    }

    // Nonisolated: AppKit may call the drawing handler whenever it renders the image.
    private nonisolated static func make(recording: Bool) -> NSImage {
        let side: CGFloat = 18
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            // Drawn on a 100 x 100 grid with y pointing down.
            context.translateBy(x: 0, y: side)
            context.scaleBy(x: side / 100, y: -side / 100)
            context.setStrokeColor(NSColor.black.cgColor)
            context.setFillColor(NSColor.black.cgColor)
            context.setLineWidth(9)
            context.setLineCap(.round)
            context.setLineJoin(.round)

            context.addPath(bubble())
            context.strokePath()

            if recording {
                for (x, top, bottom) in [(34.0, 36.0, 52.0), (50, 30, 58), (66, 38, 50)] {
                    context.move(to: CGPoint(x: x, y: top))
                    context.addLine(to: CGPoint(x: x, y: bottom))
                }
                context.strokePath()
            } else {
                for x in [34.0, 50, 66] {
                    context.fillEllipse(in: CGRect(x: x - 6.5, y: 44 - 6.5, width: 13, height: 13))
                }
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Balachka"
        return image
    }

    /// The bubble's outline: a rounded rectangle and a tail at its lower left, merged into one shape so
    /// no line crosses the tail.
    private nonisolated static func bubble() -> CGPath {
        let body = CGPath(
            roundedRect: CGRect(x: 10, y: 16, width: 80, height: 56), cornerWidth: 22, cornerHeight: 22,
            transform: nil)
        let tail = CGMutablePath()
        tail.addLines(between: [CGPoint(x: 30, y: 62), CGPoint(x: 23, y: 88), CGPoint(x: 46, y: 62)])
        tail.closeSubpath()
        return body.union(tail)
    }
}
