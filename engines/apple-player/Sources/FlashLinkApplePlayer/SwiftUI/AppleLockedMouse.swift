// SPDX-License-Identifier: GPL-3.0-only

#if canImport(UIKit)
import GameController
import UIKit

/// One binding per grant. GameController exposes one handler per element
/// process-wide, even when there are several Stage Manager windows.
@MainActor
final class AppleLockedMouse {
    private static weak var owner: AppleLockedMouse?
    private let profile: GCMouseInput
    private let pointer: ApplePointerAdapter
    private let acceptsInput: () -> Bool
    private let buttons: [(GCDeviceButtonInput, RemoteMouseButton)]

    init(profile: GCMouseInput, pointer: ApplePointerAdapter, acceptsInput: @escaping () -> Bool) {
        self.profile = profile
        self.pointer = pointer
        self.acceptsInput = acceptsInput
        var mapped: [(GCDeviceButtonInput, RemoteMouseButton)] = [(profile.leftButton, .left)]
        if let right = profile.rightButton { mapped.append((right, .right)) }
        if let middle = profile.middleButton { mapped.append((middle, .middle)) }
        mapped += zip(profile.auxiliaryButtons ?? [], [RemoteMouseButton.x1, .x2])
        buttons = mapped
        Self.owner?.release()
        Self.owner = self
        pointer.beginLock(alreadyPressed: Set(mapped.compactMap { $0.0.isPressed ? $0.1 : nil }))

        // FlashLink keeps the default main handler queue. Weak per-grant
        // captures reject events already enqueued when a window loses focus.
        profile.mouseMovedHandler = { [weak self] _, x, y in
            guard let self, self.canForward else { return }
            self.pointer.lockedMove(dx: CGFloat(x), dy: CGFloat(y))
        }
        profile.scroll.valueChangedHandler = { [weak self] _, x, y in
            guard let self, self.canForward else { return }
            self.pointer.lockedScroll(x: CGFloat(x), y: CGFloat(y))
        }
        for (button, remote) in buttons {
            button.pressedChangedHandler = { [weak self] _, _, down in
                guard let self, self.canForward else { return }
                self.pointer.lockedButton(remote, down: down)
            }
        }
    }

    private var canForward: Bool { Self.owner === self && acceptsInput() }

    func owns(_ input: GCMouseInput) -> Bool {
        Self.owner === self && profile === input && pointer.isLocked
    }

    func release() {
        guard Self.owner === self else { return }
        Self.owner = nil
        profile.mouseMovedHandler = nil
        profile.scroll.valueChangedHandler = nil
        for (button, _) in buttons { button.pressedChangedHandler = nil }
        pointer.cancel()
    }
}
#endif
