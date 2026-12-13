// SPDX-License-Identifier: GPL-3.0-or-later
// Assisted-by: ChatGPT:GPT-6.2
// Persistent renderer process. No Emacs ABI or cross-thread drawing.
#include "quiver-win32-surface.h"
#include <fcntl.h>
#include <io.h>
#include <locale>
#include <sstream>

namespace {
using namespace quiver_win32;
constexpr size_t max_line = 32768;
constexpr size_t max_curves = 100;

void acknowledge(Surface& s, uint64_t serial, const char* kind = "drawn") {
    printf("%s %llu %llu %ld %ld %d %d %u %d\n", kind,
           static_cast<unsigned long long>(serial),
           static_cast<unsigned long long>(reinterpret_cast<uintptr_t>(s.overlay)),
           s.position.x, s.position.y, s.width, s.height, s.overlay_dpi,
           s.visible ? 1 : 0);
    fflush(stdout);
}

// One line is one complete geometry generation. Never interpret shell
// syntax or filenames; bound every dimension and number before allocating.
bool command(Surface& s, const std::string& line, uint64_t& serial, bool& raster) {
    std::istringstream in(line);
    in.imbue(std::locale::classic());
    std::string op, extra;
    uint64_t next = 0;
    if (!(in >> op >> next) || next <= serial)
        throw std::runtime_error("Invalid command serial");
    serial = next;
    if (op == "hide") {
        if (in >> extra) throw std::runtime_error("Invalid hide command");
        hide(s);
        s.release_raster();
        raster = false;
        printf("hidden %llu\n", static_cast<unsigned long long>(serial));
        fflush(stdout);
        return true;
    }
    if (op != "draw" && op != "draw-app")
        throw std::runtime_error("Unknown renderer command");
    // The focus policy is part of each complete draw generation, so
    // changing the Lisp scope does not require replacing the worker.
    s.application_focus = op == "draw-app";
    Style style{};
    int flip = 0;
    size_t count = 0;
    if (!(in >> s.x >> s.y >> s.logical_width >> s.logical_height))
        throw std::runtime_error("Invalid clip");
    for (size_t i=0; i<style.size(); ++i) {
        if (!(in >> style[i]) || !std::isfinite(style[i]) || style[i] < 0 ||
            style[i] > (i==4 ? 20 : 1))
            throw std::runtime_error("Invalid style");
    }
    if (!(in >> flip >> count) || (flip != 0 && flip != 1) ||
        !count || count > max_curves || style[4] <= 0)
        throw std::runtime_error("Invalid curve count or width");
    std::vector<Curve> curves(count);
    for (auto& curve : curves)
        for (auto& coordinate : curve)
            if (!(in >> coordinate) || !std::isfinite(coordinate) ||
                std::abs(coordinate) > 32768)
                throw std::runtime_error("Invalid curve coordinate");
    if (in >> extra) throw std::runtime_error("Unexpected draw arguments");

    hide(s);
    if (!parent_alive(s) || !IsWindow(s.overlay) ||
        GetDpiForWindow(s.overlay) != s.overlay_dpi)
        return false;
    if (MonitorFromWindow(s.owner, MONITOR_DEFAULTTONEAREST) !=
        MonitorFromWindow(s.overlay, MONITOR_DEFAULTTONEAREST))
        return false;
    s.invalid_since = 0;
    validate_clip(s);
    if (style[3] == 0) {
        s.release_raster();
        raster = false;
        s.position = s.original.clip_origin;
        acknowledge(s, serial);
        return true;
    }
    draw(s, curves, style, flip != 0);
    raster = true;
    if (!sync_window(s)) return false;
    acknowledge(s, serial);
    return true;
}

int run(int argc, wchar_t** argv) {
    if (argc == 2 && std::wstring(argv[1]) == L"--version") {
        puts("quiver-win32 2");
        return 0;
    }
    if (argc != 4 || std::wstring(argv[1]) != L"--serve")
        throw std::runtime_error("Expected --serve HWND PID");
    check(SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) != FALSE,
          "SetProcessDpiAwarenessContext");
    GdiPlus gdiplus;
    Surface surface;
    surface.owner = reinterpret_cast<HWND>(static_cast<uintptr_t>(std::stoull(argv[2])));
    surface.pid = static_cast<DWORD>(std::stoul(argv[3]));
    bind_surface(surface);
    const HANDLE input = GetStdHandle(STD_INPUT_HANDLE);
    check(input && input != INVALID_HANDLE_VALUE && GetFileType(input) == FILE_TYPE_PIPE,
          "Expected private command pipe");
    _setmode(_fileno(stdout), _O_BINARY);
    printf("ready 2 %llu\n",
           static_cast<unsigned long long>(reinterpret_cast<uintptr_t>(surface.overlay)));
    fflush(stdout);
    std::string pending;
    uint64_t serial = 0;
    bool raster = false;
    // All window operations occur on this thread. Bounded nonblocking
    // pipe reads leave the ordinary Win32 message pump responsive.
    while (parent_alive(surface) && IsWindow(surface.overlay)) {
        MSG message{};
        while (PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE)) {
            if (message.message == WM_QUIT) return 0;
            TranslateMessage(&message);
            DispatchMessageW(&message);
        }
        if (raster) {
            const bool was_visible = surface.visible;
            const POINT old_position = surface.position;
            if (!sync_window(surface)) break;
            if (surface.visible != was_visible ||
                (surface.visible && (surface.position.x != old_position.x ||
                                     surface.position.y != old_position.y)))
                acknowledge(surface, serial, "presented");
        }
        DWORD available = 0;
        if (!PeekNamedPipe(input, nullptr, 0, nullptr, &available, nullptr)) {
            if (GetLastError() == ERROR_BROKEN_PIPE) return 0;
            check(false, "PeekNamedPipe");
        }
        if (available) {
            char chunk[4096];
            DWORD received = 0;
            if (!ReadFile(input, chunk,
                          std::min<DWORD>(available, sizeof(chunk)), &received, nullptr)) {
                if (GetLastError() == ERROR_BROKEN_PIPE) return 0;
                check(false, "ReadFile");
            }
            if (!received) return 0;
            pending.append(chunk, received);
            size_t end = 0;
            while ((end = pending.find('\n')) != std::string::npos) {
                if (end > max_line) throw std::runtime_error("Command too long");
                const auto line = pending.substr(0, end);
                pending.erase(0, end+1);
                if (!command(surface, line, serial, raster)) return 0;
            }
            if (pending.size() > max_line) throw std::runtime_error("Command too long");
        } else {
            MsgWaitForMultipleObjects(0, nullptr, FALSE, 25, QS_ALLINPUT);
        }
    }
    return 0;
}
} // namespace

int wmain(int argc, wchar_t** argv) {
    try {
        return run(argc, argv);
    } catch (const std::exception& error) {
        fprintf(stderr, "Quiver Win32: %s\n", error.what());
        return 1;
    }
}
