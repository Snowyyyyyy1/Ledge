#include "AppConfig.h"

#include "Log.h"

#include <algorithm>
#include <cerrno>
#include <cmath>
#include <cstddef>
#include <cstdlib>
#include <fstream>
#include <cwchar>
#include <limits>
#include <sstream>
#include <string_view>
#include <vector>

namespace ledge::native {
namespace {

constexpr wchar_t kRunKey[] = L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";
constexpr wchar_t kRunValue[] = L"Ledge";
constexpr wchar_t kConfigDirectory[] = L"Ledge";
constexpr wchar_t kManagedPathSeparator = L';';
// knownAppPaths is a record of explicit stows, not user configuration, so it
// has no removal UI. Bound it instead of letting it grow for the lifetime of a
// long-running tray application.
constexpr std::size_t kMaxKnownAppPaths = 50;

std::wstring Trim(std::wstring value) {
    const auto isSpace = [](wchar_t character) {
        return character == L' ' || character == L'\t' || character == L'\r' || character == L'\n';
    };
    while (!value.empty() && isSpace(value.front())) value.erase(value.begin());
    while (!value.empty() && isSpace(value.back())) value.pop_back();
    return value;
}

bool ParseBool(const std::wstring& value, bool& output) noexcept {
    if (value == L"1" || value == L"true" || value == L"TRUE") {
        output = true;
        return true;
    }
    if (value == L"0" || value == L"false" || value == L"FALSE") {
        output = false;
        return true;
    }
    return false;
}

bool ParseInt(const std::wstring& value, int& output) noexcept {
    if (value.empty()) return false;
    wchar_t* end = nullptr;
    errno = 0;
    const long parsed = std::wcstol(value.c_str(), &end, 10);
    if (errno == ERANGE || end != value.c_str() + value.size() ||
        parsed < std::numeric_limits<int>::min() || parsed > std::numeric_limits<int>::max()) {
        return false;
    }
    output = static_cast<int>(parsed);
    return true;
}

bool ParseUnsigned(const std::wstring& value, UINT& output) noexcept {
    if (value.empty()) return false;
    wchar_t* end = nullptr;
    errno = 0;
    const unsigned long parsed = std::wcstoul(value.c_str(), &end, 10);
    if (errno == ERANGE || end != value.c_str() + value.size() ||
        parsed > std::numeric_limits<UINT>::max()) {
        return false;
    }
    output = static_cast<UINT>(parsed);
    return true;
}

bool ParseDouble(const std::wstring& value, double& output) noexcept {
    if (value.empty()) return false;
    wchar_t* end = nullptr;
    const double parsed = std::wcstod(value.c_str(), &end);
    if (end != value.c_str() + value.size() || !std::isfinite(parsed)) return false;
    output = parsed;
    return true;
}

int HexDigit(wchar_t value) noexcept {
    if (value >= L'0' && value <= L'9') return value - L'0';
    if (value >= L'a' && value <= L'f') return value - L'a' + 10;
    if (value >= L'A' && value <= L'F') return value - L'A' + 10;
    return -1;
}

bool IsValidHexColor(const std::wstring& value) noexcept {
    if (value.size() != 7 || value.front() != L'#') return false;
    for (std::size_t index = 1; index < value.size(); ++index) {
        if (HexDigit(value[index]) < 0) return false;
    }
    return true;
}

COLORREF HexColor(const std::wstring& value) noexcept {
    return RGB(HexDigit(value[1]) * 16 + HexDigit(value[2]),
               HexDigit(value[3]) * 16 + HexDigit(value[4]),
               HexDigit(value[5]) * 16 + HexDigit(value[6]));
}

std::optional<std::wstring> DecodeUtf8(const std::string& value) {
    if (value.empty()) return std::wstring{};
    const int length = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, value.data(),
                                           static_cast<int>(value.size()), nullptr, 0);
    if (length <= 0) return std::nullopt;
    std::wstring result(static_cast<std::size_t>(length), L'\0');
    if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, value.data(),
                            static_cast<int>(value.size()), result.data(), length) != length) {
        return std::nullopt;
    }
    return result;
}

std::optional<std::string> EncodeUtf8(const std::wstring& value) {
    if (value.empty()) return std::string{};
    const int length = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, value.data(),
                                           static_cast<int>(value.size()), nullptr, 0, nullptr,
                                           nullptr);
    if (length <= 0) return std::nullopt;
    std::string result(static_cast<std::size_t>(length), '\0');
    if (WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, value.data(),
                            static_cast<int>(value.size()), result.data(), length, nullptr,
                            nullptr) != length) {
        return std::nullopt;
    }
    return result;
}

