#pragma once

#include <windows.h>
#include <shobjidl.h>
#include <wrl/client.h>
#include <cwchar>

// Call from an initialized COM apartment (STA in Flutter, MTA in the service).
// Return the primary monitor's image (1) or its COLORREF (2). A failed lookup
// is distinct from a successfully queried monitor with a solid background.
inline int ReadPrimaryWallpaper(wchar_t* path, DWORD capacity, DWORD* color) {
    Microsoft::WRL::ComPtr<IDesktopWallpaper> desktop;
    if (FAILED(CoCreateInstance(CLSID_DesktopWallpaper, nullptr,
            CLSCTX_ALL, IID_PPV_ARGS(&desktop)))) return 0;
    UINT count = 0;
    if (FAILED(desktop->GetMonitorDevicePathCount(&count))) return 0;
    for (UINT i = 0; i < count; ++i) {
        PWSTR id = nullptr;
        if (FAILED(desktop->GetMonitorDevicePathAt(i, &id))) continue;
        RECT bounds{};
        // The primary monitor starts at the desktop origin regardless of DPI
        // virtualization. Reject empty rectangles for detached monitors.
        bool primary = desktop->GetMonitorRECT(id, &bounds) == S_OK &&
            bounds.left == 0 && bounds.top == 0 && bounds.right > 0 && bounds.bottom > 0;
        PWSTR image = nullptr;
        HRESULT result = primary ? desktop->GetWallpaper(id, &image) : E_FAIL;
        CoTaskMemFree(id);
        if (result != S_OK) { CoTaskMemFree(image); continue; }
        int kind = 0;
        if (!image || !*image) {
            if (SUCCEEDED(desktop->GetBackgroundColor(color))) kind = 2;
        } else if (wcslen(image) < capacity) {
            wcscpy_s(path, capacity, image);
            kind = 1;
        }
        CoTaskMemFree(image);
        return kind;
    }
    return 0;
}
