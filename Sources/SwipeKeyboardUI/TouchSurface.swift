import SwiftUI
import SwipeCore

/// Feeds touches to the model in layout units. On iOS every finger is tracked
/// separately (UIKit), which SwiftUI's DragGesture cannot do; on the Mac the
/// single pointer drives touch 0.
struct TouchSurface: View {
    let model: KeyboardModel
    let scale: CGSize

    var body: some View {
        #if os(iOS)
        MultiTouchView(model: model, scale: scale)
        #else
        Color.clear
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { v in model.touchMoved(Pt(Float(v.location.x / scale.width), Float(v.location.y / scale.height))) }
                    .onEnded { _ in model.touchEnded() }
            )
        #endif
    }
}

#if os(iOS)
import UIKit

private struct MultiTouchView: UIViewRepresentable {
    let model: KeyboardModel
    let scale: CGSize

    func makeUIView(context: Context) -> TouchView {
        let v = TouchView()
        v.isMultipleTouchEnabled = true
        v.backgroundColor = .clear
        return v
    }

    func updateUIView(_ v: TouchView, context: Context) {
        v.model = model
        v.scale = scale
    }

    final class TouchView: UIView {
        weak var model: KeyboardModel?
        var scale = CGSize(width: 1, height: 1)

        private func pt(_ t: UITouch) -> Pt {
            let p = t.location(in: self)
            return Pt(Float(p.x / scale.width), Float(p.y / scale.height))
        }
        private func id(_ t: UITouch) -> Int { ObjectIdentifier(t).hashValue }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            // Process in time order so rollover commits taps in the order they were typed.
            for t in touches.sorted(by: { $0.timestamp < $1.timestamp }) { model?.touchBegan(id: id(t), at: pt(t), time: t.timestamp) }
        }
        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            for t in touches {
                // Coalesced samples give a denser, more accurate trajectory.
                for c in event?.coalescedTouches(for: t) ?? [t] { model?.touchMoved(id: id(t), to: pt(c), time: c.timestamp) }
            }
        }
        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            for t in touches.sorted(by: { $0.timestamp < $1.timestamp }) { model?.touchEnded(id: id(t), at: pt(t), time: t.timestamp) }
        }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            for t in touches { model?.touchCancelled(id: id(t)) }
        }
    }
}
#endif