std::optional<std::wstring> NormalizeManagedProcessPath(std::wstring value) {
    value = Trim(std::move(value));
    if (value.empty() || value.find_first_of(L";\r\n") != std::wstring::npos) {
        return std::nullopt;
    }

    // Keep this lexical gate in sync with AppConfig.TryNormalizeWindowsProcessPath
    // in the WinUI companion. In particular, GetFullPathNameW accepts relative,
    // drive-relative, and root-relative inputs by resolving them against the
    // current process directory. Calling it before this check would therefore
    // make the native side silently accept a different protocol value.
    std::replace(value.begin(), value.end(), L'/', L'\\');

    const bool isDriveAbsolute = value.size() >= 3 &&
                                 ((value[0] >= L'A' && value[0] <= L'Z') ||
                                  (value[0] >= L'a' && value[0] <= L'z')) &&
                                 value[1] == L':' && value[2] == L'\\';

    const bool isUnc = value.size() > 2 && value.starts_with(L"\\\\") &&
                      !value.starts_with(L"\\\\\\") &&
                      !value.starts_with(L"\\\\?\\") &&
                      !value.starts_with(L"\\\\.\\");
    if (!isDriveAbsolute && !isUnc) return std::nullopt;

    if (isUnc) {
        // A UNC path needs both a server and a share. Empty components caused
        // by repeated separators are ignored, matching the C# Split(...,
        // RemoveEmptyEntries) check while still rejecting "\\\\" and
        // "\\\\server".
        std::size_t componentCount = 0;
        std::size_t componentStart = 2;
        while (componentStart < value.size() && componentCount < 2) {
            while (componentStart < value.size() && value[componentStart] == L'\\') {
                ++componentStart;
            }
            if (componentStart == value.size()) break;
            ++componentCount;
            const std::size_t separator = value.find(L'\\', componentStart);
            if (separator == std::wstring::npos) break;
            componentStart = separator + 1;
        }
        if (componentCount < 2) return std::nullopt;
    }

    // Only canonicalize after the Windows lexical form has been accepted.
    std::wstring fullPath(32768, L'\0');
    const DWORD length = GetFullPathNameW(value.c_str(), static_cast<DWORD>(fullPath.size()),
                                          fullPath.data(), nullptr);
    if (length == 0 || length >= fullPath.size()) return std::nullopt;
    fullPath.resize(length);
    return fullPath;
}

void NormalizeManagedProcessPaths(std::vector<std::wstring>& paths) {
    std::vector<std::wstring> normalized;
    normalized.reserve(paths.size());
    for (const auto& value : paths) {
        const auto path = NormalizeManagedProcessPath(value);
        if (!path.has_value()) continue;
        const auto duplicate = std::any_of(normalized.begin(), normalized.end(),
            [&path](const std::wstring& existing) {
                return CompareStringOrdinal(existing.c_str(), -1, path->c_str(), -1, TRUE) ==
                       CSTR_EQUAL;
            });
        if (!duplicate) normalized.push_back(*path);
    }
    paths = std::move(normalized);
}

// knownAppPaths carries the same fully-qualified executable identity as
// managedProcessPaths, so it reuses the same lexical gate and the same
// case-insensitive deduplication. A duplicate is dropped rather than moved to
// the back: the recorded order is "first time Ledge stowed this app", and a
// re-stow must not reshuffle a list the user may already be looking at.
// Returns true only when the recorded set changed, which is what makes the
// caller persist it.
bool AddKnownAppPath(std::vector<std::wstring>& paths, const std::wstring& value) {
    const auto path = NormalizeManagedProcessPath(value);
    if (!path.has_value()) return false;
    for (const auto& existing : paths) {
        if (CompareStringOrdinal(existing.c_str(), -1, path->c_str(), -1, TRUE) == CSTR_EQUAL) {
            return false;
        }
    }
    paths.push_back(*path);
    if (paths.size() > kMaxKnownAppPaths) {
        // Bounded by policy, so evicting the oldest entry is part of the same
        // change and must be persisted with it.
        paths.erase(paths.begin(),
                    paths.begin() + static_cast<std::ptrdiff_t>(paths.size() - kMaxKnownAppPaths));
    }
    return true;
}

void NormalizeKnownAppPaths(std::vector<std::wstring>& paths) {
    NormalizeManagedProcessPaths(paths);
    if (paths.size() > kMaxKnownAppPaths) {
        paths.erase(paths.begin(),
                    paths.begin() + static_cast<std::ptrdiff_t>(paths.size() - kMaxKnownAppPaths));
    }
}

