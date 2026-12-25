import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Says that a finger touched the window, whatever was under it, and takes nothing from what is: the recognizer never
/// recognizes. (6.12.0)
struct TouchWatch: UIViewRepresentable {
    let onTouch: () -> Void

    func makeUIView(context: Context) -> Host { Host(onTouch: onTouch) }
    func updateUIView(_ view: Host, context: Context) { view.watcher.onTouch = onTouch }

    final class Host: UIView {
        fileprivate let watcher: Watcher

        init(onTouch: @escaping () -> Void) {
            watcher = Watcher(onTouch: onTouch)
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            watcher.view?.removeGestureRecognizer(watcher)
            window?.addGestureRecognizer(watcher)
        }
    }

    final class Watcher: UIGestureRecognizer {
        fileprivate var onTouch: () -> Void

        init(onTouch: @escaping () -> Void) {
            self.onTouch = onTouch
            super.init(target: nil, action: nil)
            cancelsTouchesInView = false
            delaysTouchesEnded = false
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            onTouch()
            state = .failed
        }

        override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }
        override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }
    }
}
