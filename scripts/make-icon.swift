// Renders the Pulshade app icons: swift scripts/make-icon.swift
// A round speech bubble with a heartbeat in it: a white bubble on turquoise running into blue. The asset catalog
// names the same picture for Dark mode too, because iOS darkens an icon that has none.
import SwiftUI
import AppKit

func c(_ hex: UInt32) -> Color {
    Color(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
}
let blend = LinearGradient(colors: [c(0x45E6D2), c(0x6F7DFF)], startPoint: .topLeading, endPoint: .bottomTrailing)
let pulse = LinearGradient(colors: [c(0x40E0D0), c(0x6A78FF)], startPoint: .topLeading, endPoint: .bottomTrailing)

/// One clean heartbeat: flat, a single sharp spike, flat again.
struct Beat: Shape {
    func path(in r: CGRect) -> Path {
        let pts: [(CGFloat, CGFloat)] = [(0, 0.5), (0.3444, 0.5), (0.4132, 0), (0.573, 0.9811), (0.6749, 0.5), (1, 0.5)]
        var p = Path()
        for (i, pt) in pts.enumerated() {
            let q = CGPoint(x: r.minX + pt.0 * r.width, y: r.minY + pt.1 * r.height)
            i == 0 ? p.move(to: q) : p.addLine(to: q)
        }
        return p
    }
}

/// A round speech bubble with a short tail at the bottom left.
struct Bubble: Shape {
    func path(in r: CGRect) -> Path {
        var tail = Path()
        tail.move(to: CGPoint(x: r.minX + r.width * 0.10, y: r.minY + r.height * 0.64))
        tail.addLine(to: CGPoint(x: r.minX + r.width * 0.02, y: r.minY + r.height * 0.98))
        tail.addLine(to: CGPoint(x: r.minX + r.width * 0.38, y: r.minY + r.height * 0.92))
        tail.closeSubpath()
        return Path(ellipseIn: r).union(tail)
    }
}

struct Icon: View {
    /// iOS wants a full square and rounds the corners itself.
    var bleed = true

    var body: some View {
        let side: CGFloat = bleed ? 1024 : 824
        ZStack {
            RoundedRectangle(cornerRadius: bleed ? 0 : 186, style: .continuous).fill(blend)
            ZStack {
                Bubble().fill(.white)
                // A thin outline in the same colour rounds off the tip of the tail.
                Bubble().stroke(.white, style: StrokeStyle(lineWidth: 32, lineJoin: .round))
                Beat()
                    .stroke(pulse, style: StrokeStyle(lineWidth: 60, lineCap: .round, lineJoin: .round))
                    .frame(width: 441, height: 256)
            }
            .frame(width: 585, height: 585)
            .offset(x: 10, y: -6)
            .scaleEffect(side / 1024)
        }
        .frame(width: side, height: side)
        .frame(width: 1024, height: 1024)
    }
}

@MainActor func render(_ icon: Icon) -> Data {
    let renderer = ImageRenderer(content: icon)
    renderer.isOpaque = icon.bleed
    renderer.scale = 1
    return NSBitmapImageRep(cgImage: renderer.cgImage!).representation(using: .png, properties: [:])!
}

MainActor.assumeIsolated {
    try! render(Icon(bleed: false)).write(to: URL(fileURLWithPath: "Resources/AppIcon.png"))
    let set = URL(fileURLWithPath: "ios/Assets.xcassets/AppIcon.appiconset")
    try! render(Icon()).write(to: set.appendingPathComponent("AppIcon.png"))
    print("Wrote Resources/AppIcon.png and the iPhone icon")
}