std::optional<std::wstring> NormalizeAppIndicatorPath(std::wstring path) {
    // Override-only gate. Do not tighten the historical managed-path format.
    // Match C# char.IsControl, including DEL/C1, before protocol whitespace trim.
    if (path.find_first_of(L";<>\"|?*") != std::wstring::npos ||
        std::any_of(path.begin(), path.end(), [](wchar_t ch) {
            return ch < 32 || (ch >= 127 && ch <= 159);
        })) return std::nullopt;
    path = Trim(std::move(path));
    std::replace(path.begin(), path.end(), L'/', L'\\');
    const bool drive = path.size() >= 3 &&
        ((path[0] >= L'A' && path[0] <= L'Z') || (path[0] >= L'a' && path[0] <= L'z')) &&
        path[1] == L':' && path[2] == L'\\';
    const bool unc = path.size() > 2 && path.starts_with(L"\\\\") &&
        !path.starts_with(L"\\\\\\") && !path.starts_with(L"\\\\.\\");
    if ((!drive && !unc) || path.back() == L'\\') return std::nullopt;

    // Resolve lexical segments before validation, as the companion does, but
    // without GetFullPathNameW silently stripping a trailing dot from a filename.
    const std::size_t rootSegments = unc ? 2 : 0;
    std::vector<std::wstring> segments;
    std::size_t begin = unc ? 2 : 3;
    while (begin < path.size()) {
        const auto end = path.find(L'\\', begin);
        const auto segment = path.substr(begin, end == std::wstring::npos ? end : end - begin);
        if (segment == L"..") {
            if (segments.size() > rootSegments) segments.pop_back();
        } else if (!segment.empty() && segment != L".") {
            segments.push_back(segment);
        }
        if (end == std::wstring::npos) break;
        begin = end + 1;
    }
    if (segments.size() <= rootSegments) return std::nullopt;
    for (const auto& segment : segments) {
        if (segment.find(L':') != std::wstring::npos ||
            segment.back() == L' ' || segment.back() == L'.') return std::nullopt;
    }
    const auto& filename = segments.back();
    if (filename.size() < 4 ||
        CompareStringOrdinal(filename.c_str() + filename.size() - 4, -1,
                             L".exe", -1, TRUE) != CSTR_EQUAL) return std::nullopt;
    std::wstring normalized = unc ? L"\\\\" : path.substr(0, 3);
    for (const auto& segment : segments) {
        if (normalized.back() != L'\\') normalized += L'\\';
        normalized += segment;
    }
    return normalized;
}

void AddAppIndicatorColor(std::vector<AppConfig::AppIndicatorColor>& colors,
                          const std::wstring& path, std::wstring color) {
    if (!IsValidHexColor(color)) return;
    const auto normalized = NormalizeAppIndicatorPath(path);
    if (!normalized) return;
    for (auto& digit : color) {
        if (digit >= L'a' && digit <= L'f') digit -= L'a' - L'A';
    }
    for (auto& existing : colors) {
        if (CompareStringOrdinal(existing.processPath.c_str(), -1,
                                 normalized->c_str(), -1, TRUE) == CSTR_EQUAL) {
            existing.color = color; // Last valid entry wins, including case aliases.
            return;
        }
    }
    colors.push_back({*normalized, color});
}

void ParseAppIndicatorColor(const std::wstring& value, AppConfig& config) {
    const auto separator = value.find(L'|');
    if (separator == std::wstring::npos) return;
    AddAppIndicatorColor(config.appIndicatorColors, value.substr(separator + 1),
                         value.substr(0, separator));
}

void ParseManagedProcessPaths(const std::wstring& value, std::vector<std::wstring>& paths) {
    paths.clear();
    std::size_t begin = 0;
    while (begin <= value.size()) {
        const std::size_t end = value.find(kManagedPathSeparator, begin);
        paths.push_back(value.substr(begin, end == std::wstring::npos ? std::wstring::npos
                                                                       : end - begin));
        if (end == std::wstring::npos) break;
        begin = end + 1;
    }
}

std::wstring JoinManagedProcessPaths(const std::vector<std::wstring>& paths) {
    std::wstring joined;
    for (const auto& path : paths) {
        if (!joined.empty()) joined.push_back(kManagedPathSeparator);
        joined += path;
    }
    return joined;
}

bool IsKnownAnimationStyle(ledge::core::AnimationStyle style) noexcept {
    switch (style) {
        case ledge::core::AnimationStyle::classic:
        case ledge::core::AnimationStyle::linear:
        case ledge::core::AnimationStyle::easeIn:
        case ledge::core::AnimationStyle::easeOut:
        case ledge::core::AnimationStyle::systemDefault:
        case ledge::core::AnimationStyle::smoothSpring:
        case ledge::core::AnimationStyle::snappy:
        case ledge::core::AnimationStyle::notchDrop:
            return true;
    }
    return false;
}

