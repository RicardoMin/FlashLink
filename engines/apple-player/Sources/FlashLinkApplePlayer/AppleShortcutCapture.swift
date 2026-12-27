// SPDX-License-Identifier: GPL-3.0-only

import Combine
import Foundation

extension AppleShortcut {
    /// Windows returns VK_NONE for a combination made up of modifiers alone.
    /// Store its last modifier as the primary key so the normal key-up path
    /// handles it exactly like the same chord built in the manual editor.
    static func recorded(vk: UInt16, modifiers: RemoteKeyModifiers) -> AppleShortcut? {
        if vk == 0 {
            guard let last = modifierKeys.last(where: { modifiers.contains($0.0) }) else { return nil }
            return Self(vk: last.1, modifiers: modifiers.subtracting(last.0))
        }
        return Self(vk: vk, modifiers: modifiers.subtracting(AppleDesktopKey.modifier(vk)))
    }

    /// Use the same physical mapping as gameplay, without forwarding the
    /// press to the input controller or inspecting any typed characters.
    @MainActor
    public static func recorded(usage: Int?, modifiers: RemoteKeyModifiers,
                                swapCommandAndControl: Bool) -> AppleShortcut? {
        let (code, flags) = AppleHardwareKeyboard.remap(usage ?? 0, modifiers,
                                                       swapCommandAndControl: swapCommandAndControl)
        guard let usage else { return recorded(vk: 0, modifiers: flags) }
        guard !AppleHardwareKeyboard.isModifier(usage: usage),
              let vk = AppleHardwareKeyboard.virtualKey(usage: code) else { return nil }
        return recorded(vk: vk, modifiers: flags)
    }
}

struct ShortcutRequest: Encodable, Equatable, Sendable {
    enum Verb: String, Sendable, Encodable { case start, poll, cancel }
    let verb: Verb
    let token: String

    var isValid: Bool {
        token.utf8.count == 32 && token.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

enum ShortcutReply: Equatable, Sendable {
    enum State: String, Sendable {
        case starting = "STARTING", approval = "APPROVAL", waiting = "WAIT"
        case cancelled = "CANCELLED", privacy = "PRIVACY", locked = "LOCKED", multiple = "MULTIPLE"
        case pairing = "PAIRING", notReady = "NOT_READY", busy = "BUSY", unavailable = "UNAVAILABLE"

        var message: String {
            switch self {
            case .starting: return "正在申请录制…"
            case .approval: return "请在电脑上点「允许录制」。"
            case .waiting: return "请在电脑键盘上按下一个组合键。"
            case .cancelled: return "电脑已取消录制。"
            case .privacy: return "录制电脑按键前，请先关闭防窥模式。"
            case .locked: return "请先解锁电脑或退出系统安全界面。"
            case .multiple: return "请先断开其他串流设备。"
            case .pairing: return "请等待电脑配对完成。"
            case .notReady: return "电脑尚未确认本次串流，请重试。"
            case .busy: return "电脑正忙，请稍后重试。"
            case .unavailable: return "电脑暂时无法录制快捷键。"
            }
        }
    }

    case state(State)
    case chord(UInt16, RemoteKeyModifiers)

    init(status: String, vk: UInt8?, flags: UInt8?) throws {
        if status == "OK", let vk, let flags, flags <= 15, vk > 0 || flags != 0 {
            self = .chord(UInt16(vk), RemoteKeyModifiers(rawValue: Int8(flags)))
        } else if let state = State(rawValue: status), vk == nil, flags == nil {
            self = .state(state)
        } else {
            throw LANFailure.protocolError
        }
    }
}

/// A ticket is bound to one authenticated stream. Keep polling while the
/// preview is visible so that a PC-side cancellation also clears the preview.
@MainActor
public final class AppleShortcutCapture: ObservableObject {
    @Published public private(set) var message: String?
    @Published public private(set) var preview: AppleShortcut?
    @Published public private(set) var recording = false
    private var target: LANControlTarget?
    private var send: AppleLANDesktopControls.Send?
    private var worker: Task<Void, Never>?
    private var ticket: String?
    private let sleep: (UInt64) async throws -> Void

    init(sleep: @escaping (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0 * 1_000_000) }) {
        self.sleep = sleep
    }

    deinit { worker?.cancel() }

    func bind(_ target: LANControlTarget, send: @escaping AppleLANDesktopControls.Send) {
        unbind()
        self.target = target
        self.send = send
    }

    func unbind() {
        stop()
        target = nil
        send = nil
    }

    public func stop() {
        worker?.cancel()
        ticket = nil
        preview = nil
        message = nil
        recording = false
    }

    public func start() {
        guard !recording, let target, let send else { return }
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        ticket = token
        recording = true
        preview = nil
        message = ShortcutReply.State.starting.message
        let previous = worker
        worker = Task { [weak self, sleep] in
            // Never let cancel overtake start, or a new start overtake cancel.
            await previous?.value
            var started = false
            var sent = false
            var retries = 0
            var needsCancel = true
            while !Task.isCancelled, self?.ticket == token {
                let action = ShortcutRequest(verb: started ? .poll : .start, token: token)
                sent = true
                let reply = try? await send(.shortcut(action), target)
                guard !Task.isCancelled, self?.ticket == token else { break }
                let backoff = started ? reply == nil || reply == .shortcut(.state(.busy))
                                      : reply == .shortcut(.state(.notReady))
                if backoff && retries < 3 {
                    retries += 1
                    try? await sleep(400)
                    continue
                }
                retries = 0
                switch reply {
                case .shortcut(.state(let status)) where [.starting, .approval, .waiting].contains(status):
                    started = true
                    if self?.preview == nil { self?.message = status.message }
                    try? await sleep(status == .starting ? 200 : 700)
                    continue
                case .shortcut(.chord(let vk, let flags)):
                    if let result = AppleShortcut.recorded(vk: vk, modifiers: flags) {
                        started = true
                        if self?.preview == nil {
                            self?.preview = result
                            self?.message = "请确认电脑录制的快捷键。"
                        }
                        try? await sleep(700)
                        continue
                    }
                    self?.message = "暂不支持此按键，请换一个。"
                case .shortcut(.state(let status)):
                    needsCancel = started && status == .busy
                    self?.message = status.message
                case .legacy:
                    needsCancel = false
                    self?.message = "请更新 Windows 被控端，或使用本机键盘录制。"
                default:
                    self?.message = "未收到有效的录制结果，请重试。"
                }
                self?.preview = nil
                self?.recording = false
                self?.ticket = nil
                break
            }
            if sent && needsCancel {
                // Use a fresh task because the polling task may be cancelled.
                await Task { @MainActor in
                    _ = try? await send(.shortcut(.init(verb: .cancel, token: token)), target)
                }.value
            }
        }
    }
}
