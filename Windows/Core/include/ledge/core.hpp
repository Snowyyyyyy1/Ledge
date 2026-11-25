#pragma once

#include <cstdint>
#include <optional>
#include <string>
#include <vector>

namespace ledge::core {

// All coordinates use a top-left origin and increase down/right, matching the
// coordinate system a future Win32 adapter can expose.
struct Point {
    double x = 0.0;
    double y = 0.0;
};

struct Size {
    double width = 0.0;
    double height = 0.0;
};

struct Rect {
    Point origin{};
    Size size{};

    constexpr double minX() const noexcept { return origin.x; }
    constexpr double minY() const noexcept { return origin.y; }
    constexpr double maxX() const noexcept { return origin.x + size.width; }
    constexpr double maxY() const noexcept { return origin.y + size.height; }
    constexpr double midX() const noexcept { return origin.x + size.width / 2.0; }
    constexpr double midY() const noexcept { return origin.y + size.height / 2.0; }
};

struct ScreenBox {
    Rect full{};     // Physical display bounds; used for true off-screen stow.
    Rect visible{};  // Work area; excludes taskbar and other reserved UI.
};

enum class Edge { left, right };

// Curves shared by the macOS settings contract and the Windows geometry
// adapter. The native layer owns the timer and window writes; this enum and
// its pure progress function keep the motion deterministic and testable.
enum class AnimationStyle {
    classic,
    linear,
    easeIn,
    easeOut,
    systemDefault,
    smoothSpring,
    snappy,
    notchDrop,
};

double animationProgress(AnimationStyle style, double input) noexcept;

struct EdgeMember {
    std::uint64_t id = 0;
    std::string identity;
    double top = 0.0;
    double height = 0.0;
};

struct EdgeSegment {
    std::uint64_t id = 0;
    double top = 0.0;
    double height = 0.0;
    // Zero means that no same-identity sibling exists on this edge.
    int ordinal = 0;
};

inline constexpr double minimumSegmentHeight = 56.0;

std::vector<EdgeSegment> deriveSegments(std::vector<EdgeMember> members,
                                        Rect visibleFrame);

enum class PlacementKind { floating, snapped, expanded };

enum class ExpandedWatchPhase { awaitingRelease, grace, tracking };
enum class ExpandedWatchDecision { keep, collapse };
// Foreground ownership is sampled asynchronously on Windows. Unknown means
// that a target-owned transient surface is in the middle of opening/closing;
// it must not be treated as an outside-app sample.
// active is the managed main HWND; transient is a target-owned interaction
// surface whose bounds must count as inside the expanded application.
enum class ExpandedWatchActivity { inactive, active, transient, unknown };

struct Placement {
    PlacementKind kind = PlacementKind::floating;
    std::optional<Edge> edge{};

    static constexpr Placement floating() noexcept { return {}; }
    static constexpr Placement snapped(Edge value) noexcept {
        return {PlacementKind::snapped, value};
    }
    static constexpr Placement expanded(Edge value) noexcept {
        return {PlacementKind::expanded, value};
    }
};

// restoreOrigin is the pre-snap origin. It survives collapsed/expanded
// transitions and is consumed when the window is released back to floating.
struct WindowState {
    Rect frame{};
    Placement placement = Placement::floating();
    std::optional<Point> restoreOrigin{};
};

// Pure expanded-state watcher. The native adapter supplies sampled input and
// a monotonic timestamp; keeping this reducer platform-free makes the timing
// contract testable on every host.
class ExpandedWatchPolicy final {
public:
    void reset() noexcept;
    void begin(bool afterReveal, double now, double revealGrace, double collapseDwell) noexcept;
    void setPinned(bool pinned) noexcept;
    ExpandedWatchDecision step(double now, bool mouseInside, bool mouseDown, bool appActive) noexcept;
    ExpandedWatchDecision step(double now, bool mouseInside, bool mouseDown,
                               ExpandedWatchActivity activity) noexcept;

    ExpandedWatchPhase phase() const noexcept { return phase_; }
    bool pinned() const noexcept { return pinned_; }

private:
    ExpandedWatchPhase phase_ = ExpandedWatchPhase::tracking;
    double graceUntil_ = 0.0;
    double outsideSince_ = 0.0;
    double revealGrace_ = 2.5;
    double collapseDwell_ = 0.22;
    bool hasOutsideSince_ = false;
    bool sawAppActive_ = false;
    bool previousMouseDown_ = false;
    bool pressBeganInside_ = false;
    bool pinned_ = false;
};

inline constexpr double visualPeek = 1.0;
inline constexpr double edgeProximity = 40.0;
inline constexpr double landedTolerance = 4.0;

std::optional<Edge> snapDecision(Rect windowFrame, Rect visibleFrame, Point mouseLocation);
Edge stowEdge(Rect windowFrame, Rect visibleFrame) noexcept;
// Hotkey stow side with the shared-seam exclusion. An edge that borders another
// monitor is not a desktop edge: a window collapsed past it lands on that
// monitor in full view. The nearer edge falls back to the other one, and a
// monitor sandwiched between two others has nowhere to stow.
std::optional<Edge> stowEdge(Rect windowFrame, Rect visibleFrame,
                             bool leftEdgeShared, bool rightEdgeShared) noexcept;
Edge nearerEdge(Rect windowFrame, Rect visibleFrame) noexcept;

Point collapsedOrigin(Edge edge, Rect windowFrame, ScreenBox screen) noexcept;
Point expandedOrigin(Edge edge, Rect windowFrame, Rect visibleFrame) noexcept;

bool isLanded(Rect actual, Rect expected, double tolerance = landedTolerance) noexcept;
bool isReachable(Rect windowFrame, const Rect* visibleFrames, unsigned count) noexcept;

WindowState snap(WindowState state, Edge edge, ScreenBox screen) noexcept;
WindowState expand(WindowState state, Rect visibleFrame) noexcept;
WindowState collapse(WindowState state, ScreenBox screen) noexcept;
WindowState release(WindowState state) noexcept;

} // namespace ledge::core