void Clamp(AppConfig& config) noexcept {
    config.hoverDelayMs = std::clamp(config.hoverDelayMs, 0, 800);
    config.hoverToleranceX = std::clamp(config.hoverToleranceX, 0.0, 100.0);
    config.hoverToleranceY = std::clamp(config.hoverToleranceY, 0.0, 100.0);
    config.collapseDwellMs = std::clamp(config.collapseDwellMs, 0, 1000);
    config.slideDurationMs = std::clamp(config.slideDurationMs, 0, 500);
    if (!IsKnownAnimationStyle(config.animationStyle)) {
        config.animationStyle = ledge::core::AnimationStyle::classic;
    }
    config.indicatorOpacity = std::clamp(config.indicatorOpacity, 0.2, 1.0);
    config.indicatorIconSize = std::clamp(config.indicatorIconSize, 24.0, 64.0);
    config.indicatorRailWidth = std::clamp(config.indicatorRailWidth, 1.0, 12.0);
    if (!IsValidHexColor(config.indicatorCustomColor)) config.indicatorCustomColor = L"#0A84FF";
    if (config.language != L"system" && config.language != L"zh-Hans" && config.language != L"en") {
        config.language = L"system";
    }
    if (config.updateCheckFrequency != L"never" && config.updateCheckFrequency != L"everyLaunch" &&
        config.updateCheckFrequency != L"weekly") {
        config.updateCheckFrequency = L"weekly";
    }
    NormalizeManagedProcessPaths(config.managedProcessPaths);
    NormalizeKnownAppPaths(config.knownAppPaths);
    std::vector<AppConfig::AppIndicatorColor> colors;
    for (const auto& entry : config.appIndicatorColors) {
        AddAppIndicatorColor(colors, entry.processPath, entry.color);
    }
    config.appIndicatorColors = std::move(colors);
    if (config.revealHotkeyModifiers == 0 || config.revealHotkeyVirtualKey == 0) {
        config.revealHotkeyModifiers = MOD_CONTROL | MOD_ALT;
        config.revealHotkeyVirtualKey = 'S';
    }
    if (config.stowHotkeyModifiers == 0 || config.stowHotkeyVirtualKey == 0) {
        config.stowHotkeyModifiers = MOD_CONTROL | MOD_ALT;
        config.stowHotkeyVirtualKey = VK_OEM_5;
    }
}

std::wstring ModulePath() noexcept {
    std::wstring path(32768, L'\0');
    const DWORD length = GetModuleFileNameW(nullptr, path.data(), static_cast<DWORD>(path.size()));
    if (length == 0 || length >= path.size()) return {};
    path.resize(length);
    return path;
}

} // namespace

AppConfig AppConfig::Defaults() noexcept {
    return {};
}

const wchar_t* AppConfig::AnimationStyleName(ledge::core::AnimationStyle style) noexcept {
    switch (style) {
        case ledge::core::AnimationStyle::classic: return L"classic";
        case ledge::core::AnimationStyle::linear: return L"linear";
        case ledge::core::AnimationStyle::easeIn: return L"easeIn";
        case ledge::core::AnimationStyle::easeOut: return L"easeOut";
        case ledge::core::AnimationStyle::systemDefault: return L"systemDefault";
        case ledge::core::AnimationStyle::smoothSpring: return L"smoothSpring";
        case ledge::core::AnimationStyle::snappy: return L"snappy";
        case ledge::core::AnimationStyle::notchDrop: return L"notchDrop";
    }
    return L"classic";
}

std::optional<ledge::core::AnimationStyle> AppConfig::ParseAnimationStyle(
    const std::wstring& value) noexcept {
    for (const auto style : {ledge::core::AnimationStyle::classic,
                             ledge::core::AnimationStyle::linear,
                             ledge::core::AnimationStyle::easeIn,
                             ledge::core::AnimationStyle::easeOut,
                             ledge::core::AnimationStyle::systemDefault,
                             ledge::core::AnimationStyle::smoothSpring,
                             ledge::core::AnimationStyle::snappy,
                             ledge::core::AnimationStyle::notchDrop}) {
        if (value == AnimationStyleName(style)) return style;
    }
    return std::nullopt;
}

