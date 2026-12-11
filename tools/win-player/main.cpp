// SPDX-License-Identifier: GPL-3.0-only
#include "audio_wasapi.hpp"
#include "video_d3d11.hpp"

#include <Limelight.h>
#include <windows.h>
#include <windowsx.h>
#include <combaseapi.h>

#include <atomic>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <iostream>
#include <memory>
#include <mutex>
#include <set>
#include <string>
#include <thread>
#include <vector>

namespace {

constexpr UINT WM_APP_STREAM_ENDED = WM_APP + 1;
constexpr UINT WM_APP_FIRST_FRAME = WM_APP + 2;
constexpr UINT WM_APP_PLAYER_STOPPED = WM_APP + 3;

struct LaunchConfig {
    std::string address;
    std::string rtsp_url;
    int port_offset = 0;
    std::string app_version = "7.1.431.-1";
    std::string gfe_version = "3.23.0.74";
    int server_codec_mode_support = 0x03;
    int width = 1920;
    int height = 1080;
    int fps = 60;
    int bitrate_kbps = 20000;
    std::string aes_key_hex;
    uint32_t aes_iv_u32 = 0;
    std::string host_name = "Windows";
    std::string route_label = "直连";
    bool capture_system_keys = true;
};

std::mutex g_stdout_mutex;
void emit_event(const char* event, const std::string& message = {}) {
    std::lock_guard<std::mutex> lock(g_stdout_mutex);
    std::string escaped;
    escaped.reserve(message.size());
    for (char c : message) {
        if (c == '\\' || c == '"') {
            escaped.push_back('\\');
            escaped.push_back(c);
        } else if (c == '\n') {
            escaped += "\\n";
        } else if (c == '\r') {
            escaped += "\\r";
        } else {
            escaped.push_back(c);
        }
    }
    if (escaped.empty()) {
        std::printf("{\"event\":\"%s\"}\n", event);
    } else {
        std::printf("{\"event\":\"%s\",\"message\":\"%s\"}\n", event, escaped.c_str());
    }
    std::fflush(stdout);
}

// Minimal flat-object JSON extractors for the single stdin launch line.
bool extract_json_string(const std::string& json, const char* key, std::string& out) {
    const std::string needle = std::string("\"") + key + "\"";
    auto pos = json.find(needle);
    if (pos == std::string::npos) return false;
    pos = json.find(':', pos + needle.size());
    if (pos == std::string::npos) return false;
    pos = json.find('"', pos + 1);
    if (pos == std::string::npos) return false;
    ++pos;
    std::string result;
    while (pos < json.size()) {
        char c = json[pos++];
        if (c == '"') {
            out = std::move(result);
            return true;
        }
        if (c == '\\' && pos < json.size()) {
            char next = json[pos++];
            switch (next) {
                case 'n': result.push_back('\n'); break;
                case 'r': result.push_back('\r'); break;
                case 't': result.push_back('\t'); break;
                default: result.push_back(next); break;
            }
        } else {
            result.push_back(c);
        }
    }
    return false;
}

bool extract_json_i64(const std::string& json, const char* key, int64_t& out) {
    const std::string needle = std::string("\"") + key + "\"";
    auto pos = json.find(needle);
    if (pos == std::string::npos) return false;
    pos = json.find(':', pos + needle.size());
    if (pos == std::string::npos) return false;
    ++pos;
    while (pos < json.size() && (json[pos] == ' ' || json[pos] == '\t')) ++pos;
    char* end = nullptr;
    long long val = std::strtoll(json.c_str() + pos, &end, 10);
    if (end == json.c_str() + pos) return false;
    out = static_cast<int64_t>(val);
    return true;
}

bool extract_json_bool(const std::string& json, const char* key, bool& out) {
    const std::string needle = std::string("\"") + key + "\"";
    auto pos = json.find(needle);
    if (pos == std::string::npos) return false;
    pos = json.find(':', pos + needle.size());
    if (pos == std::string::npos) return false;
    ++pos;
    while (pos < json.size() && (json[pos] == ' ' || json[pos] == '\t')) ++pos;
    if (json.compare(pos, 4, "true") == 0) {
        out = true;
        return true;
    }
    if (json.compare(pos, 5, "false") == 0) {
        out = false;
        return true;
    }
    return false;
}

bool decode_hex16(const std::string& hex, char out[16]) {
    if (hex.size() != 32) return false;
    auto nibble = [](char c) -> int {
        if (c >= '0' && c <= '9') return c - '0';
        if (c >= 'a' && c <= 'f') return c - 'a' + 10;
        if (c >= 'A' && c <= 'F') return c - 'A' + 10;
        return -1;
    };
    for (int i = 0; i < 16; ++i) {
        int hi = nibble(hex[i * 2]);
        int lo = nibble(hex[i * 2 + 1]);
        if (hi < 0 || lo < 0) return false;
        out[i] = static_cast<char>((hi << 4) | lo);
    }
    return true;
}

std::string rewrite_rtsp_port(const std::string& url, int port_offset) {
    if (port_offset == 0) return url;
    auto scheme = url.find("://");
    if (scheme == std::string::npos) return url;
    auto host_start = scheme + 3;
    auto path_start = url.find('/', host_start);
    auto authority_end = (path_start == std::string::npos) ? url.size() : path_start;
    auto colon = url.rfind(':', authority_end - 1);
    if (colon == std::string::npos || colon <= host_start) return url;
    int port = std::atoi(url.substr(colon + 1, authority_end - colon - 1).c_str());
    if (port <= 0) return url;
    int shifted = port + port_offset;
    if (shifted < 1024 || shifted > 65535) return url;
    return url.substr(0, colon + 1) + std::to_string(shifted) +
           (path_start == std::string::npos ? std::string() : url.substr(path_start));
}

std::wstring utf8_to_wide(const std::string& s) {
    if (s.empty()) return L"";
    int n = MultiByteToWideChar(CP_UTF8, 0, s.c_str(), static_cast<int>(s.size()), nullptr, 0);
    if (n <= 0) return L"";
    std::wstring w(static_cast<size_t>(n), L'\0');
    MultiByteToWideChar(CP_UTF8, 0, s.c_str(), static_cast<int>(s.size()), &w[0], n);
    return w;
}

struct PlayerApp {
    LaunchConfig cfg;
    HWND hwnd = nullptr;
    HANDLE close_event = nullptr;
    D3D11VideoRenderer video;
    WasapiAudioRenderer audio;
    std::atomic<bool> streaming{false};
    std::atomic<bool> closing{false};
    bool fullscreen = false;
    std::set<short> pressed_keys;
    std::set<short> hooked_keys;
    std::set<int> pressed_buttons;
    bool relative_mouse = false;
    bool capture_system_keys = true;
    WINDOWPLACEMENT saved_placement{sizeof(WINDOWPLACEMENT)};
    std::vector<uint8_t> decode_buf;
};

PlayerApp* g_app = nullptr;

// ---- Moonlight video callbacks ----
int dr_setup(int video_format, int width, int height, int redraw_rate, void*, int) {
    if (!g_app) return -1;
    bool ok = g_app->video.initialize(
        g_app->hwnd, video_format, width, height, redraw_rate,
        [] {
            emit_event("first_frame");
            if (g_app && g_app->hwnd) {
                PostMessageW(g_app->hwnd, WM_APP_FIRST_FRAME, 0, 0);
            }
        },
        [](const std::string& reason) {
            if (g_app) {
                g_app->streaming.store(false, std::memory_order_release);
            }
            emit_event("error", reason);
            LiInterruptConnection();
            if (g_app && g_app->hwnd) {
                PostMessageW(g_app->hwnd, WM_APP_STREAM_ENDED, 0, 0);
            }
        });
    return ok ? 0 : -1;
}

void dr_start() {}
void dr_stop() {}
void dr_cleanup() {
    if (g_app) {
        g_app->video.shutdown();
    }
}

int dr_submit_decode_unit(PDECODE_UNIT du) {
    if (!g_app || !du || du->fullLength <= 0) return DR_OK;
    if (g_app->decode_buf.size() < static_cast<size_t>(du->fullLength)) {
        g_app->decode_buf.resize(static_cast<size_t>(du->fullLength));
    }
    size_t offset = 0;
    for (PLENTRY entry = du->bufferList; entry != nullptr; entry = entry->next) {
        std::memcpy(g_app->decode_buf.data() + offset, entry->data, static_cast<size_t>(entry->length));
        offset += static_cast<size_t>(entry->length);
    }
    const int64_t pts_hns = static_cast<int64_t>(du->presentationTimeMs) * 10000LL;
    return g_app->video.submit_frame(g_app->decode_buf.data(), offset, pts_hns,
                                     du->frameType == FRAME_TYPE_IDR);
}

// ---- Moonlight audio callbacks ----
int ar_init(int, const POPUS_MULTISTREAM_CONFIGURATION opus_config, void*, int) {
    if (!g_app) return -1;
    return g_app->audio.initialize(opus_config) ? 0 : -1;
}

void ar_start() {
    if (g_app) g_app->audio.start();
}

void ar_stop() {
    if (g_app) g_app->audio.stop();
}

void ar_cleanup() {
    if (g_app) g_app->audio.cleanup();
}

void ar_decode_and_play(char* data, int length) {
    if (g_app) g_app->audio.decode_and_play(data, length);
}

// ---- Moonlight connection listener callbacks ----
bool is_network_stage(int stage) {
    return stage == STAGE_RTSP_HANDSHAKE || stage == STAGE_NAME_RESOLUTION ||
           stage == STAGE_CONTROL_STREAM_START;
}

void cl_stage_starting(int stage) {
    if (g_app && g_app->closing.load()) LiInterruptConnection();
    emit_event(is_network_stage(stage) ? "network_stage" : "stage",
               std::string("正在建立串流通道：") + LiGetStageName(stage));
}

void cl_stage_complete(int) {}

void cl_stage_failed(int stage, int error_code) {
    emit_event(is_network_stage(stage) ? "network_error" : "error", std::string("串流阶段 ") + LiGetStageName(stage) +
                        " 失败（错误码 " + std::to_string(error_code) + "）。");
}

void cl_connection_started() {
    if (g_app) g_app->streaming.store(true, std::memory_order_release);
    emit_event("connected");
}

void cl_connection_terminated(int error_code) {
    if (g_app) g_app->streaming.store(false, std::memory_order_release);
    if (error_code == ML_ERROR_GRACEFUL_TERMINATION) {
        emit_event("closed");
    } else if (error_code == ML_ERROR_NO_VIDEO_TRAFFIC) {
        emit_event("network_error", "未收到主机视频流（UDP 媒体端口可能被防火墙拦截或直连中断）。");
    } else if (error_code == ML_ERROR_NO_VIDEO_FRAME) {
        emit_event("network_error", "视频帧接收不完整，当前网络丢包较高。");
    } else {
        emit_event("error", "远程桌面连接已中断（错误码 " + std::to_string(error_code) + "）。");
    }
    if (g_app && g_app->hwnd) {
        PostMessageW(g_app->hwnd, WM_APP_STREAM_ENDED, 0, 0);
    }
}

void cl_log_message(const char*, ...) {}
void cl_set_hdr_mode(bool) {}

// ---- Window & input helpers ----
char current_modifiers() {
    char m = 0;
    if (GetKeyState(VK_SHIFT) & 0x8000) m |= MODIFIER_SHIFT;
    if (GetKeyState(VK_CONTROL) & 0x8000) m |= MODIFIER_CTRL;
    if (GetKeyState(VK_MENU) & 0x8000) m |= MODIFIER_ALT;
    const bool hooked_win =
        g_app && (g_app->hooked_keys.count(static_cast<short>(0x8000 | VK_LWIN)) > 0 ||
                  g_app->hooked_keys.count(static_cast<short>(0x8000 | VK_RWIN)) > 0);
    if (hooked_win || (GetKeyState(VK_LWIN) & 0x8000) || (GetKeyState(VK_RWIN) & 0x8000)) {
        m |= MODIFIER_META;
    }
    return m;
}

char async_modifiers(DWORD vk, bool down, bool alt_down) {
    char m = 0;
    if (GetAsyncKeyState(VK_SHIFT) & 0x8000) m |= MODIFIER_SHIFT;
    if (GetAsyncKeyState(VK_CONTROL) & 0x8000) m |= MODIFIER_CTRL;
    if (alt_down || (GetAsyncKeyState(VK_MENU) & 0x8000)) m |= MODIFIER_ALT;
    const bool lwin = (vk == VK_LWIN) ? down : ((GetAsyncKeyState(VK_LWIN) & 0x8000) != 0);
    const bool rwin = (vk == VK_RWIN) ? down : ((GetAsyncKeyState(VK_RWIN) & 0x8000) != 0);
    if (lwin || rwin) m |= MODIFIER_META;
    return m;
}

void update_window_title(PlayerApp* app) {
    if (!app || !app->hwnd) return;
    std::string title = "FlashLink · " + app->cfg.host_name + "（" + app->cfg.route_label + "）";
    if (app->relative_mouse) {
        title += " · 游戏相对鼠标 [Ctrl+Alt+Shift+M 切换 / Z 释放]";
    } else {
        title += " · Alt+Enter 全屏 · Ctrl+Alt+Shift+M 相对鼠标";
    }
    if (!app->capture_system_keys) {
        title += " · 系统键未透传 [Ctrl+Alt+Shift+K 开启]";
    }
    SetWindowTextW(app->hwnd, utf8_to_wide(title).c_str());
}

void set_relative_mouse(PlayerApp* app, bool enable) {
    if (!app || !app->hwnd || app->relative_mouse == enable) return;
    app->relative_mouse = enable;
    if (enable) {
        RECT rc{};
        GetClientRect(app->hwnd, &rc);
        MapWindowPoints(app->hwnd, nullptr, reinterpret_cast<POINT*>(&rc), 2);
        ClipCursor(&rc);
        while (ShowCursor(FALSE) >= 0) {}
    } else {
        ClipCursor(nullptr);
        while (ShowCursor(TRUE) < 0) {}
    }
    update_window_title(app);
}

void toggle_fullscreen(PlayerApp* app) {
    if (!app || !app->hwnd) return;
    DWORD style = static_cast<DWORD>(GetWindowLongPtrW(app->hwnd, GWL_STYLE));
    if (!app->fullscreen) {
        MONITORINFO mi{sizeof(mi)};
        if (GetWindowPlacement(app->hwnd, &app->saved_placement) &&
            GetMonitorInfoW(MonitorFromWindow(app->hwnd, MONITOR_DEFAULTTOPRIMARY), &mi)) {
            SetWindowLongPtrW(app->hwnd, GWL_STYLE, style & ~WS_OVERLAPPEDWINDOW);
            SetWindowPos(app->hwnd, HWND_TOP,
                         mi.rcMonitor.left, mi.rcMonitor.top,
                         mi.rcMonitor.right - mi.rcMonitor.left,
                         mi.rcMonitor.bottom - mi.rcMonitor.top,
                         SWP_NOOWNERZORDER | SWP_FRAMECHANGED);
            app->fullscreen = true;
        }
    } else {
        SetWindowLongPtrW(app->hwnd, GWL_STYLE, style | WS_OVERLAPPEDWINDOW);
        SetWindowPlacement(app->hwnd, &app->saved_placement);
        SetWindowPos(app->hwnd, nullptr, 0, 0, 0, 0,
                     SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOOWNERZORDER | SWP_FRAMECHANGED);
        app->fullscreen = false;
    }
    if (app->relative_mouse) {
        RECT rc{};
        GetClientRect(app->hwnd, &rc);
        MapWindowPoints(app->hwnd, nullptr, reinterpret_cast<POINT*>(&rc), 2);
        ClipCursor(&rc);
    }
}

short map_win32_vk(WPARAM vk, LPARAM lparam) {
    const UINT scancode = (static_cast<UINT>(lparam) >> 16) & 0xFF;
    const bool extended = (lparam & (1 << 24)) != 0;
    if (vk == VK_SHIFT) {
        vk = MapVirtualKeyW(scancode, MAPVK_VSC_TO_VK_EX);
    } else if (vk == VK_CONTROL) {
        vk = extended ? VK_RCONTROL : VK_LCONTROL;
    } else if (vk == VK_MENU) {
        vk = extended ? VK_RMENU : VK_LMENU;
    }
    return static_cast<short>(0x8000 | (vk & 0xFF));
}

void release_mouse_buttons(PlayerApp* app) {
    const bool streaming = app->streaming.load(std::memory_order_acquire);
    for (int button : app->pressed_buttons) {
        if (streaming) {
            LiSendMouseButtonEvent(BUTTON_ACTION_RELEASE, button);
        }
    }
    app->pressed_buttons.clear();
}

void release_input(PlayerApp* app) {
    const bool streaming = app->streaming.load(std::memory_order_acquire);
    for (short key : app->pressed_keys) {
        if (streaming) {
            LiSendKeyboardEvent2(key, KEY_ACTION_UP, 0, 0);
        }
    }
    app->pressed_keys.clear();
    app->hooked_keys.clear();
    release_mouse_buttons(app);
    if (GetCapture() == app->hwnd) ReleaseCapture();
}

LRESULT CALLBACK low_level_keyboard_proc(int nCode, WPARAM wParam, LPARAM lParam) {
    if (nCode != HC_ACTION || !g_app || !g_app->hwnd || !g_app->capture_system_keys ||
        !g_app->streaming.load(std::memory_order_acquire) ||
        g_app->closing.load(std::memory_order_acquire) ||
        GetForegroundWindow() != g_app->hwnd) {
        return CallNextHookEx(nullptr, nCode, wParam, lParam);
    }

    const auto* kbd = reinterpret_cast<const KBDLLHOOKSTRUCT*>(lParam);
    if (!kbd || (kbd->flags & LLKHF_INJECTED) != 0) {
        return CallNextHookEx(nullptr, nCode, wParam, lParam);
    }

    const bool down = (wParam == WM_KEYDOWN || wParam == WM_SYSKEYDOWN);
    const bool up = (wParam == WM_KEYUP || wParam == WM_SYSKEYUP);
    if (!down && !up) {
        return CallNextHookEx(nullptr, nCode, wParam, lParam);
    }

    const DWORD vk = kbd->vkCode;
    const bool ctrl = (GetAsyncKeyState(VK_CONTROL) & 0x8000) != 0;
    const bool alt = ((kbd->flags & LLKHF_ALTDOWN) != 0) ||
                     ((GetAsyncKeyState(VK_MENU) & 0x8000) != 0);
    const bool shift = (GetAsyncKeyState(VK_SHIFT) & 0x8000) != 0;

    // Never swallow local FlashLink control hotkeys.
    if ((alt && !ctrl && !shift && vk == VK_RETURN) ||
        (ctrl && alt && shift &&
         (vk == 'F' || vk == 'M' || vk == 'Z' || vk == 'Q' || vk == 'K'))) {
        return CallNextHookEx(nullptr, nCode, wParam, lParam);
    }

    const short mapped = static_cast<short>(0x8000 | (vk & 0xFF));
    const bool is_system_combo =
        vk == VK_LWIN || vk == VK_RWIN || vk == VK_SNAPSHOT ||
        (alt && (vk == VK_TAB || vk == VK_ESCAPE || vk == VK_SPACE || vk == VK_F4)) ||
        (ctrl && vk == VK_ESCAPE);

    if (down && is_system_combo) {
        g_app->hooked_keys.insert(mapped);
        g_app->pressed_keys.insert(mapped);
        LiSendKeyboardEvent2(mapped, KEY_ACTION_DOWN, async_modifiers(vk, true, alt), 0);
        return 1;
    }
    if (up && (g_app->hooked_keys.erase(mapped) > 0 || is_system_combo)) {
        if (g_app->pressed_keys.erase(mapped) > 0) {
            LiSendKeyboardEvent2(mapped, KEY_ACTION_UP, async_modifiers(vk, false, alt), 0);
        }
        return 1;
    }

    return CallNextHookEx(nullptr, nCode, wParam, lParam);
}

LRESULT CALLBACK window_proc(HWND hwnd, UINT msg, WPARAM wparam, LPARAM lparam) {
    PlayerApp* app = g_app;
    switch (msg) {
        case WM_SIZE:
            if (app && wparam != SIZE_MINIMIZED) {
                app->video.resize(LOWORD(lparam), HIWORD(lparam));
                if (app->relative_mouse) {
                    RECT rc{};
                    GetClientRect(hwnd, &rc);
                    MapWindowPoints(hwnd, nullptr, reinterpret_cast<POINT*>(&rc), 2);
                    ClipCursor(&rc);
                }
            }
            return 0;
        case WM_CAPTURECHANGED:
            if (app) release_mouse_buttons(app);
            return 0;
        case WM_KILLFOCUS:
            if (app) release_input(app);
            if (app && app->relative_mouse) {
                set_relative_mouse(app, false);
            }
            return 0;
        case WM_KEYDOWN:
        case WM_SYSKEYDOWN: {
            if (!app) break;
            const bool ctrl = (GetKeyState(VK_CONTROL) & 0x8000) != 0;
            const bool alt = (GetKeyState(VK_MENU) & 0x8000) != 0;
            const bool shift = (GetKeyState(VK_SHIFT) & 0x8000) != 0;
            if ((alt && !ctrl && !shift && wparam == VK_RETURN) ||
                (ctrl && alt && shift && wparam == 'F')) {
                toggle_fullscreen(app);
                return 0;
            }
            if (ctrl && alt && shift && wparam == 'M') {
                set_relative_mouse(app, !app->relative_mouse);
                return 0;
            }
            if (ctrl && alt && shift && wparam == 'Z') {
                set_relative_mouse(app, false);
                return 0;
            }
            if (ctrl && alt && shift && wparam == 'K') {
                app->capture_system_keys = !app->capture_system_keys;
                update_window_title(app);
                return 0;
            }
            if (ctrl && alt && shift && wparam == 'Q') {
                SendMessageW(hwnd, WM_CLOSE, 0, 0);
                return 0;
            }
            if (app->streaming.load(std::memory_order_acquire)) {
                const short key = map_win32_vk(wparam, lparam);
                app->pressed_keys.insert(key);
                LiSendKeyboardEvent2(key, KEY_ACTION_DOWN,
                                     current_modifiers(), 0);
            }
            return 0;
        }
        case WM_KEYUP:
        case WM_SYSKEYUP:
            if (app && app->streaming.load(std::memory_order_acquire)) {
                const short key = map_win32_vk(wparam, lparam);
                if (app->pressed_keys.erase(key)) {
                    LiSendKeyboardEvent2(key, KEY_ACTION_UP, current_modifiers(), 0);
                }
            }
            return 0;
        case WM_MOUSEMOVE:
            if (app && app->streaming.load(std::memory_order_acquire) && !app->relative_mouse) {
                const int mx = GET_X_LPARAM(lparam);
                const int my = GET_Y_LPARAM(lparam);
                const VideoRect vr = app->video.current_video_rect();
                int rx = mx - vr.left;
                int ry = my - vr.top;
                rx = std::max(0, std::min(vr.width, rx));
                ry = std::max(0, std::min(vr.height, ry));
                LiSendMousePositionEvent(static_cast<short>(rx), static_cast<short>(ry),
                                         static_cast<short>(vr.width), static_cast<short>(vr.height));
            }
            return 0;
        case WM_INPUT:
            if (app && app->streaming.load(std::memory_order_acquire) && app->relative_mouse) {
                UINT size = 0;
                GetRawInputData(reinterpret_cast<HRAWINPUT>(lparam), RID_INPUT, nullptr, &size,
                                sizeof(RAWINPUTHEADER));
                if (size > 0 && size <= 1024) {
                    BYTE buf[1024];
                    if (GetRawInputData(reinterpret_cast<HRAWINPUT>(lparam), RID_INPUT, buf, &size,
                                        sizeof(RAWINPUTHEADER)) == size) {
                        const auto* raw = reinterpret_cast<const RAWINPUT*>(buf);
                        if (raw->header.dwType == RIM_TYPEMOUSE &&
                            !(raw->data.mouse.usFlags & MOUSE_MOVE_ABSOLUTE)) {
                            const short dx = static_cast<short>(raw->data.mouse.lLastX);
                            const short dy = static_cast<short>(raw->data.mouse.lLastY);
                            if (dx != 0 || dy != 0) {
                                LiSendMouseMoveEvent(dx, dy);
                            }
                        }
                    }
                }
            }
            return 0;
        case WM_LBUTTONDOWN: case WM_LBUTTONUP:
        case WM_RBUTTONDOWN: case WM_RBUTTONUP:
        case WM_MBUTTONDOWN: case WM_MBUTTONUP:
        case WM_XBUTTONDOWN: case WM_XBUTTONUP: {
            if (!app || !app->streaming.load(std::memory_order_acquire)) break;
            int button;
            switch (msg) {
                case WM_LBUTTONDOWN: case WM_LBUTTONUP: button = BUTTON_LEFT; break;
                case WM_RBUTTONDOWN: case WM_RBUTTONUP: button = BUTTON_RIGHT; break;
                case WM_MBUTTONDOWN: case WM_MBUTTONUP: button = BUTTON_MIDDLE; break;
                default: button = GET_XBUTTON_WPARAM(wparam) == XBUTTON1 ? BUTTON_X1 : BUTTON_X2;
            }
            const bool down = msg == WM_LBUTTONDOWN || msg == WM_RBUTTONDOWN ||
                              msg == WM_MBUTTONDOWN || msg == WM_XBUTTONDOWN;
            if (down) {
                SetCapture(hwnd);
                app->pressed_buttons.insert(button);
                LiSendMouseButtonEvent(BUTTON_ACTION_PRESS, button);
            } else if (app->pressed_buttons.erase(button)) {
                LiSendMouseButtonEvent(BUTTON_ACTION_RELEASE, button);
                if (app->pressed_buttons.empty() && GetCapture() == hwnd) ReleaseCapture();
            }
            return msg == WM_XBUTTONDOWN || msg == WM_XBUTTONUP ? TRUE : 0;
        }
        case WM_MOUSEWHEEL:
            if (app && app->streaming.load(std::memory_order_acquire)) {
                LiSendHighResScrollEvent(GET_WHEEL_DELTA_WPARAM(wparam));
            }
            return 0;
        case WM_MOUSEHWHEEL:
            if (app && app->streaming.load(std::memory_order_acquire)) {
                LiSendHighResHScrollEvent(GET_WHEEL_DELTA_WPARAM(wparam));
            }
            return 0;
        case WM_CLOSE:
        case WM_APP_STREAM_ENDED:
            if (app && !app->closing.exchange(true)) {
                if (msg == WM_CLOSE) emit_event("user_closed");
                release_input(app);
                set_relative_mouse(app, false);
                ShowWindow(hwnd, SW_HIDE);
                LiInterruptConnection();
                SetEvent(app->close_event);
            }
            return 0;
        case WM_APP_PLAYER_STOPPED:
            DestroyWindow(hwnd);
            return 0;
        case WM_DESTROY:
            if (app) release_input(app);
            if (app) {
                set_relative_mouse(app, false);
                app->closing.store(true, std::memory_order_release);
                SetEvent(app->close_event);
            }
            PostQuitMessage(0);
            return 0;
        default:
            break;
    }
    return DefWindowProcW(hwnd, msg, wparam, lparam);
}

struct ComStaGuard {
    bool ok = false;
    ComStaGuard() : ok(SUCCEEDED(CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED))) {}
    ~ComStaGuard() {
        if (ok) {
            CoUninitialize();
        }
    }
};

