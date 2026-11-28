import AppKit
import SwiftUI

struct WindowLifecycle: NSViewRepresentable {
    let model: Model
    let appDelegate: ApplicationDelegate

    func makeNSView(context: Context) -> LifecycleView {
        LifecycleView(model: model, appDelegate: appDelegate)
    }

    func updateNSView(_ view: LifecycleView, context: Context) {}

    static func dismantleNSView(_ view: LifecycleView, coordinator: ()) {
        view.detach()
    }
}

@MainActor
final class LifecycleView: NSView {
    private let model: Model
    private let appDelegate: ApplicationDelegate
    private var windowDelegate: WindowCloseDelegate?
    private weak var attachedWindow: NSWindow?

    init(model: Model, appDelegate: ApplicationDelegate) {
        self.model = model
        self.appDelegate = appDelegate
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window !== attachedWindow else { return }
        detach()
        guard let window else { return }
        let delegate = WindowCloseDelegate(model: model, previous: window.delegate)
        attachedWindow = window
        windowDelegate = delegate
        window.delegate = delegate
        appDelegate.register(model)
    }

    func detach() {
        if let window = attachedWindow, window.delegate === windowDelegate {
            window.delegate = windowDelegate?.previous
        }
        if attachedWindow != nil { appDelegate.unregister(model) }
        attachedWindow = nil
        windowDelegate = nil
    }
}

@MainActor
final class WindowCloseDelegate: NSObject, NSWindowDelegate {
    let model: Model
    // NSObject's forwarding hooks are nonisolated; NSWindow delegates are used on the main thread.
    nonisolated(unsafe) weak var previous: (any NSWindowDelegate)?

    init(model: Model, previous: (any NSWindowDelegate)?) {
        self.model = model
        self.previous = previous
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if model.busy {
            showBusyAlert()
            return false
        }
        guard model.confirmDiscardChanges() else { return false }
        return previous?.windowShouldClose?(sender) ?? true
    }

    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || previous?.responds(to: selector) == true
    }

    override func forwardingTarget(for selector: Selector!) -> Any? {
        if previous?.responds(to: selector) == true { return previous }
        return super.forwardingTarget(for: selector)
    }
}
