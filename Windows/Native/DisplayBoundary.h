#pragma once

#include <cstddef>
#include <optional>
#include <vector>

namespace ledge::native {

// One monitor as observed by EnumDisplayMonitors + GetMonitorInfoW +
// GetDpiForMonitor.
//
// The effective DPI is part of the snapshot: the hidden host does not receive
// every monitor's WM_DPICHANGED, and the per-window GetDpiForWindow() fallback
// only re-homes a stowed window without opening the settling window, so a
// scale-only change has to be detectable from this probe.
struct MonitorBox {
    long long left = 0;
    long long top = 0;
    long long right = 0;
    long long bottom = 0;
    long long workLeft = 0;
    long long workTop = 0;
    long long workRight = 0;
    long long workBottom = 0;
    bool primary = false;
    // Effective DPI of this monitor (GetDpiForMonitor / MDT_EFFECTIVE_DPI). It
    // is part of the snapshot because the hidden host does not receive every
    // monitor's WM_DPICHANGED, so a scale-only change must be detectable here.
    unsigned dpi = 0;

    friend bool operator==(const MonitorBox& a, const MonitorBox& b) noexcept {
        return a.left == b.left && a.top == b.top && a.right == b.right &&
               a.bottom == b.bottom && a.workLeft == b.workLeft &&
               a.workTop == b.workTop && a.workRight == b.workRight &&
               a.workBottom == b.workBottom && a.primary == b.primary &&
               a.dpi == b.dpi;
    }
};

// Monitor enumeration order is not part of the contract, so the snapshot is a
// plain list and comparison is order-independent with no fixed upper bound.
using DisplayTopology = std::vector<MonitorBox>;

// One enumeration attempt. `failed` is set by the platform callback whenever a
// per-monitor read fails; it is explicit because EnumDisplayMonitors does not
// reliably surface a callback failure through its own return value.
struct TopologyCapture {
    DisplayTopology monitors;
    bool failed = false;
};

// Rejects a partial or empty capture so a failed read can never be written as a
// baseline. The retained snapshot is only ever replaced by a complete read.
inline std::optional<DisplayTopology> AcceptTopologyCapture(
    TopologyCapture capture) noexcept {
    if (capture.failed || capture.monitors.empty()) return std::nullopt;
    return std::move(capture.monitors);
}

inline bool SameDisplayTopology(const DisplayTopology& a,
                                const DisplayTopology& b) noexcept {
    if (a.size() != b.size()) return false;
    std::vector<bool> matched(b.size(), false);
    for (const auto& box : a) {
        bool found = false;
        for (std::size_t index = 0; index < b.size(); ++index) {
            if (!matched[index] && b[index] == box) {
                matched[index] = true;
                found = true;
                break;
            }
        }
        if (!found) return false;
    }
    return true;
}

// The decision boundary for a display-related message. Only an authoritative
// system message (WM_DISPLAYCHANGE / WM_DPICHANGED) or an actually observed
// geometry change is a boundary. WM_SETTINGCHANGE alone never is: its lParam is
// not a documented parameter discriminator, and unrelated
// theme/locale/environment broadcasts must not extend the settling window.
constexpr bool IsDisplayBoundary(unsigned message, bool topologyChanged,
                                 unsigned messageDisplayChange,
                                 unsigned messageDpiChanged) noexcept {
    return message == messageDisplayChange || message == messageDpiChanged ||
           topologyChanged;
}

enum class TopologyProbeOutcome { readFailed, unchanged, changed };

// Production state transition for a topology probe. `captured` is nullopt when
// the platform read failed or returned no monitors; the retained snapshot is
// then left untouched so a failed read neither fabricates a boundary nor
// consumes the next genuine change. The first successful read after an invalid
// baseline is reported as `changed` on purpose: the app could not prove the
// layout was unchanged, so it conservatively re-homes once.
inline TopologyProbeOutcome ApplyTopologyProbe(
    DisplayTopology& retained, bool& valid,
    const std::optional<DisplayTopology>& captured) noexcept {
    if (!captured.has_value() || captured->empty()) {
        return TopologyProbeOutcome::readFailed;
    }
    const bool changed = !valid || !SameDisplayTopology(retained, *captured);
    retained = *captured;
    valid = true;
    return changed ? TopologyProbeOutcome::changed
                   : TopologyProbeOutcome::unchanged;
}

} // namespace ledge::native
