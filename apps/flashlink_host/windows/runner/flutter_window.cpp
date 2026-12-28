#include "flutter_window.h"

#include <flutter/standard_method_codec.h>
#include <windows.h>
#include <shobjidl.h>
#include <wrl/client.h>
#include "utils.h"
#include "../../../../crates/host-windows/src/wallpaper/primary_monitor.h"

#include <optional>
#include <string>
#include <utility>
#include <vector>

#include "flutter/generated_plugin_registrant.h"

namespace {
// Resolve the signed-in user's static wallpaper only. Never capture the
// desktop, follow a UNC path, or download an offline cloud placeholder.
std::string LocalWallpaper() {
  std::vector<wchar_t> path(32768);
  DWORD color = 0;
  if (ReadPrimaryWallpaper(path.data(), static_cast<DWORD>(path.size()),
                           &color) != 1 ||
      !((path[0] >= L'A' && path[0] <= L'Z') ||
        (path[0] >= L'a' && path[0] <= L'z')) ||
      path[1] != L':' || path[2] != L'\\') {
    return {};
  }
  const wchar_t root[] = {path[0], L':', L'\\', 0};
  WIN32_FILE_ATTRIBUTE_DATA info{};
  if (GetDriveTypeW(root) != DRIVE_FIXED ||
      !GetFileAttributesExW(path.data(), GetFileExInfoStandard, &info) ||
      (info.dwFileAttributes & (FILE_ATTRIBUTE_OFFLINE | FILE_ATTRIBUTE_DIRECTORY |
                                FILE_ATTRIBUTE_REPARSE_POINT)) ||
      info.nFileSizeHigh || info.nFileSizeLow > 64 * 1024 * 1024) {
    return {};
  }
  return Utf8FromUtf16(path.data());
}
}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary
  // surface creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    if (!GetEnvironmentVariableW(L"FLASHLINK_TRAY", nullptr, 0)) {
      this->Show();
    } else {
      NotifyVisibility(false);
    }
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. In that case the callback won't fire, so force a frame to
  // guarantee it does.
  flutter_controller_->ForceRedraw();

  RegisterWindowChannel();
  return true;
}

void FlutterWindow::OnDestroy() {
  window_channel_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

void FlutterWindow::RegisterWindowChannel() {
  window_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "flashlink/window",
          &flutter::StandardMethodCodec::GetInstance());
  window_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<
                 flutter::MethodResult<flutter::EncodableValue>> result) {
        const std::string& method = call.method_name();
        if (method == "primaryWallpaper") {
          result->Success(flutter::EncodableValue(LocalWallpaper()));
          return;
        } else if (method == "chooseDirectory") {
          Microsoft::WRL::ComPtr<IFileOpenDialog> dialog;
          Microsoft::WRL::ComPtr<IShellItem> item;
          PWSTR selected = nullptr;
          if (SUCCEEDED(CoCreateInstance(CLSID_FileOpenDialog, nullptr,
                                         CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&dialog))) &&
              SUCCEEDED(dialog->SetOptions(FOS_PICKFOLDERS | FOS_FORCEFILESYSTEM |
                                           FOS_PATHMUSTEXIST | FOS_NOCHANGEDIR)) &&
              SUCCEEDED(dialog->Show(GetHandle())) &&
              SUCCEEDED(dialog->GetResult(&item)) &&
              SUCCEEDED(item->GetDisplayName(SIGDN_FILESYSPATH, &selected))) {
            result->Success(flutter::EncodableValue(Utf8FromUtf16(selected)));
            CoTaskMemFree(selected);
          } else {
            result->Success();
          }
          return;
        } else if (method == "setupBusy") {
          if (call.arguments() && std::holds_alternative<bool>(*call.arguments())) {
            setup_busy_ = std::get<bool>(*call.arguments());
          }
        } else if (method == "show") {
          ::ShowWindow(GetHandle(), SW_RESTORE);
          ::SetForegroundWindow(GetHandle());
          NotifyVisibility(true);
        } else if (method == "hide") {
          ::ShowWindow(GetHandle(), SW_HIDE);
          NotifyVisibility(false);
        } else if (method == "quit") {
          quitting_ = true;
          PostMessage(GetHandle(), WM_CLOSE, 0, 0);
        } else {
          result->NotImplemented();
          return;
        }
        result->Success();
      });
}

void FlutterWindow::NotifyVisibility(bool visible) {
  if (window_channel_) {
    window_channel_->InvokeMethod(
        "visibilityChanged",
        std::make_unique<flutter::EncodableValue>(visible));
  }
}

LRESULT FlutterWindow::MessageHandler(HWND hwnd,
                                      UINT const message,
                                      WPARAM const wparam,
                                      LPARAM const lparam) noexcept {
  // Windows ends a session with these two messages, not with WM_CLOSE. Never veto them.
  // Windows can still cancel a queried shutdown, so the window only stops hiding itself
  // to the host tray once WM_ENDSESSION confirms this app is closing.
  if (message == WM_QUERYENDSESSION) {
    return TRUE;
  }
  if (message == WM_ENDSESSION) {
    // Restart Manager also closes a single app to replace its files, then sends WM_CLOSE.
    // Exiting normally keeps the installer from timing out or killing this process while
    // it still holds the files being replaced.
    if (wparam) {
      quitting_ = true;
    }
    return 0;
  }

  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_SETTINGCHANGE:
    case WM_DISPLAYCHANGE:
    case WM_THEMECHANGED:
      if (window_channel_ &&
          (message != WM_SETTINGCHANGE || wparam == SPI_SETDESKWALLPAPER)) {
        window_channel_->InvokeMethod("wallpaperChanged", nullptr);
      }
      break;

    case WM_FONTCHANGE:
      if (flutter_controller_) {
        flutter_controller_->engine()->ReloadSystemFonts();
      }
      break;

    case WM_CLOSE:
      if (!quitting_ && GetEnvironmentVariableW(L"FLASHLINK_SETUP", nullptr, 0)) {
        if (setup_busy_) return 0;
        quitting_ = true;
      }
      // Closing the window hides it to the host tray. The Dart UI reports the
      // visibility change and the host decides when to really exit via the
      // "quit" method.
      if (!quitting_) {
        ::ShowWindow(GetHandle(), SW_HIDE);
        NotifyVisibility(false);
        return 0;
      }
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