AppConfig::LoadStatus AppConfig::LoadWithStatus(const std::filesystem::path& path) {
    AppConfig candidate = Defaults();
    std::ifstream input(path);
    if (!input) {
        candidate.launchAtLogin = IsLaunchAtLoginEnabled();
        SetLastError(ERROR_SUCCESS);
        const DWORD attributes = GetFileAttributesW(path.c_str());
        const DWORD error = attributes == INVALID_FILE_ATTRIBUTES ? GetLastError() : ERROR_SUCCESS;
        if (attributes == INVALID_FILE_ATTRIBUTES &&
            (error == ERROR_FILE_NOT_FOUND || error == ERROR_PATH_NOT_FOUND)) {
            *this = std::move(candidate);
            return LoadStatus::missing;
        }
        Log(L"Could not read config file %ls (error %lu)", path.c_str(), error);
        return LoadStatus::unreadable;
    }

    std::string line;
    bool versionSeen = false;
    bool firstLine = true;
    while (std::getline(input, line)) {
        if (!line.empty() && line.back() == '\r') line.pop_back();
        const std::size_t separator = line.find('=');
        if (separator == std::string::npos) continue;
        const std::string key = line.substr(0, separator);
        const std::string raw = line.substr(separator + 1);
        const auto wideKeyValue = DecodeUtf8(key);
        const auto wideRawValue = DecodeUtf8(raw);
        if (!wideKeyValue.has_value() || !wideRawValue.has_value()) {
            Log(L"Invalid UTF-8 config line in %ls", path.c_str());
            return LoadStatus::unreadable;
        }
        std::wstring wideKey = *wideKeyValue;
        std::wstring wideValue = *wideRawValue;
        // A UTF-8 BOM is legal in a text file, and the settings companion
        // already tolerates one. Without this the first key read as
        // "\uFEFFversion", version=1 was never seen, and a config re-saved by
        // an editor bricked startup.
        if (firstLine && wideKey.rfind(L'\uFEFF', 0) == 0) {
            wideKey.erase(0, 1);
        }
        firstLine = false;
        wideKey = Trim(std::move(wideKey));
        wideValue = Trim(std::move(wideValue));

        if (wideKey == L"version") {
            if (versionSeen || wideValue != L"1") {
                Log(L"Unsupported or duplicate config version in %ls", path.c_str());
                return LoadStatus::unreadable;
            }
            versionSeen = true;
            continue;
        }

        int integer = 0;
        double decimal = 0.0;
        bool boolean = false;
        UINT unsignedValue = 0;
        if (wideKey == L"hoverDelayMs" && ParseInt(wideValue, integer)) candidate.hoverDelayMs = integer;
        else if (wideKey == L"hoverToleranceX" && ParseDouble(wideValue, decimal)) candidate.hoverToleranceX = decimal;
        else if (wideKey == L"hoverToleranceY" && ParseDouble(wideValue, decimal)) candidate.hoverToleranceY = decimal;
        else if (wideKey == L"collapseDwellMs" && ParseInt(wideValue, integer)) candidate.collapseDwellMs = integer;
        else if (wideKey == L"slideDurationMs" && ParseInt(wideValue, integer)) candidate.slideDurationMs = integer;
        else if (wideKey == L"animationStyle") {
            if (const auto style = ParseAnimationStyle(wideValue)) candidate.animationStyle = *style;
        } else if (wideKey == L"indicatorShowTab" && ParseBool(wideValue, boolean)) candidate.indicatorShowTab = boolean;
        else if (wideKey == L"indicatorOpacity" && ParseDouble(wideValue, decimal)) candidate.indicatorOpacity = decimal;
        else if (wideKey == L"indicatorIconSize" && ParseDouble(wideValue, decimal)) candidate.indicatorIconSize = decimal;
        else if (wideKey == L"indicatorRailWidth" && ParseDouble(wideValue, decimal)) candidate.indicatorRailWidth = decimal;
        else if (wideKey == L"indicatorUsesCustomColor" && ParseBool(wideValue, boolean)) candidate.indicatorUsesCustomColor = boolean;
        else if (wideKey == L"pinnedWindowOutline" && ParseBool(wideValue, boolean)) candidate.pinnedWindowOutline = boolean;
        else if (wideKey == L"indicatorCustomColor" && IsValidHexColor(wideValue)) candidate.indicatorCustomColor = wideValue;
        else if (wideKey == L"appIndicatorColor") ParseAppIndicatorColor(wideValue, candidate);
        else if (wideKey == L"revealHotkeyEnabled" && ParseBool(wideValue, boolean)) candidate.revealHotkeyEnabled = boolean;
        else if (wideKey == L"revealHotkeyModifiers" && ParseUnsigned(wideValue, unsignedValue)) candidate.revealHotkeyModifiers = unsignedValue;
        else if (wideKey == L"revealHotkeyVirtualKey" && ParseUnsigned(wideValue, unsignedValue)) candidate.revealHotkeyVirtualKey = unsignedValue;
        else if (wideKey == L"stowHotkeyEnabled" && ParseBool(wideValue, boolean)) candidate.stowHotkeyEnabled = boolean;
        else if (wideKey == L"stowHotkeyModifiers" && ParseUnsigned(wideValue, unsignedValue)) candidate.stowHotkeyModifiers = unsignedValue;
        else if (wideKey == L"stowHotkeyVirtualKey" && ParseUnsigned(wideValue, unsignedValue)) candidate.stowHotkeyVirtualKey = unsignedValue;
        else if (wideKey == L"launchAtLogin" && ParseBool(wideValue, boolean)) candidate.launchAtLogin = boolean;
        else if (wideKey == L"language" && !wideValue.empty()) candidate.language = wideValue;
        else if (wideKey == L"updateCheckFrequency" && !wideValue.empty()) candidate.updateCheckFrequency = wideValue;
        else if (wideKey == L"managedProcessPaths") ParseManagedProcessPaths(wideValue, candidate.managedProcessPaths);
        else if (wideKey == L"knownApp") AddKnownAppPath(candidate.knownAppPaths, wideValue);
    }
    if (input.bad() || !versionSeen) {
        Log(L"Could not finish reading config file %ls", path.c_str());
        return LoadStatus::unreadable;
    }
    Clamp(candidate);
    // The registry is the source of truth for the effective login item. The
    // config value remains useful on systems where registry access is denied.
    candidate.launchAtLogin = IsLaunchAtLoginEnabled();
    *this = std::move(candidate);
    return LoadStatus::loaded;
}

