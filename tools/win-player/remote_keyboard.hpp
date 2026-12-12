// SPDX-License-Identifier: GPL-3.0-only
#pragma once

#include <windows.h>
#include <bitset>
#include <functional>
#include <initializer_list>
#include <string>
#include <string_view>

// Owned by the player's window thread. Only keep keys successfully submitted to
// this session. Windows and the host both repeat held keys; let the host do it.
class RemoteKeyboard {
public:
    enum Modifier : unsigned char { Shift = 1, Ctrl = 2, Alt = 4, Meta = 8 };
    enum class Action { None, Fullscreen, MouseMode, ReleaseMouse, SystemKeys, Close };

    using Send = std::function<bool(short, bool, unsigned char)>;
    explicit RemoteKeyboard(const Send& send) : send_(send) {}

    // Only the focused stream window owns keyboard input, never the launcher
    // or an unrelated foreground application.
    static bool focused(HWND window) {
        return window && !IsIconic(window) && GetForegroundWindow() == window && GetFocus() == window;
    }

    static bool translate(const MSG& msg, bool local_ime) {
        if (msg.message != WM_KEYDOWN && msg.message != WM_SYSKEYDOWN) return false;
        return msg.wParam == VK_PACKET || (local_ime && msg.wParam == VK_PROCESSKEY);
    }

    static UINT virtual_key(WPARAM vk, LPARAM data, bool local_ime) {
        const UINT scan = (static_cast<UINT>(data) >> 16) & 0xff;
        const bool extended = (data & (1 << 24)) != 0;
        // Some input services still report VK_PROCESSKEY when no IME context
        // is associated. In remote mode recover the original key from its scan.
        if (vk == VK_PROCESSKEY && !local_ime) {
            vk = MapVirtualKeyW(scan | (extended ? 0xe000 : 0), MAPVK_VSC_TO_VK_EX);
        }
        if (!vk || vk >= 0xff || vk == VK_PROCESSKEY || vk == VK_PACKET) return 0;
        if (vk == VK_SHIFT) return scan == 0x36 ? VK_RSHIFT : VK_LSHIFT;
        if (vk == VK_CONTROL) return extended ? VK_RCONTROL : VK_LCONTROL;
        if (vk == VK_MENU) return extended ? VK_RMENU : VK_LMENU;
        return static_cast<UINT>(vk);
    }

    static Action local_action(UINT vk, unsigned char mods) {
        if (mods == Alt && vk == VK_RETURN) return Action::Fullscreen;
        if (mods != (Ctrl | Alt | Shift)) return Action::None;
        switch (vk) {
            case 'F': return Action::Fullscreen;
            case 'M': return Action::MouseMode;
            case 'Z': return Action::ReleaseMouse;
            case 'K': return Action::SystemKeys;
            case 'Q': return Action::Close;
            default: return Action::None;
        }
    }

    static bool system_key(UINT vk, bool ctrl, bool alt) {
        return vk == VK_LWIN || vk == VK_RWIN || vk == VK_SNAPSHOT ||
               (alt && (vk == VK_TAB || vk == VK_ESCAPE || vk == VK_SPACE || vk == VK_F4)) ||
               (ctrl && vk == VK_ESCAPE);
    }

    unsigned char modifiers() const {
        unsigned char value = 0;
        if (held_[VK_LSHIFT] || held_[VK_RSHIFT]) value |= Shift;
        if (held_[VK_LCONTROL] || held_[VK_RCONTROL]) value |= Ctrl;
        if (held_[VK_LMENU] || held_[VK_RMENU]) value |= Alt;
        if (held_[VK_LWIN] || held_[VK_RWIN]) value |= Meta;
        return value;
    }

    bool hooked(UINT vk) const { return vk < 256 && hooked_[vk]; }

    bool keep_local(UINT vk, bool down, bool ctrl, bool alt, bool win) const {
        // Decide ownership on press. For example, pressing Alt after Tab
        // must not turn the remote Tab release into a local Alt+Tab.
        if (!down) return !held_[vk];
        return win || system_key(vk, ctrl, alt);
    }

    bool key(UINT vk, bool down, bool from_hook = false, unsigned char extra = 0) {
        if (!vk || vk >= 0xff) return true;
        if (down && pending_.any() && !retry_releases()) return false;
        if (held_[vk] == down) return true;
        held_[vk] = down;
        if (!send_(static_cast<short>(0x8000u | vk), down, modifiers() | extra)) {
            held_[vk] = !down;
            pending_[vk] = !down;
            return false;
        }
        pending_[vk] = false;
        hooked_[vk] = from_hook && down;
        return true;
    }

    // A full transport queue can reject key-up. Retry releases only, including
    // after focus loss. Never defer typed text or key-down to a later window.
    bool retry_releases() {
        if (pending_.none()) return true;
        for (UINT vk = 1; vk < 255; ++vk) {
            if (pending_[vk]) key(vk, false);
        }
        return pending_.none();
    }

    // Overlay commands must not release keys held by the physical keyboard.
    bool chord(std::initializer_list<UINT> keys) {
        for (UINT vk : keys) {
            if (!vk || vk >= 0xff || held_[vk]) return false;
        }
        bool ok = true;
        for (UINT vk : keys) {
            if (!key(vk, true)) { ok = false; break; }
        }
        for (auto it = keys.end(); it != keys.begin();) {
            const UINT vk = *--it;
            if (!key(vk, false)) ok = false;
        }
        return ok;
    }

    void reset(bool connected) {
        if (connected) {
            // Release ordinary keys before their modifiers, including keys
            // consumed by the system shortcut handler.
            for (bool modifier : {false, true}) {
                for (UINT vk = 1; vk < 255; ++vk) {
                    const bool is_modifier = (vk >= VK_LSHIFT && vk <= VK_RMENU) ||
                                             vk == VK_LWIN || vk == VK_RWIN;
                    if (held_[vk] && is_modifier == modifier) key(vk, false);
                }
            }
        }
        if (!connected) pending_.reset();
        held_ = pending_;
        hooked_.reset();
        high_ = 0;
    }

    // WM_CHAR supplies UTF-16 code units, including surrogate pairs for emoji.
    std::string character(wchar_t unit) {
        const wchar_t pair[] = {high_, unit};
        high_ = 0;
        if (IS_HIGH_SURROGATE(unit)) {
            high_ = unit;
            return {};
        }
        if (unit < L' ' || unit == 0x7f) return {};
        if (IS_LOW_SURROGATE(unit)) return utf8({pair, 2});
        return utf8({&unit, 1});
    }

    static std::string utf8(std::wstring_view text) {
        if (text.empty() || text.size() > 32768) return {};
        const auto count = static_cast<int>(text.size());
        std::string bytes(text.size() * 3, '\0');
        int n = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, text.data(), count,
                                    bytes.data(), static_cast<int>(bytes.size()), nullptr, nullptr);
        bytes.resize(n);
        return bytes;
    }

private:
    Send send_;
    std::bitset<256> held_, hooked_, pending_;
    wchar_t high_ = 0;
};
