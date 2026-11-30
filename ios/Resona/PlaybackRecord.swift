import SwiftUI

struct PlaybackRecord<Cover: View>: View {
    let playing: Bool
    @ViewBuilder let cover: Cover
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            let side = min(geometry.size.width, geometry.size.height / 1.22)
            ZStack(alignment: .topLeading) {
                Circle()
                    .fill(.white.opacity(0.025))
                    .overlay(Circle().stroke(.white.opacity(0.08), lineWidth: 1))
                    .frame(width: side * 0.97, height: side * 0.97)
                    .offset(x: side * 0.015, y: side * 0.235)
                ZStack {
                    Circle().fill(LinearGradient(colors: [Color(white: 0.13), .black, Color(white: 0.08)], startPoint: .topLeading, endPoint: .bottomTrailing))
                    ForEach(0..<32) { index in
                        Circle().stroke(.white.opacity(index.isMultiple(of: 3) ? 0.045 : 0.018), lineWidth: 0.7)
                            .padding(CGFloat(index) * side * 0.0045 + side * 0.012)
                    }
                    cover
                        .frame(width: side * 0.6072, height: side * 0.6072)
                        .clipShape(Circle())
                        .overlay(Circle().stroke(.black.opacity(0.8), lineWidth: 2))
                }
                .frame(width: side * 0.92, height: side * 0.92)
                .modifier(RecordRotation(playing: playing))
                .shadow(color: .black.opacity(0.3), radius: side * 0.025, y: side * 0.018)
                .offset(x: side * 0.04, y: side * 0.26)

                Canvas { context, _ in
                    context.scaleBy(x: side, y: side)
                    let pivot = CGRect(x: 0.455, y: 0.01, width: 0.09, height: 0.09)
                    context.fill(Path(ellipseIn: pivot), with: .color(.black.opacity(0.16)))
                    context.stroke(Path(ellipseIn: pivot), with: .color(.white.opacity(0.08)), lineWidth: 0.002)
                    var arm = Path()
                    arm.move(to: CGPoint(x: 0.5, y: 0.055))
                    arm.addLine(to: CGPoint(x: 0.545, y: 0.28))
                    arm.addQuadCurve(to: CGPoint(x: 0.625, y: 0.375), control: CGPoint(x: 0.555, y: 0.33))
                    arm.addLine(to: CGPoint(x: 0.745, y: 0.465))
                    context.stroke(arm, with: .color(Color(white: 0.94)), style: StrokeStyle(lineWidth: 0.017, lineCap: .round))
                    context.fill(Path(ellipseIn: CGRect(x: 0.475, y: 0.03, width: 0.05, height: 0.05)), with: .color(.white))
                    context.fill(Path(ellipseIn: CGRect(x: 0.49, y: 0.045, width: 0.02, height: 0.02)), with: .color(Color(white: 0.8)))
                    context.translateBy(x: 0.746, y: 0.464)
                    context.rotate(by: .degrees(38))
                    context.fill(Path(roundedRect: CGRect(x: -0.055, y: -0.029, width: 0.11, height: 0.058), cornerRadius: 0.009), with: .color(.white))
                    for y in [-0.012, 0.012] {
                        context.fill(Path(roundedRect: CGRect(x: 0.003, y: y - 0.002, width: 0.035, height: 0.004), cornerRadius: 0.002), with: .color(.gray.opacity(0.6)))
                    }
                }
                .frame(width: side, height: side * 1.22)
                .shadow(color: .black.opacity(0.22), radius: side * 0.002, y: side * 0.003)
                .rotationEffect(.degrees(playing ? 0 : -25), anchor: UnitPoint(x: 0.5, y: 0.055 / 1.22))
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: playing)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .frame(width: side, height: side * 1.22)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .aspectRatio(1 / 1.22, contentMode: .fit)
    }
}

private struct RecordRotation: ViewModifier {
    let playing: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var elapsed: TimeInterval = 0
    @State private var startedAt: Date?
    private var rotating: Bool { playing && !reduceMotion && scenePhase == .active }

    func body(content: Content) -> some View {
        TimelineView(.animation(paused: !rotating)) { context in
            let seconds = elapsed + (startedAt.map { max(0, context.date.timeIntervalSince($0)) } ?? 0)
            content.rotationEffect(.degrees((seconds / 32).truncatingRemainder(dividingBy: 1) * 360))
                .transaction { $0.animation = nil }
        }
        .onChange(of: rotating, initial: true) { _, active in
            if active { startedAt = Date() }
            else if let start = startedAt {
                elapsed += Date().timeIntervalSince(start)
                startedAt = nil
            }
        }
    }
}
