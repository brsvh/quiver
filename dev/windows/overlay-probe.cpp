// SPDX-License-Identifier: GPL-3.0-or-later
// Development-only direct raster probe and independent occluding window.
#include "../../native/quiver-win32-surface.h"
#include <filesystem>
#include <fstream>

namespace {
using namespace quiver_win32;
LRESULT CALLBACK occluder_proc(HWND window, UINT message, WPARAM wp, LPARAM lp) {
    if (message == WM_DESTROY) { PostQuitMessage(0); return 0; }
    return DefWindowProcW(window, message, wp, lp);
}

int run_occluder(int argc, wchar_t** argv) {
    if (argc != 6) throw std::runtime_error("Expected --occluder X Y W H");
    check(SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) != FALSE,
          "Occluder DPI context");
    WNDCLASSW wc{};
    wc.lpfnWndProc = occluder_proc;
    wc.hInstance = GetModuleHandleW(nullptr);
    wc.lpszClassName = L"QuiverWin32Occluder";
    wc.hbrBackground = CreateSolidBrush(RGB(93, 37, 113));
    check(wc.hbrBackground != nullptr, "CreateSolidBrush");
    check(RegisterClassW(&wc) != 0, "Register occluder");
    HWND hwnd = CreateWindowExW(WS_EX_TOOLWINDOW, wc.lpszClassName,
                                L"Quiver independent test window", WS_POPUP,
                                std::stoi(argv[2]), std::stoi(argv[3]),
                                std::stoi(argv[4]), std::stoi(argv[5]),
                                nullptr, nullptr, wc.hInstance, nullptr);
    check(hwnd != nullptr, "Create occluder");
    check(SetWindowPos(hwnd, HWND_TOP, 0, 0, 0, 0,
                       SWP_NOMOVE | SWP_NOSIZE | SWP_SHOWWINDOW | SWP_NOACTIVATE) != FALSE,
          "Show occluder");
    UpdateWindow(hwnd);
    printf("occluder %llu\n",
           static_cast<unsigned long long>(reinterpret_cast<uintptr_t>(hwnd)));
    fflush(stdout);
    MSG message{};
    int result;
    while ((result = GetMessageW(&message, nullptr, 0, 0)) > 0) {
        TranslateMessage(&message);
        DispatchMessageW(&message);
    }
    UnregisterClassW(wc.lpszClassName, wc.hInstance);
    DeleteObject(wc.hbrBackground);
    check(result >= 0, "Occluder GetMessage");
    return 0;
}

int run(int argc, wchar_t** argv) {
    if (argc > 1 && std::wstring(argv[1]) == L"--occluder")
        return run_occluder(argc, argv);
    // HWND PID X Y W H (8 cubic values) (5 style values) output.raw
    if (argc != 21) throw std::runtime_error("Expected HWND PID clip cubic style raw-output");
    check(SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) != FALSE,
          "SetProcessDpiAwarenessContext");
    GdiPlus gdiplus;
    Surface s;
    s.owner = reinterpret_cast<HWND>(static_cast<uintptr_t>(std::stoull(argv[1])));
    s.pid = static_cast<DWORD>(std::stoul(argv[2]));
    s.x = std::stoi(argv[3]); s.y = std::stoi(argv[4]);
    s.logical_width = std::stoi(argv[5]); s.logical_height = std::stoi(argv[6]);
    if (s.x < 0 || s.y < 0 || s.x > 32768 || s.y > 32768 ||
        s.logical_width <= 0 || s.logical_height <= 0 ||
        s.logical_width > 8192 || s.logical_height > 8192)
        throw std::runtime_error("Invalid or oversized clip");
    std::array<double, 8> curve{};
    std::array<double, 5> style{};
    for (size_t i = 0; i < curve.size(); ++i) {
        curve[i] = std::stod(argv[7 + i]);
        if (!std::isfinite(curve[i]) || std::abs(curve[i]) > 32768)
            throw std::runtime_error("Invalid curve coordinate");
    }
    for (size_t i = 0; i < style.size(); ++i) {
        style[i] = std::stod(argv[15 + i]);
        if (!std::isfinite(style[i]) || style[i] < 0 ||
            style[i] > (i == 4 ? 20 : 1))
            throw std::runtime_error("Invalid style");
    }
    if (style[4] <= 0) throw std::runtime_error("Invalid stroke width");
    bind_surface(s);
    validate_clip(s);
    printf("client physical=%ld,%ld..%ld,%ld logical=%ldx%ld\n",
           s.original.physical.left, s.original.physical.top,
           s.original.physical.right, s.original.physical.bottom,
           s.original.logical.right, s.original.logical.bottom);
    printf("dpi owner=%u awareness=%d overlay=%u logical=%dx%d physical=%dx%d\n",
           s.original.owner_dpi, static_cast<int>(s.original.awareness), s.overlay_dpi,
           s.logical_width, s.logical_height, s.width, s.height);
    fflush(stdout);
    draw(s, std::vector<Curve>{curve}, style);
    check(sync_window(s) && s.visible, "Frame is not active at initial draw");
    {
        std::ofstream raw(std::filesystem::path(argv[20]), std::ios::binary);
        raw.write(static_cast<const char*>(s.pixels),
                  static_cast<std::streamsize>(s.width) * s.height * 4);
        if (!raw) throw std::runtime_error("Could not write alpha evidence");
    }
    DwmFlush();
    printf("ready %llu %ld %ld %d %d\n",
           static_cast<unsigned long long>(reinterpret_cast<uintptr_t>(s.overlay)),
           s.position.x, s.position.y, s.width, s.height);
    fflush(stdout);
    // A bounded timer owns tracking independently of the Lisp event loop.
    check(SetTimer(s.overlay, 1, 30, nullptr) != 0, "SetTimer");
    MSG message{};
    int result;
    while ((result = GetMessageW(&message, nullptr, 0, 0)) > 0) {
        if (message.hwnd == s.overlay && message.message == WM_TIMER) {
            if (!sync_window(s)) break;
        } else {
            TranslateMessage(&message);
            DispatchMessageW(&message);
        }
    }
    check(result >= 0, "GetMessage");
    return 0;
}
} // namespace

int wmain(int argc, wchar_t** argv) {
    try {
        return run(argc, argv);
    } catch (const std::exception& error) {
        fprintf(stderr, "Win32 probe: %s\n", error.what());
        return 1;
    }
}