bool AppConfig::LoadSerialized(const std::wstring& serialized) {
    AppConfig candidate = *this;
    // Repeated entries represent the complete collection, including an empty one.
    candidate.appIndicatorColors.clear();
    // knownAppPaths is deliberately not parsed here. The companion does not
    // own that record: it reads the list from disk to offer a colour and never
    // sends it back, so a payload that predates the key - or a companion that
    // never knew about it - leaves the native list exactly as it was instead
    // of erasing it on every Apply.
    std::wistringstream input(serialized);
    std::wstring line;
    bool versionSeen = false;
    while (std::getline(input, line)) {
        if (!line.empty() && line.back() == L'\r') line.pop_back();
        const std::size_t separator = line.find(L'=');
        if (separator == std::wstring::npos) continue;
        const std::wstring wideKey = Trim(line.substr(0, separator));
        const std::wstring wideValue = Trim(line.substr(separator + 1));
        if (wideKey == L"version") {
            if (versionSeen || wideValue != L"1") return false;
            versionSeen = true;
            continue;
        }

        int integer = 0;
        double decimal = 0.0;
        bool boolean = false;
        UINT unsignedValue = 0;
        if (wideKey == L"hoverDelayMs" && ParseInt(wideValue, integer)) candidate.hoverDelayMs = integer;
        else if (wideKey == L"hoverToleranceX" && ParseDouble(wideValue, decimal)) candidate.hoverToleranceX = decimal;
        else if (wideKey == L"hoverToleranceY" && ParseDouble(wideValue, decimal)) candidate.hoverToleranceY = decimal;
        else if (wideKey == L"collapseDwellMs" && ParseInt(wideValue, integer)) candidate.collapseDwellMs = integer;
        else if (wideKey == L"slideDurationMs" && ParseInt(wideValue, integer)) candidate.slideDurationMs = integer;
        else if (wideKey == L"animationStyle") {
            if (const auto style = ParseAnimationStyle(wideValue)) candidate.animationStyle = *style;
        } else if (wideKey == L"indicatorShowTab" && ParseBool(wideValue, boolean)) candidate.indicatorShowTab = boolean;
        else if (wideKey == L"indicatorOpacity" && ParseDouble(wideValue, decimal)) candidate.indicatorOpacity = decimal;
        else if (wideKey == L"indicatorIconSize" && ParseDouble(wideValue, decimal)) candidate.indicatorIconSize = decimal;
        else if (wideKey == L"indicatorRailWidth" && ParseDouble(wideValue, decimal)) candidate.indicatorRailWidth = decimal;
        else if (wideKey == L"indicatorUsesCustomColor" && ParseBool(wideValue, boolean)) candidate.indicatorUsesCustomColor = boolean;
        else if (wideKey == L"pinnedWindowOutline" && ParseBool(wideValue, boolean)) candidate.pinnedWindowOutline = boolean;
        else if (wideKey == L"indicatorCustomColor" && IsValidHexColor(wideValue)) candidate.indicatorCustomColor = wideValue;
        else if (wideKey == L"appIndicatorColor") ParseAppIndicatorColor(wideValue, candidate);
        else if (wideKey == L"revealHotkeyEnabled" && ParseBool(wideValue, boolean)) candidate.revealHotkeyEnabled = boolean;
        else if (wideKey == L"revealHotkeyModifiers" && ParseUnsigned(wideValue, unsignedValue)) candidate.revealHotkeyModifiers = unsignedValue;
        else if (wideKey == L"revealHotkeyVirtualKey" && ParseUnsigned(wideValue, unsignedValue)) candidate.revealHotkeyVirtualKey = unsignedValue;
        else if (wideKey == L"stowHotkeyEnabled" && ParseBool(wideValue, boolean)) candidate.stowHotkeyEnabled = boolean;
        else if (wideKey == L"stowHotkeyModifiers" && ParseUnsigned(wideValue, unsignedValue)) candidate.stowHotkeyModifiers = unsignedValue;
        else if (wideKey == L"stowHotkeyVirtualKey" && ParseUnsigned(wideValue, unsignedValue)) candidate.stowHotkeyVirtualKey = unsignedValue;
        else if (wideKey == L"launchAtLogin" && ParseBool(wideValue, boolean)) candidate.launchAtLogin = boolean;
        else if (wideKey == L"language" && !wideValue.empty()) candidate.language = wideValue;
        else if (wideKey == L"updateCheckFrequency" && !wideValue.empty()) candidate.updateCheckFrequency = wideValue;
        else if (wideKey == L"managedProcessPaths") {
            ParseManagedProcessPaths(wideValue, candidate.managedProcessPaths);
        }
    }
    if (input.bad() || !versionSeen) return false;
    Clamp(candidate);
    *this = std::move(candidate);
    return true;
}

bool AppConfig::Load(const std::filesystem::path& path) {
    return LoadWithStatus(path) == LoadStatus::loaded;
}

