// SPDX-License-Identifier: GPL-3.0-or-later
// Assisted-by: ChatGPT:GPT-6.2
// Shared, independently owned Win32 layered surface.
#pragma once
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#define _WIN32_WINNT 0x0A00
#include <windows.h>
// GDI+ headers use COM interfaces and PROPID even for in-memory drawing.
#include <objidl.h>
#include <propidl.h>
#include <gdiplus.h>
#include <dwmapi.h>
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdio>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <stdexcept>
#include <string>
#include <vector>

namespace quiver_win32 {
using namespace Gdiplus;
struct ClientGeometry {
    RECT logical{};
    RECT physical{};
    POINT clip_origin{};
    SIZE clip_size{};
    UINT owner_dpi = 0;
    DPI_AWARENESS awareness = DPI_AWARENESS_INVALID;
    HMONITOR monitor = nullptr;
};

struct Surface {
    HWND owner = nullptr;
    HWND overlay = nullptr;
    DWORD pid = 0;
    HANDLE owner_process = nullptr;
    HDC dc = nullptr;
    HBITMAP dib = nullptr;
    HGDIOBJ old_bitmap = nullptr;
    void* pixels = nullptr;
    ClientGeometry original{};
    POINT position{};
    int x = 0, y = 0, logical_width = 0, logical_height = 0;
    int width = 0, height = 0;
    UINT overlay_dpi = 0;
    ULONGLONG invalid_since = 0;
    bool visible = false;
    // Default/direct probe retains exact foreground HWND policy.
    bool application_focus = false;

