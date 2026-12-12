// SPDX-License-Identifier: GPL-3.0-only
// Synthetic messages only. Never install a keyboard hook or inject OS input.
#include "remote_keyboard.hpp"
#include <imm.h>
#include <cstdlib>
#include <iostream>
#include <tuple>
#include <vector>

namespace {
using Event = std::tuple<UINT, bool, unsigned char>;
using Events = std::vector<Event>;
using Action = RemoteKeyboard::Action;

void check(bool ok, const char* name) {
    if (ok) return;
    std::cerr << "FAILED: " << name << '\n';
    std::exit(1);
}

void mapping() {
    const auto vk = RemoteKeyboard::virtual_key;
    for (UINT code : {'A', '7', ' '}) {
        check(vk(code, 0, false) == code, "ordinary key");
    }
    for (UINT code : {VK_RETURN, VK_LEFT, VK_DELETE, VK_BACK, VK_NUMPAD4, VK_F12, VK_OEM_PLUS}) {
        check(vk(code, 0, false) == code, "navigation and extended keys");
    }
    check(vk(VK_SHIFT, 0x2a0000, false) == VK_LSHIFT, "left shift");
    check(vk(VK_SHIFT, 0x360000, false) == VK_RSHIFT, "right shift");
    check(vk(VK_CONTROL, 0, false) == VK_LCONTROL, "left control");
    check(vk(VK_CONTROL, 1 << 24, false) == VK_RCONTROL, "right control");
    check(vk(VK_MENU, 0, false) == VK_LMENU, "left alt");
    check(vk(VK_MENU, 1 << 24, false) == VK_RMENU, "right alt");
    check(vk(VK_PROCESSKEY, 0x1c0000, false) == VK_RETURN, "recover IME scan code");
    check(!vk(VK_PROCESSKEY, 0x1c0000, true), "IME composing");
    check(!vk(VK_PACKET, 0, false), "Unicode packet isn't a physical key");
}

void keys() {
    Events events;
    RemoteKeyboard keyboard([&](short code, bool down, unsigned char modifiers) {
        check((code & 0xff00) == 0x8000, "Moonlight key prefix");
        events.emplace_back(code & 0xff, down, modifiers);
        return true;
    });
    keyboard.key(VK_RCONTROL, true);
    keyboard.key('C', true);
    keyboard.key('C', true);
    keyboard.key('C', false);
    keyboard.key('C', false);
    keyboard.key(VK_RCONTROL, false);
    check(events == Events{{VK_RCONTROL, true, 2}, {'C', true, 2}, {'C', false, 2},
                           {VK_RCONTROL, false, 0}}, "Ctrl+C, repeat and stray release");
    events.clear();
    keyboard.key(VK_LWIN, true, true);
    keyboard.key('D', true);
    check(keyboard.hooked(VK_LWIN), "system key ownership");
    keyboard.reset(true);
    keyboard.reset(true);
    keyboard.key('D', false);
    check(!keyboard.hooked(VK_LWIN) && keyboard.modifiers() == 0, "clear captured keys");
    check(events == Events{{VK_LWIN, true, 8}, {'D', true, 8}, {'D', false, 8},
                           {VK_LWIN, false, 0}}, "release held chord on focus loss once");
    events.clear();
    keyboard.key(VK_LSHIFT, true);
    keyboard.key(VK_RSHIFT, true);
    keyboard.key(VK_LSHIFT, false);
    check(keyboard.modifiers() == 1, "other shift still held");
    keyboard.reset(false);
    check(events.size() == 3 && keyboard.modifiers() == 0, "no input after disconnect");
    events.clear();
    check(keyboard.chord({VK_LMENU, VK_TAB}), "overlay Alt+Tab");
    check(events == Events{{VK_LMENU, true, 4}, {VK_TAB, true, 4}, {VK_TAB, false, 4},
                           {VK_LMENU, false, 0}}, "complete Alt+Tab sequence");
    events.clear();
    keyboard.key(VK_LCONTROL, true);
    check(!keyboard.chord({VK_LCONTROL, VK_LSHIFT, VK_ESCAPE}) &&
          keyboard.modifiers() == 2 && events.size() == 1, "overlay preserves physical ownership");
    keyboard.reset(true);

    RemoteKeyboard failing([](short code, bool, unsigned char) { return (code & 0xff) != VK_TAB; });
    check(!failing.chord({VK_LMENU, VK_TAB}) && !failing.modifiers(), "recover after send error");
    keyboard.key(VK_TAB, true);
    keyboard.key(VK_LMENU, true);
    check(!keyboard.keep_local(VK_TAB, false, false, true, false), "Tab up still belongs to host");
    keyboard.key(VK_TAB, false);
    check(keyboard.keep_local(VK_TAB, true, false, true, false), "fresh Alt+Tab stays local");
    keyboard.reset(true);

    int releases = 0;
    RemoteKeyboard congested([&](short, bool down, unsigned char) { return down || ++releases != 1; });
    congested.key(VK_LCONTROL, true);
    congested.reset(true);
    check(congested.retry_releases() && !congested.modifiers() && releases == 2,
          "retry an unqueued key-up after losing focus");
    check(congested.retry_releases() && releases == 2, "never repeat a delivered release");
}

void shortcuts() {
    check(RemoteKeyboard::system_key(VK_TAB, false, true), "Alt+Tab");
    check(RemoteKeyboard::system_key(VK_F4, false, true), "Alt+F4");
    check(RemoteKeyboard::system_key(VK_LWIN, false, false), "Windows key");
    check(!RemoteKeyboard::system_key('A', false, false), "ordinary input is independent of shortcuts");
    check(RemoteKeyboard::local_action(VK_RETURN, 4) == Action::Fullscreen, "local fullscreen");
    check(RemoteKeyboard::local_action('K', 7) == Action::SystemKeys, "local shortcut toggle");
    check(RemoteKeyboard::local_action('K', 2) == Action::None, "ordinary Ctrl+K");
}

void text() {
    MSG msg{};
    msg.message = WM_KEYDOWN;
    msg.wParam = 'A';
    check(!RemoteKeyboard::translate(msg, false) && !RemoteKeyboard::translate(msg, true),
          "never duplicate regular keystrokes into WM_CHAR");
    msg.wParam = VK_PROCESSKEY;
    check(!RemoteKeyboard::translate(msg, false) && RemoteKeyboard::translate(msg, true), "local IME only");
    msg.wParam = VK_PACKET;
    check(RemoteKeyboard::translate(msg, false), "touch keyboard Unicode packet");
    msg.message = WM_KEYUP;
    check(!RemoteKeyboard::translate(msg, false), "do not translate key-up");
    RemoteKeyboard keyboard([](short, bool, unsigned char) { return true; });
    check(RemoteKeyboard::utf8(L"中文输入") == u8"中文输入", "committed Chinese text");
    check(keyboard.character(0xd83d).empty() && keyboard.character(0xde80) == u8"🚀", "surrogate pair");
    keyboard.character(0xd83d);
    keyboard.reset(true);
    check(keyboard.character(0xde80).empty(), "no surrogate leak across focus changes");
    check(keyboard.character('\r').empty(), "no duplicate Enter");
}

void hidden_window() {
    HWND window = CreateWindowW(L"STATIC", L"FlashLink test", WS_POPUP, 0, 0, 8, 8,
                                nullptr, nullptr, GetModuleHandleW(nullptr), nullptr);
    check(window && !RemoteKeyboard::focused(window), "inactive window is not a keyboard target");
    HIMC original = ImmGetContext(window);
    if (original) {
        ImmReleaseContext(window, original);
        check(ImmAssociateContextEx(window, nullptr, 0) && !ImmGetContext(window), "detach window IME");
        check(ImmAssociateContextEx(window, nullptr, IACE_DEFAULT), "restore window IME");
        HIMC restored = ImmGetContext(window);
        check(restored != nullptr, "window IME available");
        ImmReleaseContext(window, restored);
    }
    DestroyWindow(window);
}
} // namespace

int main() {
    mapping();
    keys();
    shortcuts();
    text();
    hidden_window();
    std::cout << "Windows keyboard mapping, focus, chords, IME and Unicode passed.\n";
}