bool AppConfig::Save(const std::filesystem::path& path) const {
    AppConfig sanitized = *this;
    Clamp(sanitized);
    std::error_code error;
    if (!path.parent_path().empty()) std::filesystem::create_directories(path.parent_path(), error);
    if (error) {
        Log(L"Could not create config directory: %ls", path.parent_path().c_str());
        return false;
    }

    const auto temporary = path.wstring() + L".tmp";
    std::wostringstream serialized;
    serialized << L"version=1\n"
               << L"hoverDelayMs=" << sanitized.hoverDelayMs << L"\n"
               << L"hoverToleranceX=" << sanitized.hoverToleranceX << L"\n"
               << L"hoverToleranceY=" << sanitized.hoverToleranceY << L"\n"
               << L"collapseDwellMs=" << sanitized.collapseDwellMs << L"\n"
               << L"slideDurationMs=" << sanitized.slideDurationMs << L"\n"
               << L"animationStyle=" << AnimationStyleName(sanitized.animationStyle) << L"\n"
               << L"indicatorShowTab=" << (sanitized.indicatorShowTab ? 1 : 0) << L"\n"
               << L"indicatorOpacity=" << sanitized.indicatorOpacity << L"\n"
               << L"indicatorIconSize=" << sanitized.indicatorIconSize << L"\n"
               << L"indicatorRailWidth=" << sanitized.indicatorRailWidth << L"\n"
               << L"indicatorUsesCustomColor=" << (sanitized.indicatorUsesCustomColor ? 1 : 0) << L"\n"
               << L"pinnedWindowOutline=" << (sanitized.pinnedWindowOutline ? 1 : 0) << L"\n"
               << L"indicatorCustomColor=" << sanitized.indicatorCustomColor << L"\n"
               << L"revealHotkeyEnabled=" << (sanitized.revealHotkeyEnabled ? 1 : 0) << L"\n"
               << L"revealHotkeyModifiers=" << sanitized.revealHotkeyModifiers << L"\n"
               << L"revealHotkeyVirtualKey=" << sanitized.revealHotkeyVirtualKey << L"\n"
               << L"stowHotkeyEnabled=" << (sanitized.stowHotkeyEnabled ? 1 : 0) << L"\n"
               << L"stowHotkeyModifiers=" << sanitized.stowHotkeyModifiers << L"\n"
               << L"stowHotkeyVirtualKey=" << sanitized.stowHotkeyVirtualKey << L"\n"
               << L"launchAtLogin=" << (sanitized.launchAtLogin ? 1 : 0) << L"\n"
               << L"language=" << sanitized.language << L"\n"
               << L"updateCheckFrequency=" << sanitized.updateCheckFrequency << L"\n"
               << L"managedProcessPaths=" << JoinManagedProcessPaths(sanitized.managedProcessPaths)
               << L"\n";
    for (const auto& entry : sanitized.appIndicatorColors) {
        serialized << L"appIndicatorColor=" << entry.color << L"|" << entry.processPath << L"\n";
    }
    // Native-owned record of explicit stows. The companion reads it to offer a
    // per-application colour and never writes it back, so it is serialized on
    // the same version=1 file as everything else without a new key namespace.
    for (const auto& path : sanitized.knownAppPaths) {
        serialized << L"knownApp=" << path << L"\n";
    }
    const auto utf8 = EncodeUtf8(serialized.str());
    if (!utf8.has_value()) return false;

    std::ofstream output(std::filesystem::path(temporary), std::ios::binary | std::ios::trunc);
    if (!output) return false;
    output.write(utf8->data(), static_cast<std::streamsize>(utf8->size()));
    output.flush();
    if (!output) return false;
    output.close();
    return MoveFileExW(temporary.c_str(), path.c_str(),
                       MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH) != FALSE;
}

void AppConfig::ResetInteraction() {
    const AppConfig defaults = Defaults();
    hoverDelayMs = defaults.hoverDelayMs;
    hoverToleranceX = defaults.hoverToleranceX;
    hoverToleranceY = defaults.hoverToleranceY;
    collapseDwellMs = defaults.collapseDwellMs;
    slideDurationMs = defaults.slideDurationMs;
    animationStyle = defaults.animationStyle;
    indicatorShowTab = defaults.indicatorShowTab;
    indicatorOpacity = defaults.indicatorOpacity;
    indicatorIconSize = defaults.indicatorIconSize;
    indicatorRailWidth = defaults.indicatorRailWidth;
    indicatorUsesCustomColor = defaults.indicatorUsesCustomColor;
    pinnedWindowOutline = defaults.pinnedWindowOutline;
    indicatorCustomColor = defaults.indicatorCustomColor;
    appIndicatorColors.clear();
    revealHotkeyEnabled = defaults.revealHotkeyEnabled;
    revealHotkeyModifiers = defaults.revealHotkeyModifiers;
    revealHotkeyVirtualKey = defaults.revealHotkeyVirtualKey;
    stowHotkeyEnabled = defaults.stowHotkeyEnabled;
    stowHotkeyModifiers = defaults.stowHotkeyModifiers;
    stowHotkeyVirtualKey = defaults.stowHotkeyVirtualKey;
}

