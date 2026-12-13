// SPDX-License-Identifier: GPL-3.0-or-later
// Development-only DPI setup on an isolated single-display CI runner.
// Private DisplayConfig packet types are confined to this test tool.
// See https://github.com/lihas/windows-DPI-scaling-sample for packet layout.
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <algorithm>
#include <array>
#include <cstdio>
#include <cstdlib>
#include <utility>
#include <stdexcept>
#include <string>
#include <vector>

namespace {
constexpr std::array<int, 12> scales{100,125,150,175,200,225,250,300,350,400,450,500};
struct GetScale {
    DISPLAYCONFIG_DEVICE_INFO_HEADER header;
    INT32 minimum, current, maximum;
};
struct SetScale {
    DISPLAYCONFIG_DEVICE_INFO_HEADER header;
    INT32 relative;
};
static_assert(sizeof(GetScale) == 32 && sizeof(SetScale) == 24,
              "Unexpected Windows SDK packet ABI");

void require(LONG result, const char* operation) {
    if (result != ERROR_SUCCESS) {
        fprintf(stderr, "%s failed: %ld\n", operation, result);
        throw std::runtime_error(operation);
    }
}

DISPLAYCONFIG_PATH_SOURCE_INFO single_source() {
    UINT32 path_count = 0, mode_count = 0;
    for (int retry = 0; retry < 5; ++retry) {
        require(GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &path_count, &mode_count),
                "GetDisplayConfigBufferSizes");
        std::vector<DISPLAYCONFIG_PATH_INFO> paths(path_count);
        std::vector<DISPLAYCONFIG_MODE_INFO> modes(mode_count);
        LONG result = QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, &path_count, paths.data(),
                                         &mode_count, modes.data(), nullptr);
        if (result == ERROR_INSUFFICIENT_BUFFER) continue;
        require(result, "QueryDisplayConfig");
        if (path_count != 1)
            throw std::runtime_error("DPI lab requires exactly one active display path");
        return paths[0].sourceInfo;
    }
    throw std::runtime_error("Display topology did not stabilize");
}

GetScale query(const DISPLAYCONFIG_PATH_SOURCE_INFO& source) {
    GetScale packet{};
    packet.header.type = static_cast<DISPLAYCONFIG_DEVICE_INFO_TYPE>(-3);
    packet.header.size = sizeof(packet);
    packet.header.adapterId = source.adapterId;
    packet.header.id = source.id;
    require(DisplayConfigGetDeviceInfo(&packet.header), "Query display scale");
    const int recommended = -packet.minimum;
    const int current = recommended+packet.current;
    const int maximum = recommended+packet.maximum;
    if (recommended < 0 || recommended >= static_cast<int>(scales.size()) ||
        current < 0 || current >= static_cast<int>(scales.size()) ||
        maximum < current || maximum >= static_cast<int>(scales.size()))
        throw std::runtime_error("Unrecognized display scale range");
    return packet;
}

DEVMODEW current_mode() {
    DEVMODEW mode{};
    mode.dmSize = sizeof(mode);
    if (!EnumDisplaySettingsW(nullptr, ENUM_CURRENT_SETTINGS, &mode))
        throw std::runtime_error("EnumDisplaySettings current mode failed");
    return mode;
}

// A 1024x768 display can cap the Windows scale menu at 125%.
// Use only advertised modes, without changing the saved registry mode.
bool change_resolution(DWORD width, DWORD height) {
    DEVMODEW mode = current_mode();
    if (mode.dmPelsWidth == width && mode.dmPelsHeight == height) return true;
    mode.dmPelsWidth = width;
    mode.dmPelsHeight = height;
    mode.dmFields = DM_PELSWIDTH | DM_PELSHEIGHT;
    const LONG tested = ChangeDisplaySettingsW(&mode, CDS_TEST);
    if (tested != DISP_CHANGE_SUCCESSFUL) {
        fprintf(stderr, "Display mode %lux%lu rejected: %ld\n", width, height, tested);
        return false;
    }
    const LONG applied = ChangeDisplaySettingsW(&mode, 0);
    if (applied != DISP_CHANGE_SUCCESSFUL) {
        fprintf(stderr, "Display mode %lux%lu not applied: %ld\n", width, height, applied);
        return false;
    }
    for (int retry = 0; retry < 30; ++retry) {
        const auto actual = current_mode();
        if (actual.dmPelsWidth == width && actual.dmPelsHeight == height) {
            printf("Display resolution %lux%lu\n", width, height);
            return true;
        }
        Sleep(100);
    }
    return false;
}