    void release_raster() {
        if (dc && old_bitmap && old_bitmap != HGDI_ERROR) SelectObject(dc, old_bitmap);
        if (dib) DeleteObject(dib);
        if (dc) DeleteDC(dc);
        old_bitmap = nullptr;
        dib = nullptr;
        dc = nullptr;
        pixels = nullptr;
    }
    ~Surface() {
        if (overlay && IsWindow(overlay)) DestroyWindow(overlay);
        release_raster();
        if (owner_process) CloseHandle(owner_process);
    }
};

void check(bool success, const char* message) {
    if (!success) {
        fprintf(stderr, "%s (Win32 error %lu)\n", message, GetLastError());
        throw std::runtime_error(message);
    }
}

void gdip(Status status, const char* message) {
    if (status != Ok) {
        fprintf(stderr, "%s (GDI+ status %d)\n", message, static_cast<int>(status));
        throw std::runtime_error(message);
    }
}

struct GdiPlus {
    ULONG_PTR token = 0;
    GdiPlus() {
        GdiplusStartupInput input;
        gdip(GdiplusStartup(&token, &input, nullptr), "GdiplusStartup");
    }
    ~GdiPlus() { if (token) GdiplusShutdown(token); }
};

bool parent_alive(const Surface& s) {
    DWORD pid = 0;
    return WaitForSingleObject(s.owner_process, 0) == WAIT_TIMEOUT &&
           IsWindow(s.owner) &&
           GetWindowThreadProcessId(s.owner, &pid) && pid == s.pid;
}

// Keep the helper PMv2-aware when inspecting a foreign HWND. Switching
// to SYSTEM_AWARE does not reproduce another process's original system
// DPI after a live scale change. Read the physical client bounds and
// transform client-local Emacs pixels by the actual DPI ratio instead.
bool physical_client(HWND owner, RECT& rect) {
    WINDOWINFO info{};
    info.cbSize = sizeof(info);
    if (!GetWindowInfo(owner, &info)) return false;
    rect = info.rcClient;
    return rect.right > rect.left && rect.bottom > rect.top;
}

bool sample_geometry(const Surface& s, ClientGeometry& result) {
    const auto context = GetWindowDpiAwarenessContext(s.owner);
    if (!context) return false;
    result.awareness = GetAwarenessFromDpiAwarenessContext(context);
    result.owner_dpi = GetDpiForWindow(s.owner);
    result.monitor = MonitorFromWindow(s.owner, MONITOR_DEFAULTTONEAREST);
    const UINT dpi = GetDpiForWindow(s.overlay);
    if (!result.owner_dpi || !dpi || !result.monitor ||
        result.awareness == DPI_AWARENESS_INVALID ||
        !physical_client(s.owner, result.physical)) return false;

    const auto local_to_physical = [&](int v) {
        return MulDiv(v, static_cast<int>(dpi), static_cast<int>(result.owner_dpi));
    };
    const int width = result.physical.right - result.physical.left;
    const int height = result.physical.bottom - result.physical.top;
    result.logical = {0, 0,
                      MulDiv(width, static_cast<int>(result.owner_dpi), static_cast<int>(dpi)),
                      MulDiv(height, static_cast<int>(result.owner_dpi), static_cast<int>(dpi))};
    const int left = local_to_physical(s.x);
    const int top = local_to_physical(s.y);
    const int right = local_to_physical(s.x+s.logical_width);
    const int bottom = local_to_physical(s.y+s.logical_height);
    // The physical client edge may be rounded by DWM. Allow a single
    // pixel of rounding at that edge, but never draw beyond the client.
    if (left < 0 || top < 0 || right > width+1 || bottom > height+1)
        return false;
    result.clip_origin = {result.physical.left+left, result.physical.top+top};
    result.clip_size = {std::min(right, width)-left, std::min(bottom, height)-top};
    return result.clip_size.cx > 0 && result.clip_size.cy > 0;
}

// No global topmost style. The popup is owned by the real frame,
// cannot activate, and is transparent even over nonzero-alpha pixels.
LRESULT CALLBACK overlay_proc(HWND window, UINT message, WPARAM wp, LPARAM lp) {
    if (message == WM_NCHITTEST) return HTTRANSPARENT;
    if (message == WM_MOUSEACTIVATE) return MA_NOACTIVATE;
    if (message == WM_DPICHANGED) {
        ShowWindow(window, SW_HIDE);
        fprintf(stderr, "retired: overlay DPI changed\n");
        PostQuitMessage(0);
        return 0;
    }
    if (message == WM_DESTROY) { PostQuitMessage(0); return 0; }
    return DefWindowProcW(window, message, wp, lp);
}

void hide(Surface& s) {
    if (s.visible) ShowWindow(s.overlay, SW_HIDE);
    s.visible = false;
}

// A restore can expose a visible HWND before its client rectangle and
// DPI transforms have settled. Never paint a stale surface during this
// interval, but do not permanently retire it for one transient sample.
// This also coalesces intermediate resize notifications. Persistent
// invalid geometry must still retire the worker within a bounded time.
bool wait_for_geometry(Surface& s, const char* reason) {
    hide(s);
    const auto now = GetTickCount64();
    if (!s.invalid_since) {
        s.invalid_since = now;
        fprintf(stderr, "waiting for geometry: %s\n", reason);
        return true;
    }
    if (now - s.invalid_since < 500) return true;
    fprintf(stderr, "retired: %s\n", reason);
    return false;
}

bool foreground_permits(const Surface& s) {
    HWND foreground = GetForegroundWindow();
    if (foreground == s.owner) return true;
    if (!s.application_focus || !foreground) return false;
    DWORD pid = 0;
    return GetWindowThreadProcessId(foreground, &pid) && pid == s.pid;
}

// An owned popup must not be raised above a different Emacs frame.
// Creating or showing a popup can change its stacking position. Keep it
// within the contiguous group immediately above its actual owner, without
// activating it or moving that owner. Multiple independent split popups
// belonging to the same HWND must not fight for the immediately adjacent
// position. Bound the traversal in case the window list changes.
bool place_owned_popup(const Surface& s, bool show) {
    HWND above = GetWindow(s.owner, GW_HWNDPREV);
    HWND candidate = above;
    bool in_group = false;
    for (unsigned int i = 0; candidate && i < 256; ++i) {
        if (candidate == s.overlay) {
            in_group = true;
            break;
        }
        if (GetWindow(candidate, GW_OWNER) != s.owner) break;
        candidate = GetWindow(candidate, GW_HWNDPREV);
    }
    if (in_group && !show) return true;
    UINT flags = SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_NOOWNERZORDER;
    if (show) flags |= SWP_SHOWWINDOW;
    if (in_group) flags |= SWP_NOZORDER;
    return SetWindowPos(s.overlay, above ? above : HWND_TOP,
                        0, 0, 0, 0, flags) != FALSE;
}

bool sync_window(Surface& s) {
    if (!parent_alive(s)) {
        fprintf(stderr, "retired: frame or owner process lost\n");
        return false;
    }
    // Minimized windows can temporarily report a different location or
    // monitor. Never sample or paint that transient geometry.
    if (!IsWindowVisible(s.owner) || IsIconic(s.owner)) {
        hide(s);
        s.invalid_since = 0;
        return true;
    }
    if (GetDpiForWindow(s.owner) != s.original.owner_dpi ||
        MonitorFromWindow(s.owner, MONITOR_DEFAULTTONEAREST) != s.original.monitor ||
        GetDpiForWindow(s.overlay) != s.overlay_dpi) {
        hide(s);
        fprintf(stderr, "retired: DPI or monitor changed\n");
        return false;
    }
    ClientGeometry current{};
    if (!sample_geometry(s, current))
        return wait_for_geometry(s, "client geometry unavailable");
    if (current.owner_dpi != s.original.owner_dpi ||
        current.awareness != s.original.awareness ||
        current.monitor != s.original.monitor ||
        GetDpiForWindow(s.overlay) != s.overlay_dpi) {
        fprintf(stderr, "retired: DPI or monitor changed\n");
        return false;
    }
    if (current.logical.right != s.original.logical.right ||
        current.logical.bottom != s.original.logical.bottom ||
        current.physical.right-current.physical.left !=
            s.original.physical.right-s.original.physical.left ||
        current.physical.bottom-current.physical.top !=
            s.original.physical.bottom-s.original.physical.top ||
        current.clip_size.cx != s.width || current.clip_size.cy != s.height)
        return wait_for_geometry(s, "client size changed");
    if (s.invalid_since) {
        fprintf(stderr, "client geometry settled\n");
        s.invalid_since = 0;
    }
    if (!foreground_permits(s)) {
        hide(s);
        return true;
    }
    POINT destination = current.clip_origin;
    if (!s.visible || destination.x != s.position.x || destination.y != s.position.y) {
        POINT source{0, 0};
        SIZE size{s.width, s.height};
        BLENDFUNCTION blend{AC_SRC_OVER, 0, 255, AC_SRC_ALPHA};
        check(UpdateLayeredWindow(s.overlay, nullptr, &destination, &size,
                                  s.dc, &source, 0, &blend, ULW_ALPHA) != FALSE,
              "UpdateLayeredWindow");
        s.position = destination;
        if (s.application_focus) {
            if (!place_owned_popup(s, true)) {
                ShowWindow(s.overlay, SW_HIDE);
                return false;
            }
        } else {
            ShowWindow(s.overlay, SW_SHOWNOACTIVATE);
        }
        s.visible = true;
    } else if (s.application_focus && !place_owned_popup(s, false)) {
        hide(s);
        return false;
    }
    return true;
}

using Curve = std::array<double, 8>;
using Style = std::array<double, 5>;

void draw(Surface& s, const std::vector<Curve>& curves,
          const Style& style, bool flip_y = false) {
    s.release_raster();
    BITMAPINFO info{};
    info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    info.bmiHeader.biWidth = s.width;
    info.bmiHeader.biHeight = -s.height; // top-down BGRA
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    info.bmiHeader.biCompression = BI_RGB;
    s.dc = CreateCompatibleDC(nullptr);
    check(s.dc != nullptr, "CreateCompatibleDC");
    s.dib = CreateDIBSection(s.dc, &info, DIB_RGB_COLORS, &s.pixels, nullptr, 0);
    check(s.dib != nullptr && s.pixels != nullptr, "CreateDIBSection");
    s.old_bitmap = SelectObject(s.dc, s.dib);
    check(s.old_bitmap != nullptr && s.old_bitmap != HGDI_ERROR, "SelectObject");
    memset(s.pixels, 0, static_cast<size_t>(s.width) * s.height * 4);
    {
        Bitmap bitmap(s.width, s.height, s.width * 4, PixelFormat32bppPARGB,
                      static_cast<BYTE*>(s.pixels));
        gdip(bitmap.GetLastStatus(), "Bitmap");
        Graphics graphics(&bitmap);
        gdip(graphics.GetLastStatus(), "Graphics");
        gdip(graphics.SetPageUnit(UnitPixel), "SetPageUnit");
        gdip(graphics.ScaleTransform(static_cast<REAL>(s.width)/s.logical_width,
                                     static_cast<REAL>(s.height)/s.logical_height),
             "ScaleTransform");
        gdip(graphics.SetSmoothingMode(SmoothingModeAntiAlias), "SetSmoothingMode");
        gdip(graphics.SetCompositingMode(CompositingModeSourceOver), "SetCompositingMode");
        auto channel = [](double v) { return static_cast<BYTE>(std::lround(v * 255)); };
        Pen pen(Color(channel(style[3]), channel(style[0]), channel(style[1]),
                      channel(style[2])), static_cast<REAL>(style[4]));
        gdip(pen.GetLastStatus(), "Pen");
        gdip(pen.SetStartCap(LineCapRound), "SetStartCap");
        gdip(pen.SetEndCap(LineCapRound), "SetEndCap");
        gdip(pen.SetLineJoin(LineJoinRound), "SetLineJoin");
        auto p = [](double x, double y) {
            return PointF(static_cast<REAL>(x), static_cast<REAL>(y));
        };
        GraphicsPath path;
        for (auto a : curves) {
            if (flip_y)
                for (size_t i=1; i<a.size(); i+=2) a[i]=s.logical_height-a[i];
            path.StartFigure();
            gdip(path.AddBezier(p(a[0], a[1]), p(a[2], a[3]),
                               p(a[4], a[5]), p(a[6], a[7])), "AddBezier");
            double dx = a[6] - a[4], dy = a[7] - a[5];
            const double length = std::hypot(dx, dy);
            const double chord = std::hypot(a[6] - a[0], a[7] - a[1]);
            const double back = std::min({std::clamp(4.5 * style[4], 5., 12.),
                                          .8 * length, .55 * chord});
            if (back >= 2) {
                dx /= length; dy /= length;
                const double spread = .45 * back;
                const PointF tip = p(a[6], a[7]);
                const PointF left = p(a[6]-back*dx-spread*dy, a[7]-back*dy+spread*dx);
                const PointF right = p(a[6]-back*dx+spread*dy, a[7]-back*dy-spread*dx);
                path.StartFigure();
                gdip(path.AddLine(left, tip), "AddLine");
                gdip(path.AddLine(tip, right), "AddLine");
            }
        }
        gdip(graphics.DrawPath(&pen, &path), "DrawPath");
        graphics.Flush(FlushIntentionSync);
        gdip(graphics.GetLastStatus(), "Flush");
    }
    GdiFlush();
}


void bind_surface(Surface& s) {
    s.owner_process = OpenProcess(SYNCHRONIZE, FALSE, s.pid);
    check(s.owner_process && parent_alive(s), "Invalid frame owner/PID");
    check(GetAncestor(s.owner, GA_ROOT) == s.owner, "Expected top-level frame");
    RECT owner_rect{};
    check(physical_client(s.owner, owner_rect), "Read physical client bounds");
    MONITORINFO monitor{};
    monitor.cbSize = sizeof(monitor);
    check(GetMonitorInfoW(MonitorFromWindow(s.owner, MONITOR_DEFAULTTONEAREST),
                          &monitor) != FALSE, "GetMonitorInfo");
    RECT intersection{};
    check(IntersectRect(&intersection, &owner_rect, &monitor.rcMonitor) != FALSE,
          "Owner client is outside its monitor");
    WNDCLASSW wc{};
    wc.lpfnWndProc = overlay_proc;
    wc.hInstance = GetModuleHandleW(nullptr);
    wc.lpszClassName = L"QuiverWin32Surface";
    check(RegisterClassW(&wc) != 0, "RegisterClass");
    s.overlay = CreateWindowExW(WS_EX_LAYERED | WS_EX_TRANSPARENT |
                               WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW,
                               wc.lpszClassName, L"Quiver arrows", WS_POPUP,
                               intersection.left+(intersection.right-intersection.left)/2,
                               intersection.top+(intersection.bottom-intersection.top)/2,
                               1, 1, s.owner, nullptr, wc.hInstance, nullptr);
    check(s.overlay != nullptr, "CreateWindowEx");
    check(GetWindow(s.overlay, GW_OWNER) == s.owner, "Unexpected popup owner");
    s.overlay_dpi = GetDpiForWindow(s.overlay);
    check(s.overlay_dpi != 0, "GetDpiForWindow overlay");
}

void validate_clip(Surface& s) {
    if (s.x < 0 || s.y < 0 || s.x > 32768 || s.y > 32768 ||
        s.logical_width <= 0 || s.logical_height <= 0 ||
        s.logical_width > 8192 || s.logical_height > 8192)
        throw std::runtime_error("Invalid or oversized clip");
    check(sample_geometry(s, s.original), "Sample owner client geometry");
    s.width = s.original.clip_size.cx;
    s.height = s.original.clip_size.cy;
    if (s.width <= 0 || s.height <= 0 || s.width > 8192 || s.height > 8192 ||
        static_cast<int64_t>(s.width)*s.height > 16000000)
        throw std::runtime_error("Invalid physical raster dimensions");
}
} // namespace quiver_win32
