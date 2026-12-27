// SPDX-License-Identifier: GPL-3.0-only

import Combine
import Foundation

/// Cursor visibility is independent of the encoder transaction. A touch-mode
/// change can supersede a pending request, but a missing ACK never retries it.
@MainActor
public final class AppleCursorControls: ObservableObject {
    @Published public private(set) var visible: Bool?
    @Published public private(set) var checking = false
    @Published public private(set) var unsupported = false
    @Published public private(set) var failed = false

    private enum Operation { case query, set, verify }
    private var send: AppleLANVideoControls.Send?
    private var desired: UInt32?
    private var sequence: UInt32 = 0
    private var pending: (id: UInt32, operation: Operation, expected: UInt32)?
    private var timer: Task<Void, Never>?

    deinit { timer?.cancel() }

    func activate(_ send: @escaping AppleLANVideoControls.Send) {
        self.send = send
        refresh()
    }

    func suspend() {
        timer?.cancel()
        timer = nil
        pending = nil
        send = nil
        visible = nil
        checking = false
        unsupported = false
        failed = false
    }

    public func update(directVisible: Bool, trackpad: Bool) {
        let next: UInt32 = directVisible || trackpad ? 1 : 2
        desired = next
        guard send != nil, pending == nil, !unsupported else { return }
        if let visible {
            if visible != (next == 1) { issue(.set, next) }
        } else {
            refresh()
        }
    }

    public func refresh() {
        guard let desired, send != nil, pending == nil else { return }
        issue(.query, desired)
    }

    private func issue(_ operation: Operation, _ expected: UInt32) {
        sequence &+= 1
        if sequence == 0 { sequence = 1 }
        let id = sequence
        checking = true
        failed = false
        pending = (id, operation, expected)
        timer = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch { return }
            self?.timeout(id: id)
        }
        if send?(.cursor, id, operation == .set ? expected : 0) != true {
            receive(id: id, status: 3, value: 0)
        }
    }

    func timeout(id: UInt32) {
        guard let pending, pending.id == id else { return }
        if pending.operation == .set {
            timer?.cancel()
            issue(.verify, pending.expected)
        } else {
            receive(id: id, status: 3, value: 0)
        }
    }

    func receive(id: UInt32, status: UInt32, value: UInt32) {
        guard let pending, id == pending.id, status <= 3, status != 0 || AppleVideoSetting.cursor.accepts(value),
              let desired else { return }
        self.pending = nil
        timer?.cancel()
        timer = nil
        checking = false
        unsupported = status == 1
        guard status == 0 else {
            visible = nil
            failed = !unsupported
            return
        }
        visible = value == 1
        guard value != desired else { return }
        if pending.operation == .query || pending.expected != desired {
            issue(.set, desired)
        } else {
            failed = true
        }
    }
}
