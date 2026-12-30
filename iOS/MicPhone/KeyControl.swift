import SwiftUI
import MicPhoneLink

/// A repeating tap stops at the edge. A held shortcut stays down until lift.
struct KeyControl<Label: View>: View {
    let key: RemoteButton
    let trigger: Trigger
    let enabled: Bool
    let repeatsTap: Bool
    let onHold: () -> ((_ cancelled: Bool) -> Void)?
    let onClick: () -> Void
    @ViewBuilder var label: () -> Label

    var body: some View {
        Group {
            if trigger == .hold || repeatsTap {
                label()
                    .overlay {
                        if repeatsTap {
                            if enabled {
                                TouchSurface(circular: false, cancelOnExit: true, begin: startRepeat)
                            }
                        } else {
                            TouchSurface(circular: key.isMain, begin: onHold)
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { if enabled { onClick() } }
                    .accessibilityHint(repeatsTap ? "长按连续删除，松手或滑出停止" : "轻点两下按下，再轻点两下释放")
            } else {
                Button(action: onClick, label: label).buttonStyle(.plain)
            }
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.42)
        .accessibilityLabel(key.isMain ? "主按钮，" + key.keyLabel : key.title + "，" + key.keyLabel)
        .accessibilityIdentifier("remote.key." + key.id)
    }

    private func startRepeat() -> ((Bool) -> Void)? {
        var repeated = false
        let task = Task { @MainActor in
            try await Task.sleep(for: .milliseconds(450))
            while !Task.isCancelled {
                repeated = true
                onClick()
                try await Task.sleep(for: .milliseconds(110))
            }
        }
        return { cancelled in
            task.cancel()
            if !cancelled && !repeated { onClick() }
        }
    }
}

private struct TouchSurface: UIViewRepresentable {
    let circular: Bool
    var cancelOnExit = false
    let begin: () -> ((_ cancelled: Bool) -> Void)?

    func makeUIView(context: Context) -> TouchView {
        let view = TouchView()
        view.isExclusiveTouch = true
        return view
    }

    func updateUIView(_ view: TouchView, context: Context) {
        view.circular = circular
        view.cancelOnExit = cancelOnExit
        view.begin = begin
    }

    final class TouchView: UIView {
        var circular = false
        var cancelOnExit = false
        var begin: (() -> ((Bool) -> Void)?)?
        private var finish: ((Bool) -> Void)?
        private weak var finger: UITouch?

        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
            if !circular { return bounds.contains(point) }
            return hypot(point.x - bounds.midX, point.y - bounds.midY) <= bounds.width / 2
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard finger == nil, let touch = touches.first, let end = begin?() else { return }
            finger = touch
            finish = end
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            if cancelOnExit, let finger, !bounds.contains(finger.location(in: self)) { release(cancelled: true) }
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            if let finger, touches.contains(finger) {
                release(cancelled: cancelOnExit && !bounds.contains(finger.location(in: self)))
            }
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { release(cancelled: true) }
        override func willMove(toWindow newWindow: UIWindow?) {
            if newWindow == nil { release(cancelled: true) }
        }

        private func release(cancelled: Bool) {
            let end = finish
            finish = nil
            finger = nil
            end?(cancelled)
        }
    }
}
