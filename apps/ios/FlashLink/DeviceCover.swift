// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

/// Reuse the landscape motif of the Android device covers. The drawing is
/// decorative and never contains a captured desktop or credentials.
struct DeviceCover: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Canvas { context, size in
            let w = size.width, h = size.height
            guard w > 0, h > 0 else { return }
            let dark = scheme == .dark
            func color(_ day: UInt32, _ night: UInt32) -> Color {
                let value = dark ? night : day
                return Color(red: Double(value >> 16) / 255, green: Double((value >> 8) & 255) / 255,
                             blue: Double(value & 255) / 255)
            }
            func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: x * w / 400, y: y * h / 220)
            }
            let sky = [color(0xc6e3ff, 0x182647), color(0xebe1ff, 0x343864), color(0xffcfbd, 0x935a89)]
            context.fill(Path(CGRect(origin: .zero, size: size)),
                         with: .linearGradient(Gradient(colors: sky), startPoint: .zero, endPoint: point(325, 162)))
            let sun = point(307, 89)
            let radius = min(h * 0.127, w * 0.09)
            for (factor, opacity) in [(2.2, 0.11), (1.5, 0.19), (1.0, 0.98)] {
                let r = radius * CGFloat(factor)
                let disc = CGRect(x: sun.x - r, y: sun.y - r, width: 2 * r, height: 2 * r)
                context.fill(Path(ellipseIn: disc), with: .color(color(0xfff8dd, 0xffecd5).opacity(opacity)))
            }

            // Control points use a 400 × 220 reference. Keep the upper left
            // clear for the hostname even on the narrowest iPhone.
            func ridge(_ y: CGFloat, _ curves: [[CGFloat]], _ left: Color, _ right: Color) {
                var path = Path()
                path.move(to: point(0, y))
                for c in curves {
                    path.addCurve(to: point(c[4], c[5]), control1: point(c[0], c[1]), control2: point(c[2], c[3]))
                }
                path.addLine(to: point(400, 220))
                path.addLine(to: point(0, 220))
                path.closeSubpath()
                context.fill(path, with: .linearGradient(
                    Gradient(colors: [left, right]), startPoint: point(0, 135), endPoint: point(400, 160)
                ))
            }
            ridge(145, [[96,126,127,145,191,111], [259,71,266,110,322,106], [356,104,382,71,400,68]],
                  color(0xbbbffa, 0x404a82), color(0xf6aebf, 0x99588a))
            ridge(123, [[58,115,116,177,187,138], [222,119,263,78,298,103], [341,136,368,104,400,93]],
                  color(0xa7c4fa, 0x374579), color(0xc39ce1, 0x664b8a))
            ridge(161, [[73,128,129,145,203,150], [288,163,325,112,400,108]],
                  color(0x8ba9f0, 0x23365e), color(0x8c86d9, 0x4f4183))
            ridge(157, [[97,171,143,126,196,147], [277,181,297,194,400,138]],
                  color(0x728be2, 0x253056), color(0x6267bb, 0x383872))
            ridge(204, [[88,162,145,202,224,185], [298,169,344,139,400,150]],
                  color(0x4257b0, 0x171f40), color(0x45469e, 0x232254))

            let birds: [(CGFloat, CGFloat, CGFloat)] = [(250, 71, 6), (264, 63, 4), (236, 62, 3)]
            for (x, y, span) in birds {
                var bird = Path()
                bird.move(to: point(x - span, y))
                bird.addQuadCurve(to: point(x, y + 2), control: point(x - span / 3, y))
                bird.addQuadCurve(to: point(x + span, y - 1), control: point(x + span / 3, y - 1))
                context.stroke(bird, with: .color(color(0x64629b, 0xe1dfff)), lineWidth: 1.2)
            }
        }
        .accessibilityHidden(true)
    }
}