bool AppConfig::IsManagedProcessPath(const std::wstring& path) const noexcept {
    const auto normalized = NormalizeManagedProcessPath(path);
    if (!normalized.has_value()) return false;
    return std::any_of(managedProcessPaths.begin(), managedProcessPaths.end(),
        [&normalized](const std::wstring& existing) {
            return CompareStringOrdinal(existing.c_str(), -1, normalized->c_str(), -1, TRUE) ==
                   CSTR_EQUAL;
        });
}

bool AppConfig::AddManagedProcessPath(const std::wstring& path) {
    const auto normalized = NormalizeManagedProcessPath(path);
    if (!normalized.has_value()) return false;
    if (!IsManagedProcessPath(*normalized)) managedProcessPaths.push_back(*normalized);
    return true;
}

bool AppConfig::IsKnownAppPath(const std::wstring& path) const noexcept {
    const auto normalized = NormalizeManagedProcessPath(path);
    if (!normalized.has_value()) return false;
    return std::any_of(knownAppPaths.begin(), knownAppPaths.end(),
        [&normalized](const std::wstring& existing) {
            return CompareStringOrdinal(existing.c_str(), -1, normalized->c_str(), -1, TRUE) ==
                   CSTR_EQUAL;
        });
}

bool AppConfig::RememberKnownAppPath(const std::wstring& path) {
    return AddKnownAppPath(knownAppPaths, path);
}

COLORREF AppConfig::IndicatorColor() const noexcept {
    if (!IsValidHexColor(indicatorCustomColor)) return RGB(10, 132, 255);
    return HexColor(indicatorCustomColor);
}

std::optional<COLORREF> AppConfig::ConfiguredIndicatorColor(const std::wstring& path) const {
    const auto normalized = NormalizeAppIndicatorPath(path);
    if (normalized) {
        for (auto entry = appIndicatorColors.rbegin(); entry != appIndicatorColors.rend(); ++entry) {
            if (IsValidHexColor(entry->color) &&
                CompareStringOrdinal(entry->processPath.c_str(), -1,
                                     normalized->c_str(), -1, TRUE) == CSTR_EQUAL) {
                return HexColor(entry->color);
            }
        }
    }
    return indicatorUsesCustomColor ? std::optional<COLORREF>(IndicatorColor()) : std::nullopt;
}

std::filesystem::path AppConfig::DefaultPath() {
    std::wstring value(32768, L'\0');
    const DWORD length = GetEnvironmentVariableW(L"LOCALAPPDATA", value.data(),
                                                 static_cast<DWORD>(value.size()));
    if (length != 0 && length < value.size()) {
        value.resize(length);
        return std::filesystem::path(value) / kConfigDirectory / L"config.v1.ini";
    }
    return std::filesystem::path(L"config.v1.ini");
}

bool IsLaunchAtLoginEnabled() noexcept {
    HKEY key = nullptr;
    if (RegOpenKeyExW(HKEY_CURRENT_USER, kRunKey, 0, KEY_QUERY_VALUE, &key) != ERROR_SUCCESS) {
        return false;
    }
    DWORD type = 0;
    DWORD bytes = 0;
    const LONG result = RegQueryValueExW(key, kRunValue, nullptr, &type, nullptr, &bytes);
    RegCloseKey(key);
    return result == ERROR_SUCCESS && (type == REG_SZ || type == REG_EXPAND_SZ) && bytes > 0;
}

bool SetLaunchAtLoginEnabled(bool enabled) noexcept {
    HKEY key = nullptr;
    if (enabled) {
        if (RegCreateKeyExW(HKEY_CURRENT_USER, kRunKey, 0, nullptr, 0, KEY_SET_VALUE,
                            nullptr, &key, nullptr) != ERROR_SUCCESS) {
            return false;
        }
        const std::wstring module = ModulePath();
        if (module.empty()) {
            RegCloseKey(key);
            return false;
        }
        const std::wstring command = L"\"" + module + L"\" --background";
        const DWORD bytes = static_cast<DWORD>((command.size() + 1) * sizeof(wchar_t));
        const LONG result = RegSetValueExW(key, kRunValue, 0, REG_SZ,
                                           reinterpret_cast<const BYTE*>(command.c_str()), bytes);
        RegCloseKey(key);
        return result == ERROR_SUCCESS;
    }
    if (RegOpenKeyExW(HKEY_CURRENT_USER, kRunKey, 0, KEY_SET_VALUE, &key) != ERROR_SUCCESS) {
        return true;
    }
    const LONG result = RegDeleteValueW(key, kRunValue);
    RegCloseKey(key);
    return result == ERROR_SUCCESS || result == ERROR_FILE_NOT_FOUND;
}

} // namespace ledge::native