struct MtaUsageGuard {
    CO_MTA_USAGE_COOKIE cookie = nullptr;
    MtaUsageGuard() {
        CoIncrementMTAUsage(&cookie);
    }
    ~MtaUsageGuard() {
        if (cookie) {
            CoDecrementMTAUsage(cookie);
        }
    }
};

} // namespace

int WINAPI wWinMain(HINSTANCE hinstance, HINSTANCE, PWSTR, int) {
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    ComStaGuard com_sta;
    // Keep the process-wide COM MTA alive across net_thread exit, Moonlight's
    // audio/video worker threads (WASAPI + Media Foundation), and final teardown.
    MtaUsageGuard mta_usage;

    std::string line;
    if (!std::getline(std::cin, line) || line.empty()) {
        emit_event("error", "未收到播放器启动参数。");
        return 1;
    }

    auto app = std::make_unique<PlayerApp>();
    g_app = app.get();

    extract_json_string(line, "address", app->cfg.address);
    extract_json_string(line, "rtsp_url", app->cfg.rtsp_url);
    extract_json_string(line, "app_version", app->cfg.app_version);
    extract_json_string(line, "gfe_version", app->cfg.gfe_version);
    extract_json_string(line, "aes_key_hex", app->cfg.aes_key_hex);
    extract_json_string(line, "host_name", app->cfg.host_name);
    extract_json_string(line, "route_label", app->cfg.route_label);
    int64_t tmp = 0;
    if (extract_json_i64(line, "port_offset", tmp)) app->cfg.port_offset = static_cast<int>(tmp);
    if (extract_json_i64(line, "server_codec_mode_support", tmp))
        app->cfg.server_codec_mode_support = static_cast<int>(tmp);
    if (extract_json_i64(line, "width", tmp) && tmp > 0) app->cfg.width = static_cast<int>(tmp);
    if (extract_json_i64(line, "height", tmp) && tmp > 0) app->cfg.height = static_cast<int>(tmp);
    if (extract_json_i64(line, "fps", tmp) && tmp > 0) app->cfg.fps = static_cast<int>(tmp);
    if (extract_json_i64(line, "bitrate_kbps", tmp) && tmp > 0)
        app->cfg.bitrate_kbps = static_cast<int>(tmp);
    if (extract_json_i64(line, "aes_iv_u32", tmp))
        app->cfg.aes_iv_u32 = static_cast<uint32_t>(tmp);
    extract_json_bool(line, "capture_system_keys", app->cfg.capture_system_keys);
    app->capture_system_keys = app->cfg.capture_system_keys;

    if (app->cfg.address.empty() || app->cfg.aes_key_hex.size() != 32) {
        emit_event("error", "播放器启动配置不完整。");
        return 1;
    }

    WNDCLASSEXW wc{};
    wc.cbSize = sizeof(wc);
    wc.lpfnWndProc = window_proc;
    wc.hInstance = hinstance;
    wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    wc.hbrBackground = CreateSolidBrush(RGB(12, 12, 18));
    wc.lpszClassName = L"FlashLinkStreamWindow";
    RegisterClassExW(&wc);

    app->close_event = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    if (!app->close_event) {
        emit_event("error", "无法创建播放器停止事件。");
        return 1;
    }
    RECT wr{0, 0, 1280, 720};
    AdjustWindowRect(&wr, WS_OVERLAPPEDWINDOW, FALSE);
    app->hwnd = CreateWindowExW(
        0, wc.lpszClassName, L"FlashLink", WS_OVERLAPPEDWINDOW | WS_VISIBLE,
        CW_USEDEFAULT, CW_USEDEFAULT, wr.right - wr.left, wr.bottom - wr.top,
        nullptr, nullptr, hinstance, nullptr);
    if (!app->hwnd) {
        CloseHandle(app->close_event);
        emit_event("error", "无法创建远程桌面播放窗口。");
        return 1;
    }
    update_window_title(app.get());

    RAWINPUTDEVICE rid{};
    rid.usUsagePage = 0x01;
    rid.usUsage = 0x02; // Mouse
    rid.dwFlags = 0;
    rid.hwndTarget = app->hwnd;
    RegisterRawInputDevices(&rid, 1, sizeof(rid));

    const std::string shifted_rtsp = rewrite_rtsp_port(app->cfg.rtsp_url, app->cfg.port_offset);

    auto start_connection = [&]() -> int {
        const int supported_formats = D3D11VideoRenderer::probe_supported_video_formats();
        if (supported_formats == 0) {
            emit_event("error", "本机缺少可用的 H.264 / HEVC 视频解码器，无法播放远程桌面。");
            return -1;
        }

        SERVER_INFORMATION server_info;
        LiInitializeServerInformation(&server_info);
        server_info.address = app->cfg.address.c_str();
        server_info.serverInfoAppVersion = app->cfg.app_version.c_str();
        server_info.serverInfoGfeVersion = app->cfg.gfe_version.c_str();
        server_info.rtspSessionUrl = shifted_rtsp.c_str();
        server_info.serverCodecModeSupport = app->cfg.server_codec_mode_support;

        STREAM_CONFIGURATION stream_cfg;
        LiInitializeStreamConfiguration(&stream_cfg);
        stream_cfg.width = app->cfg.width;
        stream_cfg.height = app->cfg.height;
        stream_cfg.fps = app->cfg.fps;
        stream_cfg.bitrate = app->cfg.bitrate_kbps;
        stream_cfg.packetSize = (app->cfg.address == "127.0.0.1") ? 1024 : 1392;
        stream_cfg.streamingRemotely =
            (app->cfg.address == "127.0.0.1") ? STREAM_CFG_REMOTE : STREAM_CFG_AUTO;
        stream_cfg.audioConfiguration = AUDIO_CONFIGURATION_STEREO;
        stream_cfg.supportedVideoFormats = supported_formats;
        stream_cfg.colorSpace = COLORSPACE_REC_709;
        stream_cfg.colorRange = COLOR_RANGE_LIMITED;
        stream_cfg.encryptionFlags = ENCFLG_ALL;
        decode_hex16(app->cfg.aes_key_hex, stream_cfg.remoteInputAesKey);
        std::memset(stream_cfg.remoteInputAesIv, 0, sizeof(stream_cfg.remoteInputAesIv));
        const uint32_t iv = app->cfg.aes_iv_u32;
        stream_cfg.remoteInputAesIv[0] = static_cast<char>((iv >> 24) & 0xFF);
        stream_cfg.remoteInputAesIv[1] = static_cast<char>((iv >> 16) & 0xFF);
        stream_cfg.remoteInputAesIv[2] = static_cast<char>((iv >> 8) & 0xFF);
        stream_cfg.remoteInputAesIv[3] = static_cast<char>(iv & 0xFF);

        CONNECTION_LISTENER_CALLBACKS cl;
        LiInitializeConnectionCallbacks(&cl);
        cl.stageStarting = cl_stage_starting;
        cl.stageComplete = cl_stage_complete;
        cl.stageFailed = cl_stage_failed;
        cl.connectionStarted = cl_connection_started;
        cl.connectionTerminated = cl_connection_terminated;
        cl.logMessage = cl_log_message;
        cl.setHdrMode = cl_set_hdr_mode;

        DECODER_RENDERER_CALLBACKS dr;
        LiInitializeVideoCallbacks(&dr);
        dr.setup = dr_setup;
        dr.start = dr_start;
        dr.stop = dr_stop;
        dr.cleanup = dr_cleanup;
        dr.submitDecodeUnit = dr_submit_decode_unit;
        dr.capabilities = CAPABILITY_DIRECT_SUBMIT;

        AUDIO_RENDERER_CALLBACKS ar;
        LiInitializeAudioCallbacks(&ar);
        ar.init = ar_init;
        ar.start = ar_start;
        ar.stop = ar_stop;
        ar.cleanup = ar_cleanup;
        ar.decodeAndPlaySample = ar_decode_and_play;
        ar.capabilities = CAPABILITY_DIRECT_SUBMIT | CAPABILITY_SUPPORTS_ARBITRARY_AUDIO_DURATION;

        LiSetPortOffset(app->cfg.port_offset);
        return LiStartConnection(&server_info, &stream_cfg, &cl, &dr, &ar, nullptr, 0, nullptr, 0);
    };

    std::thread net_thread([&] {
        const HRESULT co_hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
        if (!app->closing.load() && start_connection() == 0) {
            WaitForSingleObject(app->close_event, INFINITE);
            LiStopConnection();
        }
        // DXGI can synchronously message hwnd during teardown. Keep the UI pumping
        // until the worker has released every swap-chain reference.
        app->video.shutdown();
        app->audio.cleanup();
        if (SUCCEEDED(co_hr)) {
            CoUninitialize();
        }
        PostMessageW(app->hwnd, WM_APP_PLAYER_STOPPED, 0, 0);
    });

    HHOOK keyboard_hook =
        SetWindowsHookExW(WH_KEYBOARD_LL, low_level_keyboard_proc, hinstance, 0);

    MSG msg{};
    while (GetMessageW(&msg, nullptr, 0, 0) > 0) {
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }

    if (keyboard_hook) {
        UnhookWindowsHookEx(keyboard_hook);
    }

    SetEvent(app->close_event);
    net_thread.join();
    CloseHandle(app->close_event);
    g_app = nullptr;
    return 0;
}
