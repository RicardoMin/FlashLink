//! The phone explicitly requests one shortcut. Only receive ordinary key messages
//! while this visible, non-modal recording strip has keyboard focus.
use std::{
    cell::Cell,
    ptr,
    sync::{
        atomic::{AtomicBool, Ordering},
        mpsc::Sender,
        Arc, OnceLock,
    },
};
use windows_sys::{
    core::w,
    Win32::{
        Foundation::{HWND, LPARAM, LRESULT, RECT, WPARAM},
        Graphics::Gdi::*,
        System::LibraryLoader::GetModuleHandleW,
        UI::{
            Input::KeyboardAndMouse::{GetFocus, SetActiveWindow, SetFocus},
            WindowsAndMessaging::*,
        },
    },
};

const WIDTH: i32 = 150;
const HEIGHT: i32 = 40;

// Keep the allowlist aligned with FlashLinkCustomKeys.catalog(). There
// is no WM_CHAR/Unicode translation, including for the OEM punctuation keys.
fn supported(vk: u8) -> bool {
    matches!(vk, b'A'..=b'Z' | b'0'..=b'9' | 0x60..=0x6b | 0x6d..=0x7b
        | 0x08 | 0x09 | 0x0c | 0x0d | 0x13 | 0x14 | 0x1b | 0x20..=0x28
        | 0x2c..=0x2e | 0x5d | 0x90 | 0x91 | 0xba..=0xc0 | 0xdb..=0xde)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Phase {
    Waiting,
    Listening(u8),
    Unsupported,
    Complete(u8, u8),
}

impl Phase {
    fn key(self, vk: u8, down: bool, repeat: bool) -> Self {
        if self == Self::Unsupported && down && !repeat {
            return Self::Listening(0).key(vk, down, repeat);
        }
        let Self::Listening(held) = self else {
            return self;
        };
        let bit = match vk {
            0x10 | 0xa0 | 0xa1 => 1,
            0x11 | 0xa2 | 0xa3 => 2,
            0x12 | 0xa4 | 0xa5 => 4,
            0x5b | 0x5c => 8,
            _ => 0,
        };
        match (down, repeat) {
            (false, _) if held & bit != 0 => Self::Complete(0, held),
            (true, false) if bit != 0 => Self::Listening(held | bit),
            (true, false) if supported(vk) => Self::Complete(vk, held),
            (true, false) => Self::Unsupported,
            _ => self,
        }
    }

    fn selected(self) -> Option<(u8, u8)> {
        match self {
            Self::Complete(vk, modifiers) => Some((vk, modifiers)),
            _ => None,
        }
    }
}

struct Request {
    cancel: Arc<AtomicBool>,
    output: Sender<Option<(u8, u8)>>,
    phase: Cell<Phase>,
    dpi: i32,
}

impl Request {
    fn new(cancel: Arc<AtomicBool>, dpi: i32, output: Sender<Option<(u8, u8)>>) -> Self {
        Self {
            cancel,
            dpi,
            output,
            phase: Cell::new(Phase::Waiting),
        }
    }

    fn cancelled(&self) -> bool {
        self.cancel.load(Ordering::Acquire)
    }

    fn key(&self, vk: u8, down: bool, repeat: bool) -> bool {
        let phase = self.phase.get();
        if self.cancelled() || phase.selected().is_some() {
            return false;
        }
        let next = phase.key(vk, down, repeat);
        if next == phase {
            return false;
        }
        self.phase.set(next);
        if let Some(shortcut) = next.selected() {
            // Freeze the first chord. Only the phone can accept or discard it.
            let _ = self.output.send(Some(shortcut));
        }
        true
    }

    fn px(&self, n: i32) -> i32 {
        (n * self.dpi + 48) / 96
    }

    unsafe fn paint(&self, dc: HDC) {
        // FlashLink's over-video palette. GDI expects COLORREF (BGR).
        let p = |n| self.px(n);
        let saved = SaveDC(dc);
        SelectObject(dc, GetStockObject(DC_BRUSH));
        SelectObject(dc, GetStockObject(NULL_PEN));
        SetDCBrushColor(dc, 0x1f1b1b);
        Rectangle(dc, 0, 0, p(WIDTH) + 1, p(HEIGHT) + 1);
        SetDCBrushColor(dc, 0x362e39);
        Ellipse(dc, p(13), p(11), p(31), p(29));
        SetDCBrushColor(dc, 0xc3a2f2);
        Ellipse(dc, p(18), p(16), p(26), p(24));

        let prompt = match self.phase.get() {
            Phase::Waiting | Phase::Listening(_) => "正在录制按键",
            Phase::Unsupported => "请换一个按键",
            Phase::Complete(..) => "等待手机确认",
        };
        let face = font(p(15), FW_SEMIBOLD);
        let old = SelectObject(dc, face);
        SetBkMode(dc, TRANSPARENT as i32);
        SetTextColor(dc, 0xf8f5f4);
        let mut bounds = RECT {
            left: p(35),
            top: 0,
            right: p(WIDTH - 11),
            bottom: p(HEIGHT),
        };
        DrawTextW(
            dc,
            wide(prompt).as_ptr(),
            -1,
            &mut bounds,
            DT_VCENTER | DT_SINGLELINE | DT_CENTER,
        );
        SelectObject(dc, old);
        DeleteObject(face);
        RestoreDC(dc, saved);
    }
}

fn wide(text: &str) -> Vec<u16> {
    text.encode_utf16().chain([0]).collect()
}

unsafe fn has_focus(hwnd: HWND) -> bool {
    IsWindowVisible(hwnd) != 0 && GetForegroundWindow() == hwnd && GetFocus() == hwnd
}

unsafe extern "system" fn wndproc(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    // The dedicated UI thread owns this request until after DestroyWindow.
    let Some(request) = (GetWindowLongPtrW(hwnd, GWLP_USERDATA) as *const Request).as_ref() else {
        return DefWindowProcW(hwnd, msg, wp, lp);
    };
    match msg {
        WM_DESTROY => PostQuitMessage(0),
        WM_PAINT => {
            let mut paint = PAINTSTRUCT::default();
            let dc = BeginPaint(hwnd, &mut paint);
            request.paint(dc);
            EndPaint(hwnd, &paint);
        }
        WM_PRINTCLIENT => request.paint(wp as HDC),
        WM_KILLFOCUS | WM_ACTIVATE if msg == WM_KILLFOCUS || wp as u32 & 0xffff == WA_INACTIVE => {
            if request.phase.replace(Phase::Waiting) != Phase::Waiting {
                PostMessageW(hwnd, WM_CLOSE, 0, 0);
            }
        }
        WM_TIMER => {
            if request.cancelled() || !has_focus(hwnd) {
                DestroyWindow(hwnd);
            }
        }
        WM_KEYDOWN | WM_KEYUP | WM_SYSKEYDOWN | WM_SYSKEYUP => {
            if wp <= 255 && has_focus(hwnd) {
                let down = matches!(msg, WM_KEYDOWN | WM_SYSKEYDOWN);
                if request.key(wp as u8, down, lp & (1 << 30) != 0) {
                    InvalidateRect(hwnd, ptr::null(), 0);
                }
            }
        }
        _ => return DefWindowProcW(hwnd, msg, wp, lp),
    }
    0
}

unsafe fn font(size: i32, weight: u32) -> windows_sys::Win32::Graphics::Gdi::HFONT {
    CreateFontW(
        -size,
        0,
        0,
        0,
        weight as i32,
        0,
        0,
        0,
        DEFAULT_CHARSET as u32,
        0,
        0,
        DEFAULT_QUALITY as u32,
        0,
        w!("Microsoft YaHei UI"),
    )
}

pub(crate) fn capture(cancel: Arc<AtomicBool>, output: Sender<Option<(u8, u8)>>) {
    static REGISTERED: OnceLock<bool> = OnceLock::new();
    unsafe {
        let dpi = windows_sys::Win32::UI::HiDpi::GetDpiForSystem() as i32;
        let request = Request::new(cancel, dpi.max(96), output);
        let instance = GetModuleHandleW(ptr::null());
        let class = w!("FlashLinkShortcutWindow");
        if request.cancelled()
            || !*REGISTERED.get_or_init(|| {
                RegisterClassW(&WNDCLASSW {
                    lpfnWndProc: Some(wndproc),
                    hInstance: instance,
                    hCursor: LoadCursorW(ptr::null_mut(), IDC_ARROW),
                    lpszClassName: class,
                    ..Default::default()
                }) != 0
            })
        {
            return;
        }
        let (width, height) = (request.px(WIDTH), request.px(HEIGHT));
        let hwnd = CreateWindowExW(
            WS_EX_TOPMOST | WS_EX_TOOLWINDOW,
            class,
            w!("FlashLink · 录制手机快捷键"),
            WS_POPUP,
            (GetSystemMetrics(SM_CXSCREEN) - width) / 2,
            request.px(16),
            width,
            height,
            ptr::null_mut(),
            ptr::null_mut(),
            instance,
            ptr::null(),
        );
        if hwnd.is_null() {
            return;
        }
        let radius = request.px(HEIGHT);
        let region = CreateRoundRectRgn(0, 0, width + 1, height + 1, radius, radius);
        if !region.is_null() && SetWindowRgn(hwnd, region, 0) == 0 {
            DeleteObject(region);
        }
        let data = ptr::from_ref(&request) as isize;
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, data);
        if GetWindowLongPtrW(hwnd, GWLP_USERDATA) == data && SetTimer(hwnd, 1, 100, None) != 0 {
            ShowWindow(hwnd, SW_SHOW);
            // The phone initiates activation. Never wait for a click on the label
            // or record input belonging to a different foreground application.
            SetForegroundWindow(hwnd);
            SetActiveWindow(hwnd);
            SetFocus(hwnd);
            if has_focus(hwnd) {
                request.phase.set(Phase::Listening(0));
                UpdateWindow(hwnd);
                let mut msg = MSG::default();
                while !request.cancelled() && GetMessageW(&mut msg, ptr::null_mut(), 0, 0) > 0 {
                    DispatchMessageW(&msg);
                }
            } else {
                let _ = request.output.send(None);
            }
        }
        if IsWindow(hwnd) != 0 {
            DestroyWindow(hwnd);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn focus_and_first_chord_only() {
        assert_eq!(Phase::Waiting.key(b'A', true, false), Phase::Waiting);
        let start = Phase::Listening(0);
        assert_eq!(start.key(0x11, false, false), start);
        assert_eq!(start.key(b'K', true, true), start);
        let held = start.key(0x11, true, false).key(0x12, true, false);
        assert_eq!(held.selected(), None);
        let combo = held.key(b'K', true, false);
        assert_eq!(combo.selected(), Some((b'K', 6)));
        assert_eq!(combo.key(b'X', true, false), combo);
        assert_eq!(combo.key(0x11, false, false), combo);
    }

    #[test]
    fn modifiers_only_and_unsupported_keys() {
        let alt = Phase::Listening(0).key(0x12, true, false);
        assert_eq!(alt.key(0x12, false, false).selected(), Some((0, 4)));
        let both = alt.key(0x11, true, false);
        assert_eq!(both.key(0x12, false, false).selected(), Some((0, 6)));
        assert_eq!(
            both.key(0x7c, true, false)
                .key(0x11, false, false)
                .selected(),
            None
        );
        for vk in [0, 0x10, 0x11, 0x12, 0x5b, 0x6c, 0x7c, 0xe7, 0xff] {
            assert!(!supported(vk));
        }
    }

    #[test]
    fn phone_gets_one_preview_and_controls_the_lifetime() {
        let cancel = Arc::new(AtomicBool::new(false));
        let (output, rx) = std::sync::mpsc::channel();
        let request = Request::new(cancel.clone(), 96, output);
        request.phase.set(Phase::Listening(0));
        assert!(request.key(b'A', true, false));
        assert_eq!(rx.try_recv(), Ok(Some((b'A', 0))));
        assert!(!request.cancelled());
        assert!(!request.key(b'B', true, false));
        assert!(rx.try_recv().is_err());
        cancel.store(true, Ordering::Release);
        assert!(request.cancelled());
    }
}