bool supports_scale(int target) {
    const auto info = query(single_source());
    const int minimum = scales[0];
    const int maximum = scales[-info.minimum+info.maximum];
    printf("Display scale range %d%%..%d%% (current %d%%)\n", minimum, maximum,
           scales[-info.minimum+info.current]);
    return target >= minimum && target <= maximum;
}

void prepare_resolution(int target) {
    if (supports_scale(target)) return;
    std::vector<std::pair<DWORD, DWORD>> candidates;
    DEVMODEW mode{};
    mode.dmSize = sizeof(mode);
    for (DWORD index = 0; EnumDisplaySettingsW(nullptr, index, &mode); ++index) {
        const auto dimensions = std::make_pair(mode.dmPelsWidth, mode.dmPelsHeight);
        if (mode.dmBitsPerPel >= 24 && dimensions.first >= 1280 &&
            dimensions.second >= 900 &&
            std::find(candidates.begin(), candidates.end(), dimensions) == candidates.end())
            candidates.push_back(dimensions);
        mode = {};
        mode.dmSize = sizeof(mode);
    }
    // Prefer conventional HD/Full-HD sizes; avoid unnecessarily huge
    // framebuffers on the software-rendered hosted runner.
    std::sort(candidates.begin(), candidates.end(), [](auto a, auto b) {
        const auto score = [](auto size) {
            return std::abs(static_cast<long>(size.first) - 1920) +
                   std::abs(static_cast<long>(size.second) - 1080);
        };
        return score(a) < score(b);
    });
    for (const auto& [width, height] : candidates) {
        printf("Advertised larger display mode: %lux%lu\n", width, height);
        if (!change_resolution(width, height)) continue;
        Sleep(750);
        if (supports_scale(target)) return;
    }
    throw std::runtime_error("No advertised display mode supports requested scale");
}

int run(int argc, wchar_t** argv) {
    if (argc == 2 && std::wstring(argv[1]) == L"resolution") {
        const auto mode = current_mode();
        printf("%lu %lu\n", mode.dmPelsWidth, mode.dmPelsHeight);
        return 0;
    }
    if (argc == 4 && std::wstring(argv[1]) == L"set-resolution") {
        if (!change_resolution(std::stoul(argv[2]), std::stoul(argv[3])))
            throw std::runtime_error("Could not restore display resolution");
        return 0;
    }
    if (argc == 3 && std::wstring(argv[1]) == L"prepare-resolution") {
        prepare_resolution(std::stoi(argv[2]));
        return 0;
    }
    const auto source = single_source();
    const auto info = query(source);
    const int current = scales[-info.minimum+info.current];
    if (argc == 2 && std::wstring(argv[1]) == L"query") {
        printf("%d\n", current);
        return 0;
    }
    if (argc != 3 || std::wstring(argv[1]) != L"set")
        throw std::runtime_error("Usage: dpi-lab query | set PERCENT");
    const int target = std::stoi(argv[2]);
    auto found = std::find(scales.begin(), scales.end(), target);
    if (found == scales.end()) throw std::runtime_error("Unsupported scale step");
    const auto relative = static_cast<int>(found-scales.begin())+info.minimum;
    if (relative < info.minimum || relative > info.maximum)
        throw std::runtime_error("Requested scale is unavailable on this display");
    SetScale packet{};
    packet.header.type = static_cast<DISPLAYCONFIG_DEVICE_INFO_TYPE>(-4);
    packet.header.size = sizeof(packet);
    packet.header.adapterId = source.adapterId;
    packet.header.id = source.id;
    packet.relative = relative;
    if (relative != info.current)
        require(DisplayConfigSetDeviceInfo(&packet.header), "Set display scale");
    for (int i = 0; i < 50; ++i) {
        if (query(source).current == relative) {
            printf("Display scale %d%% -> %d%%\n", current, target);
            return 0;
        }
        Sleep(100);
    }
    throw std::runtime_error("Display scale did not settle");
}
} // namespace

int wmain(int argc, wchar_t** argv) {
    try {
        return run(argc, argv);
    } catch (const std::exception& error) {
        fprintf(stderr, "DPI lab: %s\n", error.what());
        return 1;
    }
}
